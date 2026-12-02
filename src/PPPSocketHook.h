#import <Foundation/Foundation.h>

@class PPPProxyProfile;

NS_ASSUME_NONNULL_BEGIN

/**
 * Low-level (BSD socket) redirection. EXPERIMENTAL — off by default.
 *
 * Rebinds connect() so TCP sockets are transparently tunnelled through the
 * configured SOCKS5 / HTTP CONNECT proxy. This is what is needed for apps that
 * bypass NSURLSession (YouTube's Cronet stack, gRPC, custom curl builds...).
 *
 * getaddrinfo() is also observed (never modified) to build an IP -> hostname
 * map. connect() only sees resolved IP addresses; handing the proxy a polluted
 * local IP instead of the original hostname is why video streams stalled while
 * NSURLSession-based API calls worked. With the map, SOCKS5 uses ATYP=DOMAIN
 * and HTTP CONNECT uses the hostname, so DNS is resolved by the proxy.
 *
 * Handshakes are driven by poll() on a temporarily non-blocking fd with a hard
 * deadline, and a circuit breaker stops repeated timeouts from stalling every
 * new connection.
 */
@interface PPPSocketHook : NSObject
+ (void)install;
@end

/** Thread-local bypass used by the latency probe so it is not re-hooked. */
FOUNDATION_EXPORT void PPPSocketHookSetBypass(BOOL bypass);

/** Drop the cached proxy address after the active profile changes. */
FOUNDATION_EXPORT void PPPSocketHookInvalidateCache(void);

/**
 * Measures a *complete* proxy round trip (DNS + TCP connect + SOCKS5/HTTP
 * CONNECT handshake to a test hostname), matching Telegram's Ping semantics.
 * milliseconds < 0 means failure; detail carries a human-readable reason.
 */
FOUNDATION_EXPORT void PPPMeasureProxyLatency(PPPProxyProfile *profile,
                                              void (^completion)(NSInteger milliseconds,
                                                                 BOOL reachable,
                                                                 NSString * _Nullable detail));

NS_ASSUME_NONNULL_END
