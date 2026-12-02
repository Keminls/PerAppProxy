#import <Foundation/Foundation.h>

#ifndef PPPAVRelay_h
#define PPPAVRelay_h

/**
 * Experimental AVFoundation relay.
 *
 * Some apps (X/Twitter in particular) play video through AVURLAsset /
 * AVPlayer instead of NSURLSession. That stack ignores
 * connectionProxyDictionary and bypasses the BSD connect() hook (system
 * frameworks use arm64e + dyld chained fixups), so video always connects
 * directly while the rest of the app is proxied.
 *
 * We rewrite http(s) AVURLAsset URLs to a custom scheme, which makes
 * AVFoundation hand every byte request to our AVAssetResourceLoaderDelegate.
 * The delegate fetches the real URL with our own NSURLSession — whose
 * configuration carries the injected proxy dictionary — and feeds the data
 * back. Range requests, HLS playlist rewriting and cancellation are handled.
 *
 * Install is gated by PPPSettings.videoRelayEnabled (default OFF). When the
 * switch is off this file installs NO hooks at all, so the dylib behaves
 * exactly as before.
 */
FOUNDATION_EXPORT void PPPAVRelayInstall(void);

#endif /* PPPAVRelay_h */
