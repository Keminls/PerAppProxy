#import "PPPLog.h"
#import "PPPVersion.h"

#include <pthread.h>
#include <time.h>
#include <string.h>
#include <errno.h>
#include <sys/time.h>
#include <mach/mach_time.h>

#pragma mark - Monotonic clock

double PPPMonotonicSeconds(void) {
    static mach_timebase_info_data_t info = {0, 0};
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (mach_timebase_info(&info) != KERN_SUCCESS) {
            info.numer = 1; info.denom = 1;
        }
    });
    uint64_t t = mach_absolute_time();
    return (double)t * (double)info.numer / (double)info.denom / 1e9;
}

/** Cheap wall-clock timestamp. Pure C so it is safe during dyld init and on
 *  the connect() hot path (no NSDateFormatter / NSLocale allocation). */
static NSString *PPPTimestamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    return [NSString stringWithFormat:@"%02d:%02d:%02d.%03d",
            tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000)];
}

#pragma mark - State

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<NSString *> *g_lines = nil;
static NSMutableDictionary<NSString *, NSNumber *> *g_throttle = nil;

static const NSUInteger kMaxLines = 600;
static BOOL g_verbose = NO;
static BOOL g_consoleEnabled = YES;
static NSUInteger g_suppressed = 0;

typedef struct {
    NSUInteger total;
    NSUInteger proxied;
    NSUInteger direct;
    NSUInteger success;
    NSUInteger failure;
    NSUInteger quicBlocked;
    NSUInteger timed;
    double     totalMs;
    double     maxMs;

    /* Passive observation: TCP connects seen while redirection is off. */
    NSUInteger observed;
    NSUInteger observedViaProxy;
    NSUInteger observedDirect;
    NSUInteger observedFailed;
    NSUInteger dnsQueries;
    NSUInteger dnsFailures;
    double     dnsTotalMs;
    double     dnsMaxMs;
    NSUInteger sessionsCreated;
    NSUInteger dictReads;

    /* NSURLSessionTask watchdog outcomes (network vs business vs cancelled). */
    NSUInteger requestsTracked;
    NSUInteger requestsLongLived;
    NSUInteger requestsFinished;
    NSUInteger requestsSucceeded;
    NSUInteger requestsFailed;
    NSUInteger requestsHTTPErrors;
    NSUInteger requestsCancelled;
    NSUInteger requestsFastReleased;
    NSUInteger requestsUnknown;
    NSUInteger requestsOver20s;
    NSUInteger requestsTimed;       // non-long-lived results folded into the average
    double     requestTotalSeconds;
    double     requestMaxSeconds;

    /* Burst / queue diagnostics: how many requests the app fires inside one
     * second. */
    NSUInteger batchCurrent;
    NSUInteger batchMax;
    double     batchWindowStart;

    /* dev.21: domain short-circuit + honest per-host concurrency. batchMax is
     * a GLOBAL count across all domains — it does NOT tell us whether any
     * single host hit CFNetwork's ~6 connection limit. hostBurstMax tracks the
     * busiest single host per 1s window instead. */
    NSUInteger shortCircuited;
    NSUInteger hostBurstMax;
    NSUInteger videoRelayHooks;
} PPPStats;

static PPPStats g_stats;
static NSMutableArray<NSString *> *g_recentFailures = nil;
static NSMutableArray<NSString *> *g_recentObservations = nil;
static NSMutableArray<NSString *> *g_recentRequests = nil;
/** host -> @{ @"n": count, @"fail": network/http failures, @"sum": seconds,
 *  @"max": seconds }. Lets the report name the domain that drags the batch. */
static NSMutableDictionary<NSString *, NSMutableDictionary *> *g_hostStats = nil;
/** host -> @{ @"start": double, @"current": count, @"max": count } for the
 *  per-host 1-second launch burst. Written on the resume hot path under g_lock. */
static NSMutableDictionary<NSString *, NSMutableDictionary *> *g_hostBurst = nil;
/** host -> count of short-circuited requests. */
static NSMutableDictionary<NSString *, NSNumber *> *g_shortHosts = nil;
/** Host with the largest per-host 1s burst (for the report). */
static NSString *g_hostBurstLeader = nil;

static const NSUInteger kMaxObservations = 14;
static const NSUInteger kMaxRecentRequests = 12;

static NSString *PPPLevelName(PPPLogLevel level) {
    switch (level) {
        case PPPLogLevelError:   return @"E";
        case PPPLogLevelWarning: return @"W";
        case PPPLogLevelInfo:    return @"I";
        case PPPLogLevelDebug:   return @"D";
        case PPPLogLevelTrace:   return @"T";
    }
    return @"?";
}

static void PPPEnsureStateLocked(void) {
    if (!g_lines) {
        g_lines = [[NSMutableArray alloc] initWithCapacity:kMaxLines];
        g_throttle = [[NSMutableDictionary alloc] init];
        g_recentFailures = [[NSMutableArray alloc] init];
        g_recentObservations = [[NSMutableArray alloc] init];
        g_recentRequests = [[NSMutableArray alloc] init];
    }
    // Older buffers may predate the request-outcome array (defensive).
    if (!g_recentRequests) g_recentRequests = [[NSMutableArray alloc] init];
    if (!g_hostStats) g_hostStats = [[NSMutableDictionary alloc] init];
    if (!g_hostBurst) g_hostBurst = [[NSMutableDictionary alloc] init];
    if (!g_shortHosts) g_shortHosts = [[NSMutableDictionary alloc] init];
}

#pragma mark - Configuration

void PPPLogSetVerbose(BOOL verbose) {
    pthread_mutex_lock(&g_lock);
    g_verbose = verbose;
    pthread_mutex_unlock(&g_lock);
    PPPLogWrite(PPPLogLevelInfo, @"log", @"verbose logging %@", verbose ? @"ON" : @"OFF");
}

BOOL PPPLogIsVerbose(void) {
    pthread_mutex_lock(&g_lock);
    BOOL v = g_verbose;
    pthread_mutex_unlock(&g_lock);
    return v;
}

void PPPLogSetConsoleEnabled(BOOL enabled) {
    pthread_mutex_lock(&g_lock);
    g_consoleEnabled = enabled;
    pthread_mutex_unlock(&g_lock);
}

#pragma mark - Writing

static void PPPLogCommit(PPPLogLevel level, NSString *tag, NSString *message) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    BOOL verbose = g_verbose;
    BOOL console = g_consoleEnabled;
    if (level >= PPPLogLevelDebug && !verbose) {
        g_suppressed++;
        pthread_mutex_unlock(&g_lock);
        return;
    }
    NSString *tagPart = tag.length ? [NSString stringWithFormat:@"[%@] ", tag] : @"";
    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@%@", PPPTimestamp(),
                      PPPLevelName(level), tagPart, message];
    [g_lines addObject:line];
    if (g_lines.count > kMaxLines) {
        [g_lines removeObjectsInRange:NSMakeRange(0, g_lines.count - kMaxLines)];
    }
    pthread_mutex_unlock(&g_lock);

    if (console) {
        NSLog(@"[PerAppProxy][%@]%@ %@", PPPLevelName(level),
              tag.length ? [NSString stringWithFormat:@"[%@]", tag] : @"", message);
    }
}

void PPPLogWriteV(PPPLogLevel level, NSString *tag, NSString *format, va_list args) {
    if (!format) return;
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    PPPLogCommit(level, tag ?: @"", message);
}

void PPPLogWrite(PPPLogLevel level, NSString *tag, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    PPPLogWriteV(level, tag, format, args);
    va_end(args);
}

void PPPLogThrottled(NSString *key, NSTimeInterval minInterval, PPPLogLevel level,
                     NSString *tag, NSString *format, ...) {
    double now = PPPMonotonicSeconds();
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSNumber *last = g_throttle[key];
    if (last && (now - last.doubleValue) < minInterval) {
        g_suppressed++;
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_throttle[key] = @(now);
    if (g_throttle.count > 256) [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);

    va_list args;
    va_start(args, format);
    PPPLogWriteV(level, tag, format, args);
    va_end(args);
}

#pragma mark - Passive observation

BOOL PPPLogShouldSample(NSString *key, NSTimeInterval minInterval) {
    double now = PPPMonotonicSeconds();
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSNumber *last = g_throttle[key];
    if (last && (now - last.doubleValue) < minInterval) {
        g_suppressed++;
        pthread_mutex_unlock(&g_lock);
        return NO;
    }
    g_throttle[key] = @(now);
    if (g_throttle.count > 512) [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);
    return YES;
}

/** Non-blocking sockets legitimately return -1/EINPROGRESS on every connect. */
static BOOL PPPConnectResultIsBenign(int result, int errorNumber) {
    if (result == 0) return YES;
    return errorNumber == EINPROGRESS || errorNumber == EALREADY ||
           errorNumber == EISCONN;
}

static void PPPAppendObservationLocked(NSString *line) {
    [g_recentObservations insertObject:[NSString stringWithFormat:@"%@ %@",
                                        PPPTimestamp(), line] atIndex:0];
    if (g_recentObservations.count > kMaxObservations) {
        [g_recentObservations removeLastObject];
    }
}

void PPPLogRecordObservedConnect(BOOL viaProxy, int result, int errorNumber,
                                 double milliseconds, NSString *sampleLine) {
    BOOL failed = !PPPConnectResultIsBenign(result, errorNumber);
    PPPLogLevel level = (!viaProxy || failed) ? PPPLogLevelWarning : PPPLogLevelInfo;
    (void)milliseconds;  // folded into the sample line; kept for API symmetry

    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.observed++;
    if (viaProxy) g_stats.observedViaProxy++; else g_stats.observedDirect++;
    if (failed) g_stats.observedFailed++;
    if (sampleLine.length) PPPAppendObservationLocked(sampleLine);
    pthread_mutex_unlock(&g_lock);

    // PPPLogCommit takes g_lock itself, so it must run after unlocking.
    if (sampleLine.length) PPPLogCommit(level, @"obs", sampleLine);
}

void PPPLogRecordDNS(int rc, NSUInteger addressCount, double milliseconds,
                     NSString *sampleLine) {
    BOOL failed = (rc != 0);
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.dnsQueries++;
    if (failed) g_stats.dnsFailures++;
    g_stats.dnsTotalMs += milliseconds;
    if (milliseconds > g_stats.dnsMaxMs) g_stats.dnsMaxMs = milliseconds;
    if (sampleLine.length) PPPAppendObservationLocked(sampleLine);
    pthread_mutex_unlock(&g_lock);
    (void)addressCount;

    if (sampleLine.length) {
        PPPLogLevel level = (failed || milliseconds > 200.0)
            ? PPPLogLevelWarning : PPPLogLevelDebug;
        PPPLogCommit(level, @"dns", sampleLine);
    }
}

void PPPLogRecordSessionCreated(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.sessionsCreated++;
    pthread_mutex_unlock(&g_lock);
}

void PPPLogRecordProxyDictionaryRead(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.dictReads++;
    pthread_mutex_unlock(&g_lock);
}

#pragma mark - Request outcome accounting

void PPPLogRecordRequestStarted(BOOL longLived) {
    double now = PPPMonotonicSeconds();
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.requestsTracked++;
    if (longLived) g_stats.requestsLongLived++;
    // Count how many requests the app fires inside a 1-second window. A burst
    // much larger than CFNetwork's ~6 connections/host is what produces the
    // "everything stalls, then suddenly all of it completes" pattern.
    if (now - g_stats.batchWindowStart >= 1.0) {
        g_stats.batchWindowStart = now;
        g_stats.batchCurrent = 0;
    }
    g_stats.batchCurrent++;
    if (g_stats.batchCurrent > g_stats.batchMax) g_stats.batchMax = g_stats.batchCurrent;
    pthread_mutex_unlock(&g_lock);
}

static NSString *PPPOutcomeName(PPPRequestOutcome outcome) {
    switch (outcome) {
        case PPPRequestOutcomeSuccess:       return @"成功";
        case PPPRequestOutcomeNetworkError:  return @"网络失败";
        case PPPRequestOutcomeHTTPError:     return @"业务错误";
        case PPPRequestOutcomeCancelled:     return @"已取消";
        case PPPRequestOutcomeFastReleased:  return @"快速完成";
        case PPPRequestOutcomeUnknown:       return @"结果未知";
    }
    return @"?";
}

void PPPLogRecordRequestFinished(NSString *host, NSString *method,
                                 PPPRequestOutcome outcome, BOOL longLived,
                                 double seconds, NSInteger errorCode, NSString *detail) {
    NSString *entry = [NSString stringWithFormat:
        @"%@ %@ %@ · %.1fs · %@%@",
        PPPTimestamp(), method ?: @"GET", host ?: @"?", seconds,
        PPPOutcomeName(outcome),
        detail.length ? [NSString stringWithFormat:@" (%@)", detail] : @""];
    (void)errorCode;

    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.requestsFinished++;
    switch (outcome) {
        case PPPRequestOutcomeSuccess:       g_stats.requestsSucceeded++; break;
        case PPPRequestOutcomeNetworkError:  g_stats.requestsFailed++; break;
        case PPPRequestOutcomeHTTPError:     g_stats.requestsHTTPErrors++; break;
        case PPPRequestOutcomeCancelled:     g_stats.requestsCancelled++; break;
        case PPPRequestOutcomeFastReleased:  g_stats.requestsFastReleased++; break;
        case PPPRequestOutcomeUnknown:       g_stats.requestsUnknown++; break;
    }
    // Long-lived WebSocket/stream tasks never "complete" on a useful timescale;
    // folding their 60–90s lifetime into the average would be misleading.
    if (!longLived) {
        g_stats.requestsTimed++;
        if (seconds >= 20.0) g_stats.requestsOver20s++;
        g_stats.requestTotalSeconds += seconds;
        if (seconds > g_stats.requestMaxSeconds) g_stats.requestMaxSeconds = seconds;
    }
    // Per-host aggregation: names the domain that is actually dragging the
    // batch down, instead of making the user guess from 12 raw log lines.
    NSString *key = host.length ? host : @"?";
    NSMutableDictionary *h = g_hostStats[key];
    if (!h) {
        h = [NSMutableDictionary dictionaryWithObjectsAndKeys:
             @0, @"n", @0, @"fail", @0, @"slow", @0.0, @"sum", @0.0, @"max", nil];
        g_hostStats[key] = h;
    }
    h[@"n"] = @([(NSNumber *)h[@"n"] unsignedIntegerValue] + 1);
    BOOL bad = (outcome == PPPRequestOutcomeNetworkError ||
                outcome == PPPRequestOutcomeUnknown);
    if (bad) h[@"fail"] = @([(NSNumber *)h[@"fail"] unsignedIntegerValue] + 1);
    if (!longLived) {
        if (seconds >= 3.0) h[@"slow"] = @([(NSNumber *)h[@"slow"] unsignedIntegerValue] + 1);
        h[@"sum"] = @([(NSNumber *)h[@"sum"] doubleValue] + seconds);
        if (seconds > [(NSNumber *)h[@"max"] doubleValue]) h[@"max"] = @(seconds);
    }
    // Fast releases are healthy noise. Keep them in the counters but NOT in
    // the 12-slot detail list, otherwise they bury the few real failures the
    // user needs to see (dev.19 showed 26 "unknown" lines crowding out errors).
    if (outcome != PPPRequestOutcomeFastReleased) {
        [g_recentRequests insertObject:entry atIndex:0];
        if (g_recentRequests.count > kMaxRecentRequests) [g_recentRequests removeLastObject];
    }
    pthread_mutex_unlock(&g_lock);
}

NSUInteger PPPLogObservedConnectCount(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSUInteger n = g_stats.observed;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSUInteger PPPLogDNSQueryCount(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSUInteger n = g_stats.dnsQueries;
    pthread_mutex_unlock(&g_lock);
    return n;
}

#pragma mark - Domain short-circuit / per-host burst

void PPPLogRecordShortCircuited(NSString *host) {
    NSString *key = host.length ? [host lowercaseString] : @"?";
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.shortCircuited++;
    NSUInteger n = [(NSNumber *)g_shortHosts[key] unsignedIntegerValue] + 1;
    g_shortHosts[key] = @(n);
    pthread_mutex_unlock(&g_lock);
    // Throttled so a telemetry SDK retrying 20x/s cannot flood the ring buffer.
    PPPLogThrottled([NSString stringWithFormat:@"short-%@", key], 3.0,
                    PPPLogLevelInfo, @"block",
                    @"拦截(不发送) %@ · 累计 %lu 次 · 未建立 CONNECT 隧道",
                    key, (unsigned long)n);
}

void PPPLogRecordHostBurst(NSString *host) {
    double now = PPPMonotonicSeconds();
    NSString *key = host.length ? [host lowercaseString] : @"?";
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSMutableDictionary *entry = g_hostBurst[key];
    if (!entry) {
        entry = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                 @(now), @"start", @0, @"current", @0, @"max", nil];
        g_hostBurst[key] = entry;
    }
    double start = [(NSNumber *)entry[@"start"] doubleValue];
    NSUInteger current = [(NSNumber *)entry[@"current"] unsignedIntegerValue];
    if (now - start >= 1.0) {
        entry[@"start"] = @(now);
        current = 0;
    }
    current++;
    entry[@"current"] = @(current);
    NSUInteger perHostMax = [(NSNumber *)entry[@"max"] unsignedIntegerValue];
    if (current > perHostMax) {
        perHostMax = current;
        entry[@"max"] = @(perHostMax);
    }
    if (current > g_stats.hostBurstMax) {
        g_stats.hostBurstMax = current;
        g_hostBurstLeader = [key copy];
    }
    pthread_mutex_unlock(&g_lock);
}

void PPPLogRecordVideoRelayHook(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.videoRelayHooks++;
    pthread_mutex_unlock(&g_lock);
}

NSUInteger PPPLogVideoRelayHookCount(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSUInteger n = g_stats.videoRelayHooks;
    pthread_mutex_unlock(&g_lock);
    return n;
}

NSString *PPPLogWorstHost(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSString *worst = nil;
    double worstScore = 0.0;
    for (NSString *host in g_hostStats) {
        if ([host isEqualToString:@"?"] || host.length == 0) continue;
        NSDictionary *h = g_hostStats[host];
        NSUInteger fail = [(NSNumber *)h[@"fail"] unsignedIntegerValue];
        NSUInteger slow = [(NSNumber *)h[@"slow"] unsignedIntegerValue];
        double max = [(NSNumber *)h[@"max"] doubleValue];
        double score = fail * 10.0 + slow * 3.0 + max;
        if (score > worstScore) { worstScore = score; worst = host; }
    }
    pthread_mutex_unlock(&g_lock);
    return worst;
}

#pragma mark - Connection accounting

void PPPLogRecordConnection(NSString *endpoint, BOOL proxied, BOOL success,
                            double milliseconds, NSString *reason) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.total++;
    if (proxied) g_stats.proxied++; else g_stats.direct++;
    if (success) g_stats.success++; else g_stats.failure++;
    if (milliseconds > 0) {
        g_stats.timed++;
        g_stats.totalMs += milliseconds;
        if (milliseconds > g_stats.maxMs) g_stats.maxMs = milliseconds;
    }
    if (!success) {
        NSString *entry = [NSString stringWithFormat:@"%@ %@ → 失败%@",
                           PPPTimestamp(), endpoint ?: @"?",
                           reason.length ? [NSString stringWithFormat:@" (%@)", reason] : @""];
        [g_recentFailures insertObject:entry atIndex:0];
        if (g_recentFailures.count > 8) [g_recentFailures removeLastObject];
    }
    pthread_mutex_unlock(&g_lock);
}

void PPPLogRecordBlockedQUIC(NSString *endpoint) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    g_stats.quicBlocked++;
    pthread_mutex_unlock(&g_lock);
}

void PPPLogResetStats(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    memset(&g_stats, 0, sizeof(g_stats));
    [g_recentFailures removeAllObjects];
    [g_recentObservations removeAllObjects];
    [g_recentRequests removeAllObjects];
    [g_hostStats removeAllObjects];
    [g_hostBurst removeAllObjects];
    [g_shortHosts removeAllObjects];
    g_hostBurstLeader = nil;
    g_suppressed = 0;
    [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);
    PPPLogWrite(PPPLogLevelInfo, @"diag", @"统计已重置");
}

NSString *PPPLogDiagnosticsSummary(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    PPPStats s = g_stats;
    NSUInteger suppressed = g_suppressed;
    pthread_mutex_unlock(&g_lock);

    double avg = s.timed ? (s.totalMs / (double)s.timed) : 0;
    double dnsAvg = s.dnsQueries ? (s.dnsTotalMs / (double)s.dnsQueries) : 0;
    double reqAvg = s.requestsTimed
        ? (s.requestTotalSeconds / (double)s.requestsTimed) : 0;
    return [NSString stringWithFormat:
            @"代理握手 %lu (成功 %lu / 失败 %lu, 均 %.0fms) · UDP阻断 %lu\n"
            @"观测连接 %lu (经代理 %lu / 直连 %lu / 失败 %lu) · DNS %lu 次 · 会话 %lu · 抑制 %lu\n"
            @"请求 %lu (成功 %lu / 快速完成 %lu / 失败 %lu / 业务错误 %lu / 取消 %lu / >20s %lu, 均 %.1fs)\n"
            @"批量峰值 %lu 个/秒(跨域名) · 单主机峰值 %lu · 域名短路 %lu",
            (unsigned long)s.total, (unsigned long)s.success, (unsigned long)s.failure, avg,
            (unsigned long)s.quicBlocked,
            (unsigned long)s.observed, (unsigned long)s.observedViaProxy,
            (unsigned long)s.observedDirect, (unsigned long)s.observedFailed,
            (unsigned long)s.dnsQueries,
            (unsigned long)s.sessionsCreated, (unsigned long)suppressed,
            (unsigned long)s.requestsTracked, (unsigned long)s.requestsSucceeded,
            (unsigned long)s.requestsFastReleased,
            (unsigned long)s.requestsFailed, (unsigned long)s.requestsHTTPErrors,
            (unsigned long)s.requestsCancelled, (unsigned long)s.requestsOver20s,
            reqAvg,
            (unsigned long)s.batchMax, (unsigned long)s.hostBurstMax,
            (unsigned long)s.shortCircuited];
}

NSString *PPPLogDiagnosticsReport(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    PPPStats s = g_stats;
    NSUInteger suppressed = g_suppressed;
    NSArray *failures = [g_recentFailures copy];
    NSArray *observations = [g_recentObservations copy];
    NSArray *requests = [g_recentRequests copy];
    // Deep-snapshot under the lock: the inner NSMutableDictionary values are
    // shared pointers, so copying only the outer dict would still race with
    // network-thread writers. Rank by "drag" = failures*10 + slow*3 + max.
    NSMutableArray<NSDictionary *> *ranked = [NSMutableArray arrayWithCapacity:g_hostStats.count];
    for (NSString *host in g_hostStats) {
        NSDictionary *h = g_hostStats[host];
        NSUInteger fail = [(NSNumber *)h[@"fail"] unsignedIntegerValue];
        NSUInteger slow = [(NSNumber *)h[@"slow"] unsignedIntegerValue];
        double max = [(NSNumber *)h[@"max"] doubleValue];
        [ranked addObject:@{@"host": host,
                            @"n": h[@"n"], @"fail": @(fail), @"slow": @(slow),
                            @"sum": h[@"sum"], @"max": @(max),
                            @"score": @(fail * 10.0 + slow * 3.0 + max)}];
    }
    [ranked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double sa = [(NSNumber *)a[@"score"] doubleValue];
        double sb = [(NSNumber *)b[@"score"] doubleValue];
        return sa > sb ? NSOrderedAscending : (sa < sb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSArray *hostRanking = [ranked copy];
    NSUInteger buffered = g_lines.count;
    NSString *burstLeader = [g_hostBurstLeader copy];
    // Short-circuit ranking (host -> count), copied under the lock.
    NSMutableArray<NSDictionary *> *shortRanked =
        [NSMutableArray arrayWithCapacity:g_shortHosts.count];
    for (NSString *host in g_shortHosts) {
        [shortRanked addObject:@{@"host": host, @"n": g_shortHosts[host]}];
    }
    [shortRanked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSUInteger na = [(NSNumber *)a[@"n"] unsignedIntegerValue];
        NSUInteger nb = [(NSNumber *)b[@"n"] unsignedIntegerValue];
        return na > nb ? NSOrderedAscending : (na < nb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSArray *shortRanking = [shortRanked copy];
    pthread_mutex_unlock(&g_lock);

    double avg = s.timed ? (s.totalMs / (double)s.timed) : 0;
    double dnsAvg = s.dnsQueries ? (s.dnsTotalMs / (double)s.dnsQueries) : 0;
    NSMutableString *report = [NSMutableString string];
    [report appendFormat:@"PerAppProxy %@\n", PPPFullVersionString()];
    [report appendString:@"── 代理握手（低级 Socket 重定向开启时）──\n"];
    [report appendFormat:@"拦截连接    %lu\n", (unsigned long)s.total];
    [report appendFormat:@"  经代理    %lu\n", (unsigned long)s.proxied];
    [report appendFormat:@"  直连/放行 %lu\n", (unsigned long)s.direct];
    [report appendFormat:@"握手成功    %lu\n", (unsigned long)s.success];
    [report appendFormat:@"握手失败    %lu\n", (unsigned long)s.failure];
    [report appendFormat:@"UDP/443阻断 %lu\n", (unsigned long)s.quicBlocked];
    [report appendFormat:@"握手耗时    平均 %.1f ms / 最慢 %.1f ms\n", avg, s.maxMs];

    [report appendString:@"\n── 被动连接观测（低级重定向关闭时，不改变连接）──\n"];
    [report appendFormat:@"观测连接    %lu\n", (unsigned long)s.observed];
    [report appendFormat:@"  经代理    %lu\n", (unsigned long)s.observedViaProxy];
    [report appendFormat:@"  直连/绕过 %lu\n", (unsigned long)s.observedDirect];
    [report appendFormat:@"  connect失败 %lu\n", (unsigned long)s.observedFailed];
    [report appendFormat:@"DNS 解析    %lu 次 · 失败 %lu · 平均 %.1f ms · 最慢 %.1f ms\n",
     (unsigned long)s.dnsQueries, (unsigned long)s.dnsFailures, dnsAvg, s.dnsMaxMs];
    [report appendFormat:@"会话创建    %lu · 代理字典读取 %lu\n",
     (unsigned long)s.sessionsCreated, (unsigned long)s.dictReads];
    [report appendFormat:@"日志缓冲    %lu 条，抑制 %lu 条\n",
     (unsigned long)buffered, (unsigned long)suppressed];

    double reqAvg = s.requestsTimed
        ? (s.requestTotalSeconds / (double)s.requestsTimed) : 0;
    [report appendString:@"\n── 请求耗时（NSURLSessionTask 级，含最终结果）──\n"];
    [report appendFormat:@"追踪请求    %lu（其中长连接/WebSocket %lu）\n",
     (unsigned long)s.requestsTracked, (unsigned long)s.requestsLongLived];
    [report appendFormat:@"已完成      %lu\n", (unsigned long)s.requestsFinished];
    [report appendFormat:@"  网络成功  %lu（含 WebSocket 101 / 2xx / 3xx）\n",
     (unsigned long)s.requestsSucceeded];
    [report appendFormat:@"  网络失败  %lu（NSError 非取消 / 90s 超时未返回）\n",
     (unsigned long)s.requestsFailed];
    [report appendFormat:@"  业务错误  %lu（HTTP 4xx/5xx，网络是通的，不计入故障）\n",
     (unsigned long)s.requestsHTTPErrors];
    [report appendFormat:@"  主动取消  %lu（-999）· 快速完成 %lu（<2s 已释放）· 结果未知 %lu · 超过20秒 %lu\n",
     (unsigned long)s.requestsCancelled, (unsigned long)s.requestsFastReleased,
     (unsigned long)s.requestsUnknown, (unsigned long)s.requestsOver20s];
    [report appendFormat:@"耗时        平均 %.1f s / 最慢 %.1f s（长连接不计入）\n",
     reqAvg, s.requestMaxSeconds];
    [report appendFormat:@"批量发起    1 秒内最多 %lu 个请求（全部域名合计，不等于单主机并发）\n",
     (unsigned long)s.batchMax];
    [report appendFormat:@"单主机峰值  1 秒内同一域名最多 %lu 个请求%@\n",
     (unsigned long)s.hostBurstMax,
     burstLeader.length ? [NSString stringWithFormat:@"（%@）", burstLeader] : @""];
    [report appendString:@"              判读：只有单主机峰值 >6 才是 CFNetwork「每主机 6 条」排队；\n"
     "              若峰值 ≤6，说明请求分散在多个域名，「连接池调优」提并发对此无效，\n"
     "              卡顿来自长尾域名占住代理的 CONNECT 隧道 / 上游队列（见下方按域名）。\n"];
    [report appendFormat:@"域名短路    累计拦截(不发送) %lu 个请求\n",
     (unsigned long)s.shortCircuited];
    if (s.requestsFinished > 0) {
        if (s.requestsOver20s == 0 && s.requestsFailed == 0) {
            [report appendString:@"本次判读    未发现 >20s 请求或网络失败 → 本次运行链路健康，卡顿未复现\n"];
        } else {
            [report appendFormat:@"本次判读    发现 %lu 个 >20s 请求 / %lu 个网络失败 → 业务域名普遍 0.5-1.5s 秒回，\n"
             "              慢/失败集中在下方长尾域名；它们反复重试占住 CONNECT 隧道，\n"
             "              这才是「一堆卡住 → 突然全通 → 新页面又卡」的来源。\n",
             (unsigned long)s.requestsOver20s, (unsigned long)s.requestsFailed];
        }
    }
    [report appendString:@"\n── 按域名排行（谁在拖慢整批；按 失败/慢/最慢耗时 加权）──\n"];
    if (hostRanking.count == 0) {
        [report appendString:@"  （无 —— 观测开关可能已关闭）\n"];
    } else {
        NSUInteger shown = MIN(hostRanking.count, (NSUInteger)10);
        for (NSUInteger i = 0; i < shown; i++) {
            NSDictionary *h = hostRanking[i];
            [report appendFormat:@"  %-42@ %2lu 次 · 失败 %lu · ≥3s %lu · 累计 %.1fs · 最慢 %.1fs\n",
             h[@"host"], (unsigned long)[(NSNumber *)h[@"n"] unsignedIntegerValue],
             (unsigned long)[(NSNumber *)h[@"fail"] unsignedIntegerValue],
             (unsigned long)[(NSNumber *)h[@"slow"] unsignedIntegerValue],
             [(NSNumber *)h[@"sum"] doubleValue],
             [(NSNumber *)h[@"max"] doubleValue]];
        }
        if (hostRanking.count > shown) {
            [report appendFormat:@"  … 另有 %lu 个域名（省略）\n",
             (unsigned long)(hostRanking.count - shown)];
        }
        [report appendString:@"  判读：若失败/超时集中在 firebase / googleads / 遥测类域名，\n"
         "    它们会反复重试并占住 CONNECT 隧道，拖慢同批的业务请求；\n"
         "    可在代理服务端把这类域名设为 REJECT/直连（不排队），或开启下方「域名短路」。\n"];
    }

    [report appendString:@"\n── 域名短路（命中即在 App 内取消、不发送、不占隧道）──\n"];
    if (shortRanking.count == 0) {
        [report appendString:@"  （未拦截任何请求 —— 开关未开，或黑名单未命中）\n"];
    } else {
        NSUInteger shown = MIN(shortRanking.count, (NSUInteger)6);
        for (NSUInteger i = 0; i < shown; i++) {
            NSDictionary *e = shortRanking[i];
            [report appendFormat:@"  %-42@ %lu 次\n", e[@"host"],
             (unsigned long)[(NSNumber *)e[@"n"] unsignedIntegerValue]];
        }
        [report appendString:@"  判读：这些请求被本地直接取消，App 收到 -999；广告/遥测/AI 入口可能失效属预期。\n"];
    }

    [report appendString:@"\n── 视频转发（AVURLAsset 入口）──\n"];
    [report appendFormat:@"hook 命中  %lu 次（转发是否开启见 [cfg] 能力行）\n",
     (unsigned long)s.videoRelayHooks];
    if (s.videoRelayHooks == 0) {
        [report appendString:@"  ⚠ 已安装转发 hook 但一次都没命中：本 App 播放视频没有走\n"
         "    AVURLAsset -initWithURL:options: / +URLAssetWithURL:options:，\n"
         "    而是别的使用入口（如 AVPlayerItem/AVPlayer 直接初始化、\n"
         "    AVAssetResourceLoader 自定义 scheme、或第三方播放器）。\n"
         "    → 这种情况转发开关再开也无效；请把「打开视频那一刻」的日志贴出来，\n"
         "      以便定位真正入口再补 hook。日志里 video.twimg.com 只有 79 B 的 200\n"
         "      也说明拿到的是占位/错误响应，不是真实视频数据。\n"];
    } else {
        [report appendString:@"  判读：转发已介入；若仍无法播放，看下方 [video] 加载/失败日志。\n"];
    }

    [report appendString:@"最近请求结果：\n"];
    if (requests.count == 0) {
        [report appendString:@"  （无 —— 若为空，说明 -resume 未命中或观测开关已关闭）\n"];
    } else {
        for (NSString *line in requests) [report appendFormat:@"  %@\n", line];
    }

    [report appendString:@"\n── BSD socket 层覆盖率（重要）──\n"];
    [report appendFormat:@"connect() 观测 %lu 次 · getaddrinfo() %lu 次\n",
     (unsigned long)s.observed, (unsigned long)s.dnsQueries];
    if (s.observed == 0) {
        [report appendString:@"  ⚠ 未捕获到任何 TCP connect()：该 App 的网络连接未经过我们可重绑的 BSD socket 符号。\n"
         "    iOS 16 起系统库（CFNetwork / Network.framework）普遍使用 dyld chained fixups，\n"
         "    经典 fishhook 只覆盖 App 自身二进制的 lazy stub，无法拦截系统库内部的连接。\n"
         "    → 「低级 Socket 重定向」与「阻断 QUIC」对该 App 基本不生效；\n"
         "      代理只能由 NSURLSession 代理字典提供，卡顿需从代理服务端/请求耗时排查。\n"];
    } else if (s.observedViaProxy == 0) {
        [report appendString:@"  ⚠ 观测到的连接全部为「直连/绕过代理」：代理字典未作用到这些连接。\n"];
    }

    [report appendString:@"\n最近连接 / DNS（按目标采样）：\n"];
    if (observations.count == 0) {
        [report appendString:@"  （无 —— 该 App 可能完全绕过了 BSD connect()/getaddrinfo()，见上方覆盖率结论）\n"];
    } else {
        for (NSString *line in observations) [report appendFormat:@"  %@\n", line];
    }
    [report appendString:@"\n最近握手失败：\n"];
    if (failures.count == 0) {
        [report appendString:@"  （无）\n"];
    } else {
        for (NSString *line in failures) [report appendFormat:@"  %@\n", line];
    }
    return report;
}

#pragma mark - Ring buffer access

NSArray<NSString *> *PPPLogRecentLines(NSUInteger limit) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSArray *all = [g_lines copy];
    pthread_mutex_unlock(&g_lock);
    if (limit == 0 || all.count <= limit) return all;
    return [all subarrayWithRange:NSMakeRange(all.count - limit, limit)];
}

NSString *PPPLogAllLines(void) {
    return [PPPLogRecentLines(0) componentsJoinedByString:@"\n"];
}

void PPPLogClear(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    [g_lines removeAllObjects];
    [g_throttle removeAllObjects];
    pthread_mutex_unlock(&g_lock);
}

NSUInteger PPPLogSuppressedCount(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    NSUInteger n = g_suppressed;
    pthread_mutex_unlock(&g_lock);
    return n;
}
