#import "PPPMediaServer.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"

#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <errno.h>
#import <fcntl.h>
#import <stdarg.h>
#import <string.h>

#pragma mark - Tunables

/** Simultaneous client connections being served.
 *
 *  Every served connection uses two resources: one client thread parked on a
 *  semaphore, and one delegate worker doing the upstream transfer. They are
 *  sized together on purpose. 12 is comfortably above what one HLS stream
 *  needs (a playlist request plus a couple of segments in flight) while
 *  staying small enough that thread stacks are irrelevant. */
static const int kPPMMaxClients = 12;

/** Header block limit. AVFoundation sends tiny headers. */
static const size_t kPPMMaxHeader = 16 * 1024;

/** How long an accepted connection may wait for a free slot before we answer
 *  503. This is deliberately short and finite: the previous revision waited
 *  forever inside the accept loop, which stopped the listener dead as soon as
 *  the cap was reached and left the player waiting on connections that would
 *  never be answered. A fast 503 makes the player retry; a stalled listener
 *  makes the whole app look frozen and gets us killed by the watchdog. */
static const int kPPMAdmissionWaitMs = 1500;

/** Budget for one request end to end. */
static const int kPPMRequestTimeoutSec = 45;

/** Socket read/write timeouts on the client side. */
static const int kPPMClientSocketTimeoutSec = 10;

/** A playlist is a text file of a few KB. Anything larger is not one, and
 *  buffering it would put us back in the memory business. */
static const NSUInteger kPPMPlaylistLimit = 4 * 1024 * 1024;

/** Consecutive failures before the relay disables itself for a while. A relay
 *  that keeps failing is worse than no relay: the video just falls back to a
 *  direct connection and the app stays alive. */
static const int kPPMBreakerThreshold = 6;
static const double kPPMBreakerCooldown = 120.0;

#pragma mark - State

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_listenFD = -1;
static uint16_t g_port = 0;
/** Admission control: at most kPPMMaxClients threads inside PPMClientThread. */
static dispatch_semaphore_t g_slots = NULL;

/** Circuit breaker. */
static pthread_mutex_t g_breakerLock = PTHREAD_MUTEX_INITIALIZER;
static int g_consecutiveFailures = 0;
static double g_breakerOpenUntil = 0;

/** Last request being served, for the crash report. Written without a lock
 *  (strlcpy is bounded) and read from the signal handler, which must not
 *  allocate or take locks. A torn read only costs us a garbled hint. */
static char g_activity[192];

static void PPMSetActivity(const char *text) {
    if (!text) return;
    strlcpy(g_activity, text, sizeof(g_activity));
}

/** Called by the crash guard from the signal handler. */
const char *PPPMediaServerActivity(void) {
    return g_activity;
}

#pragma mark - Black box

/*
 * A jetsam or watchdog kill (SIGKILL) is invisible to the crash guard: no
 * signal, no exception, no report. That is exactly the shape of the "opening a
 * video closes the app" reports we could not explain. So every stage of the
 * media path appends one short line to a small file. After a SIGKILL the page
 * cache still holds it, and the next launch prints the last few lines in the
 * log. A build that dies therefore tells us where it died.
 *
 * Only open/write/close are used: no allocation, no locks, no Foundation.
 */
static char g_tracePath[1024];

static void PPMTraceInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            NSString *directory = NSTemporaryDirectory();
            if (!directory.length) directory = @"/tmp";
            NSString *path = [directory stringByAppendingPathComponent:@"ppp_media_trace.txt"];
            const char *fileSystemPath = path.fileSystemRepresentation;
            if (fileSystemPath) strlcpy(g_tracePath, fileSystemPath, sizeof(g_tracePath));
            // Cap the file so a long session cannot grow it without bound.
            struct stat st;
            if (g_tracePath[0] && stat(g_tracePath, &st) == 0 && st.st_size > 512 * 1024) {
                truncate(g_tracePath, 0);
            }
        }
    });
}

static void PPMTrace(const char *format, ...) {
    if (!g_tracePath[0]) return;
    int fd = open(g_tracePath, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    char line[256];
    struct timeval tv;
    gettimeofday(&tv, NULL);
    int n = snprintf(line, sizeof(line), "%lld.%03d ",
                     (long long)tv.tv_sec, (int)(tv.tv_usec / 1000));
    if (n > 0) write(fd, line, (size_t)n);

    va_list args;
    va_start(args, format);
    n = vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    if (n > 0) {
        if (n > (int)sizeof(line) - 1) n = (int)sizeof(line) - 1;
        write(fd, line, (size_t)n);
    }
    write(fd, "\n", 1);
    close(fd);
}

NSString * _Nullable PPPMediaServerPreviousTrace(void) {
    PPMTraceInit();
    if (!g_tracePath[0]) return nil;
    NSString *path = [NSString stringWithUTF8String:g_tracePath];
    if (!path) return nil;
    NSString *text = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (!text.length) return nil;
    truncate(g_tracePath, 0);                 // consumed: keep only this launch
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger count = lines.count;
    while (count > 0 && !lines[count - 1].length) count--;   // drop trailing blanks
    if (!count) return nil;
    NSUInteger start = count > 14 ? count - 14 : 0;
    return [[lines subarrayWithRange:NSMakeRange(start, count - start)]
            componentsJoinedByString:@"\n"];
}

#pragma mark - Circuit breaker

static BOOL PPMBreakerAllows(void) {
    pthread_mutex_lock(&g_breakerLock);
    BOOL allowed = YES;
    if (g_breakerOpenUntil > 0) {
        if (PPPMonotonicSeconds() >= g_breakerOpenUntil) {
            g_breakerOpenUntil = 0;
            g_consecutiveFailures = 0;
            allowed = YES;
        } else {
            allowed = NO;
        }
    }
    pthread_mutex_unlock(&g_breakerLock);
    return allowed;
}

static void PPMBreakerRecord(BOOL success) {
    pthread_mutex_lock(&g_breakerLock);
    if (success) {
        g_consecutiveFailures = 0;
        g_breakerOpenUntil = 0;
    } else if (++g_consecutiveFailures >= kPPMBreakerThreshold && g_breakerOpenUntil <= 0) {
        g_breakerOpenUntil = PPPMonotonicSeconds() + kPPMBreakerCooldown;
        g_consecutiveFailures = 0;
        PPMTrace("breaker open");
        PPPLogWrite(PPPLogLevelWarning, @"video",
                    @"连续失败 %d 次，视频转发暂停 %.0f 秒（期间视频走直连，不再改写 URL）",
                    kPPMBreakerThreshold, kPPMBreakerCooldown);
    }
    pthread_mutex_unlock(&g_breakerLock);
}

#pragma mark - Small helpers

/** Case-insensitive header lookup on NSHTTPURLResponse. */
static NSString *PPMHeaderValue(NSHTTPURLResponse *response, NSString *name) {
    if (!response) return nil;
    NSDictionary *fields = response.allHeaderFields;
    for (NSString *key in fields) {
        if ([key isKindOfClass:[NSString class]] &&
            [key caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = fields[key];
            return [value isKindOfClass:[NSString class]] ? value : [value description];
        }
    }
    return nil;
}

static NSString *PPMBase64URLEncode(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;
    NSString *b64 = [data base64EncodedStringWithOptions:0];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"=" withString:@""];
    return b64;
}

static NSString *PPMStringFromBase64URL(NSString *token) {
    if (!token.length) return nil;
    NSString *s = [[token stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                          stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger rem = s.length % 4;
    if (rem == 1) return nil;          // impossible length
    if (rem) s = [s stringByAppendingString:[@"===" substringToIndex:4 - rem]];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:s options:0];
    if (!data.length) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static BOOL PPMSendAll(int fd, const void *bytes, size_t length) {
    if (!bytes || !length) return YES;
    const uint8_t *cursor = (const uint8_t *)bytes;
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = send(fd, cursor + sent, length - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

static NSString *PPMReasonForStatus(NSInteger status) {
    switch (status) {
        case 200: return @"OK";
        case 206: return @"Partial Content";
        case 400: return @"Bad Request";
        case 404: return @"Not Found";
        case 405: return @"Method Not Allowed";
        case 416: return @"Range Not Satisfiable";
        case 502: return @"Bad Gateway";
        case 503: return @"Service Unavailable";
        case 504: return @"Gateway Timeout";
        default:  return @"Unknown";
    }
}

/** length < 0 means "not known": the header is omitted and the close
 *  delimits the body, which is the only correct thing to do for a response we
 *  are streaming from a source that did not declare a size. Emitting
 *  Content-Length: -1 (an earlier bug) is not a length at all. */
static BOOL PPMWriteHead(int fd, NSInteger status, NSString *contentType,
                         NSString *contentRange, long long length) {
    NSMutableString *head = [NSMutableString stringWithCapacity:256];
    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status, PPMReasonForStatus(status)];
    [head appendFormat:@"Content-Type: %@\r\n",
        contentType.length ? contentType : @"application/octet-stream"];
    if (length >= 0) [head appendFormat:@"Content-Length: %lld\r\n", length];
    [head appendString:@"Accept-Ranges: bytes\r\n"];
    if (contentRange.length) [head appendFormat:@"Content-Range: %@\r\n", contentRange];
    // Never let AVFoundation serve media out of a cache we do not control.
    [head appendString:@"Cache-Control: no-store\r\n"];
    [head appendString:@"Connection: close\r\n\r\n"];

    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    return PPMSendAll(fd, headData.bytes, headData.length);
}

static BOOL PPMSendError(int fd, NSInteger status, NSString *text) {
    NSData *body = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    if (!PPMWriteHead(fd, status, @"text/plain; charset=utf-8", nil, (long long)body.length)) {
        return NO;
    }
    return PPMSendAll(fd, body.bytes, body.length);
}

#pragma mark - Playlist rewriting

static NSString *PPMWrapRelative(NSString *rawValue, NSURL *base) {
    if (!rawValue.length) return nil;
    NSString *value = [rawValue stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!value.length || [value hasPrefix:@"#"]) return nil;
    NSString *lower = value.lowercaseString;
    // DRM key URIs and inline data cannot be proxied by us; leave them be so
    // the player reports an honest failure instead of a bogus one.
    if ([lower hasPrefix:@"skd:"] || [lower hasPrefix:@"data:"] ||
        [lower hasPrefix:@"file:"]) return nil;
    NSURL *absolute = [NSURL URLWithString:value relativeToURL:base].absoluteURL;
    if (!absolute) return nil;
    NSURL *wrapped = PPPMediaServerWrapURL(absolute);
    return wrapped.absoluteString;
}

/** Rewrites every URI="..." attribute inside one playlist tag line. */
static NSString *PPMRewriteTagURIs(NSString *line, NSURL *base) {
    if ([line rangeOfString:@"URI=\""].location == NSNotFound) return line;
    NSMutableString *work = [line mutableCopy];
    NSUInteger cursor = 0;
    for (int guard = 0; guard < 32; guard++) {
        if (cursor >= work.length) break;
        NSRange search = NSMakeRange(cursor, work.length - cursor);
        NSRange found = [work rangeOfString:@"URI=\"" options:0 range:search];
        if (found.location == NSNotFound) break;
        NSUInteger valueStart = found.location + found.length;
        if (valueStart >= work.length) break;
        NSRange close = [work rangeOfString:@"\"" options:0
                                      range:NSMakeRange(valueStart, work.length - valueStart)];
        if (close.location == NSNotFound) break;
        NSString *value = [work substringWithRange:NSMakeRange(valueStart, close.location - valueStart)];
        NSString *wrapped = PPMWrapRelative(value, base);
        if (!wrapped) {
            cursor = close.location + 1;
            continue;
        }
        [work replaceCharactersInRange:NSMakeRange(valueStart, close.location - valueStart)
                            withString:wrapped];
        cursor = valueStart + wrapped.length + 1;
    }
    return work;
}

static NSString *PPMRewritePlaylist(NSString *text, NSURL *base) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length + 2048];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *raw = lines[i];
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!trimmed.length) {
            [out appendString:raw];
        } else if ([trimmed hasPrefix:@"#"]) {
            [out appendString:PPMRewriteTagURIs(raw, base)];
        } else {
            NSString *wrapped = PPMWrapRelative(trimmed, base);
            [out appendString:(wrapped ?: raw)];
        }
        if (i + 1 < lines.count) [out appendString:@"\n"];
    }
    return out;
}

static BOOL PPMIsPlaylist(NSString *contentType, NSString *path) {
    if (contentType &&
        [contentType rangeOfString:@"mpegurl" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return YES;
    }
    return [path.lowercaseString hasSuffix:@".m3u8"];
}

#pragma mark - Upstream streaming transfer

/**
 * One request, streamed.
 *
 * The previous revision used the completion-handler form of NSURLSessionDataTask,
 * which can only deliver the body after it has been fully buffered — and that
 * body was then checked against a 32 MiB ceiling *after* the fact. A single
 * origin that ignored Range and streamed a whole file therefore allocated the
 * file in the app's heap before we ever saw it, which is a jetsam kill. Here
 * bytes go from the delegate callback straight to the client socket, so peak
 * memory is one URLSession chunk (~16 KB) regardless of how big the media is.
 */
@interface PPMUpstream : NSObject <NSURLSessionDataDelegate>

@property (nonatomic, assign) int fd;
@property (nonatomic, assign) BOOL headOnly;
@property (nonatomic, strong) NSURL *origin;
@property (nonatomic, copy)   NSString *method;
@property (nonatomic, copy)   NSString *rangeHeader;

@property (nonatomic, assign) NSInteger status;
@property (nonatomic, copy)   NSString *contentType;
@property (nonatomic, copy)   NSString *contentRange;
@property (nonatomic, assign) long long declaredLength;   // -1 unknown
@property (nonatomic, assign) BOOL playlist;
@property (nonatomic, strong) NSMutableData *playlistBody;
@property (nonatomic, assign) BOOL headersSent;
@property (nonatomic, assign) BOOL clientGone;
@property (nonatomic, assign) unsigned long long bytesSent;
@property (nonatomic, strong) NSError *error;

@property (nonatomic, strong) dispatch_semaphore_t done;
/** Weak: the session owns the task for as long as it runs. Only used to stop
 *  pulling bytes when the client has gone away. */
@property (nonatomic, weak)   NSURLSessionTask *task;

- (BOOL)sendHead;
- (void)cancelTask;
- (void)handleResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler;
- (void)handleData:(NSData *)data;
- (void)handleCompletion:(NSError *)error;

@end

@implementation PPMUpstream

- (instancetype)init {
    if ((self = [super init])) {
        _declaredLength = -1;
        _done = dispatch_semaphore_create(0);
    }
    return self;
}

- (BOOL)sendHead {
    if (self.headersSent) return YES;
    self.headersSent = YES;
    NSString *range = (self.status == 206) ? self.contentRange : nil;
    return PPMWriteHead(self.fd, self.status, self.contentType, range, self.declaredLength);
}

- (void)cancelTask {
    NSURLSessionTask *task = self.task;
    if (task) [task cancel];
}

#pragma mark Stage implementations

- (void)handleResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    @autoreleasepool {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? (NSHTTPURLResponse *)response : nil;
        self.status = http ? http.statusCode : 200;
        self.contentType = PPMHeaderValue(http, @"Content-Type");
        self.contentRange = PPMHeaderValue(http, @"Content-Range");
        NSString *declared = PPMHeaderValue(http, @"Content-Length");
        self.declaredLength = declared.length ? [declared longLongValue] : -1;

        // NSURLSession hands us a decoded body. If the origin compressed it
        // anyway (ignoring our Accept-Encoding: identity), the upstream
        // Content-Length counts bytes we will never send, so promising it to
        // the player would truncate or hang the response. Drop the header and
        // let the connection close delimit the body instead.
        NSString *encoding = PPMHeaderValue(http, @"Content-Encoding");
        if (encoding.length &&
            [encoding caseInsensitiveCompare:@"identity"] != NSOrderedSame) {
            self.declaredLength = -1;
        }

        self.playlist = (!self.headOnly && self.status == 200 &&
                         PPMIsPlaylist(self.contentType, self.origin.path));
        if (self.playlist) {
            self.playlistBody = [NSMutableData dataWithCapacity:8192];
        } else if (!self.headOnly) {
            if (![self sendHead]) self.clientGone = YES;
        }
        if (completionHandler) completionHandler(NSURLSessionResponseAllow);
    }
}

- (void)handleData:(NSData *)data {
    if (self.clientGone || !data.length) return;

    if (self.playlist) {
        if (self.playlistBody.length + data.length > kPPMPlaylistLimit) {
            // Not a playlist after all, or a hostile one. Stop buffering and
            // let the request fail honestly rather than growing without bound.
            self.clientGone = YES;
            [self cancelTask];
            return;
        }
        [self.playlistBody appendData:data];
        return;
    }

    if (!self.headersSent && ![self sendHead]) {
        self.clientGone = YES;
        [self cancelTask];
        return;
    }
    if (!PPMSendAll(self.fd, data.bytes, data.length)) {
        // The player closed the connection (seek, stop, next item). Stop
        // pulling bytes; no point downloading a segment nobody will read.
        self.clientGone = YES;
        [self cancelTask];
        return;
    }
    self.bytesSent += data.length;
}

- (void)handleCompletion:(NSError *)error {
    @autoreleasepool {
        self.error = error;
        BOOL success = (error == nil && !self.clientGone && self.status < 400);

        if (success && self.playlist) {
            if (self.playlistBody.length) {
                NSString *text = [[NSString alloc] initWithData:self.playlistBody
                                                       encoding:NSUTF8StringEncoding];
                if (text.length) {
                    NSString *rewritten = PPMRewritePlaylist(text, self.origin);
                    NSData *data = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
                    if (data.length) self.playlistBody = [data mutableCopy];
                }
            }
            self.contentType = @"application/vnd.apple.mpegurl";
            // Zero for an empty playlist, so the header always matches the
            // bytes we are about to write. Reusing the upstream length here
            // would promise a body that never arrives.
            self.declaredLength = (long long)self.playlistBody.length;
        }

        if (success && !self.headersSent) {
            if (![self sendHead]) self.clientGone = YES;
        }
        if (success && self.playlistBody.length && !self.clientGone) {
            if (!PPMSendAll(self.fd, self.playlistBody.bytes, self.playlistBody.length)) {
                self.clientGone = YES;
            }
        }
        dispatch_semaphore_signal(self.done);
    }
}

@end

#pragma mark - Session delegate dispatcher

/*
 * One NSURLSession, one delegate, one state object per request.
 *
 * NSURLSessionTask.delegate (iOS 15+) would put the state object directly on
 * the task, but it is a newer API with less predictable behaviour, and if it
 * silently failed to deliver callbacks every segment would sit in the 45 s
 * timeout instead of playing. Routing through the session delegate and a task
 * identifier table is the long-established pattern and cannot fail that way.
 */
@interface PPMSessionDispatcher : NSObject <NSURLSessionDataDelegate>
@end

static pthread_mutex_t g_taskLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSNumber *, PPMUpstream *> *g_taskMap = nil;

static void PPMRegisterTask(NSURLSessionTask *task, PPMUpstream *upstream) {
    if (!task || !upstream) return;
    pthread_mutex_lock(&g_taskLock);
    if (!g_taskMap) g_taskMap = [NSMutableDictionary dictionaryWithCapacity:16];
    // Defensive: a task whose completion never arrived would otherwise stay
    // registered forever. Dropping everything is fine -- those transfers are
    // long dead by then.
    if (g_taskMap.count > 256) [g_taskMap removeAllObjects];
    g_taskMap[@(task.taskIdentifier)] = upstream;
    pthread_mutex_unlock(&g_taskLock);
}

static PPMUpstream *PPMUpstreamForTask(NSURLSessionTask *task) {
    if (!task) return nil;
    pthread_mutex_lock(&g_taskLock);
    PPMUpstream *upstream = g_taskMap[@(task.taskIdentifier)];
    pthread_mutex_unlock(&g_taskLock);
    return upstream;
}

static PPMUpstream *PPMRemoveTaskFor(NSURLSessionTask *task) {
    if (!task) return nil;
    pthread_mutex_lock(&g_taskLock);
    PPMUpstream *upstream = g_taskMap[@(task.taskIdentifier)];
    if (upstream) [g_taskMap removeObjectForKey:@(task.taskIdentifier)];
    pthread_mutex_unlock(&g_taskLock);
    return upstream;
}

@implementation PPMSessionDispatcher

+ (instancetype)shared {
    static PPMSessionDispatcher *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[PPMSessionDispatcher alloc] init]; });
    return shared;
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    PPMUpstream *upstream = PPMUpstreamForTask(dataTask);
    if (!upstream) {
        if (completionHandler) completionHandler(NSURLSessionResponseCancel);
        return;
    }
    [upstream handleResponse:response completionHandler:completionHandler];
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    PPMUpstream *upstream = PPMUpstreamForTask(dataTask);
    if (upstream) [upstream handleData:data];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    PPMUpstream *upstream = PPMRemoveTaskFor(task);
    [upstream handleCompletion:error];
}

@end

#pragma mark - Session

static NSOperationQueue *PPMDelegateQueue(void) {
    static NSOperationQueue *queue = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [[NSOperationQueue alloc] init];
        queue.maxConcurrentOperationCount = kPPMMaxClients;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
    return queue;
}

/** One session for all upstream fetches. Its configuration carries the
 *  injected proxy dictionary, so the bytes really travel through the user's
 *  proxy instead of the app's direct route. */
static NSURLSession *PPMSession(void) {
    static NSURLSession *session = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        NSDictionary *proxy = [PPPRuntimeConfig current].proxyDictionary;
        if (proxy) [config setConnectionProxyDictionary:proxy];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        config.URLCache = nil;
        config.timeoutIntervalForRequest = 30.0;
        config.timeoutIntervalForResource = 120.0;
        config.HTTPMaximumConnectionsPerHost = 8;
        config.HTTPShouldUsePipelining = NO;
        session = [NSURLSession sessionWithConfiguration:config
                                                delegate:[PPMSessionDispatcher shared]
                                           delegateQueue:PPMDelegateQueue()];
    });
    return session;
}

#pragma mark - Request handling

static NSURL *PPMOriginURLFromTarget(NSString *target) {
    if (![target hasPrefix:@"/v/"]) return nil;
    NSString *token = [target substringFromIndex:3];
    NSRange q = [token rangeOfString:@"?"];
    if (q.location != NSNotFound) token = [token substringToIndex:q.location];
    NSString *origin = PPMStringFromBase64URL(token);
    if (!origin.length) return nil;
    NSURL *url = [NSURL URLWithString:origin];
    if (!url) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    if (!url.host.length) return nil;
    return url;
}

/** Serves one parsed request. Always returns NO: one request per connection. */
static BOOL PPMServeOne(int fd, NSString *requestLine, NSDictionary<NSString *, NSString *> *headers) {
    NSArray<NSString *> *parts = [requestLine componentsSeparatedByString:@" "];
    if (parts.count < 2) {
        PPMSendError(fd, 400, @"bad request line");
        return NO;
    }
    NSString *method = parts[0].uppercaseString;
    NSString *target = parts[1];
    BOOL headOnly = [method isEqualToString:@"HEAD"];
    if (!headOnly && ![method isEqualToString:@"GET"]) {
        PPMSendError(fd, 405, @"only GET and HEAD");
        return NO;
    }

    NSURL *origin = PPMOriginURLFromTarget(target);
    if (!origin) {
        PPMSendError(fd, 400, @"bad target");
        return NO;
    }

    PPPLogRecordVideoRelayServe();

    NSString *range = headers[@"range"];
    NSString *hostPath = [NSString stringWithFormat:@"%@%@", origin.host ?: @"?", origin.path ?: @""];
    NSString *activity = [NSString stringWithFormat:@"%@ %@%@%@", method, origin.host ?: @"?",
                          origin.path ?: @"", range.length ? [@" " stringByAppendingString:range] : @""];
    PPMSetActivity(activity.UTF8String);
    PPMTrace("serve %s %s%s", method.UTF8String ?: "?",
             origin.host.UTF8String ?: "?", origin.path.UTF8String ?: "");

    @autoreleasepool {
        NSMutableURLRequest *request =
            [NSMutableURLRequest requestWithURL:origin
                                    cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                                timeoutInterval:30.0];
        request.HTTPMethod = headOnly ? @"HEAD" : @"GET";
        [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
        if (range.length) [request setValue:range forHTTPHeaderField:@"Range"];

        PPMUpstream *upstream = [[PPMUpstream alloc] init];
        upstream.fd = fd;
        upstream.headOnly = headOnly;
        upstream.origin = origin;
        upstream.method = method;
        upstream.rangeHeader = range;

        NSURLSessionDataTask *task = [PPMSession() dataTaskWithRequest:request];
        // The shared session keeps its connection pool, and the dispatcher
        // routes each task's callbacks to its own state object by identifier.
        upstream.task = task;
        PPMRegisterTask(task, upstream);
        [task resume];

        long timedOut = dispatch_semaphore_wait(upstream.done,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)kPPMRequestTimeoutSec * NSEC_PER_SEC));
        if (timedOut != 0) {
            [task cancel];
            upstream.clientGone = YES;
            if (!upstream.headersSent) {
                PPMSendError(fd, 504, @"upstream timeout");
            }
            PPPLogRecordVideoRelayFail([NSString stringWithFormat:@"%@ 超时", hostPath]);
            PPMTrace("timeout %s", hostPath.UTF8String ?: "?");
            PPMBreakerRecord(NO);
            return NO;
        }

        BOOL ok = (upstream.error == nil && !upstream.clientGone && upstream.status < 400);

        // The player hanging up mid-segment is normal (seek, pause, next item).
        // Counting that as a relay failure would trip the breaker during
        // ordinary scrubbing and disable video for two minutes.
        BOOL clientAborted = (!ok && upstream.error == nil && upstream.status < 400);
        if (clientAborted) {
            PPPLogThrottled([NSString stringWithFormat:@"video-abort-%@", origin.host ?: @""],
                            5.0, PPPLogLevelDebug, @"video",
                            @"本地服务客户端提前断开 %@", hostPath);
            PPMTrace("abort %s", hostPath.UTF8String ?: "?");
            return NO;
        }

        if (!ok) {
            NSString *reason = upstream.error
                ? [NSString stringWithFormat:@"%@ (code=%ld)",
                   upstream.error.localizedDescription ?: @"请求失败", (long)upstream.error.code]
                : [NSString stringWithFormat:@"HTTP %ld", (long)upstream.status];
            PPPLogRecordVideoRelayFail([NSString stringWithFormat:@"%@ %@", hostPath, reason]);
            PPPLogThrottled([NSString stringWithFormat:@"video-serve-fail-%@", origin.host ?: @""],
                            2.0, PPPLogLevelWarning, @"video",
                            @"本地服务失败 %@ · %@", hostPath, reason);
            PPMTrace("fail %s %s", hostPath.UTF8String ?: "?", reason.UTF8String ?: "?");
            PPMBreakerRecord(NO);
            // If nothing has been written yet we can still send a real error;
            // otherwise the connection is already committed to a status line
            // and closing is the only honest ending.
            if (!upstream.headersSent) {
                PPMSendError(fd, upstream.status >= 400 ? upstream.status : 502, reason);
            }
            return NO;
        }

        PPPLogRecordVideoRelayOK();
        PPMBreakerRecord(YES);
        PPPLogThrottled([NSString stringWithFormat:@"video-serve-ok-%@", origin.host ?: @""],
                        3.0, PPPLogLevelInfo, @"video",
                        @"本地服务 %@ %@ · HTTP %ld · %llu B%@", method, hostPath,
                        (long)upstream.status, upstream.bytesSent,
                        upstream.playlistBody.length
                            ? [NSString stringWithFormat:@" · playlist %lu B",
                               (unsigned long)upstream.playlistBody.length]
                            : @"");
        PPMTrace("done %s %llu", hostPath.UTF8String ?: "?", upstream.bytesSent);
        return NO;
    }
}

static void *PPMClientThread(void *argument) {
    int fd = (int)(intptr_t)argument;
    char *buffer = NULL;
    BOOL admitted = NO;

    // Admission control lives here, not in the accept loop: the listener must
    // stay responsive no matter how many connections the player opens at once.
    // Waiting a bounded moment absorbs a burst; anything beyond that gets a
    // fast 503 that the player retries, instead of an unbounded stall.
    if (g_slots) {
        if (dispatch_semaphore_wait(g_slots,
                dispatch_time(DISPATCH_TIME_NOW,
                              (int64_t)kPPMAdmissionWaitMs * NSEC_PER_MSEC)) != 0) {
            static const char *busy =
                "HTTP/1.1 503 Service Unavailable\r\n"
                "Content-Length: 0\r\n"
                "Retry-After: 1\r\n"
                "Connection: close\r\n\r\n";
            send(fd, busy, strlen(busy), 0);
            shutdown(fd, SHUT_RDWR);
            close(fd);
            PPMTrace("busy");
            return NULL;
        }
        admitted = YES;
    }

    // An ObjC exception escaping a pthread does not unwind: it terminates the
    // process. Everything that touches Foundation on this thread is therefore
    // inside @try; a failure here costs one playback, not the whole app.
    @autoreleasepool {
        @try {
            struct timeval timeout = { kPPMClientSocketTimeoutSec, 0 };
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

            buffer = malloc(kPPMMaxHeader + 1);
            if (buffer) {
                size_t used = 0;
                BOOL complete = NO;
                while (used < kPPMMaxHeader) {
                    ssize_t n = recv(fd, buffer + used, kPPMMaxHeader - used, 0);
                    if (n <= 0) break;
                    used += (size_t)n;
                    buffer[used] = '\0';
                    if (strstr(buffer, "\r\n\r\n")) { complete = YES; break; }
                }
                if (complete) {
                    @autoreleasepool {
                        NSString *head = [[NSString alloc] initWithBytes:buffer length:used
                                                                encoding:NSUTF8StringEncoding];
                        if (!head) head = [[NSString alloc] initWithBytes:buffer length:used
                                                                 encoding:NSISOLatin1StringEncoding];
                        NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
                        if (lines.count) {
                            NSString *requestLine = lines.firstObject;
                            NSMutableDictionary<NSString *, NSString *> *headers =
                                [NSMutableDictionary dictionaryWithCapacity:8];
                            for (NSUInteger i = 1; i < lines.count; i++) {
                                NSString *line = lines[i];
                                if (!line.length) break;
                                NSRange colon = [line rangeOfString:@":"];
                                if (colon.location == NSNotFound) continue;
                                NSString *name = [[line substringToIndex:colon.location] lowercaseString];
                                NSString *value = [[line substringFromIndex:colon.location + 1]
                                    stringByTrimmingCharactersInSet:
                                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                if (name.length) headers[name] = value ?: @"";
                            }
                            PPMServeOne(fd, requestLine, headers);
                        }
                    }
                }
            }
        } @catch (NSException *exception) {
            PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务连接异常: %@", exception);
            PPMTrace("exception %s", exception.reason.UTF8String ?: "?");
        }

        if (buffer) free(buffer);
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }

    // Release the admission slot only after the socket is gone, so the cap
    // really bounds live threads rather than just open requests.
    if (admitted && g_slots) dispatch_semaphore_signal(g_slots);
    return NULL;
}

static void *PPMAcceptLoop(void *argument) {
    (void)argument;
    @autoreleasepool {
        for (;;) {
            int fd = accept(g_listenFD, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                usleep(50 * 1000);
                continue;
            }
            // The listener must never block. The previous revision waited on
            // the slot semaphore here, so once the cap was hit no new
            // connection was accepted at all: the kernel backlog filled, the
            // player's requests hung, and the app was killed by the watchdog
            // while it waited. A finite admission wait inside the worker keeps
            // the listener free and turns overload into a fast 503.
            pthread_t thread;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setstacksize(&attr, 256 * 1024);   // threads do no deep recursion
            int created = pthread_create(&thread, &attr, PPMClientThread, (void *)(intptr_t)fd);
            pthread_attr_destroy(&attr);
            if (created == 0) {
                pthread_detach(thread);
            } else {
                close(fd);
            }
        }
    }
    return NULL;
}

#pragma mark - Public API

BOOL PPPMediaServerEnsureStarted(void) {
    pthread_mutex_lock(&g_lock);
    if (g_listenFD >= 0) {
        pthread_mutex_unlock(&g_lock);
        return YES;
    }
    if (!g_slots) g_slots = dispatch_semaphore_create(kPPMMaxClients);
    PPMTraceInit();

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        pthread_mutex_unlock(&g_lock);
        PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务创建 socket 失败 errno=%d", errno);
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_len = (uint8_t)sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;                       // kernel picks a free port

    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0 ||
        listen(fd, 128) < 0) {
        int saved = errno;
        close(fd);
        pthread_mutex_unlock(&g_lock);
        PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务 bind/listen 失败 errno=%d", saved);
        return NO;
    }

    socklen_t length = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &length) < 0) {
        close(fd);
        pthread_mutex_unlock(&g_lock);
        PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务 getsockname 失败 errno=%d", errno);
        return NO;
    }

    g_listenFD = fd;
    g_port = ntohs(address.sin_port);

    pthread_t thread;
    if (pthread_create(&thread, NULL, PPMAcceptLoop, NULL) != 0) {
        close(fd);
        g_listenFD = -1;
        g_port = 0;
        pthread_mutex_unlock(&g_lock);
        PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务线程创建失败");
        return NO;
    }
    pthread_detach(thread);
    pthread_mutex_unlock(&g_lock);

    PPMTrace("listen %u", (unsigned)g_port);
    PPPLogRecordVideoRelayAttach(YES);
    PPPLogWrite(PPPLogLevelInfo, @"video",
                @"本地媒体服务已启动 127.0.0.1:%u（流式转发，字节经带代理的 NSURLSession）",
                (unsigned)g_port);
    return YES;
}

uint16_t PPPMediaServerPort(void) {
    return g_port;
}

NSString *PPPMediaServerDescription(void) {
    if (g_listenFD < 0 || g_port == 0) return @"未启动";
    return [NSString stringWithFormat:@"127.0.0.1:%u", (unsigned)g_port];
}

NSURL *PPPMediaServerWrapURL(NSURL *origin) {
    if (!origin) return nil;
    NSString *scheme = origin.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    NSString *absolute = origin.absoluteString;
    if (!absolute.length) return nil;
    if (!PPMBreakerAllows()) return nil;        // let the video go direct for now
    if (!PPPMediaServerEnsureStarted()) return nil;

    NSString *token = PPMBase64URLEncode(absolute);
    if (!token.length) return nil;
    NSString *text = [NSString stringWithFormat:@"http://127.0.0.1:%u/v/%@",
                      (unsigned)g_port, token];
    return [NSURL URLWithString:text];
}

BOOL PPPMediaServerIsLocalURL(NSURL *url) {
    if (!url) return NO;
    if (![url.scheme.lowercaseString isEqualToString:@"http"]) return NO;
    NSString *host = url.host;
    if (![host isEqualToString:@"127.0.0.1"] && ![host isEqualToString:@"localhost"]) return NO;
    return g_port != 0 && url.port.intValue == (int)g_port;
}
