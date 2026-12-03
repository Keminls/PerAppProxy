#import <Foundation/Foundation.h>
#include <stdarg.h>

#ifndef PPPLog_h
#define PPPLog_h

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, PPPLogLevel) {
    PPPLogLevelError   = 0,
    PPPLogLevelWarning = 1,
    PPPLogLevelInfo    = 2,
    PPPLogLevelDebug   = 3,
    PPPLogLevelTrace   = 4,
};

/** Monotonic seconds for timing. Never affected by wall-clock adjustments. */
FOUNDATION_EXPORT double PPPMonotonicSeconds(void);

/** Verbose (Debug/Trace) logging is off by default to keep the hot path cheap. */
FOUNDATION_EXPORT void PPPLogSetVerbose(BOOL verbose);
FOUNDATION_EXPORT BOOL PPPLogIsVerbose(void);
FOUNDATION_EXPORT void PPPLogSetConsoleEnabled(BOOL enabled);

FOUNDATION_EXPORT void PPPLogWriteV(PPPLogLevel level, NSString *tag,
                                    NSString *format, va_list args) NS_FORMAT_FUNCTION(3, 0);
FOUNDATION_EXPORT void PPPLogWrite(PPPLogLevel level, NSString *tag,
                                   NSString *format, ...) NS_FORMAT_FUNCTION(3, 4);

/** Drops repeats of the same key within minInterval; counts them as suppressed. */
FOUNDATION_EXPORT void PPPLogThrottled(NSString *key, NSTimeInterval minInterval,
                                       PPPLogLevel level, NSString *tag,
                                       NSString *format, ...) NS_FORMAT_FUNCTION(5, 6);

#pragma mark - Passive observation (works even when low-level redirection is OFF)

/**
 * Cheap sampling gate for hot paths. Returns YES at most once per key per
 * minInterval, so callers can avoid building an NSString on every connect().
 * Do NOT use PPPLogThrottled for this: variadic arguments are evaluated
 * before the call, which would construct the string anyway.
 */
FOUNDATION_EXPORT BOOL PPPLogShouldSample(NSString *key, NSTimeInterval minInterval);

/**
 * Account for one TCP connect() observed while TCP redirection is disabled.
 * This never alters the connection. sampleLine is nil unless the caller
 * decided (via PPPLogShouldSample) to record a human-readable detail line.
 */
FOUNDATION_EXPORT void PPPLogRecordObservedConnect(BOOL viaProxy, int result, int errorNumber,
                                                   double milliseconds,
                                                   NSString * _Nullable sampleLine);

/** Account for one getaddrinfo() call, including failures and slow lookups. */
FOUNDATION_EXPORT void PPPLogRecordDNS(int rc, NSUInteger addressCount,
                                       double milliseconds, NSString * _Nullable sampleLine);

FOUNDATION_EXPORT void PPPLogRecordSessionCreated(void);
FOUNDATION_EXPORT void PPPLogRecordProxyDictionaryRead(void);

#pragma mark - Request outcome accounting (NSURLSessionTask level)

/**
 * Keep "network reached the server" separate from "the app cancelled" and
 * "the server returned a 4xx/5xx". Treating all of them as "failed" made an
 * otherwise healthy run look broken.
 */
typedef NS_ENUM(NSUInteger, PPPRequestOutcome) {
    PPPRequestOutcomeSuccess = 0,   // 1xx (incl. WebSocket 101) / 2xx / 3xx / no error
    PPPRequestOutcomeNetworkError,  // NSError other than cancellation, or 90s timeout
    PPPRequestOutcomeHTTPError,     // 4xx / 5xx: network is fine, app/server rejected it
    PPPRequestOutcomeCancelled,     // NSURLErrorCancelled (-999)
    PPPRequestOutcomeFastReleased,  // task deallocated < 2s after resume: almost certainly a fast success
    PPPRequestOutcomeUnknown,       // task deallocated later, result genuinely unreadable
};

/**
 * A request was started and is being tracked by the watchdog. longLived marks
 * WebSocket / streaming tasks which legitimately stay Running forever.
 */
FOUNDATION_EXPORT void PPPLogRecordRequestStarted(BOOL longLived);

/** A tracked request reached a terminal state (or the 90s observation cap).
 *  longLived results are excluded from the latency average. */
FOUNDATION_EXPORT void PPPLogRecordRequestFinished(NSString *host, NSString *method,
                                                   PPPRequestOutcome outcome,
                                                   BOOL longLived, double seconds,
                                                   NSInteger errorCode,
                                                   NSString * _Nullable detail);

/** 0 means the app's TCP connections never reached our connect() hook. */
FOUNDATION_EXPORT NSUInteger PPPLogObservedConnectCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogDNSQueryCount(void);

#pragma mark - Domain short-circuit / per-host burst

/** A request was cancelled before -resume by the domain blocklist, so it never
 *  opened an HTTP CONNECT tunnel. Called on the resume hot path. */
FOUNDATION_EXPORT void PPPLogRecordShortCircuited(NSString *host);

/** Count one request launch for `host` inside a 1-second window, BEFORE the
 *  watchdog's per-host+method sampling. Lets the report state honestly whether
 *  CFNetwork's ~6 connections-per-host limit was actually hit. */
FOUNDATION_EXPORT void PPPLogRecordHostBurst(NSString *host);

/** Weighted-worst host of the current run (fail*10 + slow*3 + max seconds),
 *  or nil. Used to auto-pick the Ping comparison target instead of a fast
 *  domain that yields a false negative. */
FOUNDATION_EXPORT NSString * _Nullable PPPLogWorstHost(void);

/** Count one AVURLAsset initialiser intercepted by the video relay. 0 means
 *  the app never uses the hooked entry points, so video cannot be relayed. */
FOUNDATION_EXPORT void PPPLogRecordVideoRelayHook(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayHookCount(void);

#pragma mark - Connection accounting

FOUNDATION_EXPORT void PPPLogRecordConnection(NSString *endpoint, BOOL proxied, BOOL success,
                                              double milliseconds, NSString * _Nullable reason);
FOUNDATION_EXPORT void PPPLogRecordBlockedQUIC(NSString *endpoint);
FOUNDATION_EXPORT void PPPLogResetStats(void);

/** Single-line summary for the settings cell. */
FOUNDATION_EXPORT NSString *PPPLogDiagnosticsSummary(void);
/** Full multi-line report for copy / share. */
FOUNDATION_EXPORT NSString *PPPLogDiagnosticsReport(void);

#pragma mark - Ring buffer

FOUNDATION_EXPORT NSArray<NSString *> *PPPLogRecentLines(NSUInteger limit);
FOUNDATION_EXPORT NSString *PPPLogAllLines(void);
FOUNDATION_EXPORT void PPPLogClear(void);
FOUNDATION_EXPORT NSUInteger PPPLogSuppressedCount(void);

NS_ASSUME_NONNULL_END

/* Convenience macros. PPPLog keeps the original call sites working. */
#define PPPLog(fmt, ...)          PPPLogWrite(PPPLogLevelInfo,    @"", fmt, ##__VA_ARGS__)
#define PPPLogError(fmt, ...)     PPPLogWrite(PPPLogLevelError,   @"", fmt, ##__VA_ARGS__)
#define PPPLogWarn(fmt, ...)      PPPLogWrite(PPPLogLevelWarning, @"", fmt, ##__VA_ARGS__)
#define PPPLogDebug(fmt, ...)     PPPLogWrite(PPPLogLevelDebug,   @"", fmt, ##__VA_ARGS__)
#define PPPLogTrace(fmt, ...)     PPPLogWrite(PPPLogLevelTrace,   @"", fmt, ##__VA_ARGS__)
/* Hot-path logging uses PPPLogThrottled directly: a macro wrapper cannot
 * safely accept keys built with [NSString stringWithFormat:...] because the
 * preprocessor splits on commas inside square brackets. */

#endif /* PPPLog_h */
