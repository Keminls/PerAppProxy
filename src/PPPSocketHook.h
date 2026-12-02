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
 * CONNECT handshake), matching Telegram's Ping semantics.
 *
 * Two targets are probed: a fixed baseline (www.google.com) and `probeHost`
 * (set it to the host that feels slow, e.g. api.twitter.com). If the baseline
 * is 10 ms but the comparison target takes seconds, the delay is on the proxy
 * server's routing/upstream for that host, not in this dylib.
 *
 * When「深度连接观测」is OFF the comparison probe is skipped (single baseline
 * probe only) so diagnostics can be disabled instantly if anything misbehaves.
 * The whole background block is @try/@catch protected and always invokes the
 * completion, so an exception can never terminate the host app.
 * milliseconds < 0 means failure; detail carries both results.
 */
FOUNDATION_EXPORT void PPPMeasureProxyLatency(PPPProxyProfile *profile,
                                              NSString *probeHost,
                                              void (^completion)(NSInteger milliseconds,
                                                                 BOOL reachable,
                                                                 NSString * _Nullable detail));

NS_ASSUME_NONNULL_END
