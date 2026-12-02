#import "PPPSocketHook.h"
#import "PPPSettings.h"
#import "PPPLog.h"
#import "fishhook.h"

#include <sys/socket.h>
#include <sys/types.h>
#include <sys/time.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>
#include <string.h>

static int (*ppp_orig_connect)(int, const struct sockaddr *, socklen_t);
static __thread int ppp_bypass = 0;

void PPPSocketHookSetBypass(BOOL bypass) {
    ppp_bypass = bypass ? 1 : 0;
}

#pragma mark - sockaddr helpers

static int ppp_port(const struct sockaddr *addr) {
    if (addr->sa_family == AF_INET) {
        return ntohs(((const struct sockaddr_in *)addr)->sin_port);
    }
    if (addr->sa_family == AF_INET6) {
        return ntohs(((const struct sockaddr_in6 *)addr)->sin6_port);
    }
    return 0;
}

static BOOL ppp_is_loopback(const struct sockaddr *addr) {
    if (addr->sa_family == AF_INET) {
        uint32_t a = ntohl(((const struct sockaddr_in *)addr)->sin_addr.s_addr);
        return (a & 0xFF000000u) == 0x7F000000u || a == 0;
    }
    if (addr->sa_family == AF_INET6) {
        return IN6_IS_ADDR_LOOPBACK(&((const struct sockaddr_in6 *)addr)->sin6_addr);
    }
    return NO;
}

static BOOL ppp_sockaddr_equal(const struct sockaddr *a, const struct sockaddr *b) {
    if (!a || !b || a->sa_family != b->sa_family) return NO;
    if (a->sa_family == AF_INET) {
        const struct sockaddr_in *x = (const struct sockaddr_in *)a;
        const struct sockaddr_in *y = (const struct sockaddr_in *)b;
        return x->sin_addr.s_addr == y->sin_addr.s_addr && x->sin_port == y->sin_port;
    }
    if (a->sa_family == AF_INET6) {
        const struct sockaddr_in6 *x = (const struct sockaddr_in6 *)a;
        const struct sockaddr_in6 *y = (const struct sockaddr_in6 *)b;
        return memcmp(&x->sin6_addr, &y->sin6_addr, 16) == 0 && x->sin6_port == y->sin6_port;
    }
    return NO;
}

#pragma mark - Reliable I/O over a blocking socket

static int ppp_send_all(int fd, const void *buffer, size_t length) {
    const uint8_t *p = (const uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) return -1;
        p += n;
        left -= (size_t)n;
    }
    return 0;
}

static int ppp_recv_all(int fd, void *buffer, size_t length) {
    uint8_t *p = (uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = recv(fd, p, left, 0);
        if (n <= 0) return -1;
        p += n;
        left -= (size_t)n;
    }
    return 0;
}

#pragma mark - SOCKS5 handshake (RFC 1928)

static int ppp_socks5_handshake(int fd, const struct sockaddr *dst,
                                socklen_t dstlen, PPPProxyProfile *profile) {
    uint8_t reply[2] = {0};
    const BOOL useAuth = profile.username.length > 0;

    if (useAuth) {
        uint8_t greeting[4] = {0x05, 0x02, 0x00, 0x02}; // no-auth + user/pass
        if (ppp_send_all(fd, greeting, sizeof(greeting)) != 0) return -1;
        if (ppp_recv_all(fd, reply, 2) != 0 || reply[0] != 0x05) return -1;

        if (reply[1] == 0x02) {
            const char *user = profile.username.UTF8String;
            const char *pass = profile.password.UTF8String ?: "";
            size_t ulen = strlen(user), plen = strlen(pass);
            if (ulen > 255 || plen > 255) return -1;
            uint8_t auth[515];
            size_t n = 0;
            auth[n++] = 0x01;
            auth[n++] = (uint8_t)ulen;
            memcpy(auth + n, user, ulen); n += ulen;
            auth[n++] = (uint8_t)plen;
            memcpy(auth + n, pass, plen); n += plen;
            if (ppp_send_all(fd, auth, n) != 0) return -1;
            uint8_t authReply[2] = {0};
            if (ppp_recv_all(fd, authReply, 2) != 0 || authReply[1] != 0x00) return -1;
        } else if (reply[1] != 0x00) {
            return -1;
        }
    } else {
        uint8_t greeting[3] = {0x05, 0x01, 0x00};
        if (ppp_send_all(fd, greeting, sizeof(greeting)) != 0) return -1;
        if (ppp_recv_all(fd, reply, 2) != 0 || reply[0] != 0x05 || reply[1] != 0x00) return -1;
    }

    // CONNECT request. We only have a resolved sockaddr (DNS already happened
    // locally), so we send ATYP=IPv4 / IPv6 rather than a hostname.
    uint8_t request[22] = {0};
    size_t n = 0;
    request[n++] = 0x05;
    request[n++] = 0x01;
    request[n++] = 0x00;
    if (dst->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)dst;
        request[n++] = 0x01;
        memcpy(request + n, &in->sin_addr.s_addr, 4); n += 4;
        memcpy(request + n, &in->sin_port, 2);       n += 2;
    } else {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)dst;
        request[n++] = 0x04;
        memcpy(request + n, &in6->sin6_addr, 16); n += 16;
        memcpy(request + n, &in6->sin6_port, 2); n += 2;
    }
    if (ppp_send_all(fd, request, n) != 0) return -1;

    uint8_t head[4] = {0};
    if (ppp_recv_all(fd, head, 4) != 0 || head[0] != 0x05 || head[1] != 0x00) return -1;

    size_t remaining = 2; // BND.PORT
    if (head[3] == 0x01) remaining += 4;
    else if (head[3] == 0x04) remaining += 16;
    else if (head[3] == 0x03) {
        uint8_t length = 0;
        if (ppp_recv_all(fd, &length, 1) != 0) return -1;
        remaining += length;
    } else {
        return -1;
    }
    uint8_t *tail = (uint8_t *)malloc(remaining);
    if (!tail) return -1;
    int rc = ppp_recv_all(fd, tail, remaining);
    free(tail);
    (void)dstlen;
    return rc;
}

#pragma mark - HTTP CONNECT handshake

static int ppp_http_connect_handshake(int fd, const struct sockaddr *dst,
                                      socklen_t dstlen, PPPProxyProfile *profile) {
    char ip[INET6_ADDRSTRLEN] = {0};
    int port = 0;
    if (dst->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)dst;
        inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip));
        port = ntohs(in->sin_port);
    } else {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)dst;
        inet_ntop(AF_INET6, &in6->sin6_addr, ip, sizeof(ip));
        port = ntohs(in6->sin6_port);
    }

    NSMutableString *request = [NSMutableString stringWithFormat:
        @"CONNECT %s:%d HTTP/1.1\r\nHost: %s:%d\r\nProxy-Connection: Keep-Alive\r\n",
        ip, port, ip, port];
    if (profile.username.length) {
        NSString *credentials = [NSString stringWithFormat:@"%@:%@",
                                 profile.username, profile.password ?: @""];
        NSData *data = [credentials dataUsingEncoding:NSUTF8StringEncoding];
        [request appendFormat:@"Proxy-Authorization: Basic %@\r\n",
         [data base64EncodedStringWithOptions:0]];
    }
    [request appendString:@"\r\n"];

    const char *raw = [request UTF8String];
    if (ppp_send_all(fd, raw, strlen(raw)) != 0) return -1;

    // Read byte-by-byte: the proxy may start forwarding the TLS payload
    // immediately after the blank line, and we must not consume it.
    char response[2048] = {0};
    size_t total = 0;
    while (total + 1 < sizeof(response)) {
        ssize_t n = recv(fd, response + total, 1, 0);
        if (n <= 0) return -1;
        total += (size_t)n;
        response[total] = '\0';
        if (total >= 4 && strstr(response, "\r\n\r\n")) break;
    }
    (void)dstlen;
    return (strstr(response, " 200 ") || strstr(response, " 200\r")) ? 0 : -1;
}

#pragma mark - connect() replacement

static int ppp_connect(int fd, const struct sockaddr *addr, socklen_t length) {
    if (!ppp_orig_connect) { errno = EIO; return -1; }

    PPPSettings *settings = [PPPSettings shared];
    if (ppp_bypass || !settings.enabled || !settings.socketHookEnabled || !addr) {
        return ppp_orig_connect(fd, addr, length);
    }

    int socketType = 0;
    socklen_t typeLength = sizeof(socketType);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socketType, &typeLength) != 0) {
        return ppp_orig_connect(fd, addr, length);
    }
    int destinationPort = ppp_port(addr);

    // QUIC is UDP/443. An HTTP or SOCKS TCP proxy cannot carry it, so refuse
    // the association and let Cronet fall back to TCP/TLS where we can see it.
    if (socketType == SOCK_DGRAM) {
        if (settings.blockQUIC && destinationPort == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return ppp_orig_connect(fd, addr, length);
    }

    if (socketType != SOCK_STREAM ||
        (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) ||
        ppp_is_loopback(addr)) {
        return ppp_orig_connect(fd, addr, length);
    }

    PPPProxyProfile *profile = settings.activeProfile;
    if (![profile isValid]) return ppp_orig_connect(fd, addr, length);

    NSString *host = [profile.host stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *portString = [NSString stringWithFormat:@"%ld", (long)profile.port];

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *proxyAddress = NULL;
    if (getaddrinfo(host.UTF8String, portString.UTF8String, &hints, &proxyAddress) != 0 ||
        !proxyAddress) {
        return ppp_orig_connect(fd, addr, length);
    }

    // Never tunnel a connection that already targets the proxy itself.
    if (ppp_sockaddr_equal(addr, proxyAddress->ai_addr)) {
        freeaddrinfo(proxyAddress);
        return ppp_orig_connect(fd, addr, length);
    }

    int originalFlags = fcntl(fd, F_GETFL, 0);
    BOOL wasNonBlocking = (originalFlags >= 0) && (originalFlags & O_NONBLOCK);
    if (wasNonBlocking) fcntl(fd, F_SETFL, originalFlags & ~O_NONBLOCK);

    struct timeval oldReceive = {5, 0}, oldSend = {5, 0};
    socklen_t timeoutLength = sizeof(struct timeval);
    getsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &oldReceive, &timeoutLength);
    timeoutLength = sizeof(struct timeval);
    getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &oldSend, &timeoutLength);
    struct timeval timeout = {5, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

    int handshakeResult = -1;
    if (ppp_orig_connect(fd, proxyAddress->ai_addr, proxyAddress->ai_addrlen) == 0) {
        if (profile.type == PPPProxyTypeSOCKS5) {
            handshakeResult = ppp_socks5_handshake(fd, addr, length, profile);
        } else {
            handshakeResult = ppp_http_connect_handshake(fd, addr, length, profile);
        }
    }
    freeaddrinfo(proxyAddress);

    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &oldReceive, sizeof(oldReceive));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &oldSend, sizeof(oldSend));
    if (wasNonBlocking) fcntl(fd, F_SETFL, originalFlags);

    if (handshakeResult != 0) {
        errno = ECONNREFUSED;
        return -1;
    }
    return 0; // caller believes it is connected to the original destination
}

#pragma mark - Latency probe

void PPPMeasureProxyLatency(PPPProxyProfile *profile,
                            void (^completion)(NSInteger, BOOL)) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *host = [profile.host stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *portString = [NSString stringWithFormat:@"%ld", (long)profile.port];
        struct addrinfo hints;
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        struct addrinfo *result = NULL;
        if (![profile isValid] ||
            getaddrinfo(host.UTF8String, portString.UTF8String, &hints, &result) != 0 ||
            !result) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(-1, NO); });
            return;
        }

        int fd = socket(result->ai_family, SOCK_STREAM, 0);
        struct timeval timeout = {2, 0};
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

        struct timeval begin, end;
        gettimeofday(&begin, NULL);
        ppp_bypass = 1;
        int rc = connect(fd, result->ai_addr, result->ai_addrlen);
        ppp_bypass = 0;
        gettimeofday(&end, NULL);

        close(fd);
        freeaddrinfo(result);

        NSInteger milliseconds = (NSInteger)((end.tv_sec - begin.tv_sec) * 1000 +
                                             (end.tv_usec - begin.tv_usec) / 1000);
        BOOL reachable = (rc == 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(reachable ? milliseconds : -1, reachable);
        });
    });
}

#pragma mark - PPPSocketHook

@implementation PPPSocketHook

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct rebinding rebindings[] = {
            { "connect", (void *)ppp_connect, (void **)&ppp_orig_connect },
        };
        ppp_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));
        PPPLog(@"socket hook installed (inactive until enabled in the panel)");
    });
}

@end
