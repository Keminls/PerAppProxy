#import "PPPSocketHook.h"
#import "PPPSettings.h"
#import "PPPRuntimeConfig.h"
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
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <dlfcn.h>

static int (*ppp_orig_connect)(int, const struct sockaddr *, socklen_t);
static int (*ppp_orig_getaddrinfo)(const char *, const char *,
                                   const struct addrinfo *, struct addrinfo **);
static __thread int ppp_bypass = 0;

static const double kHandshakeTimeout = 4.0;
static const double kProbeTimeout    = 6.0;
static NSString * const kProbeHostname = @"www.google.com";

void PPPSocketHookSetBypass(BOOL bypass) {
    ppp_bypass = bypass ? 1 : 0;
}

#pragma mark - sockaddr helpers

static int ppp_port(const struct sockaddr *addr) {
    if (!addr) return 0;
    if (addr->sa_family == AF_INET)  return ntohs(((const struct sockaddr_in *)addr)->sin_port);
    if (addr->sa_family == AF_INET6) return ntohs(((const struct sockaddr_in6 *)addr)->sin6_port);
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

static NSString *ppp_ip_string(const struct sockaddr *addr) {
    if (!addr) return nil;
    char ip[INET6_ADDRSTRLEN] = {0};
    const void *src = NULL;
    if (addr->sa_family == AF_INET)       src = &((const struct sockaddr_in *)addr)->sin_addr;
    else if (addr->sa_family == AF_INET6) src = &((const struct sockaddr_in6 *)addr)->sin6_addr;
    else return nil;
    if (!inet_ntop(addr->sa_family, src, ip, sizeof(ip))) return nil;
    return [NSString stringWithUTF8String:ip];
}

static BOOL ppp_is_numeric_host(const char *host) {
    if (!host || !*host) return YES;
    struct in_addr a4;
    struct in6_addr a6;
    return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}

#pragma mark - Proxy address cache + IP -> hostname map

static pthread_mutex_t g_proxyLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *g_proxyCacheKey = nil;
static struct sockaddr_storage g_proxyCacheAddr;
static socklen_t g_proxyCacheLen = 0;
static BOOL g_proxyCacheValid = NO;

static pthread_mutex_t g_dnsLock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, NSString *> *g_dnsMap = nil;

void PPPSocketHookInvalidateCache(void) {
    pthread_mutex_lock(&g_proxyLock);
    g_proxyCacheValid = NO;
    g_proxyCacheKey = nil;
    pthread_mutex_unlock(&g_proxyLock);
    PPPLogDebug(@"proxy address cache invalidated");
}

/** Observe DNS results (never alter them) so connect() can recover the
 *  original hostname and let the proxy resolve it remotely. */
static int ppp_getaddrinfo(const char *hostname, const char *service,
                           const struct addrinfo *hints, struct addrinfo **res) {
    if (!ppp_orig_getaddrinfo) return EAI_FAIL;

    double start = PPPMonotonicSeconds();
    int rc = ppp_orig_getaddrinfo(hostname, service, hints, res);
    double ms = (PPPMonotonicSeconds() - start) * 1000.0;

    // Our own resolver calls are marked with ppp_bypass, and numeric literals
    // are not DNS lookups at all (they return immediately from inet_pton).
    if (ppp_bypass || !hostname || ppp_is_numeric_host(hostname)) return rc;

    NSString *name = [NSString stringWithUTF8String:hostname];
    if (!name.length || name.length > 253) return rc;

    NSMutableArray<NSArray<NSString *> *> *pairs = [NSMutableArray arrayWithCapacity:4];
    NSMutableArray<NSString *> *ips = [NSMutableArray arrayWithCapacity:4];
    NSUInteger ipv6Count = 0;
    char ip[INET6_ADDRSTRLEN];
    int count = 0;
    if (rc == 0 && res && *res) {
        for (struct addrinfo *ai = *res; ai && count < 8; ai = ai->ai_next, count++) {
            const void *src = NULL;
            if (ai->ai_family == AF_INET && ai->ai_addr) {
                src = &((struct sockaddr_in *)ai->ai_addr)->sin_addr;
            } else if (ai->ai_family == AF_INET6 && ai->ai_addr) {
                src = &((struct sockaddr_in6 *)ai->ai_addr)->sin6_addr;
                ipv6Count++;
            } else {
                continue;
            }
            if (!inet_ntop(ai->ai_family, src, ip, sizeof(ip))) continue;
            NSString *key = [NSString stringWithUTF8String:ip];
            if (key) {
                [pairs addObject:@[key, name]];
                [ips addObject:key];
            }
        }
    }

    if (pairs.count) {
        pthread_mutex_lock(&g_dnsLock);
        if (!g_dnsMap) g_dnsMap = [[NSMutableDictionary alloc] init];
        if (g_dnsMap.count > 512) [g_dnsMap removeAllObjects];
        for (NSArray<NSString *> *pair in pairs) g_dnsMap[pair[0]] = pair[1];
        pthread_mutex_unlock(&g_dnsLock);
    }

    // The IP->hostname map above is functional (SOCKS5 ATYP=DOMAIN) and must
    // always run. Only the diagnostics below follow the observation switch.
    if (![PPPRuntimeConfig current].observationEnabled) return rc;

    // DNS latency is a prime suspect for "an API takes ~20s". Sampling keeps
    // the hot path cheap; failures and slow lookups are escalated to Warning
    // inside PPPLogRecordDNS so they are visible even without verbose logging.
    NSString *sample = nil;
    if (PPPLogShouldSample([NSString stringWithFormat:@"dns-%@", name], 3.0)) {
        if (rc != 0) {
            sample = [NSString stringWithFormat:@"DNS 失败 %@ rc=%d (%.0fms)", name, rc, ms];
        } else {
            sample = [NSString stringWithFormat:@"DNS %@ → %lu 地址 (IPv6 %lu) %.0fms [%@]",
                      name, (unsigned long)ips.count, (unsigned long)ipv6Count, ms,
                      [ips componentsJoinedByString:@", "]];
        }
    }
    PPPLogRecordDNS(rc, ips.count, ms, sample);
    return rc;
}

static NSString *ppp_hostname_for_addr(const struct sockaddr *addr) {
    NSString *ip = ppp_ip_string(addr);
    if (!ip) return nil;
    pthread_mutex_lock(&g_dnsLock);
    NSString *host = g_dnsMap ? g_dnsMap[ip] : nil;
    pthread_mutex_unlock(&g_dnsLock);
    return host;
}

/** Uncached resolver. Used by the latency probe so probing an inactive
 *  profile cannot evict the active profile's cached address. */
static BOOL ppp_resolve_host(NSString *host, NSInteger port,
                             struct sockaddr_storage *out, socklen_t *outLen) {
    if (!host.length || port <= 0 || port > 65535) return NO;
    NSString *portString = [NSString stringWithFormat:@"%ld", (long)port];
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *result = NULL;
    int saved = ppp_bypass;
    ppp_bypass = 1;
    int rc = ppp_orig_getaddrinfo
        ? ppp_orig_getaddrinfo(host.UTF8String, portString.UTF8String, &hints, &result)
        : EAI_FAIL;
    ppp_bypass = saved;

    if (rc != 0 || !result || !result->ai_addr || result->ai_addrlen > sizeof(*out)) {
        if (result) freeaddrinfo(result);
        return NO;
    }
    memset(out, 0, sizeof(*out));
    memcpy(out, result->ai_addr, result->ai_addrlen);
    *outLen = result->ai_addrlen;
    freeaddrinfo(result);
    return YES;
}

static BOOL ppp_resolve_proxy(NSString *host, NSInteger port,
                              struct sockaddr_storage *out, socklen_t *outLen) {
    NSString *key = [NSString stringWithFormat:@"%@:%ld", host, (long)port];
    pthread_mutex_lock(&g_proxyLock);
    if (g_proxyCacheValid && [g_proxyCacheKey isEqualToString:key]) {
        *out = g_proxyCacheAddr;
        *outLen = g_proxyCacheLen;
        pthread_mutex_unlock(&g_proxyLock);
        return YES;
    }
    pthread_mutex_unlock(&g_proxyLock);

    struct sockaddr_storage ss;
    socklen_t len = 0;
    if (!ppp_resolve_host(host, port, &ss, &len)) {
        PPPLogThrottled(@"resolve-fail", 10.0, PPPLogLevelWarning, @"net",
                        @"代理地址解析失败: %@", key);
        return NO;
    }

    pthread_mutex_lock(&g_proxyLock);
    g_proxyCacheKey = key;
    g_proxyCacheAddr = ss;
    g_proxyCacheLen = len;
    g_proxyCacheValid = YES;
    pthread_mutex_unlock(&g_proxyLock);
    PPPLogWrite(PPPLogLevelInfo, @"net", @"代理地址已缓存 %@ → %@",
                key, ppp_ip_string((const struct sockaddr *)&ss) ?: @"?");
    return YES;
}

#pragma mark - Deadline-driven I/O (fd stays non-blocking, no thread stalls)

static int ppp_wait_fd(int fd, short events, double deadline) {
    for (;;) {
        double now = PPPMonotonicSeconds();
        if (now >= deadline) { errno = ETIMEDOUT; return -1; }
        int ms = (int)((deadline - now) * 1000.0);
        if (ms < 1) ms = 1;
        if (ms > 500) ms = 500;
        struct pollfd pfd;
        memset(&pfd, 0, sizeof(pfd));
        pfd.fd = fd;
        pfd.events = events;
        int rc = poll(&pfd, 1, ms);
        if (rc > 0) {
            if (pfd.revents & (POLLERR | POLLNVAL)) { errno = EIO; return -1; }
            if (pfd.revents & (POLLHUP | events)) return 0;
            continue;
        }
        if (rc == 0) continue;
        if (errno == EINTR) continue;
        return -1;
    }
}

static int ppp_send_all(int fd, const void *buffer, size_t length, double deadline) {
    const uint8_t *p = (const uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (ppp_wait_fd(fd, POLLOUT, deadline) != 0) return -1;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

static int ppp_recv_all(int fd, void *buffer, size_t length, double deadline) {
    uint8_t *p = (uint8_t *)buffer;
    size_t left = length;
    while (left > 0) {
        ssize_t n = recv(fd, p, left, 0);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (ppp_wait_fd(fd, POLLIN, deadline) != 0) return -1;
            continue;
        }
        if (n == 0) { errno = ECONNRESET; return -1; }
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
    return 0;
}

#pragma mark - SOCKS5 handshake (RFC 1928)

static NSString *ppp_socks5_error(uint8_t rep) {
    switch (rep) {
        case 0x01: return @"代理一般性失败";
        case 0x02: return @"规则禁止连接";
        case 0x03: return @"网络不可达";
        case 0x04: return @"主机不可达";
        case 0x05: return @"目标拒绝连接";
        case 0x06: return @"TTL 过期";
        case 0x07: return @"不支持的命令";
        case 0x08: return @"不支持的地址类型";
        default:   return [NSString stringWithFormat:@"SOCKS5 错误 0x%02X", rep];
    }
}

static int ppp_socks5_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                                PPPRuntimeConfig *cfg, double deadline,
                                NSString **outError) {
    uint8_t reply[2] = {0};
    const BOOL useAuth = cfg.username.length > 0;

    if (useAuth) {
        uint8_t greeting[4] = {0x05, 0x02, 0x00, 0x02}; // no-auth + user/pass
        if (ppp_send_all(fd, greeting, sizeof(greeting), deadline) != 0) {
            *outError = @"发送 SOCKS5 协商失败"; return -1;
        }
        if (ppp_recv_all(fd, reply, 2, deadline) != 0 || reply[0] != 0x05) {
            *outError = @"SOCKS5 协商响应无效"; return -1;
        }
        if (reply[1] == 0x02) {
            const char *user = cfg.username.UTF8String;
            const char *pass = cfg.password.UTF8String ?: "";
            size_t ulen = strlen(user), plen = strlen(pass);
            if (ulen > 255 || plen > 255) { *outError = @"认证字段过长"; return -1; }
            uint8_t auth[515];
            size_t n = 0;
            auth[n++] = 0x01;
            auth[n++] = (uint8_t)ulen;
            memcpy(auth + n, user, ulen); n += ulen;
            auth[n++] = (uint8_t)plen;
            memcpy(auth + n, pass, plen); n += plen;
            if (ppp_send_all(fd, auth, n, deadline) != 0) {
                *outError = @"发送代理认证失败"; return -1;
            }
            uint8_t authReply[2] = {0};
            if (ppp_recv_all(fd, authReply, 2, deadline) != 0 || authReply[1] != 0x00) {
                *outError = @"代理认证失败（用户名/密码）"; return -1;
            }
        } else if (reply[1] != 0x00) {
            *outError = @"代理不支持可用的认证方式"; return -1;
        }
    } else {
        uint8_t greeting[3] = {0x05, 0x01, 0x00};
        if (ppp_send_all(fd, greeting, sizeof(greeting), deadline) != 0) {
            *outError = @"发送 SOCKS5 协商失败"; return -1;
        }
        if (ppp_recv_all(fd, reply, 2, deadline) != 0 || reply[0] != 0x05 || reply[1] != 0x00) {
            *outError = @"SOCKS5 协商被拒绝"; return -1;
        }
    }

    // Prefer ATYP=DOMAIN so the proxy resolves DNS remotely. connect() only
    // gives us an IP, which is often polluted on restricted networks.
    NSData *hostData = hostname.length ? [hostname dataUsingEncoding:NSUTF8StringEncoding] : nil;
    BOOL useDomain = hostData.length > 0 && hostData.length <= 255 &&
                     !ppp_is_numeric_host(hostname.UTF8String);

    uint8_t request[262] = {0};
    size_t n = 0;
    request[n++] = 0x05;
    request[n++] = 0x01;
    request[n++] = 0x00;
    if (useDomain) {
        request[n++] = 0x03;
        request[n++] = (uint8_t)hostData.length;
        memcpy(request + n, hostData.bytes, hostData.length);
        n += hostData.length;
    } else if (dst->sa_family == AF_INET) {
        request[n++] = 0x01;
        memcpy(request + n, &((const struct sockaddr_in *)dst)->sin_addr.s_addr, 4); n += 4;
    } else if (dst->sa_family == AF_INET6) {
        request[n++] = 0x04;
        memcpy(request + n, &((const struct sockaddr_in6 *)dst)->sin6_addr, 16); n += 16;
    } else {
        *outError = @"目标地址族不支持"; return -1;
    }
    uint16_t netPort = htons((uint16_t)ppp_port(dst));
    memcpy(request + n, &netPort, 2); n += 2;

    if (ppp_send_all(fd, request, n, deadline) != 0) {
        *outError = @"发送 SOCKS5 CONNECT 失败"; return -1;
    }

    uint8_t head[4] = {0};
    if (ppp_recv_all(fd, head, 4, deadline) != 0 || head[0] != 0x05) {
        *outError = @"SOCKS5 CONNECT 响应无效"; return -1;
    }
    if (head[1] != 0x00) {
        *outError = ppp_socks5_error(head[1]); return -1;
    }

    size_t remaining = 2; // BND.PORT
    if (head[3] == 0x01) remaining += 4;
    else if (head[3] == 0x04) remaining += 16;
    else if (head[3] == 0x03) {
        uint8_t length = 0;
        if (ppp_recv_all(fd, &length, 1, deadline) != 0) {
            *outError = @"读取 SOCKS5 绑定地址失败"; return -1;
        }
        remaining += length;
    } else {
        *outError = @"SOCKS5 响应地址类型无效"; return -1;
    }
    uint8_t tail[300] = {0};
    if (ppp_recv_all(fd, tail, remaining, deadline) != 0) {
        *outError = @"读取 SOCKS5 响应尾失败"; return -1;
    }
    return 0;
}

#pragma mark - HTTP CONNECT handshake

static int ppp_http_connect_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                                      PPPRuntimeConfig *cfg, double deadline,
                                      NSString **outError) {
    int port = ppp_port(dst);
    NSString *ip = ppp_ip_string(dst) ?: @"0.0.0.0";
    BOOL useDomain = hostname.length > 0 && !ppp_is_numeric_host(hostname.UTF8String);
    NSString *targetHost = useDomain ? hostname : ip;
    NSString *target = [NSString stringWithFormat:@"%@:%d", targetHost, port];

    NSMutableString *request = [NSMutableString stringWithFormat:
        @"CONNECT %@ HTTP/1.1\r\nHost: %@\r\nProxy-Connection: Keep-Alive\r\n",
        target, target];
    if (cfg.username.length) {
        NSString *credentials = [NSString stringWithFormat:@"%@:%@", cfg.username, cfg.password ?: @""];
        NSData *data = [credentials dataUsingEncoding:NSUTF8StringEncoding];
        [request appendFormat:@"Proxy-Authorization: Basic %@\r\n",
         [data base64EncodedStringWithOptions:0]];
    }
    [request appendString:@"\r\n"];

    const char *raw = request.UTF8String;
    if (ppp_send_all(fd, raw, strlen(raw), deadline) != 0) {
        *outError = @"发送 HTTP CONNECT 失败"; return -1;
    }

    // Read byte-by-byte: the proxy may start forwarding the TLS payload
    // immediately after the blank line, and we must not consume it.
    char response[2048] = {0};
    size_t total = 0;
    while (total + 1 < sizeof(response)) {
        ssize_t n = recv(fd, response + total, 1, 0);
        if (n > 0) {
            total += (size_t)n;
            response[total] = '\0';
            if (total >= 4 && (strstr(response, "\r\n\r\n") || strstr(response, "\n\n"))) break;
            continue;
        }
        if (n == 0) { *outError = @"代理在响应前关闭连接"; return -1; }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (ppp_wait_fd(fd, POLLIN, deadline) != 0) {
                *outError = @"等待代理响应超时"; return -1;
            }
            continue;
        }
        if (errno == EINTR) continue;
        *outError = @"读取代理响应失败"; return -1;
    }

    int code = 0;
    char *line = strstr(response, "HTTP/");
    if (line) sscanf(line, "HTTP/%*s %d", &code);
    NSString *firstLine = [[NSString stringWithUTF8String:response]
                           componentsSeparatedByString:@"\r\n"].firstObject;
    PPPLogDebug(@"HTTP CONNECT 响应: %@", firstLine ?: @"(空)");

    if (code == 0) { *outError = @"代理响应不是有效 HTTP"; return -1; }
    if (code < 200 || code >= 300) {
        if (code == 407)      *outError = @"代理认证失败 (407)";
        else if (code == 403) *outError = @"代理拒绝 CONNECT (403)";
        else                  *outError = [NSString stringWithFormat:@"代理返回 HTTP %d", code];
        return -1;
    }
    return 0;
}

static int ppp_handshake(int fd, const struct sockaddr *dst, NSString *hostname,
                         PPPRuntimeConfig *cfg, double deadline, NSString **outError) {
    if (cfg.proxyType == PPPProxyTypeHTTPS) {
        PPPLogThrottled(@"https-tls", 30.0, PPPLogLevelWarning, @"net",
            @"HTTPS(TLS) 代理在低级重定向中按普通 HTTP CONNECT 处理；若代理要求 TLS 包装，请改用 SOCKS5 或关闭低级重定向");
    }
    if (cfg.proxyType == PPPProxyTypeSOCKS5) {
        return ppp_socks5_handshake(fd, dst, hostname, cfg, deadline, outError);
    }
    return ppp_http_connect_handshake(fd, dst, hostname, cfg, deadline, outError);
}

#pragma mark - Circuit breaker (stop repeated 4s timeouts from stalling the app)

static volatile double g_breakUntil = 0.0;
static pthread_mutex_t g_breakerLock = PTHREAD_MUTEX_INITIALIZER;
static int g_failStreak = 0;

static void ppp_breaker_record(BOOL success) {
    BOOL tripped = NO;
    pthread_mutex_lock(&g_breakerLock);
    if (success) {
        g_failStreak = 0;
        g_breakUntil = 0.0;
    } else if (++g_failStreak >= 3) {
        g_failStreak = 0;
        g_breakUntil = PPPMonotonicSeconds() + 8.0;
        tripped = YES;
    }
    pthread_mutex_unlock(&g_breakerLock);
    if (tripped) {
        PPPLogWrite(PPPLogLevelWarning, @"net",
                    @"连续握手失败 3 次，熔断 8 秒（期间直连放行，避免每个连接都等待超时）");
    }
}

#pragma mark - Passive connection observation

static NSString *ppp_errno_description(int e) {
    switch (e) {
        case 0:            return @"ok";
        case EINPROGRESS:  return @"连接中(EINPROGRESS)";
        case ECONNREFUSED: return @"连接被拒绝";
        case ETIMEDOUT:    return @"连接超时";
        case ENETUNREACH:  return @"网络不可达";
        case EHOSTUNREACH: return @"主机不可达";
        default:           return [NSString stringWithFormat:@"errno=%d", e];
    }
}

/** Cheap "did CFNetwork route this connection to our proxy?" check. Numeric
 *  proxy hosts (the common case) need no DNS and no lock at all. */
static BOOL ppp_is_proxy_endpoint(const struct sockaddr *addr, PPPRuntimeConfig *cfg) {
    if (!addr || !cfg || !cfg.proxyValid) return NO;
    if (ppp_port(addr) != (int)cfg.port) return NO;
    const char *host = cfg.host.UTF8String;
    if (!host || !*host) return NO;
    if (addr->sa_family == AF_INET) {
        struct in_addr a;
        if (inet_pton(AF_INET, host, &a) == 1) {
            return a.s_addr == ((const struct sockaddr_in *)addr)->sin_addr.s_addr;
        }
    } else if (addr->sa_family == AF_INET6) {
        struct in6_addr a;
        if (inet_pton(AF_INET6, host, &a) == 1) {
            return memcmp(&a, &((const struct sockaddr_in6 *)addr)->sin6_addr, 16) == 0;
        }
    }
    // Domain-name proxy host: fall back to the cached resolver (one lookup).
    struct sockaddr_storage proxy;
    socklen_t proxyLen = 0;
    if (ppp_resolve_proxy(cfg.host, cfg.port, &proxy, &proxyLen)) {
        return ppp_sockaddr_equal(addr, (const struct sockaddr *)&proxy);
    }
    return NO;
}

/**
 * Observe a TCP connect() WITHOUT changing it. This is the only diagnostics
 * channel when "低级 Socket 重定向" is off — previously those logs were
 * completely empty, which made "X stalls for ~20s" impossible to diagnose.
 *
 * Every NSString is built only after PPPLogShouldSample() passes, so the
 * common path costs little more than the original connect() syscall.
 */
static int ppp_passive_connect(int fd, const struct sockaddr *addr, socklen_t length,
                               PPPRuntimeConfig *cfg, int socketType) {
    if (!ppp_orig_connect) { errno = EIO; return -1; }
    if (!cfg.observationEnabled) {
        return ppp_orig_connect(fd, addr, length);   // zero overhead when off
    }
    if (socketType != SOCK_STREAM || !addr ||
        (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) ||
        ppp_is_loopback(addr)) {
        return ppp_orig_connect(fd, addr, length);
    }

    int port = ppp_port(addr);
    BOOL viaProxy = ppp_is_proxy_endpoint(addr, cfg);

    double start = PPPMonotonicSeconds();
    int rc = ppp_orig_connect(fd, addr, length);
    int savedErrno = errno;
    double ms = (PPPMonotonicSeconds() - start) * 1000.0;

    NSString *sample = nil;
    NSString *ip = ppp_ip_string(addr) ?: @"?";
    if (PPPLogShouldSample([NSString stringWithFormat:@"obs-%@:%d", ip, port], 3.0)) {
        NSString *host = ppp_hostname_for_addr(addr);
        NSString *endpoint = host.length
            ? [NSString stringWithFormat:@"%@ (%@:%d)", host, ip, port]
            : [NSString stringWithFormat:@"%@:%d", ip, port];
        sample = [NSString stringWithFormat:@"%@ → %@ · %@ · %.1fms",
                  endpoint,
                  viaProxy ? @"经代理" : @"直连/绕过代理",
                  (rc == 0) ? @"ok" : ppp_errno_description(savedErrno),
                  ms];
    }
    PPPLogRecordObservedConnect(viaProxy, rc, savedErrno, ms, sample);
    errno = savedErrno;
    return rc;
}

#pragma mark - connect() replacement

static int ppp_connect(int fd, const struct sockaddr *addr, socklen_t length) {
    if (!ppp_orig_connect) { errno = EIO; return -1; }

    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    // Only the master switch gates the cheap checks. TCP redirection is gated
    // separately further down: QUIC blocking must NOT depend on it, otherwise
    // the default-on "阻断 QUIC" switch is a silent no-op for every user who
    // leaves the experimental low-level redirection off (the common case).
    if (ppp_bypass || !cfg.enabled || !addr) {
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
    // Independent of socketHookEnabled on purpose.
    if (socketType == SOCK_DGRAM) {
        if (cfg.blockQUIC && destinationPort == 443) {
            NSString *ip = ppp_ip_string(addr) ?: @"?";
            NSString *host = ppp_hostname_for_addr(addr);
            NSString *endpoint = [NSString stringWithFormat:@"%@:%d", ip, destinationPort];
            PPPLogRecordBlockedQUIC(endpoint);
            PPPLogThrottled([NSString stringWithFormat:@"quic-%@", endpoint], 3.0,
                            PPPLogLevelInfo, @"net",
                            @"阻断 QUIC UDP/443 → %@%@", endpoint,
                            host.length ? [NSString stringWithFormat:@" [%@]", host]
                                        : @" (未命中域名反查：本机 DNS 已解析为 IP)");
            errno = ECONNREFUSED;
            return -1;
        }
        return ppp_orig_connect(fd, addr, length);
    }

    // TCP proxying is the experimental opt-in part. With this off we still
    // block QUIC above, but every TCP connect goes through untouched and is
    // handled by NSURLSession's connectionProxyDictionary. We still OBSERVE
    // each connection so the app's behaviour can be diagnosed from the log.
    if (!cfg.socketHookEnabled || !cfg.proxyValid) {
        return ppp_passive_connect(fd, addr, length, cfg, socketType);
    }

    if (socketType != SOCK_STREAM ||
        (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) ||
        ppp_is_loopback(addr)) {
        return ppp_orig_connect(fd, addr, length);
    }

    double now = PPPMonotonicSeconds();
    if (now < g_breakUntil) {
        PPPLogThrottled(@"breaker-open", 3.0, PPPLogLevelInfo, @"net",
                        @"熔断中，直连放行（代理连续失败）");
        return ppp_orig_connect(fd, addr, length);
    }

    struct sockaddr_storage proxy;
    socklen_t proxyLen = 0;
    if (!ppp_resolve_proxy(cfg.host, cfg.port, &proxy, &proxyLen)) {
        return ppp_orig_connect(fd, addr, length);
    }
    const struct sockaddr *proxyAddr = (const struct sockaddr *)&proxy;
    if (ppp_sockaddr_equal(addr, proxyAddr)) {
        return ppp_orig_connect(fd, addr, length);
    }

    NSString *hostname = ppp_hostname_for_addr(addr);
    NSString *target = hostname.length
        ? [NSString stringWithFormat:@"%@:%d", hostname, destinationPort]
        : [NSString stringWithFormat:@"%@:%d", ppp_ip_string(addr) ?: @"?", destinationPort];
    if (!hostname.length) {
        PPPLogThrottled([NSString stringWithFormat:@"no-domain-%@", target], 8.0,
                        PPPLogLevelWarning, @"net",
                        @"域名反查未命中，将以 IP 交给代理（可能被本机 DNS 污染）: %@", target);
    }

    // Handshakes must never block for the kernel's default TCP timeout
    // (which can be ~75s). If we cannot make the fd non-blocking, bail out
    // to a direct connection rather than stall the caller's network thread.
    int savedFlags = fcntl(fd, F_GETFL, 0);
    BOOL madeNonBlocking = NO;
    if (savedFlags >= 0 && !(savedFlags & O_NONBLOCK)) {
        madeNonBlocking = (fcntl(fd, F_SETFL, savedFlags | O_NONBLOCK) == 0);
    }
    BOOL alreadyNonBlocking = (savedFlags >= 0) && (savedFlags & O_NONBLOCK);
    if (!madeNonBlocking && !alreadyNonBlocking) {
        PPPLogThrottled(@"fd-not-nonblocking", 15.0, PPPLogLevelWarning, @"net",
                        @"无法将 fd 设为非阻塞，直连放行: %@", target);
        return ppp_orig_connect(fd, addr, length);
    }

    double start = PPPMonotonicSeconds();
    double deadline = start + kHandshakeTimeout;
    NSString *failure = nil;

    int rc = ppp_orig_connect(fd, proxyAddr, proxyLen);
    if (rc != 0 && errno != EINPROGRESS) {
        failure = [NSString stringWithFormat:@"连接代理失败 errno=%d", errno];
    } else {
        if (rc != 0) { // EINPROGRESS -> wait for writability
            if (ppp_wait_fd(fd, POLLOUT, deadline) != 0) {
                failure = @"连接代理超时";
            } else {
                int soError = 0;
                socklen_t elen = sizeof(soError);
                if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &elen) != 0 || soError != 0) {
                    failure = [NSString stringWithFormat:@"代理 TCP 连接错误 %d", soError];
                }
            }
        }
        if (!failure) {
            NSString *handshakeError = nil;
            double handshakeStart = PPPMonotonicSeconds();
            if (ppp_handshake(fd, addr, hostname, cfg, deadline, &handshakeError) != 0) {
                failure = handshakeError ?: @"代理握手失败";
            }
            double handshakeMs = (PPPMonotonicSeconds() - handshakeStart) * 1000.0;
            PPPLogThrottled(@"handshake-detail", 2.0, PPPLogLevelDebug, @"net",
                            @"代理协商 %@ 耗时 %.1fms ATYP=%@ 结果=%@",
                            target, handshakeMs,
                            hostname.length ? @"DOMAIN" : @"IP",
                            failure ?: @"成功");
        }
    }

    if (madeNonBlocking) fcntl(fd, F_SETFL, savedFlags);
    double elapsedMs = (PPPMonotonicSeconds() - start) * 1000.0;

    if (failure) {
        PPPLogRecordConnection(target, YES, NO, elapsedMs, failure);
        PPPLogThrottled([NSString stringWithFormat:@"fail-%@", target], 5.0,
                        PPPLogLevelWarning, @"net",
                        @"代理失败 %@ → %@ (%.0fms)", target, failure, elapsedMs);
        ppp_breaker_record(NO);
        errno = ECONNREFUSED;
        return -1;
    }

    PPPLogRecordConnection(target, YES, YES, elapsedMs, nil);
    PPPLogThrottled([NSString stringWithFormat:@"ok-%@", hostname.length ? hostname : target], 5.0,
                    PPPLogLevelInfo, @"net",
                    @"已代理 %@ 经 %@:%ld (%@, %.0fms)", target, cfg.host, (long)cfg.port,
                    hostname.length ? @"域名" : @"IP", elapsedMs);
    PPPLogDebug(@"connect ok fd=%d %@ %.1fms", fd, target, elapsedMs);
    ppp_breaker_record(YES);
    return 0; // caller believes it is connected to the original destination
}

#pragma mark - Latency probe (full proxy handshake, not just TCP connect)

static NSString *PPPTrimmedHost(NSString *host, NSString *fallback) {
    NSString *trimmed = [host stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return trimmed.length ? trimmed : fallback;
}

/** One complete probe against a single CONNECT target. Never touches the cache. */
static NSString * _Nullable PPPProbeOnce(PPPProxyProfile *p, NSString *targetHost,
                                         NSInteger *outMs) {
    *outMs = -1;
    double start = PPPMonotonicSeconds();
    double deadline = start + kProbeTimeout;
    NSString *failure = nil;

    NSString *proxyHost = PPPTrimmedHost(p.host, @"");
    struct sockaddr_storage proxy;
    socklen_t proxyLen = 0;
    if (!ppp_orig_connect) {
        failure = @"connect hook 未就绪";
    } else if (!ppp_resolve_host(proxyHost, p.port, &proxy, &proxyLen)) {
        failure = @"无法解析代理地址";
    } else {
        struct sockaddr_in target;
        memset(&target, 0, sizeof(target));
        target.sin_family = AF_INET;
        target.sin_port = htons(443);
        target.sin_addr.s_addr = 0;

        int fd = socket(((const struct sockaddr *)&proxy)->sa_family, SOCK_STREAM, 0);
        if (fd < 0) {
            failure = @"无法创建 socket";
        } else {
            int flags = fcntl(fd, F_GETFL, 0);
            if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

            int saved = ppp_bypass;
            ppp_bypass = 1;
            int rc = ppp_orig_connect(fd, (const struct sockaddr *)&proxy, proxyLen);
            ppp_bypass = saved;

            if (rc != 0 && errno != EINPROGRESS) {
                failure = [NSString stringWithFormat:@"连接代理失败 errno=%d", errno];
            } else {
                if (rc != 0) {
                    if (ppp_wait_fd(fd, POLLOUT, deadline) != 0) {
                        failure = @"连接代理超时";
                    } else {
                        int soError = 0;
                        socklen_t elen = sizeof(soError);
                        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &elen) != 0 ||
                            soError != 0) {
                            failure = [NSString stringWithFormat:@"代理 TCP 错误 %d", soError];
                        }
                    }
                }
                if (!failure) {
                    NSString *handshakeError = nil;
                    PPPRuntimeConfig *cfg = [PPPRuntimeConfig testConfigWithProfile:p];
                    if (ppp_handshake(fd, (const struct sockaddr *)&target,
                                      targetHost, cfg, deadline, &handshakeError) == 0) {
                        NSInteger ms = (NSInteger)((PPPMonotonicSeconds() - start) * 1000.0);
                        *outMs = ms < 1 ? 1 : ms;
                    } else {
                        failure = handshakeError ?: @"代理握手失败";
                    }
                }
            }
            close(fd);
        }
    }
    return failure;   // nil = success
}

void PPPMeasureProxyLatency(PPPProxyProfile *profile, NSString *probeHost,
                            void (^completion)(NSInteger, BOOL, NSString * _Nullable)) {
    if (!completion) return;
    if (![profile isValid]) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(-1, NO, @"配置不完整"); });
        return;
    }
    // Never let the probe touch the mutable profile owned by the main thread.
    PPPProxyProfile *p = [PPPProxyProfile profileWithDictionary:[profile dictionaryValue]];
    NSString *baseline = kProbeHostname;   // fixed: www.google.com
    // dev.21: an empty (or legacy "api.twitter.com") comparison target used to
    // probe the FASTEST domain, producing two false-negative reports. Auto-pick
    // the worst host from this run's diagnostics instead.
    NSString *rawProbe = probeHost;
    BOOL autoPick = rawProbe.length == 0 ||
                    [rawProbe caseInsensitiveCompare:@"api.twitter.com"] == NSOrderedSame;
    NSString *compare = baseline;
    if (autoPick) {
        NSString * _Nullable worst = PPPLogWorstHost();
        if (worst.length) compare = PPPTrimmedHost(worst, baseline);
    } else {
        compare = PPPTrimmedHost(rawProbe, baseline);
    }
    BOOL compareIsAuto = autoPick && compare.length;

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            // An uncaught ObjC exception inside a GCD block terminates the
            // process. Everything here touches NSString / NSData / logging,
            // so isolate it and always deliver a completion.
            @try {
                // When diagnostics are switched off, fall back to ONE probe so
                // the panel stays responsive and no extra network work runs.
                BOOL compareEnabled = [PPPRuntimeConfig current].observationEnabled;
                NSString *target = compareEnabled ? compare : baseline;

                NSInteger baseMs = -1;
                NSString *baseFail = PPPProbeOnce(p, baseline, &baseMs);

                BOOL same = ([target caseInsensitiveCompare:baseline] == NSOrderedSame);
                NSInteger cmpMs = baseMs;
                NSString *cmpFail = baseFail;
                if (!same) cmpFail = PPPProbeOnce(p, target, &cmpMs);

                NSString *address = [NSString stringWithFormat:@"%@:%ld",
                                     PPPTrimmedHost(p.host, @"?"), (long)p.port];
                NSString *baseText = baseFail
                    ? [NSString stringWithFormat:@"失败: %@", baseFail]
                    : [NSString stringWithFormat:@"%ld ms", (long)baseMs];
                NSString *cmpText = cmpFail
                    ? [NSString stringWithFormat:@"失败: %@", cmpFail]
                    : [NSString stringWithFormat:@"%ld ms", (long)cmpMs];

                PPPLogWrite(baseFail ? PPPLogLevelWarning : PPPLogLevelInfo, @"ping",
                            @"[基准] %@ %@ → %@ %@", p.typeName, address, baseline, baseText);
                if (!same) {
                    PPPLogWrite(cmpFail ? PPPLogLevelWarning : PPPLogLevelInfo, @"ping",
                                @"[对照] %@ %@ → %@ %@%@", p.typeName, address, target, cmpText,
                                compareIsAuto ? @" [自动选取本次最慢/失败最多域名]" : @"");

                    NSString *verdict;
                    if (cmpFail && !baseFail) {
                        verdict = [NSString stringWithFormat:
                            @"对照 %@ 握手失败/超时而基准正常 → 代理服务端对该域名的分流或出口有问题",
                            target];
                    } else if (baseFail && !cmpFail) {
                        verdict = @"基准失败但对照正常 → 检查基准域名规则，或代理服务端状态波动";
                    } else if (baseFail && cmpFail) {
                        verdict = @"两个目标都失败 → 代理本身不可达，检查地址 / 端口 / 认证";
                    } else {
                        long long diff = (long long)baseMs - (long long)cmpMs;
                        if (diff < 0) diff = -diff;
                        BOOL slow = diff >= 1000 || (baseMs > 0 && cmpMs >= baseMs * 5);
                        verdict = slow
                            ? [NSString stringWithFormat:
                                @"差异 %lld ms，对照 %@ 明显更慢 → 优先检查代理服务端对该域名的分流规则 / 节点",
                                diff, target]
                            : [NSString stringWithFormat:
                                @"两者都很快（差 %lld ms）→ 仅说明 CONNECT 隧道握手正常。Ping 只测隧道握手，不测代理服务端连上游的耗时，所以 %@ 即便 20s+ 才返回也可能显示很快；请以诊断报告「按域名排行」为准，并开启「域名短路」把这些长尾请求在 App 内直接取消",
                                diff, target];
                    }
                    PPPLogWrite(PPPLogLevelInfo, @"ping",
                                @"对比: 基准 %@ / 对照 %@ —— %@", baseText, cmpText, verdict);
                }

                BOOL reachable = (cmpFail == nil);
                NSString *detail = same
                    ? [NSString stringWithFormat:@"%@ %@", baseline, cmpText]
                    : [NSString stringWithFormat:@"基准 %@ %@ / 对照 %@ %@",
                       baseline, baseText, target, cmpText];
                NSInteger ms = cmpMs;
                dispatch_async(dispatch_get_main_queue(), ^{ completion(ms, reachable, detail); });
            } @catch (NSException *exception) {
                PPPLogWrite(PPPLogLevelError, @"ping", @"延迟探测异常: %@", exception.reason ?: @"unknown");
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(-1, NO, @"探测内部异常（已安全降级）");
                });
            }
        }
    });
}

#pragma mark - PPPSocketHook

@implementation PPPSocketHook

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct rebinding rebindings[] = {
            { "connect",     (void *)ppp_connect,     (void **)&ppp_orig_connect },
            { "getaddrinfo", (void *)ppp_getaddrinfo, (void **)&ppp_orig_getaddrinfo },
        };
        ppp_rebind_symbols(rebindings, sizeof(rebindings) / sizeof(rebindings[0]));

        // Fallbacks for the (unlikely) case no image had a lazy binding for
        // these symbols: dlsym returns the real implementation, bypassing
        // the symbol stub entirely.
        if (!ppp_orig_connect) {
            ppp_orig_connect = (int (*)(int, const struct sockaddr *, socklen_t))
                dlsym(RTLD_DEFAULT, "connect");
        }
        if (!ppp_orig_getaddrinfo) {
            ppp_orig_getaddrinfo = (int (*)(const char *, const char *,
                                            const struct addrinfo *, struct addrinfo **))
                dlsym(RTLD_DEFAULT, "getaddrinfo");
        }
        PPPLogWrite(PPPLogLevelInfo, @"hook",
                    @"socket hook installed (connect=%@ getaddrinfo=%@) | TCP 代理需开启「低级重定向」；QUIC 阻断随总开关独立生效",
                    ppp_orig_connect ? @"OK" : @"MISSING",
                    ppp_orig_getaddrinfo ? @"OK" : @"MISSING");
    });
}

@end
