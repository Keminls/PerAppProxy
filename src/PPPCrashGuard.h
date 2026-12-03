#import <Foundation/Foundation.h>

#ifndef PPPCrashGuard_h
#define PPPCrashGuard_h

NS_ASSUME_NONNULL_BEGIN

/**
 * Records why the host app died, so the next launch can report it.
 *
 * A tweak that hooks system classes cannot be debugged from "it crashes
 * sometimes": the app is killed by the system (jetsam), by a Swift assertion
 * (SIGTRAP/SIGILL) or by an uncaught ObjC exception, and all three look
 * identical to the user. This writes the signal / exception plus a backtrace to
 * a temp file and surfaces it in the next launch's log and diagnostics report.
 *
 * The signal path only uses async-signal-safe calls (open/write/close,
 * backtrace_symbols_fd) because it runs on the crashed thread with a broken
 * stack, and it re-raises after writing so the system still produces its own
 * crash log.
 */
FOUNDATION_EXPORT void PPPCrashGuardInstall(void);

/** Text recorded during the previous launch, or nil. */
FOUNDATION_EXPORT NSString * _Nullable PPPLastCrashReport(void);

/** Returns a short description of what the process was doing (must be cheap
 *  and must not allocate — it is called from the signal handler). */
typedef const char *(*PPPCrashGuardActivityProvider)(void);

/** Optional: lets a subsystem describe what it was doing right before the
 *  crash (e.g. the media request in flight). */
FOUNDATION_EXPORT void PPPCrashGuardSetActivityProvider(PPPCrashGuardActivityProvider _Nullable provider);

NS_ASSUME_NONNULL_END

#endif /* PPPCrashGuard_h */
