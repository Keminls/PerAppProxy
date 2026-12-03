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

#pragma mark - Video relay accounting

/** AVFoundation loads media through its own network stack, so the injected
 *  NSURLSession proxy dictionary does not apply to it. Media URLs are rewritten
 *  to a loopback HTTP server inside this process, which fetches the bytes
 *  through our proxied session. The counters make the report state exactly
 *  where that chain breaks instead of "video does not play". */
FOUNDATION_EXPORT void PPPLogRecordVideoRelayHook(void);
FOUNDATION_EXPORT void PPPLogRecordVideoRelayRewrite(void);
/** Local server state and requests it received. These are separate on purpose:
 *  "rewritten but the server never saw a request" means the player never used
 *  the rewritten asset, which is a different bug from a failed upstream fetch. */
FOUNDATION_EXPORT void PPPLogRecordVideoRelayAttach(BOOL verified);
FOUNDATION_EXPORT void PPPLogRecordVideoRelayServe(void);
FOUNDATION_EXPORT void PPPLogRecordVideoRelayOK(void);
FOUNDATION_EXPORT void PPPLogRecordVideoRelayFail(NSString *reason);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayHookCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayRewriteCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayAttachCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayAttachFailedCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayServeCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayOKCount(void);
FOUNDATION_EXPORT NSUInteger PPPLogVideoRelayFailCount(void);
FOUNDATION_EXPORT NSString * _Nullable PPPLogLastVideoFailure(void);

#pragma mark - Connection accounting

FOUNDATION_EXPORT void PPPLogRecordConnection(NSString *endpoint, BOOL proxied, BOOL success,
                                              double milliseconds, NSString * _Nullable reason);
FOUNDATION_EXPORT void PPPLogRecordBlockedQUIC(NSString *endpoint);
FOUNDATION_EXPORT void PPPLogResetStats(void);

/** Crash recorded during the previous launch (set once at startup by the crash
 *  guard). Shown in the report so "it crashes sometimes" becomes a signal name
 *  and a backtrace instead of a guess. */
FOUNDATION_EXPORT void PPPLogSetLastCrashReport(NSString * _Nullable report);
FOUNDATION_EXPORT NSString * _Nullable PPPLogLastCrashReport(void);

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
