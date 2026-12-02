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
} PPPStats;

static PPPStats g_stats;
static NSMutableArray<NSString *> *g_recentFailures = nil;
static NSMutableArray<NSString *> *g_recentObservations = nil;

static const NSUInteger kMaxObservations = 14;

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
    }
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
    return [NSString stringWithFormat:
            @"代理握手 %lu (成功 %lu / 失败 %lu, 均 %.0fms) · UDP阻断 %lu\n"
            @"观测连接 %lu (经代理 %lu / 直连 %lu / 失败 %lu) · DNS %lu 次 (失败 %lu, 均 %.0fms) · 会话 %lu · 抑制 %lu",
            (unsigned long)s.total, (unsigned long)s.success, (unsigned long)s.failure, avg,
            (unsigned long)s.quicBlocked,
            (unsigned long)s.observed, (unsigned long)s.observedViaProxy,
            (unsigned long)s.observedDirect, (unsigned long)s.observedFailed,
            (unsigned long)s.dnsQueries, (unsigned long)s.dnsFailures, dnsAvg,
            (unsigned long)s.sessionsCreated, (unsigned long)suppressed];
}

NSString *PPPLogDiagnosticsReport(void) {
    pthread_mutex_lock(&g_lock);
    PPPEnsureStateLocked();
    PPPStats s = g_stats;
    NSUInteger suppressed = g_suppressed;
    NSArray *failures = [g_recentFailures copy];
    NSArray *observations = [g_recentObservations copy];
    NSUInteger buffered = g_lines.count;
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

    [report appendString:@"\n最近连接 / DNS（按目标采样）：\n"];
    if (observations.count == 0) {
        [report appendString:@"  （无 —— 若为空请检查代理总开关是否开启）\n"];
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
