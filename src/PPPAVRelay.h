#import <Foundation/Foundation.h>

#ifndef PPPAVRelay_h
#define PPPAVRelay_h

NS_ASSUME_NONNULL_BEGIN

/**
 * Route AVFoundation media loads through the proxied NSURLSession.
 *
 * AVPlayer / AVURLAsset open their media connections with AVFoundation's own
 * network stack. NSURLSessionConfiguration.connectionProxyDictionary only
 * affects NSURLSession, so video silently bypasses the proxy even when every
 * API call in the app is proxied correctly. A plain page loads fine while
 * every video stalls — exactly the symptom this hook addresses.
 *
 * The fix rewrites http(s) media URLs to a private scheme, registers an
 * AVAssetResourceLoader delegate for that asset, and downloads the bytes with
 * our own proxied session.
 *
 * Call once from the dylib constructor. Hooks stay installed for the process
 * lifetime; the enable switch is re-checked for every asset so toggling it can
 * never leave a rewritten URL without a delegate (which breaks all playback).
 */
FOUNDATION_EXPORT void PPPAVRelayInstall(void);

NS_ASSUME_NONNULL_END

#endif /* PPPAVRelay_h */
