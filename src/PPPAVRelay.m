#import "PPPAVRelay.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"

#import <AVFoundation/AVFoundation.h>
#import <MobileCoreServices/MobileCoreServices.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#pragma mark - Constants

/** Custom schemes force AVFoundation to ask AVAssetResourceLoader for the
 *  bytes instead of opening the socket itself. Relative URLs inside an HLS
 *  playlist resolve against these schemes too, so every segment comes back. */
static NSString * const kPPPSchemeHTTPS = @"ppphttps";
static NSString * const kPPPSchemeHTTP  = @"ppphttp";

/** Upper bound for one HTTP Range request. AVFoundation may ask for
 *  "everything to the end" of a multi-hundred-MB file; buffering that in
 *  memory is what turns a failed video into a killed process. */
static const NSUInteger kPPPMaxChunk = 1 << 20;          // 1 MiB

/** Hard cap on the total bytes we will stream for a single loading request
 *  when AVFoundation asked for all data to the end of the resource. */
static const long long kPPPMaxStream = 24LL << 20;       // 24 MiB

/** Safety valve against a server that never reaches EOF. */
static const NSUInteger kPPPMaxChunks = 32;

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

/**
 * Only touch media that is actually video.
 *
 * The previous build rewrote every http(s) AVURLAsset in the process. Any
 * code that inspects the asset URL afterwards (an assert, a force-unwrap, a
 * cache key) then saw a ppphttps:// URL it did not expect and the app died —
 * which is why enabling video relay crashed. Narrowing the blast radius to
 * known media CDNs and media file extensions removes that class of crash.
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
    if (PPPAVHostIsMediaCDN(url.host)) return YES;
    return PPPAVPathLooksLikeMedia(url.path);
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

/** Total resource size from "Content-Range: bytes 0-1/12345". 0 when absent. */
static long long PPPAVTotalBytes(NSHTTPURLResponse *response) {
    NSString *range = PPPAVHeader(response, @"Content-Range");
    if (!range.length) return 0;
    NSRange slash = [range rangeOfString:@"/" options:NSBackwardsSearch];
    if (slash.location == NSNotFound) return 0;
    NSString *tail = [range substringFromIndex:slash.location + 1];
    if ([tail isEqualToString:@"*"]) return 0;
    return [tail longLongValue];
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
 * HLS playlists contain absolute https:// segment and key URLs. Left alone
 * AVFoundation would fetch them directly, bypassing the proxy. Rewrite them to
 * the custom scheme; relative URLs already resolve against it.
 *
 * "http://" is not a substring of "https://" (the 's' breaks it), and after
 * the first replacement the produced "ppphttps://" still has an 's' before
 * "://", so the second pass cannot corrupt it.
 */
static NSData *PPPAVRewritePlaylist(NSData *data, NSUInteger *outCount) {
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) { if (outCount) *outCount = 0; return data; }
    NSUInteger count = [[text componentsSeparatedByString:@"https://"] count] - 1
                     + [[text componentsSeparatedByString:@"http://"] count] - 1;
    NSString *rewritten = [text stringByReplacingOccurrencesOfString:@"https://"
                                                          withString:@"ppphttps://"];
    rewritten = [rewritten stringByReplacingOccurrencesOfString:@"http://"
                                                     withString:@"ppphttp://"];
    NSData *out = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
    if (outCount) *outCount = count;
    return out ?: data;
}

#pragma mark - Resource loader delegate (the actual relay)

@interface PPPAVRelay : NSObject <AVAssetResourceLoaderDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, NSURLSessionDataTask *> *tasks;
+ (instancetype)shared;
- (void)startLoading:(AVAssetResourceLoadingRequest *)loadingRequest;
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

/** Our own session: its configuration carries the injected proxy dictionary,
 *  both because +defaultSessionConfiguration is swizzled and because we set it
 *  explicitly here. Nothing in this session touches a raw socket. */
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

- (void)finishWithError:(AVAssetResourceLoadingRequest *)loadingRequest
                message:(NSString *)message
                   code:(NSInteger)code {
    PPPLogRecordVideoRelayFail(message);
    @try {
        [loadingRequest finishLoadingWithError:
            [NSError errorWithDomain:@"PPPAVRelay" code:code
                            userInfo:@{NSLocalizedDescriptionKey: message ?: @"视频转发失败"}]];
    } @catch (NSException *exception) {
        (void)exception;    // request already finished/cancelled
    }
}

#pragma mark Delegate callbacks

- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)loadingRequest {
    @try {
        // The single most informative line in the whole feature: without it,
        // "rewritten but never served" is indistinguishable from a failed
        // download. Info level on purpose — this fires once per media chunk
        // group, not on a hot path.
        PPPLogRecordVideoRelayServe();
        NSURL *requested = loadingRequest.request.URL;
        PPPLogThrottled([NSString stringWithFormat:@"video-serve-%@", requested.path ?: @""],
                        2.0, PPPLogLevelInfo, @"video", @"取数 %@%@",
                        requested.host ?: @"?", requested.path ?: @"");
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

#pragma mark Loading

- (void)startLoading:(AVAssetResourceLoadingRequest *)loadingRequest {
    NSURL *url = PPPAVRestoreURL(loadingRequest.request.URL);
    if (!url) {
        [self finishWithError:loadingRequest message:@"无法还原视频 URL" code:-1];
        return;
    }

    AVAssetResourceLoadingDataRequest *dataRequest = loadingRequest.dataRequest;
    long long offset = 0;
    NSUInteger want = kPPPMaxChunk;
    BOOL toEnd = NO;
    if (dataRequest) {
        offset = dataRequest.requestedOffset;
        if (offset < 0) offset = 0;
        // AVFoundation uses this for playlists and for "just give me the file".
        // It MUST be honoured by streaming further chunks, otherwise the
        // player is handed a truncated body and every video fails to play.
        toEnd = dataRequest.requestsAllDataToEndOfResource;
        if (!toEnd && dataRequest.requestedLength > 0) {
            want = dataRequest.requestedLength;
            if (want > kPPPMaxChunk) want = kPPPMaxChunk;
        }
    }

    PPPLogWrite(PPPLogLevelDebug, @"video", @"加载 %@%@ · offset=%lld len=%lu%@",
                url.host ?: @"?", url.path ?: @"", offset, (unsigned long)want,
                toEnd ? @" [to end]" : @"");

    [self fetchFor:loadingRequest url:url offset:offset want:want toEnd:toEnd
             total:0 chunk:0];
}

- (void)fetchFor:(AVAssetResourceLoadingRequest *)loadingRequest
             url:(NSURL *)url
          offset:(long long)offset
            want:(NSUInteger)want
           toEnd:(BOOL)toEnd
           total:(long long)total
           chunk:(NSUInteger)chunk {
    if ([loadingRequest isCancelled]) return;
    if (chunk >= kPPPMaxChunks) {
        [self finishWithError:loadingRequest message:@"分片续传次数超出上限" code:-3];
        return;
    }

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:30.0];
    request.HTTPMethod = @"GET";
    long long end = offset + (long long)want - 1;
    [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", offset, end]
   forHTTPHeaderField:@"Range"];

    __weak PPPAVRelay *weakSelf = self;
    NSURLSessionDataTask *task = [[self relaySession]
        dataTaskWithRequest:request
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        @autoreleasepool {
            PPPAVRelay *strong = weakSelf;
            if (!strong) return;
            [strong handleChunkFor:loadingRequest data:data response:response error:error
                            offset:offset want:want toEnd:toEnd total:total
                               url:url chunk:chunk];
        }
    }];

    NSValue *key = [NSValue valueWithNonretainedObject:loadingRequest];
    @synchronized(self) { self.tasks[key] = task; }
    [task resume];
}

- (void)handleChunkFor:(AVAssetResourceLoadingRequest *)loadingRequest
                  data:(NSData *)data
              response:(NSURLResponse *)response
                 error:(NSError *)error
                offset:(long long)offset
                  want:(NSUInteger)want
                 toEnd:(BOOL)toEnd
                 total:(long long)total
                   url:(NSURL *)url
                 chunk:(NSUInteger)chunk {
    @try {
        [self removeTaskFor:loadingRequest];
        if ([loadingRequest isCancelled]) return;

        if (error) {
            [self finishWithError:loadingRequest
                          message:[NSString stringWithFormat:@"%@ 请求失败: %@ (code=%ld)",
                                   url.host ?: @"?", error.localizedDescription, (long)error.code]
                             code:error.code];
            return;
        }

        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? (NSHTTPURLResponse *)response : nil;
        NSInteger status = http ? http.statusCode : 200;
        if (status >= 400) {
            [self finishWithError:loadingRequest
                          message:[NSString stringWithFormat:@"%@ 返回 HTTP %ld",
                                   url.host ?: @"?", (long)status]
                             code:status];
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

        // ---- content information (AVFoundation asks for this first) ----
        AVAssetResourceLoadingContentInformationRequest *info =
            loadingRequest.contentInformationRequest;
        if (info) {
            NSString *uti = PPPAVUTIForMIME(cleanMime);
            // A raw MIME string ("video/mp4") is not a UTI; assigning it makes
            // AVFoundation raise an exception we would rather not provoke.
            if (uti.length && [uti rangeOfString:@"/"].location == NSNotFound) {
                info.contentType = uti;
            }
            long long totalBytes = PPPAVTotalBytes(http);
            if (totalBytes <= 0) totalBytes = [PPPAVHeader(http, @"Content-Length") longLongValue];
            if (totalBytes <= 0) totalBytes = (long long)payload.length;
            info.byteRangeAccessSupported = (status == 206);
            info.contentLength = totalBytes;
            if (totalBytes > 0) total = totalBytes;
        }

        if (playlist) {
            NSUInteger rewritten = 0;
            payload = PPPAVRewritePlaylist(payload, &rewritten);
            if (loadingRequest.dataRequest && payload.length) {
                [loadingRequest.dataRequest respondWithData:payload];
            }
            [loadingRequest finishLoading];
            PPPLogRecordVideoRelayOK();
            PPPLogThrottled(@"video-playlist", 2.0, PPPLogLevelInfo, @"video",
                            @"转发 playlist %@ · HTTP %ld · %lu B · 改写 %lu 处",
                            url.host ?: @"?", (long)status,
                            (unsigned long)payload.length, (unsigned long)rewritten);
            return;
        }

        // A 200 means the server ignored our Range header and sent the whole
        // file. Without this trim the first chunk of a large video would be
        // buffered in full — the memory spike that got the app killed.
        BOOL rangeless = (status == 200);
        if (rangeless && offset > 0) {
            if ((long long)payload.length <= offset) {
                [self finishWithError:loadingRequest
                              message:@"服务器忽略 Range 且回传数据不足" code:-4];
                return;
            }
            payload = [payload subdataWithRange:
                       NSMakeRange((NSUInteger)offset,
                                   payload.length - (NSUInteger)offset)];
        }
        if (payload.length > want) {
            payload = [payload subdataWithRange:NSMakeRange(0, want)];
        }

        if (loadingRequest.dataRequest && payload.length) {
            [loadingRequest.dataRequest respondWithData:payload];
        }

        if (rangeless) {
            // No range support: what we have is all we will ever get. Handing
            // it back and finishing is honest; looping would re-download the
            // whole file for every chunk.
            [loadingRequest finishLoading];
            PPPLogRecordVideoRelayOK();
            PPPLogThrottled(@"video-relay-ok", 2.0, PPPLogLevelInfo, @"video",
                            @"转发 %@ · HTTP %ld · %lu B（无 Range 支持）· type=%@",
                            url.host ?: @"?", (long)status,
                            (unsigned long)payload.length, cleanMime);
            return;
        }

        long long next = offset + (long long)payload.length;
        BOOL more = toEnd && payload.length > 0 &&
                    (total > 0 ? (next < total) : (payload.length == want));
        if (more && next >= kPPPMaxStream) {
            // Refuse to buffer an entire feature-length video. Failing here is
            // recoverable (AVFoundation falls back); OOM is not.
            [self finishWithError:loadingRequest message:@"单次请求数据量超出上限" code:-5];
            return;
        }
        if (more) {
            [self fetchFor:loadingRequest url:url offset:next want:kPPPMaxChunk
                    toEnd:YES total:total chunk:chunk + 1];
            return;
        }

        [loadingRequest finishLoading];
        PPPLogRecordVideoRelayOK();
        PPPLogThrottled(@"video-relay-ok", 2.0, PPPLogLevelInfo, @"video",
                        @"转发 %@ · HTTP %ld · %lu B · type=%@",
                        url.host ?: @"?", (long)status,
                        (unsigned long)payload.length, cleanMime);
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"回填异常: %@", exception);
        [self finishWithError:loadingRequest message:@"视频数据回填失败" code:-2];
    }
}

@end

#pragma mark - AVFoundation hooks

/** The delegate queue. Apple documents this as the queue on which the
 *  resource loader calls the delegate; a concurrent global queue is not a
 *  valid substitute (ordering is undefined and AVFoundation may drop the
 *  assignment entirely). One serial queue for the process is enough — the
 *  relay only hands bytes back, it does no blocking work on it. */
static dispatch_queue_t PPPAVDelegateQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.perappproxy.avrelay", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static BOOL PPPAVDelegateIsAttached(AVAssetResourceLoader *loader) {
    if (!loader) return NO;
    @try {
        return loader.delegate == (id)[PPPAVRelay shared];
    } @catch (NSException *exception) {
        return NO;   // older SDKs without the accessor: assume best effort
    }
}

static void PPPAVMarkAsset(AVURLAsset *asset, NSURL *original) {
    @try {
        AVAssetResourceLoader *loader = asset.resourceLoader;
        if (!loader) {
            PPPLogThrottled(@"video-noloader", 5.0, PPPLogLevelWarning, @"video",
                            @"%@ 没有 resourceLoader，无法接管", original.host ?: @"?");
            PPPLogRecordVideoRelayAttach(NO);
            return;
        }
        objc_setAssociatedObject(asset, &PPPAVMarkKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [loader setDelegate:[PPPAVRelay shared] queue:PPPAVDelegateQueue()];
        PPPLogRecordVideoRelayRewrite();

        BOOL attached = PPPAVDelegateIsAttached(loader);
        PPPLogRecordVideoRelayAttach(attached);
        if (!attached) {
            // Some builds discard a delegate assigned immediately after a
            // custom-scheme asset is created. One retry on the next runloop
            // is enough and cannot lose a race with the player, which cannot
            // start loading before it returns to its caller.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                           PPPAVDelegateQueue(), ^{
                @try {
                    [loader setDelegate:[PPPAVRelay shared] queue:PPPAVDelegateQueue()];
                    if (PPPAVDelegateIsAttached(loader)) {
                        PPPLogWrite(PPPLogLevelDebug, @"video", @"接管重试成功: %@",
                                    original.host ?: @"?");
                    }
                } @catch (NSException *exception) { (void)exception; }
            });
        }
        PPPLogThrottled(@"video-rewrite", 2.0, PPPLogLevelInfo, @"video",
                        @"改写 %@%@ → 自定义 scheme%@",
                        original.host ?: @"?", original.path ?: @"",
                        attached ? @"，已接管" : @"，接管待重试");
    } @catch (NSException *exception) {
        PPPLogWrite(PPPLogLevelWarning, @"video", @"标记资源异常: %@", exception);
        PPPLogRecordVideoRelayAttach(NO);
    }
}

@implementation AVURLAsset (PPPAVRelayHooks)

- (instancetype)pppav_initWithURL:(NSURL *)URL
                          options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    // Re-check the switch on EVERY asset. The hook cannot be uninstalled, so
    // a rewritten URL with no delegate would break all playback after the
    // user turned the feature off.
    BOOL relay = (cfg.enabled && cfg.videoRelayEnabled &&
                  cfg.proxyDictionary != nil && PPPAVShouldRelay(URL));
    NSURL *rewritten = relay ? PPPAVRewriteURL(URL) : nil;
    AVURLAsset *asset = [self pppav_initWithURL:(rewritten ?: URL) options:options];
    if (rewritten && asset) PPPAVMarkAsset(asset, URL);
    return asset;
}

+ (instancetype)pppav_URLAssetWithURL:(NSURL *)URL
                              options:(NSDictionary<NSString *, id> *)options {
    PPPLogRecordVideoRelayHook();
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    BOOL relay = (cfg.enabled && cfg.videoRelayEnabled &&
                  cfg.proxyDictionary != nil && PPPAVShouldRelay(URL));
    NSURL *rewritten = relay ? PPPAVRewriteURL(URL) : nil;
    AVURLAsset *asset = [self pppav_URLAssetWithURL:(rewritten ?: URL) options:options];
    if (rewritten && asset) PPPAVMarkAsset(asset, URL);
    return asset;
}

@end

#pragma mark - Player-side re-assertion

/**
 * Players rarely hand the asset straight to AVPlayerItem. They build the item
 * from the asset, from the asset's URL, or from a copy — and a copy carries a
 * fresh resource loader with no delegate. Re-asserting here costs one pointer
 * comparison and covers the case where AVURLAsset was rewritten but the
 * loading instance never inherited the delegate.
 *
 * The log line is equally important: it answers "does the player even see our
 * rewritten URL?" which is the question the dev.22 counters could not.
 */
static void PPPAVReassertForAsset(AVAsset *asset, NSString *where) {
    if (![asset isKindOfClass:[AVURLAsset class]]) return;
    AVURLAsset *urlAsset = (AVURLAsset *)asset;
    NSURL *url = urlAsset.URL;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:kPPPSchemeHTTPS] &&
        ![scheme isEqualToString:kPPPSchemeHTTP]) return;

    PPPLogThrottled(@"video-player-sees", 2.0, PPPLogLevelInfo, @"video",
                    @"播放器(%@)使用自定义 scheme: %@%@",
                    where, url.host ?: @"?", url.path ?: @"");
    @try {
        AVAssetResourceLoader *loader = urlAsset.resourceLoader;
        if (loader && !PPPAVDelegateIsAttached(loader)) {
            [loader setDelegate:[PPPAVRelay shared] queue:PPPAVDelegateQueue()];
            PPPLogWrite(PPPLogLevelDebug, @"video", @"播放器侧补挂 delegate: %@", where);
        }
    } @catch (NSException *exception) { (void)exception; }
}

static void PPPAVNoteURL(NSURL *url, NSString *where) {
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:kPPPSchemeHTTPS] &&
        ![scheme isEqualToString:kPPPSchemeHTTP]) return;
    PPPLogThrottled(@"video-player-url", 2.0, PPPLogLevelInfo, @"video",
                    @"播放器(%@)收到自定义 scheme URL: %@%@",
                    where, url.host ?: @"?", url.path ?: @"");
}

@implementation AVPlayerItem (PPPAVRelayHooks)

- (instancetype)pppav_itemInitWithURL:(NSURL *)URL {
    PPPAVNoteURL(URL, @"AVPlayerItem -initWithURL:");
    AVPlayerItem *item = [self pppav_itemInitWithURL:URL];
    @try { PPPAVReassertForAsset(item.asset, @"AVPlayerItem(URL)"); }
    @catch (NSException *exception) { (void)exception; }
    return item;
}

+ (instancetype)pppav_playerItemWithURL:(NSURL *)URL {
    PPPAVNoteURL(URL, @"AVPlayerItem +playerItemWithURL:");
    AVPlayerItem *item = [self pppav_playerItemWithURL:URL];
    @try { PPPAVReassertForAsset(item.asset, @"AVPlayerItem(+URL)"); }
    @catch (NSException *exception) { (void)exception; }
    return item;
}

- (instancetype)pppav_initWithAsset:(AVAsset *)asset
      automaticallyLoadedAssetKeys:(NSArray<NSString *> *)keys {
    AVPlayerItem *item = [self pppav_initWithAsset:asset
                        automaticallyLoadedAssetKeys:keys];
    @try {
        PPPAVReassertForAsset(item.asset, @"AVPlayerItem");
    } @catch (NSException *exception) { (void)exception; }
    return item;
}

@end

@implementation AVPlayer (PPPAVRelayHooks)

- (instancetype)pppav_playerInitWithURL:(NSURL *)URL {
    PPPAVNoteURL(URL, @"AVPlayer -initWithURL:");
    return [self pppav_playerInitWithURL:URL];
}

+ (instancetype)pppav_playerWithURL:(NSURL *)URL {
    PPPAVNoteURL(URL, @"AVPlayer +playerWithURL:");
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

            PPPLogWrite(PPPLogLevelInfo, @"video",
                @"视频转发已安装：仅改写视频 CDN / 视频后缀的资源，字节经带代理的 NSURLSession 加载");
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
