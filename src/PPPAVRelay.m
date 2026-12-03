#import "PPPAVRelay.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "PPPMediaServer.h"
#import "PPPCrashGuard.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#pragma mark - Scope

/**
 * Only touch media that is actually video.
 *
 * Rewriting every http(s) AVURLAsset in the process was the crash-on-enable
 * bug: any code that inspects the asset URL afterwards (an assert, a
 * force-unwrap, a cache key) saw a URL it did not expect. Narrowing the blast
 * radius to known media CDNs and media file extensions removes that class of
 * crash, and the local server handles the rest of the chain.
 */
static BOOL PPPAVHostIsMediaCDN(NSString *host) {
    NSString *h = host.lowercaseString;
    if (!h.length) return NO;
    if ([h isEqualToString:@"video.twimg.com"]) return YES;
    if ([h hasSuffix:@".twimg.com"])            return YES;
    if ([h hasSuffix:@"googlevideo.com"])       return YES;
    if ([h hasSuffix:@"ytimg.com"])             return YES;
    if ([h hasSuffix:@"fbcdn.net"])             return YES;
    if ([h hasSuffix:@"cdninstagram.com"])      return YES;
    if ([h hasSuffix:@"tiktokcdn.com"])         return YES;
    if ([h hasSuffix:@"tiktokcdn-us.com"])      return YES;
    if ([h hasSuffix:@"byteoversea.com"])       return YES;
    if ([h hasSuffix:@"ibytedtos.com"])         return YES;
    if ([h hasSuffix:@"akamaihd.net"])          return YES;
    if ([h hasSuffix:@"ttvnw.net"])             return YES;
    return NO;
}

static BOOL PPPAVPathLooksLikeMedia(NSString *path) {
    NSString *p = path.lowercaseString;
    if (!p.length) return NO;
    static NSArray<NSString *> *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[@".m3u8", @".mpd", @".mp4", @".m4s", @".m4v", @".ts", @".mov", @".webm"];
    });
    for (NSString *ext in exts) {
        if ([p hasSuffix:ext]) return YES;
    }
    return NO;
}

static BOOL PPPAVShouldRelay(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return NO;
    if (PPPMediaServerIsLocalURL(url)) return NO;      // never wrap twice
    if (PPPAVHostIsMediaCDN(url.host)) return YES;
    return PPPAVPathLooksLikeMedia(url.path);
}

/** Relaying is a process-wide decision, re-read for every asset: the hooks
 *  cannot be uninstalled, so a stale decision would keep rewriting URLs after
 *  the user turned the feature off. */
static NSURL *PPPAVMaybeWrap(NSURL *url, NSString *where) {
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    if (!cfg.enabled || !cfg.videoRelayEnabled || cfg.proxyDictionary == nil) return nil;
    if (!PPPAVShouldRelay(url)) return nil;

    NSURL *wrapped = PPPMediaServerWrapURL(url);
    if (!wrapped) {
        PPPLogThrottled(@"video-noserver", 5.0, PPPLogLevelWarning, @"video",
                        @"本地媒体服务不可用，%@ 仍走直连", url.host ?: @"?");
        return nil;
    }
    PPPLogRecordVideoRelayRewrite();
    // This runs inside AVURLAsset's own initialiser. Keep the logging cheap:
    // one line per host per five seconds is plenty to prove the rewrite fired,
    // and it keeps Foundation work off a path AVFoundation owns.
    PPPLogThrottled([NSString stringWithFormat:@"video-wrap-%@", url.host ?: @""],
                    5.0, PPPLogLevelInfo, @"video",
                    @"改写 %@%@ → %@（%@）", url.host ?: @"?", url.path ?: @"",
                    PPPMediaServerDescription(), where);
    return wrapped;
}

#pragma mark - AVURLAsset

@implementation AVURLAsset (PPPAVRelayHooks)

- (instancetype)pppav_initWithURL:(NSURL *)URL
                          options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    NSURL *wrapped = nil;
    @try {
        wrapped = PPPAVMaybeWrap(URL, @"AVURLAsset");
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"改写异常（AVURLAsset init）: %@", exception);
    }
    // Fall back to the original URL on any failure: a video that bypasses the
    // proxy is a bug, a video asset that fails to initialise is a crash.
    return [self pppav_initWithURL:(wrapped ?: URL) options:options];
}

+ (instancetype)pppav_URLAssetWithURL:(NSURL *)URL
                              options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    NSURL *wrapped = nil;
    @try {
        wrapped = PPPAVMaybeWrap(URL, @"+URLAssetWithURL:");
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"改写异常（+URLAssetWithURL:）: %@", exception);
    }
    return [self pppav_URLAssetWithURL:(wrapped ?: URL) options:options];
}

@end

#pragma mark - Why AVPlayerItem / AVPlayer are no longer hooked

/*
 * Earlier revisions swizzled AVPlayerItem -initWithURL: / +playerItemWithURL: /
 * -initWithAsset:automaticallyLoadedAssetKeys: and AVPlayer's two URL
 * initialisers. They were observation only, but they sat on the player's
 * hottest initialisation path, and the item variant dereferenced item.asset
 * immediately after init — reaching into the host app's own AVAsset subclass on
 * every single item creation. That is a genuine crash surface (Swift
 * precondition, unexpected subclass, reentrancy during init) for zero
 * functional benefit: the player is always handed an asset or a URL that has
 * already gone through the AVURLAsset hooks above, which is where the rewrite
 * happens.
 *
 * The "video relay crashes the app" reports started with this hook set, so it
 * is gone. Fewer places where we run code inside AVFoundation's own init paths
 * is strictly better. */

#pragma mark - Install

static void PPPAVSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        PPPLogWarn(@"video swizzle skipped: %@ %@", NSStringFromClass(cls),
                   NSStringFromSelector(original));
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

static void PPPAVInstallWithRetry(int attempt) {
    @autoreleasepool {
        Class urlAsset = objc_getClass("AVURLAsset");
        if (!urlAsset) {
            // The constructor can run before AVFoundation is loaded by the
            // host app. Force the framework in, then retry on the main queue.
            dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
                   RTLD_LAZY | RTLD_GLOBAL);
            urlAsset = objc_getClass("AVURLAsset");
        }
        if (!urlAsset) {
            if (attempt < 8) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    PPPAVInstallWithRetry(attempt + 1);
                });
            } else {
                PPPLogWrite(PPPLogLevelWarning, @"video",
                            @"AVFoundation 未就绪，视频转发未安装（该 App 可能未链接 AVFoundation）");
            }
            return;
        }
        @try {
            // Only the two AVURLAsset entry points. Everything else about the
            // player is left exactly as iOS shipped it (see the note above on
            // why the AVPlayerItem / AVPlayer hooks were removed).
            PPPAVSwizzle(urlAsset, @selector(initWithURL:options:),
                         @selector(pppav_initWithURL:options:), NO);
            PPPAVSwizzle(urlAsset, @selector(URLAssetWithURL:options:),
                         @selector(pppav_URLAssetWithURL:options:), YES);

            // If the app dies while a segment is in flight, the crash report
            // names the URL instead of saying "video crashed".
            PPPCrashGuardSetActivityProvider(PPPMediaServerActivity);

            BOOL listening = PPPMediaServerEnsureStarted();
            PPPLogWrite(PPPLogLevelInfo, @"video",
                        @"视频转发已安装：媒体 URL 改写为本地 %@，字节经带代理的 NSURLSession 转发%@",
                        PPPMediaServerDescription(),
                        listening ? @"" : @"（本地服务启动失败，转发不会生效）");
        } @catch (NSException *exception) {
            PPPLogWrite(PPPLogLevelWarning, @"video", @"安装失败: %@", exception);
        }
    }
}

void PPPAVRelayInstall(void) {
    if (![PPPRuntimeConfig current].videoRelayEnabled) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        PPPAVInstallWithRetry(0);
    });
}
