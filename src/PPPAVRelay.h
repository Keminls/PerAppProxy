#import <Foundation/Foundation.h>

#ifndef PPPAVRelay_h
#define PPPAVRelay_h

NS_ASSUME_NONNULL_BEGIN

/**
 * Route AVFoundation media loads through the injected proxy.
 *
 * AVPlayer / AVURLAsset open their media connections with AVFoundation's own
 * network stack. NSURLSessionConfiguration.connectionProxyDictionary only
 * affects NSURLSession, so video silently bypasses the proxy even when every
 * API call in the app is proxied correctly: pages load, video never plays.
 *
 * Two earlier attempts are worth recording because they failed for different
 * reasons:
 *
 *   1. rewriting media URLs to a custom scheme and serving them from an
 *      AVAssetResourceLoader delegate — AVFoundation never asked the delegate
 *      for a single byte in the X app (0 serve calls, 57 attached delegates);
 *   2. rewriting every AVURLAsset in the process — that broke unrelated
 *      assets and crashed the app on enable.
 *
 * What is left is the only layer that both the app and AVFoundation agree on:
 * a normal http://127.0.0.1 URL served by an in-process HTTP server, whose
 * bytes we fetch through the proxied session (see PPPMediaServer).
 *
 * Call once from the dylib constructor. Hooks stay installed for the process
 * lifetime; the enable switch is re-checked for every asset.
 */
FOUNDATION_EXPORT void PPPAVRelayInstall(void);

NS_ASSUME_NONNULL_END

#endif /* PPPAVRelay_h */
