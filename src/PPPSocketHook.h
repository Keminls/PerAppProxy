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
 * Known limits are documented in README.md: non-blocking sockets are temporarily
 * forced blocking during the handshake, DNS is resolved locally, and QUIC/UDP
 * can only be discouraged (by failing UDP/443) rather than tunnelled.
 */
@interface PPPSocketHook : NSObject
+ (void)install;
@end

/** Thread-local bypass used by the latency probe so it is not re-hooked. */
FOUNDATION_EXPORT void PPPSocketHookSetBypass(BOOL bypass);

/** Measures TCP reachability/RTT of a proxy (in ms). Negative = unreachable. */
FOUNDATION_EXPORT void PPPMeasureProxyLatency(PPPProxyProfile *profile,
                                              void (^completion)(NSInteger milliseconds, BOOL reachable));

NS_ASSUME_NONNULL_END
