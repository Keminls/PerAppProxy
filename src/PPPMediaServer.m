#import "PPPMediaServer.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"

#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <errno.h>
#import <string.h>

#pragma mark - Tunables

/** Simultaneous client sockets actually being served.
 *
 *  This used to be 24, one detached pthread each, every one of them blocking
 *  on an upstream fetch while holding a whole response body in memory. Peak
 *  memory therefore scaled with the cap, which is how a long video session
 *  ended in a jetsam kill (indistinguishable from a crash for the user).
 *
 *  8 matches the per-host connection limit of the upstream session, so extra
 *  connections only queue inside NSURLSession anyway. Connections beyond the
 *  cap now WAIT on a semaphore instead of getting a 503: the loopback backlog
 *  holds them, so the player sees a slow start rather than a failed segment. */
static const int kPPMMaxClients = 8;

/** Header block limit. AVFoundation sends tiny headers. */
static const size_t kPPMMaxHeader = 16 * 1024;

/** Requests we will serve on one keep-alive connection before closing. */
static const int kPPMMaxRequestsPerConn = 200;

/** Upstream budget for one segment / playlist. */
static const int64_t kPPMSemaphoreTimeout = 45LL * NSEC_PER_SEC;

/** Refuse to buffer more than this for a single response. A HLS segment is a
 *  few hundred KB; anything approaching this ceiling is an origin that ignored
 *  Range and started streaming a whole file into our heap. */
static const NSUInteger kPPMMaxBodyBytes = 32 * 1024 * 1024;

#pragma mark - State

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_listenFD = -1;
static uint16_t g_port = 0;
/** Admission control: at most kPPMMaxClients threads inside PPMClientThread. */
static dispatch_semaphore_t g_slots = NULL;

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

/** declaredLength < 0 means "use body.length". A HEAD answer needs the real
 *  length even though there is no body to send. */
static BOOL PPMSendResponse(int fd, NSInteger status, NSString *contentType,
                            NSString *contentRange, NSData *body,
                            long long declaredLength,
                            BOOL keepAlive, BOOL headOnly) {
    long long length = declaredLength >= 0 ? declaredLength : (long long)body.length;
    NSMutableString *head = [NSMutableString stringWithCapacity:256];
    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status, PPMReasonForStatus(status)];
    [head appendFormat:@"Content-Type: %@\r\n",
        contentType.length ? contentType : @"application/octet-stream"];
    [head appendFormat:@"Content-Length: %lld\r\n", length];
    [head appendString:@"Accept-Ranges: bytes\r\n"];
    if (contentRange.length) [head appendFormat:@"Content-Range: %@\r\n", contentRange];
    // Never let AVFoundation serve media out of a cache we do not control.
    [head appendString:@"Cache-Control: no-store\r\n"];
    [head appendFormat:@"Connection: %@\r\n\r\n", keepAlive ? @"keep-alive" : @"close"];

    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    if (!PPMSendAll(fd, headData.bytes, headData.length)) return NO;
    if (headOnly || body.length == 0) return YES;
    return PPMSendAll(fd, body.bytes, body.length);
}

#pragma mark - Upstream fetch

@interface PPMFetchResult : NSObject
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, copy)   NSString *contentType;
@property (nonatomic, copy)   NSString *contentRange;
@property (nonatomic, strong) NSData   *body;
@property (nonatomic, copy)   NSString *error;
/** Upstream Content-Length, -1 when absent. Needed to answer HEAD honestly. */
@property (nonatomic, assign) long long expectedLength;
@end

@implementation PPMFetchResult
@end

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
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

static PPMFetchResult *PPMFetch(NSURL *url, NSString *range, BOOL headOnly) {
    PPMFetchResult *result = [[PPMFetchResult alloc] init];
    result.expectedLength = -1;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:30.0];
    request.HTTPMethod = headOnly ? @"HEAD" : @"GET";
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    if (range.length) [request setValue:range forHTTPHeaderField:@"Range"];

    NSURLSessionDataTask *task = [PPMSession() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            body = data;
            response = resp;
            error = err;
            dispatch_semaphore_signal(semaphore);
        }];
    [task resume];

    if (dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, kPPMSemaphoreTimeout)) != 0) {
        [task cancel];
        result.status = 504;
        result.error = @"上游请求超时";
        return result;
    }
    if (error) {
        result.status = 502;
        result.error = [NSString stringWithFormat:@"%@ (code=%ld)",
                        error.localizedDescription ?: @"请求失败", (long)error.code];
        return result;
    }

    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)response : nil;
    result.status        = http ? http.statusCode : 200;
    result.contentType   = PPMHeaderValue(http, @"Content-Type");
    result.contentRange  = PPMHeaderValue(http, @"Content-Range");
    result.body          = body ?: [NSData data];

    long long declared = [PPMHeaderValue(http, @"Content-Length") longLongValue];
    if (declared > 0) result.expectedLength = declared;

    // An origin that ignores Range answers 200 and starts streaming the whole
    // file. Buffering that into one NSData is what turned a long video session
    // into a memory kill, so refuse instead of holding it.
    if (result.body.length > kPPMMaxBodyBytes) {
        NSUInteger oversize = result.body.length;
        result.status = 502;
        result.body = [NSData data];
        result.error = [NSString stringWithFormat:@"响应体 %lu B 超过上限 %lu B（上游忽略了 Range）",
                        (unsigned long)oversize, (unsigned long)kPPMMaxBodyBytes];
    }
    return result;
}

#pragma mark - Range handling

/** "bytes=100-199" -> start/end. Returns NO when unparseable. */
static BOOL PPMParseRange(NSString *header, long long *start, long long *end) {
    if (!header.length) return NO;
    NSRange eq = [header rangeOfString:@"="];
    if (eq.location == NSNotFound) return NO;
    NSString *spec = [[header substringFromIndex:eq.location + 1]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSArray *parts = [spec componentsSeparatedByString:@"-"];
    if (parts.count != 2) return NO;
    NSString *a = [parts[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *b = [parts[1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!a.length) {
        if (!b.length) return NO;
        *start = -[b longLongValue];
        *end = -1;
        return YES;
    }
    *start = [a longLongValue];
    *end = b.length ? [b longLongValue] : -1;
    return YES;
}

/** Server ignored Range and sent the whole body: cut out the requested slice
 *  so both memory use and HTTP semantics stay sane. */
static NSData *PPMApplyRequestedRange(NSData *body, NSString *rangeHeader,
                                      long long total, NSInteger *statusIO,
                                      NSString **contentRangeOut) {
    long long start = 0, end = -1;
    if (!PPMParseRange(rangeHeader, &start, &end)) return body;
    long long length = (long long)body.length;
    if (start < 0) {                       // suffix range: last N bytes
        long long want = -start;
        if (want <= 0 || want > length) want = length;
        start = length - want;
        end = length - 1;
    }
    if (end < 0 || end >= length) end = length - 1;
    if (start >= length || start < 0) {
        *statusIO = 416;
        return [NSData data];
    }
    NSRange slice = NSMakeRange((NSUInteger)start, (NSUInteger)(end - start + 1));
    *statusIO = 206;
    if (contentRangeOut) {
        *contentRangeOut = [NSString stringWithFormat:@"bytes %lld-%lld/%lld",
                            start, end, total > 0 ? total : length];
    }
    return [body subdataWithRange:slice];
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

/** Serves one parsed request. Returns YES to keep the connection alive. */
static BOOL PPMServeOne(int fd, NSString *requestLine, NSDictionary<NSString *, NSString *> *headers) {
    NSArray<NSString *> *parts = [requestLine componentsSeparatedByString:@" "];
    if (parts.count < 2) {
        PPMSendResponse(fd, 400, @"text/plain", nil, nil, 0, NO, NO);
        return NO;
    }
    NSString *method = parts[0].uppercaseString;
    NSString *target = parts[1];
    BOOL headOnly = [method isEqualToString:@"HEAD"];
    if (!headOnly && ![method isEqualToString:@"GET"]) {
        PPMSendResponse(fd, 405, @"text/plain", nil, nil, 0, NO, NO);
        return NO;
    }

    // One request per connection, then close.
    //
    // Keep-alive would leave a client thread parked in recv() until its idle
    // timeout, and AVFoundation opens several connections per segment; a
    // handful of plays would then exhaust the client cap. On loopback a fresh
    // TCP connection costs microseconds, so closing is both cheaper and immune
    // to that failure mode.
    BOOL keepAlive = NO;

    NSURL *origin = PPMOriginURLFromTarget(target);
    if (!origin) {
        PPMSendResponse(fd, 400, @"text/plain", nil, nil, 0, NO, NO);
        return NO;
    }

    PPPLogRecordVideoRelayServe();

    NSString *range = headers[@"range"];

    // Recorded for the crash report: if the app dies while we are serving a
    // segment, the next launch names the exact URL instead of "video crashed".
    NSString *activity = [NSString stringWithFormat:@"%@ %@%@%@",
                          method, origin.host ?: @"?", origin.path ?: @"",
                          range.length ? [@" " stringByAppendingString:range] : @""];
    PPMSetActivity(activity.UTF8String);

    @autoreleasepool {
        // HEAD is answered by a real HEAD upstream. It used to be turned into a
        // full GET "to report an honest Content-Length", which meant every probe
        // pulled an entire file into memory.
        PPMFetchResult *result = PPMFetch(origin, range, headOnly);
        NSString *hostPath = [NSString stringWithFormat:@"%@%@",
                              origin.host ?: @"?", origin.path ?: @""];

        if (result.error) {
            PPPLogRecordVideoRelayFail([NSString stringWithFormat:@"%@ %@", hostPath, result.error]);
            PPPLogThrottled([NSString stringWithFormat:@"video-serve-fail-%@", origin.host ?: @""],
                            2.0, PPPLogLevelWarning, @"video",
                            @"本地服务取流失败 %@ · %@", hostPath, result.error);
            NSString *text = [result.error dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
            return PPMSendResponse(fd, result.status ?: 502, @"text/plain", nil, text,
                                   (long long)text.length, keepAlive, headOnly) && keepAlive;
        }

        NSInteger status = result.status;
        NSString *contentType = result.contentType;
        NSString *contentRange = result.contentRange;
        NSData *body = result.body;

        if (status >= 400) {
            PPPLogRecordVideoRelayFail([NSString stringWithFormat:@"%@ HTTP %ld",
                                        hostPath, (long)status]);
            PPPLogThrottled([NSString stringWithFormat:@"video-serve-http-%@", origin.host ?: @""],
                            2.0, PPPLogLevelWarning, @"video",
                            @"本地服务上游返回 %@ · HTTP %ld", hostPath, (long)status);
            BOOL alive = PPMSendResponse(fd, status, contentType, nil, body, -1,
                                         keepAlive, headOnly);
            return alive && keepAlive;
        }

        NSString *path = origin.path.lowercaseString;
        BOOL playlist = (contentType &&
            [contentType rangeOfString:@"mpegurl" options:NSCaseInsensitiveSearch].location != NSNotFound)
            || [path hasSuffix:@".m3u8"];

        if (playlist && status == 200 && !headOnly) {
            NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
            if (text.length) {
                NSString *rewritten = PPMRewritePlaylist(text, origin);
                NSData *data = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
                if (data.length) body = data;
                contentType = @"application/vnd.apple.mpegurl";
                PPPLogThrottled([NSString stringWithFormat:@"video-playlist-%@", hostPath],
                                2.0, PPPLogLevelInfo, @"video",
                                @"本地服务转发 playlist %@ · %lu B", hostPath,
                                (unsigned long)body.length);
            }
        } else if (range.length && status == 200) {
            // The origin ignored Range; cut the slice out ourselves.
            long long total = (long long)body.length;
            body = PPMApplyRequestedRange(body, range, total, &status, &contentRange);
        }

        if (contentRange.length && status != 206) contentRange = nil;

        PPPLogRecordVideoRelayOK();
        PPPLogThrottled([NSString stringWithFormat:@"video-serve-ok-%@", origin.host ?: @""],
                        3.0, PPPLogLevelInfo, @"video",
                        @"本地服务 %@ %@ · HTTP %ld · %lu B", method, hostPath,
                        (long)status, (unsigned long)body.length);

        BOOL alive = PPMSendResponse(fd, status, contentType, contentRange, body,
                                     headOnly ? result.expectedLength : -1,
                                     keepAlive, headOnly);
        return alive && keepAlive;
    }
}

static void *PPMClientThread(void *argument) {
    int fd = (int)(intptr_t)argument;
    char *buffer = NULL;

    // An ObjC exception escaping a pthread does not unwind: it terminates the
    // process. Everything that touches Foundation on this thread is therefore
    // inside @try; a failure here costs one playback, not the whole app.
    @autoreleasepool {
        @try {
            struct timeval timeout = { 30, 0 };
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

            buffer = malloc(kPPMMaxHeader + 1);
            if (buffer) {
                for (int served = 0; served < kPPMMaxRequestsPerConn; served++) {
                    size_t used = 0;
                    BOOL complete = NO;
                    while (used < kPPMMaxHeader) {
                        ssize_t n = recv(fd, buffer + used, kPPMMaxHeader - used, 0);
                        if (n <= 0) break;
                        used += (size_t)n;
                        buffer[used] = '\0';
                        if (strstr(buffer, "\r\n\r\n")) { complete = YES; break; }
                    }
                    if (!complete) break;

                    @autoreleasepool {
                        NSString *head = [[NSString alloc] initWithBytes:buffer length:used
                                                                encoding:NSUTF8StringEncoding];
                        if (!head) head = [[NSString alloc] initWithBytes:buffer length:used
                                                                 encoding:NSISOLatin1StringEncoding];
                        NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
                        if (lines.count == 0) break;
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

                        NSArray<NSString *> *requestParts = [requestLine componentsSeparatedByString:@" "];
                        if (requestParts.count >= 3 &&
                            [requestParts[2] hasPrefix:@"HTTP/1.0"] &&
                            !headers[@"connection"]) {
                            headers[@"connection"] = @"close";
                        }

                        BOOL keepAlive = PPMServeOne(fd, requestLine, headers);
                        if (!keepAlive) break;
                    }
                }
            }
        } @catch (NSException *exception) {
            PPPLogWrite(PPPLogLevelWarning, @"video", @"本地服务连接异常: %@", exception);
        }

        if (buffer) free(buffer);
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }

    // Release the admission slot only after the socket is gone, so the cap
    // really bounds live threads rather than just open requests.
    if (g_slots) dispatch_semaphore_signal(g_slots);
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
            // Admission control. Rejecting with 503 (the old behaviour) makes
            // the player treat a segment as failed; queueing only delays the
            // read. While we block here the kernel backlog holds the pending
            // connections.
            if (g_slots) dispatch_semaphore_wait(g_slots, DISPATCH_TIME_FOREVER);

            pthread_t thread;
            if (pthread_create(&thread, NULL, PPMClientThread, (void *)(intptr_t)fd) == 0) {
                pthread_detach(thread);
            } else {
                if (g_slots) dispatch_semaphore_signal(g_slots);
                close(fd);
            }
        }
    }
    return NULL;
}

/*
 * No ATS self-test here on purpose.
 *
 * A loopback probe would have to go through NSURLSession, and the proxy engine
 * injects connectionProxyDictionary into *every* configuration in this process
 * — including the one used for the probe. The request would therefore be sent
 * to the proxy ("connect to 127.0.0.1:<port> on the proxy host"), fail for a
 * reason that has nothing to do with ATS, and produce a false verdict. A raw
 * BSD socket probe would bypass the URL loading system altogether and thus
 * cannot observe ATS either.
 *
 * If the host app forbids cleartext loopback, the report shows
 * "改写 >0 · 取数 0" and names -1022 as the thing to look for.
 */

#pragma mark - Public API

BOOL PPPMediaServerEnsureStarted(void) {
    pthread_mutex_lock(&g_lock);
    if (g_listenFD >= 0) {
        pthread_mutex_unlock(&g_lock);
        return YES;
    }
    if (!g_slots) g_slots = dispatch_semaphore_create(kPPMMaxClients);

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
        listen(fd, 64) < 0) {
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

    PPPLogRecordVideoRelayAttach(YES);
    PPPLogWrite(PPPLogLevelInfo, @"video",
                @"本地媒体服务已启动 127.0.0.1:%u（视频字节经带代理的 NSURLSession 转发）",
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
