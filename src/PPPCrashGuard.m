#import "PPPCrashGuard.h"
#import "PPPLog.h"

#import <errno.h>
#import <execinfo.h>
#import <fcntl.h>
#import <pthread.h>
#import <signal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

#pragma mark - State

/** Pre-computed at install time: the signal path must not touch Foundation. */
static char g_crashPath[1024];

/** Guards against a crash inside the handler (a second fault would loop). */
static volatile sig_atomic_t g_inSignalHandler = 0;

static pthread_mutex_t g_reportLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_previousReport = nil;

static PPPCrashGuardActivityProvider g_activityProvider = NULL;

#pragma mark - Signal-safe helpers

static const char *PPPSignalName(int sig) {
    switch (sig) {
        case SIGABRT: return "SIGABRT";
        case SIGSEGV: return "SIGSEGV";
        case SIGBUS:  return "SIGBUS";
        case SIGILL:  return "SIGILL";
        case SIGFPE:  return "SIGFPE";
        case SIGTRAP: return "SIGTRAP";
        default:      return "SIG?";
    }
}

static void PPPWriteRaw(int fd, const char *text) {
    if (!text) return;
    size_t length = strlen(text);
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = write(fd, text + sent, length - sent);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return;
    }
}

static void PPPSignalHandler(int sig) {
    if (g_inSignalHandler) {
        // Faulted inside the handler (or a second thread raced us): restore the
        // default action so the process really dies instead of spinning.
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    g_inSignalHandler = 1;

    if (g_crashPath[0]) {
        int fd = open(g_crashPath, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd >= 0) {
            char head[320];
            int n = snprintf(head, sizeof(head), "signal %d (%s)\n",
                             sig, PPPSignalName(sig));
            if (n > 0) PPPWriteRaw(fd, head);

            if (g_activityProvider) {
                const char *activity = g_activityProvider();
                if (activity && activity[0]) {
                    PPPWriteRaw(fd, "last activity: ");
                    PPPWriteRaw(fd, activity);
                    PPPWriteRaw(fd, "\n");
                }
            }

            void *frames[64];
            int count = backtrace(frames, 64);
            // backtrace_symbols_fd writes straight to the fd without allocating,
            // which is what makes it usable here.
            backtrace_symbols_fd(frames, count, fd);
            close(fd);
        }
    }

    // Re-raise with the default handler: iOS still gets its own crash report,
    // and the app dies here instead of continuing in an undefined state.
    signal(sig, SIG_DFL);
    raise(sig);
}

static void PPPExceptionHandler(NSException *exception) {
    @try {
        NSString *text = [NSString stringWithFormat:
            @"uncaught %@\nreason: %@\n%@",
            exception.name ?: @"NSException",
            exception.reason ?: @"(no reason)",
            [[exception callStackSymbols] componentsJoinedByString:@"\n"]];
        if (g_crashPath[0]) {
            NSString *path = [NSString stringWithUTF8String:g_crashPath];
            if (path) {
                [text writeToFile:path atomically:YES
                         encoding:NSUTF8StringEncoding error:NULL];
            }
        }
    } @catch (__unused NSException *ignored) {
        // Nothing sensible left to do from an exception handler.
    }
}

#pragma mark - Public API

void PPPCrashGuardSetActivityProvider(PPPCrashGuardActivityProvider provider) {
    g_activityProvider = provider;
}

NSString *PPPLastCrashReport(void) {
    pthread_mutex_lock(&g_reportLock);
    NSString *report = g_previousReport;
    pthread_mutex_unlock(&g_reportLock);
    return report;
}

void PPPCrashGuardInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            NSString *directory = NSTemporaryDirectory();
            if (!directory.length) directory = @"/tmp";
            NSString *path = [directory stringByAppendingPathComponent:@"ppp_last_crash.txt"];
            const char *fileSystemPath = path.fileSystemRepresentation;
            if (fileSystemPath) {
                strlcpy(g_crashPath, fileSystemPath, sizeof(g_crashPath));
            }

            // Read (and clear) a record left by the previous launch before this
            // launch can overwrite it.
            NSString *previous = [NSString stringWithContentsOfFile:path
                                                           encoding:NSUTF8StringEncoding
                                                              error:NULL];
            if (previous.length) {
                pthread_mutex_lock(&g_reportLock);
                g_previousReport = [previous copy];
                pthread_mutex_unlock(&g_reportLock);
                [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
                PPPLogSetLastCrashReport(previous);
                PPPLogWrite(PPPLogLevelError, @"crash",
                            @"上次运行崩溃记录（本次已恢复）：\n%@", previous);
            }

            NSSetUncaughtExceptionHandler(&PPPExceptionHandler);
            static const int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP};
            for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
                signal(signals[i], PPPSignalHandler);
            }
        } @catch (__unused NSException *exception) {
            // A crash recorder that crashes the app would be self-defeating.
        }
    });
}
