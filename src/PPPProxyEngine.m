#import "PPPProxyEngine.h"
#import "PPPSettings.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "fishhook.h"

#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>

#pragma mark - Swizzling helper (handles inherited implementations)

static void PPPSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        PPPLogWarn(@"swizzle skipped (method missing): %@ %@",
                   NSStringFromClass(cls), NSStringFromSelector(original));
        return;
    }
    if (class_addMethod(target, original,
                        method_getImplementation(mReplacement),
                        method_getTypeEncoding(mReplacement))) {
        class_replaceMethod(target, replacement,
                            method_getImplementation(mOriginal),
                            method_getTypeEncoding(mOriginal));
    } else {
        method_exchangeImplementations(mOriginal, mReplacement);
    }
}

#pragma mark - NSURLSessionConfiguration hooks

@interface NSURLSessionConfiguration (PPPProxyHooks)
@end

@implementation NSURLSessionConfiguration (PPPProxyHooks)

+ (NSURLSessionConfiguration *)ppp_defaultSessionConfiguration {
    NSURLSessionConfiguration *config = [self ppp_defaultSessionConfiguration];
    [PPPProxyEngine applyProxyToConfiguration:config];
    return config;
}

+ (NSURLSessionConfiguration *)ppp_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config = [self ppp_ephemeralSessionConfiguration];
    [PPPProxyEngine applyProxyToConfiguration:config];
    return config;
}

+ (NSURLSessionConfiguration *)ppp_backgroundSessionConfigurationWithIdentifier:(NSString *)identifier {
    NSURLSessionConfiguration *config = [self ppp_backgroundSessionConfigurationWithIdentifier:identifier];
    [PPPProxyEngine applyProxyToConfiguration:config];
    return config;
}

/** Getter is the last line of defence: even a configuration the app built by
 *  hand reports our dictionary whenever NSURLSession reads the property. */
- (NSDictionary *)ppp_connectionProxyDictionary {
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    if (cfg.observationEnabled) PPPLogRecordProxyDictionaryRead();
    NSDictionary *ours = cfg.proxyDictionary;
    if (ours) {
        // Verbose mode used to NSLog the entire dictionary on every getter
        // call (300+ multi-line entries in 25s). Throttle to one line / 10s.
        PPPLogThrottled(@"getter-injected", 10.0, PPPLogLevelTrace, @"session",
                        @"connectionProxyDictionary getter -> injected %@", ours);
        return ours;
    }
    return [self ppp_connectionProxyDictionary]; // swizzled -> original
}

/** Some apps explicitly clear the proxy (@{}) to defeat capture tools. Keep ours. */
- (void)ppp_setConnectionProxyDictionary:(NSDictionary *)dictionary {
    NSDictionary *ours = [PPPRuntimeConfig current].proxyDictionary;
    if (ours && ![dictionary isEqualToDictionary:ours]) {
        PPPLogThrottled(@"setter-override", 10.0, PPPLogLevelDebug, @"session",
                        @"应用尝试覆盖代理字典，已保留我们的配置");
    }
    [self ppp_setConnectionProxyDictionary:(ours ?: dictionary)]; // swizzled -> original
}

@end

#pragma mark - NSURLSession factory hooks

@interface NSURLSession (PPPProxyHooks)
@end

@implementation NSURLSession (PPPProxyHooks)

+ (NSURLSession *)ppp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    if ([PPPRuntimeConfig current].observationEnabled) PPPLogRecordSessionCreated();
    [PPPProxyEngine applyProxyToConfiguration:configuration];
    return [self ppp_sessionWithConfiguration:configuration];
}

+ (NSURLSession *)ppp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                      delegate:(nullable id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(nullable NSOperationQueue *)queue {
    if ([PPPRuntimeConfig current].observationEnabled) PPPLogRecordSessionCreated();
    [PPPProxyEngine applyProxyToConfiguration:configuration];
    return [self ppp_sessionWithConfiguration:configuration delegate:delegate delegateQueue:queue];
}

@end

#pragma mark - Request-level watchdog (read-only diagnostics)

/**
 * Times NSURLSessionTask requests and records their OUTCOME. This is the only
 * diagnostics channel that works for apps whose TCP stack bypasses our BSD
 * connect() hook (X / CFNetwork / Network.framework).
 *
 * CRASH-SAFETY (dev.18): dev.17 scheduled 12 concurrent dispatch_after blocks
 * per request, each reading NSURLSessionTask properties from a background
 * queue, plus a custom @synchronized token. That was the largest new surface
 * in the build that started crashing. Now there is exactly ONE outstanding
 * block per request (a self-rescheduling 0.5s chain) and task properties are
 * read once, only when the chain terminates. A __weak reference ensures we
 * never extend the task's lifetime, and every ObjC access is @try/@catch
 * protected.
 */
/** WebSocket / streaming tasks stay Running by design: never flag them slow. */
static BOOL PPPRequestIsLongLived(NSURLRequest *request, NSString *host,
                                  NSURLSessionTask *task) {
    NSString *lower = [host lowercaseString];
    if ([lower containsString:@"chat-ws"] || [lower containsString:@"api-stream"] ||
        [lower containsString:@"stream"] || [lower containsString:@"push"] ||
        [lower containsString:@"-ws."] || [lower hasPrefix:@"ws."]) return YES;

    NSDictionary *headers = request.allHTTPHeaderFields;
    for (NSString *key in headers) {
        if ([(NSString *)key caseInsensitiveCompare:@"Upgrade"] == NSOrderedSame &&
            [(NSString *)headers[key] caseInsensitiveCompare:@"websocket"] == NSOrderedSame) return YES;
    }
    Class webSocket = NSClassFromString(@"NSURLSessionWebSocketTask");
    if (webSocket && [task isKindOfClass:webSocket]) return YES;
    return NO;
}

/** Literal NSURLError codes: stable across SDKs, no header-version dependency. */
static NSString *PPPURLErrorDescription(NSInteger code) {
    switch (code) {
        case -999:  return @"主动取消(NSURLErrorCancelled)";
        case -1001: return @"请求超时(NSURLErrorTimedOut)";
        case -1003: return @"DNS/找不到主机(CannotFindHost)";
        case -1004: return @"无法连接到主机(CannotConnectToHost)";
        case -1005: return @"连接中断(NetworkConnectionLost)";
        case -1009: return @"无网络连接(NotConnectedToInternet)";
        case -1200: return @"SSL 握手失败(SecureConnectionFailed)";
        case -1202: return @"服务器证书不可信";
        default:    return [NSString stringWithFormat:@"NSError %ld", (long)code];
    }
}

/** Classify the final result. HTTP 101 / 4xx / -999 are NOT network failures. */
static void PPPFinishRequest(NSURLSessionTask *task, NSString *method, NSString *host,
                             BOOL longLived, double seconds, BOOL observationCap) {
    @try {
        NSError *error = nil;
        NSInteger status = 0;
        long long received = 0;
        if (task) {
            error = task.error;
            id response = task.response;
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                status = [(NSHTTPURLResponse *)response statusCode];
            }
            received = (long long)task.countOfBytesReceived;
        }

        PPPRequestOutcome outcome = PPPRequestOutcomeUnknown;
        NSString *label = @"结果未知";
        NSString *detail = @"未知结果";
        PPPLogLevel level = PPPLogLevelDebug;

        if (!task) {
            // A weak task that is already gone at the first 0.5s tick means the
            // request finished (and X's completion-handler session released it)
            // almost immediately. Reporting that as "unknown" made 26/53
            // requests look lost in dev.19 when they were actually fast wins.
            if (!longLived && seconds < 2.0) {
                outcome = PPPRequestOutcomeFastReleased;
                label = @"快速完成";
                detail = @"<2s 内任务已释放（按完成计）";
                level = PPPLogLevelDebug;
            } else {
                outcome = PPPRequestOutcomeUnknown;
                label = @"结果未知"; detail = @"任务已释放，无法读取结果"; level = PPPLogLevelDebug;
            }
        } else if (observationCap) {
            if (longLived) {
                outcome = PPPRequestOutcomeSuccess;
                label = @"长连接在线"; detail = @">90s 仍在线，停止追踪（正常）"; level = PPPLogLevelDebug;
            } else {
                outcome = PPPRequestOutcomeNetworkError;
                label = @"超时未返回"; detail = @"90s 仍未结束，已停止追踪"; level = PPPLogLevelWarning;
            }
        } else if (error) {
            detail = [NSString stringWithFormat:@"%@ code=%ld",
                      PPPURLErrorDescription(error.code), (long)error.code];
            if (error.code == -999) {   // NSURLErrorCancelled
                outcome = PPPRequestOutcomeCancelled;
                label = @"已取消"; level = PPPLogLevelDebug;
            } else {
                outcome = PPPRequestOutcomeNetworkError;
                label = @"网络失败"; level = PPPLogLevelWarning;
            }
        } else if (status >= 400) {
            outcome = PPPRequestOutcomeHTTPError;
            label = @"业务错误响应";
            detail = [NSString stringWithFormat:@"HTTP %ld（网络正常，服务端返回）", (long)status];
            level = PPPLogLevelInfo;
        } else {
            // 1xx (WebSocket 101), 2xx, 3xx and status==0 all mean the network path worked.
            outcome = PPPRequestOutcomeSuccess;
            label = @"完成";
            detail = status > 0
                ? [NSString stringWithFormat:@"HTTP %ld", (long)status]
                : @"无响应对象(按完成计)";
            level = PPPLogLevelInfo;
        }

        NSString *bytes = received > 0
            ? [NSString stringWithFormat:@" · %lld B", received] : @"";
        PPPLogWrite(level, @"req", @"%@ %@ %@ · %.1fs · %@%@%@",
                    label, method, host, seconds, detail, bytes,
                    longLived ? @" [长连接]" : @"");
        PPPLogRecordRequestFinished(host, method, outcome, longLived, seconds,
                                    error ? error.code : 0, detail);
    } @catch (NSException *exception) { (void)exception; }
}

@interface NSURLSessionTask (PPPRequestWatchdog)
@end

@implementation NSURLSessionTask (PPPRequestWatchdog)

- (void)ppp_resume {
    // dev.21: short-circuit BEFORE the original -resume. A matched request is
    // cancelled while still suspended, so it never opens an HTTP CONNECT
    // tunnel and never occupies a slot in the proxy's upstream queue. This is
    // independent of the observation switch: it is a functional feature, not
    // diagnostics. Everything is @try/@catch guarded — on any exception we
    // fall through to the original -resume so the app behaves normally.
    @try {
        PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
        if (cfg.enabled && cfg.requestBlockEnabled && cfg.blockedHostPatterns.count) {
            NSURLRequest *request = self.originalRequest ?: self.currentRequest;
            NSString *host = request.URL.host;
            if (host.length) {
                NSString *lower = [host lowercaseString];
                for (NSString *pattern in cfg.blockedHostPatterns) {
                    if ([lower containsString:pattern]) {
                        PPPLogRecordShortCircuited(host);
                        [self cancel];   // completion handler receives -999
                        return;          // do NOT call the original -resume
                    }
                }
            }
        }
    } @catch (NSException *exception) { (void)exception; }

    [self ppp_resume];  // swizzled -> original implementation

    if (![PPPRuntimeConfig current].observationEnabled) return;
    @try {
        NSURLRequest *request = self.originalRequest ?: self.currentRequest;
        NSString *host = request.URL.host;
        if (!host.length) return;
        NSString *method = request.HTTPMethod ?: @"GET";

        // dev.21: per-host 1s burst, measured BEFORE sampling. The 3s gate
        // below would discard most same-host requests and make a per-host
        // concurrency number meaningless.
        PPPLogRecordHostBurst(host);

        // One tracked request per host+method per 3s keeps the hot path cheap.
        if (!PPPLogShouldSample([NSString stringWithFormat:@"req-%@-%@", method, host], 3.0)) {
            return;
        }
        BOOL longLived = PPPRequestIsLongLived(request, host, self);
        PPPLogWrite(PPPLogLevelDebug, @"req", @"发起 %@ %@%@", method, host,
                    longLived ? @" [长连接]" : @"");
        PPPLogRecordRequestStarted(longLived);

        double start = PPPMonotonicSeconds();
        __weak NSURLSessionTask *weakTask = self;
        __block BOOL warned5 = NO;
        __block BOOL warned20 = NO;
        dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);

        // Single self-rescheduling chain: one outstanding block per request.
        // weakTick is __block __weak so the chain never retains itself.
        __block __weak void (^weakTick)(void);
        void (^tick)(void) = ^{
            @autoreleasepool {
                @try {
                    NSURLSessionTask *task = weakTask;
                    double elapsed = PPPMonotonicSeconds() - start;
                    if (!task || task.state != NSURLSessionTaskStateRunning) {
                        PPPFinishRequest(task, method, host, longLived, elapsed, NO);
                        return;
                    }
                    if (elapsed >= 5.0 && !warned5) {
                        warned5 = YES;
                        if (!longLived) {
                            PPPLogWrite(PPPLogLevelWarning, @"req",
                                        @"请求 5 秒仍未完成: %@ %@ (state=Running；以完成/失败日志为准)",
                                        method, host);
                        }
                    }
                    if (elapsed >= 20.0 && !warned20) {
                        warned20 = YES;
                        if (longLived) {
                            PPPLogWrite(PPPLogLevelDebug, @"req",
                                        @"长连接保持中（正常，非卡顿）: %@ %@ · %.0fs",
                                        method, host, elapsed);
                        } else {
                            PPPLogWrite(PPPLogLevelWarning, @"req",
                                        @"请求 20 秒仍未完成: %@ %@ (state=Running)",
                                        method, host);
                        }
                    }
                    if (elapsed >= 90.0) {
                        PPPFinishRequest(task, method, host, longLived, elapsed, YES);
                        return;
                    }
                    void (^next)(void) = weakTick;
                    if (next) {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                     (int64_t)(0.5 * NSEC_PER_SEC)),
                                       queue, next);
                    }
                } @catch (NSException *exception) { (void)exception; }
            }
        };
        weakTick = tick;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       queue, tick);
    } @catch (NSException *exception) { (void)exception; }
}

@end

#pragma mark - CFNetworkCopySystemProxySettings

static CFDictionaryRef (*ppp_orig_CFNetworkCopySystemProxySettings)(void);

static CFDictionaryRef ppp_CFNetworkCopySystemProxySettings(void) {
    NSDictionary *ours = [PPPRuntimeConfig current].proxyDictionary;
    if (ours) {
        // "Copy" semantics: caller owns the returned dictionary.
        return (__bridge_retained CFDictionaryRef)[ours copy];
    }
    if (ppp_orig_CFNetworkCopySystemProxySettings) {
        return ppp_orig_CFNetworkCopySystemProxySettings();
    }
    return CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                              &kCFTypeDictionaryKeyCallBacks,
                              &kCFTypeDictionaryValueCallBacks);
}

#pragma mark - PPPProxyEngine

@implementation PPPProxyEngine

+ (void)applyProxyToConfiguration:(NSURLSessionConfiguration *)configuration {
    if (!configuration) return;
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    NSDictionary *dictionary = cfg.proxyDictionary;
    if (dictionary) {
        [configuration setConnectionProxyDictionary:dictionary];

        // Experimental stall mitigation. When a page fires 8-10 requests at
        // once and a few of them are slow telemetry/ad hosts, CFNetwork's
        // ~6 connections-per-host (and the proxy's finite CONNECT tunnels)
        // queue everything behind them. The queue drains only when the slow
        // requests time out -> "everything suddenly completes at once".
        // Widen the pool and cap the per-request wait so a stuck request
        // fails fast instead of holding a slot for 20-60s.
        if (cfg.connectionTuningEnabled) {
            @try {
                configuration.HTTPMaximumConnectionsPerHost = 12;
                configuration.HTTPShouldUsePipelining = YES;
                if (configuration.timeoutIntervalForRequest > 20.0) {
                    configuration.timeoutIntervalForRequest = 20.0;
                }
                PPPLogThrottled(@"tuning-applied", 30.0, PPPLogLevelInfo, @"tune",
                                @"卡顿缓解已应用: 每主机并发 12 · 管线化开 · 请求超时 20s");
            } @catch (NSException *exception) {
                PPPLogThrottled(@"tuning-failed", 30.0, PPPLogLevelWarning, @"tune",
                                @"连接池调优失败: %@", exception.reason ?: @"unknown");
            }
        }
        PPPLogThrottled(@"apply-config", 10.0, PPPLogLevelDebug, @"session",
                        @"已注入 NSURLSession 代理字典: %@", dictionary);
    }
    // When disabled we deliberately leave the app's own configuration untouched.
}

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class configClass = [NSURLSessionConfiguration class];
        PPPSwizzle(configClass, @selector(defaultSessionConfiguration),
                   @selector(ppp_defaultSessionConfiguration), YES);
        PPPSwizzle(configClass, @selector(ephemeralSessionConfiguration),
                   @selector(ppp_ephemeralSessionConfiguration), YES);
        PPPSwizzle(configClass, @selector(backgroundSessionConfigurationWithIdentifier:),
                   @selector(ppp_backgroundSessionConfigurationWithIdentifier:), YES);
        PPPSwizzle(configClass, @selector(connectionProxyDictionary),
                   @selector(ppp_connectionProxyDictionary), NO);
        PPPSwizzle(configClass, @selector(setConnectionProxyDictionary:),
                   @selector(ppp_setConnectionProxyDictionary:), NO);

        Class sessionClass = [NSURLSession class];
        PPPSwizzle(sessionClass, @selector(sessionWithConfiguration:),
                   @selector(ppp_sessionWithConfiguration:), YES);
        PPPSwizzle(sessionClass, @selector(sessionWithConfiguration:delegate:delegateQueue:),
                   @selector(ppp_sessionWithConfiguration:delegate:delegateQueue:), YES);

        // Request-level watchdog. Read-only; see the category above.
        PPPSwizzle([NSURLSessionTask class], @selector(resume), @selector(ppp_resume), NO);

        struct rebinding rebindings[] = {
            { "CFNetworkCopySystemProxySettings",
              (void *)ppp_CFNetworkCopySystemProxySettings,
              (void **)&ppp_orig_CFNetworkCopySystemProxySettings },
        };
        ppp_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        if (!ppp_orig_CFNetworkCopySystemProxySettings) {
            ppp_orig_CFNetworkCopySystemProxySettings = (CFDictionaryRef (*)(void))
                dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");
        }

        PPPLogWrite(PPPLogLevelInfo, @"hook",
                    @"NSURLSession proxy engine installed (CFNetwork orig=%@) | 请求看门狗已挂载，受「深度连接观测」开关控制",
                    ppp_orig_CFNetworkCopySystemProxySettings ? @"OK" : @"MISSING");
    });
}

@end
