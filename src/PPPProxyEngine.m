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
 * connect() hook (X / CFNetwork / Network.framework): the proxy dictionary is
 * injected correctly, but a request can still take ~20s if the proxy's
 * upstream node for that host is slow.
 *
 * The watchdog never alters a request. All ObjC access is @try/@catch
 * protected and it keeps a weak reference, so it cannot extend task lifetime
 * or crash the host app. A shared token makes sure exactly one checkpoint
 * writes the final result.
 */
@interface PPPWatchdogToken : NSObject
- (BOOL)claimFinish;
@end

@implementation PPPWatchdogToken {
    BOOL _finished;
}
- (BOOL)claimFinish {
    @synchronized(self) {
        if (_finished) return NO;
        _finished = YES;
        return YES;
    }
}
@end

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

static NSString *PPPURLErrorDescription(NSInteger code) {
    switch (code) {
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

static void PPPFinishRequest(NSURLSessionTask *task, NSString *method, NSString *host,
                             BOOL longLived, double seconds, PPPWatchdogToken *token,
                             BOOL observationCap) {
    if (![token claimFinish]) return;
    @try {
        NSError *error = task ? task.error : nil;
        NSInteger status = 0;
        id response = task ? task.response : nil;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            status = [(NSHTTPURLResponse *)response statusCode];
        }
        long long received = task ? (long long)task.countOfBytesReceived : 0;

        BOOL success = NO;
        NSString *detail = nil;
        if (!task) {
            success = YES;
            detail = @"任务已释放（按完成计）";
        } else if (observationCap) {
            success = longLived;   // a live WebSocket is normal, not a failure
            detail = @"90s 仍未结束，已停止追踪";
        } else if (error) {
            detail = [NSString stringWithFormat:@"%@ code=%ld",
                      PPPURLErrorDescription(error.code), (long)error.code];
        } else {
            success = (status == 0 || (status >= 200 && status < 400));
            detail = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        }

        NSString *bytes = received > 0
            ? [NSString stringWithFormat:@" · %lld B", received] : @"";
        NSString *label = success ? @"完成"
            : (observationCap ? @"结束追踪" : @"失败");
        PPPLogLevel level = success ? PPPLogLevelInfo
            : (observationCap && longLived ? PPPLogLevelDebug : PPPLogLevelWarning);
        PPPLogWrite(level, @"req", @"%@ %@ %@ · %.1fs · %@%@%@",
                    label, method, host, seconds, detail, bytes,
                    longLived ? @" [长连接]" : @"");
        PPPLogRecordRequestFinished(host, method, success, seconds,
                                    error ? error.code : 0, detail);
    } @catch (NSException *exception) { (void)exception; }
}

@interface NSURLSessionTask (PPPRequestWatchdog)
@end

@implementation NSURLSessionTask (PPPRequestWatchdog)

- (void)ppp_resume {
    [self ppp_resume];  // swizzled -> original implementation

    if (![PPPRuntimeConfig current].observationEnabled) return;
    @try {
        NSURLRequest *request = self.originalRequest ?: self.currentRequest;
        NSString *host = request.URL.host;
        if (!host.length) return;
        NSString *method = request.HTTPMethod ?: @"GET";

        // One tracked request per host+method per 3s keeps the hot path cheap.
        if (!PPPLogShouldSample([NSString stringWithFormat:@"req-%@-%@", method, host], 3.0)) {
            return;
        }
        BOOL longLived = PPPRequestIsLongLived(request, host, self);
        PPPLogWrite(PPPLogLevelDebug, @"req", @"发起 %@ %@%@", method, host,
                    longLived ? @" [长连接]" : @"");
        PPPLogRecordRequestStarted(longLived);

        double start = PPPMonotonicSeconds();
        PPPWatchdogToken *token = [[PPPWatchdogToken alloc] init];
        __weak NSURLSessionTask *weakTask = self;
        dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);

        NSArray<NSNumber *> *checkpoints = @[@0.5, @1.0, @2.0, @3.0, @5.0, @8.0,
                                             @12.0, @20.0, @30.0, @45.0, @60.0, @90.0];
        for (NSNumber *checkpoint in checkpoints) {
            double delay = checkpoint.doubleValue;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           queue, ^{
                @autoreleasepool {
                    @try {
                        NSURLSessionTask *task = weakTask;
                        double elapsed = PPPMonotonicSeconds() - start;
                        if (!task || task.state != NSURLSessionTaskStateRunning) {
                            PPPFinishRequest(task, method, host, longLived, elapsed, token, NO);
                            return;
                        }
                        if (delay == 5.0 && !longLived) {
                            PPPLogWrite(PPPLogLevelWarning, @"req",
                                        @"请求 5 秒仍未完成: %@ %@ (state=Running；本层无法判断连接是否已建立，以完成/失败日志为准)",
                                        method, host);
                        } else if (delay == 20.0) {
                            if (longLived) {
                                PPPLogWrite(PPPLogLevelDebug, @"req",
                                            @"长连接保持中（正常，非卡顿）: %@ %@ · %.0fs",
                                            method, host, elapsed);
                            } else {
                                PPPLogWrite(PPPLogLevelWarning, @"req",
                                            @"请求 20 秒仍未完成: %@ %@ (state=Running；请对照代理服务器端该域名的分流日志)",
                                            method, host);
                            }
                        }
                        if (delay >= 90.0) {
                            PPPFinishRequest(task, method, host, longLived, elapsed, token, YES);
                        }
                    } @catch (NSException *exception) { (void)exception; }
                }
            });
        }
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
    NSDictionary *dictionary = [PPPRuntimeConfig current].proxyDictionary;
    if (dictionary) {
        [configuration setConnectionProxyDictionary:dictionary];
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
