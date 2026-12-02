#import "PPPProxyEngine.h"
#import "PPPSettings.h"
#import "PPPLog.h"
#import "fishhook.h"

#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

#pragma mark - Swizzling helper (handles inherited implementations)

static void PPPSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        PPPLog(@"swizzle skipped (method missing): %@ %@",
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

/** Getter is the last line of defence: even a configuration the app built by hand
 *  reports our dictionary whenever NSURLSession reads the property. */
- (NSDictionary *)ppp_connectionProxyDictionary {
    NSDictionary *ours = [[PPPSettings shared] connectionProxyDictionary];
    if (ours) return ours;
    return [self ppp_connectionProxyDictionary]; // swizzled -> original
}

/** Some apps explicitly clear the proxy (@{}) to defeat capture tools. Keep ours. */
- (void)ppp_setConnectionProxyDictionary:(NSDictionary *)dictionary {
    NSDictionary *ours = [[PPPSettings shared] connectionProxyDictionary];
    [self ppp_setConnectionProxyDictionary:(ours ?: dictionary)]; // swizzled -> original
}

@end

#pragma mark - NSURLSession factory hooks

@interface NSURLSession (PPPProxyHooks)
@end

@implementation NSURLSession (PPPProxyHooks)

+ (NSURLSession *)ppp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    [PPPProxyEngine applyProxyToConfiguration:configuration];
    return [self ppp_sessionWithConfiguration:configuration];
}

+ (NSURLSession *)ppp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                      delegate:(nullable id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(nullable NSOperationQueue *)queue {
    [PPPProxyEngine applyProxyToConfiguration:configuration];
    return [self ppp_sessionWithConfiguration:configuration delegate:delegate delegateQueue:queue];
}

@end

#pragma mark - CFNetworkCopySystemProxySettings

static CFDictionaryRef (*ppp_orig_CFNetworkCopySystemProxySettings)(void);

static CFDictionaryRef ppp_CFNetworkCopySystemProxySettings(void) {
    NSDictionary *ours = [[PPPSettings shared] connectionProxyDictionary];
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
    NSDictionary *dictionary = [[PPPSettings shared] connectionProxyDictionary];
    if (dictionary) {
        [configuration setConnectionProxyDictionary:dictionary];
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

        struct rebinding rebindings[] = {
            { "CFNetworkCopySystemProxySettings",
              (void *)ppp_CFNetworkCopySystemProxySettings,
              (void **)&ppp_orig_CFNetworkCopySystemProxySettings },
        };
        ppp_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        PPPLog(@"NSURLSession proxy engine installed");
    });
}

@end
