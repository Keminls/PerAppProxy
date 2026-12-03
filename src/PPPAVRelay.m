#import "PPPAVRelay.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"

#import <AVFoundation/AVFoundation.h>
#import <MobileCoreServices/MobileCoreServices.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <dispatch/dispatch.h>

#pragma mark - Constants

/** Custom schemes force AVFoundation to use AVAssetResourceLoader instead of
 *  opening the socket itself. Relative URLs inside an HLS playlist resolve
 *  against these schemes too, so every segment also comes back to us. */
static NSString * const kPPPSchemeHTTPS = @"ppphttps";
static NSString * const kPPPSchemeHTTP  = @"ppphttp";

/** Never buffer more than 1 MiB per loading request, even when AVFoundation
 *  asks for "all data to end of resource" on a large video. It simply issues
 *  another request for the next chunk. */
static const NSUInteger kPPPMaxChunk = 1 << 20;

static char PPPAVMarkKey;

#pragma mark - URL helpers

static NSURL *PPPAVRewriteURL(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    NSString *replacement = nil;
    if ([scheme isEqualToString:@"https"])      replacement = kPPPSchemeHTTPS;
    else if ([scheme isEqualToString:@"http"])  replacement = kPPPSchemeHTTP;
    else return nil;   // file://, data:, already-custom -> leave untouched
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (!c) return nil;
    c.scheme = replacement;
    return c.URL;
}

static NSURL *PPPAVRestoreURL(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    NSString *original = nil;
    if ([scheme isEqualToString:kPPPSchemeHTTPS])      original = @"https";
    else if ([scheme isEqualToString:kPPPSchemeHTTP])  original = @"http";
    else return nil;
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (!c) return nil;
    c.scheme = original;
    return c.URL;
}

/** HTTP header lookup is case-insensitive even though NSDictionary is not. */
static NSString *PPPAVHeader(NSHTTPURLResponse *response, NSString *name) {
    if (!response) return nil;
    NSDictionary *fields = response.allHeaderFields;
    for (NSString *key in fields) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = fields[key];
            return [value isKindOfClass:[NSString class]] ? value : [value description];
        }
    }
    return nil;
}

static NSString *PPPAVUTIForMIME(NSString *mime) {
    NSString *clean = [[[mime componentsSeparatedByString:@";"] firstObject]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!clean.length) clean = mime ?: @"video/mp4";
    CFStringRef uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassMIMEType,
                                                            (__bridge CFStringRef)clean, NULL);
    if (uti) {
        NSString *result = CFBridgingRelease(uti);
        if (result.length) return result;
    }
    return clean;
}

/**
 * HLS playlists often contain absolute https:// segment / key URLs. Left as-is
 * they would be fetched by AVFoundation directly, bypassing the proxy. Rewrite
 * them to the custom scheme; relative URLs already resolve to it.
 * NOTE: "http://" is not a substring of "https://" (the 's' breaks it), and a
 * single pass never rescans its own output, so the two replacements are safe.
 */
static NSData *PPPAVRewritePlaylist(NSData *data, NSUInteger *outCount) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) { *outCount = 0; return data; }
    NSUInteger count = [[text componentsSeparatedByString:@"https://"] count] - 1
                     + [[text componentsSeparatedByString:@"http://"] count] - 1;
    NSString *rewritten = [text stringByReplacingOccurrencesOfString:@"https://"
                                                          withString:@"ppphttps://"];
    rewritten = [rewritten stringByReplacingOccurrencesOfString:@"http://"
                                                     withString:@"ppphttp://"];
    NSData *out = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
    *outCount = count;
    return out ?: data;
}

#pragma mark - Resource loader delegate (the actual relay)

@interface PPPAVRelay : NSObject <AVAssetResourceLoaderDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, NSURLSessionDataTask *> *tasks;
+ (instancetype)shared;
@end

@implementation PPPAVRelay

+ (instancetype)shared {
    static PPPAVRelay *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[PPPAVRelay alloc] init];
        instance.tasks = [NSMutableDictionary dictionary];
    });
    return instance;
}

/** Our own session: its configuration carries the injected proxy dictionary
 *  (both because +defaultSessionConfiguration is swizzled and because we set
 *  it explicitly). Nothing in this session touches a raw socket. */
- (NSURLSession *)relaySession {
    if (!self.session) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        NSDictionary *proxy = [PPPRuntimeConfig current].proxyDictionary;
        if (proxy) [config setConnectionProxyDictionary:proxy];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 30.0;
        config.timeoutIntervalForResource = 120.0;
        self.session = [NSURLSession sessionWithConfiguration:config];
    }
    return self.session;
}

- (void)removeTaskFor:(AVAssetResourceLoadingRequest *)request {
    NSValue *key = [NSValue valueWithNonretainedObject:request];
    @synchronized(self) { [self.tasks removeObjectForKey:key]; }
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
       shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {
    @try {
        [self startLoading:loadingRequest];
        return YES;
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"加载回调异常: %@", exception);
        return NO;
    }
}

- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
shouldWaitForRenewalOfRequestedResource:(AVAssetResourceRenewalRequest *)renewalRequest {
    return NO;
}

- (void)resourceLoader:(AVAssetResourceLoader *)resourceLoader
        didCancelLoadingRequest:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSValue *key = [NSValue valueWithNonretainedObject:loadingRequest];
    NSURLSessionDataTask *task = nil;
    @synchronized(self) {
        task = self.tasks[key];
        [self.tasks removeObjectForKey:key];
    }
    [task cancel];
}

- (void)startLoading:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSURL *url = PPPAVRestoreURL(loadingRequest.request.URL);
    if (!url) {
        [loadingRequest finishLoadingWithError:
            [NSError errorWithDomain:@"PPPAVRelay" code:-1
                            userInfo:@{NSLocalizedDescriptionKey: @"无法还原视频 URL"}]];
        return;
    }

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:30.0];
    request.HTTPMethod = @"GET";

    long long offset = 0;
    NSUInteger want = 0;
    BOOL isRange = NO;
    AVAssetResourceLoadingDataRequest *dataRequest = loadingRequest.dataRequest;
    if (dataRequest) {
        offset = dataRequest.requestedOffset;
        want = dataRequest.requestedLength;
        if (want == 0 || want > kPPPMaxChunk) want = kPPPMaxChunk;
        isRange = YES;
        long long end = offset + (long long)want - 1;
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", offset, end]
       forHTTPHeaderField:@"Range"];
    } else if (loadingRequest.contentInformationRequest) {
        [request setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
    }

    PPPLogWrite(PPPLogLevelDebug, @"video", @"加载 %@%@ · offset=%lld len=%lu",
                url.host ?: @"?", url.path ?: @"", offset, (unsigned long)want);

    __weak PPPAVRelay *weakSelf = self;
    NSURLSessionDataTask *task = [[self relaySession]
        dataTaskWithRequest:request
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        @autoreleasepool {
            PPPAVRelay *strong = weakSelf;
            if (!strong) return;
            [strong finishLoading:loadingRequest data:data response:response
                            error:error offset:offset url:url isRange:isRange];
        }
    }];

    NSValue *key = [NSValue valueWithNonretainedObject:loadingRequest];
    @synchronized(self) { self.tasks[key] = task; }
    [task resume];
}

- (void)finishLoading:(AVAssetResourceLoadingRequest *)loadingRequest
                 data:(NSData *)data
             response:(NSURLResponse *)response
                error:(NSError *)error
               offset:(long long)offset
                  url:(NSURL *)url
              isRange:(BOOL)isRange {
    @try {
        [self removeTaskFor:loadingRequest];
        if ([loadingRequest isCancelled]) return;

        if (error) {
            PPPLogWrite(PPPLogLevelWarning, @"video", @"转发失败 %@ · %@ (code=%ld)",
                        url.host ?: @"?", error.localizedDescription, (long)error.code);
            [loadingRequest finishLoadingWithError:error];
            return;
        }

        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? (NSHTTPURLResponse *)response : nil;
        NSInteger status = http ? http.statusCode : 200;
        if (status >= 400) {
            PPPLogWrite(PPPLogLevelWarning, @"video", @"转发被拒绝 %@ · HTTP %ld",
                        url.host ?: @"?", (long)status);
            [loadingRequest finishLoadingWithError:
                [NSError errorWithDomain:@"PPPAVRelay" code:status
                                userInfo:@{NSLocalizedDescriptionKey:
                                    [NSString stringWithFormat:@"HTTP %ld", (long)status]}]];
            return;
        }

        NSString *mime = PPPAVHeader(http, @"Content-Type") ?: @"video/mp4";
        NSString *cleanMime = [[[mime componentsSeparatedByString:@";"] firstObject]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!cleanMime.length) cleanMime = mime;

        NSData *payload = data ?: [NSData data];
        BOOL playlist = ([cleanMime rangeOfString:@"mpegurl"
                                          options:NSCaseInsensitiveSearch].location != NSNotFound)
            || [url.path.lowercaseString hasSuffix:@".m3u8"];
        NSUInteger rewrittenCount = 0;
        if (playlist) {
            payload = PPPAVRewritePlaylist(payload, &rewrittenCount);
        } else if (status == 200 && isRange && offset > 0 &&
                   (long long)payload.length > offset) {
            // Server ignored our Range header: drop the bytes before offset.
            payload = [payload subdataWithRange:NSMakeRange((NSUInteger)offset,
                (NSUInteger)((long long)payload.length - offset))];
        }

        AVAssetResourceLoadingContentInformationRequest *info =
            loadingRequest.contentInformationRequest;
        if (info) {
            info.contentType = PPPAVUTIForMIME(cleanMime);
            info.byteRangeAccessSupported = (status == 206);
            long long total = 0;
            NSString *contentRange = PPPAVHeader(http, @"Content-Range");
            if (contentRange.length) {
                NSRange slash = [contentRange rangeOfString:@"/" options:NSBackwardsSearch];
                if (slash.location != NSNotFound) {
                    total = [[contentRange substringFromIndex:slash.location + 1] longLongValue];
                }
            }
            if (total <= 0) total = [PPPAVHeader(http, @"Content-Length") longLongValue];
            if (total <= 0 || (playlist && rewrittenCount)) total = (long long)payload.length;
            info.contentLength = total;
        }

        if (loadingRequest.dataRequest && payload.length) {
            [loadingRequest.dataRequest respondWithData:payload];
        }
        [loadingRequest finishLoading];

        PPPLogThrottled(@"video-relay-ok", 2.0, PPPLogLevelInfo, @"video",
            @"转发 %@ · HTTP %ld · %lu B%@ · type=%@",
            url.host ?: @"?", (long)status, (unsigned long)payload.length,
            playlist ? [NSString stringWithFormat:@" · playlist 改写 %lu 处",
                        (unsigned long)rewrittenCount] : @"",
            cleanMime);
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"回填异常: %@", exception);
        @try {
            [loadingRequest finishLoadingWithError:
                [NSError errorWithDomain:@"PPPAVRelay" code:-2
                                userInfo:@{NSLocalizedDescriptionKey: @"视频数据回填失败"}]];
        } @catch (NSException *ignored) { (void)ignored; }
    }
}

@end

#pragma mark - AVFoundation hooks

static void PPPAVMarkAsset(AVURLAsset *asset, NSURL *original) {
    @try {
        objc_setAssociatedObject(asset, &PPPAVMarkKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        AVAssetResourceLoader *loader = asset.resourceLoader;
        if (!loader) return;
        objc_setAssociatedObject(loader, &PPPAVMarkKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [loader setDelegate:[PPPAVRelay shared]
                      queue:dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0)];
        PPPLogThrottled(@"video-rewrite", 2.0, PPPLogLevelInfo, @"video",
                        @"改写视频资源 %@ → 自定义 scheme，改由 NSURLSession(带代理) 加载",
                        original.host ?: @"?");
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"标记资源异常: %@", exception);
    }
}

@implementation AVURLAsset (PPPAVRelayHooks)

- (instancetype)pppav_initWithURL:(NSURL *)URL
                          options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    // The hooks stay installed for the process lifetime. Re-check the switch
    // on EVERY asset: if the user turns it off later, a rewritten URL with no
    // delegate would break all playback. Also require an actual proxy dict.
    BOOL relay = (cfg.videoRelayEnabled && cfg.proxyDictionary != nil);
    NSURL *rewritten = relay ? PPPAVRewriteURL(URL) : nil;
    AVURLAsset *asset = [self pppav_initWithURL:(rewritten ?: URL) options:options];
    if (rewritten && asset) PPPAVMarkAsset(asset, URL);
    return asset;
}

+ (instancetype)pppav_URLAssetWithURL:(NSURL *)URL
                              options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    BOOL relay = (cfg.videoRelayEnabled && cfg.proxyDictionary != nil);
    NSURL *rewritten = relay ? PPPAVRewriteURL(URL) : nil;
    AVURLAsset *asset = [self pppav_URLAssetWithURL:(rewritten ?: URL) options:options];
    if (rewritten && asset) PPPAVMarkAsset(asset, URL);
    return asset;
}

@end

@implementation AVAssetResourceLoader (PPPAVRelayHooks)

- (void)pppav_setDelegate:(id<AVAssetResourceLoaderDelegate>)delegate
                    queue:(dispatch_queue_t)queue {
    id marked = objc_getAssociatedObject(self, &PPPAVMarkKey);
    if (marked && delegate != [PPPAVRelay shared]) {
        PPPLogThrottled(@"video-delegate", 10.0, PPPLogLevelWarning, @"video",
                        @"应用尝试覆盖视频加载代理，已保留转发代理");
        delegate = [PPPAVRelay shared];
    }
    [self pppav_setDelegate:delegate queue:queue];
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
            // The constructor runs before main(); AVFoundation may not be
            // loaded yet. Force it, then retry on the main queue a few times.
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
            Class loader = objc_getClass("AVAssetResourceLoader");
            if (loader) {
                PPPAVSwizzle(loader, @selector(setDelegate:queue:),
                             @selector(pppav_setDelegate:queue:), NO);
            }
            PPPLogWrite(PPPLogLevelInfo, @"video",
                @"视频代理转发已安装：AVURLAsset 的 http(s) 资源改由 NSURLSession（代理字典已注入）加载，仅对安装后创建的资源生效");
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
