#import "PPPAVRelay.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "PPPMediaServer.h"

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
    PPPLogThrottled([NSString stringWithFormat:@"video-wrap-%@", url.host ?: @""],
                    2.0, PPPLogLevelInfo, @"video",
                    @"改写 %@%@ → %@（%@）", url.host ?: @"?", url.path ?: @"",
                    PPPMediaServerDescription(), where);
    return wrapped;
}

#pragma mark - AVURLAsset

@implementation AVURLAsset (PPPAVRelayHooks)

- (instancetype)pppav_initWithURL:(NSURL *)URL
                          options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    NSURL *wrapped = PPPAVMaybeWrap(URL, @"AVURLAsset");
    return [self pppav_initWithURL:(wrapped ?: URL) options:options];
}

+ (instancetype)pppav_URLAssetWithURL:(NSURL *)URL
                              options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    NSURL *wrapped = PPPAVMaybeWrap(URL, @"+URLAssetWithURL:");
    return [self pppav_URLAssetWithURL:(wrapped ?: URL) options:options];
}

@end

#pragma mark - Player observation

/**
 * Observation only — no behaviour change here.
 *
 * These hooks answer one question the counters cannot: does the player really
 * end up with our rewritten URL? If it builds its item some other way we see
 * nothing here and the next step is a different hook point, not another guess.
 */
static void PPPAVNotePlayerURL(NSURL *url, NSString *where) {
    if (!PPPMediaServerIsLocalURL(url)) return;
    PPPLogThrottled([NSString stringWithFormat:@"video-player-%@", where],
                    2.0, PPPLogLevelInfo, @"video",
                    @"播放器(%@)已使用本地媒体地址", where);
}

@implementation AVPlayerItem (PPPAVRelayHooks)

- (instancetype)pppav_itemInitWithURL:(NSURL *)URL {
    PPPAVNotePlayerURL(URL, @"AVPlayerItem -initWithURL:");
    return [self pppav_itemInitWithURL:URL];
}

+ (instancetype)pppav_playerItemWithURL:(NSURL *)URL {
    PPPAVNotePlayerURL(URL, @"AVPlayerItem +playerItemWithURL:");
    return [self pppav_playerItemWithURL:URL];
}

- (instancetype)pppav_initWithAsset:(AVAsset *)asset
      automaticallyLoadedAssetKeys:(NSArray<NSString *> *)keys {
    AVPlayerItem *item = [self pppav_initWithAsset:asset
                        automaticallyLoadedAssetKeys:keys];
    @try {
        if ([item.asset isKindOfClass:[AVURLAsset class]]) {
            PPPAVNotePlayerURL(((AVURLAsset *)item.asset).URL, @"AVPlayerItem(asset)");
        }
    } @catch (NSException *exception) { (void)exception; }
    return item;
}

@end

@implementation AVPlayer (PPPAVRelayHooks)

- (instancetype)pppav_playerInitWithURL:(NSURL *)URL {
    PPPAVNotePlayerURL(URL, @"AVPlayer -initWithURL:");
    return [self pppav_playerInitWithURL:URL];
}

+ (instancetype)pppav_playerWithURL:(NSURL *)URL {
    PPPAVNotePlayerURL(URL, @"AVPlayer +playerWithURL:");
    return [self pppav_playerWithURL:URL];
}

@end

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
            PPPAVSwizzle(urlAsset, @selector(initWithURL:options:),
                         @selector(pppav_initWithURL:options:), NO);
            PPPAVSwizzle(urlAsset, @selector(URLAssetWithURL:options:),
                         @selector(pppav_URLAssetWithURL:options:), YES);

            Class item = objc_getClass("AVPlayerItem");
            if (item) {
                PPPAVSwizzle(item, @selector(initWithURL:),
                             @selector(pppav_itemInitWithURL:), NO);
                PPPAVSwizzle(item, @selector(playerItemWithURL:),
                             @selector(pppav_playerItemWithURL:), YES);
                PPPAVSwizzle(item, @selector(initWithAsset:automaticallyLoadedAssetKeys:),
                             @selector(pppav_initWithAsset:automaticallyLoadedAssetKeys:), NO);
            }
            Class player = objc_getClass("AVPlayer");
            if (player) {
                PPPAVSwizzle(player, @selector(initWithURL:),
                             @selector(pppav_playerInitWithURL:), NO);
                PPPAVSwizzle(player, @selector(playerWithURL:),
                             @selector(pppav_playerWithURL:), YES);
            }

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
