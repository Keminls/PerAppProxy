#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, PPPProxyType) {
    PPPProxyTypeSOCKS5 = 0,
    PPPProxyTypeHTTP   = 1,
    PPPProxyTypeHTTPS  = 2,
};

FOUNDATION_EXPORT NSString *PPPNameForProxyType(PPPProxyType type);

/** A single saved proxy entry, mirroring Telegram's "stored proxies" list. */
@interface PPPProxyProfile : NSObject

@property (nonatomic, copy)   NSString *identifier;
@property (nonatomic, assign) PPPProxyType type;
@property (nonatomic, copy)   NSString *host;
@property (nonatomic, assign) NSInteger port;
@property (nonatomic, copy)   NSString *username;
@property (nonatomic, copy)   NSString *password;

+ (instancetype)blank;
+ (instancetype)profileWithDictionary:(NSDictionary *)dict;
- (NSDictionary *)dictionaryValue;

- (NSString *)displayAddress;   // "192.168.3.9:7891"
- (NSString *)typeName;         // "SOCKS5" / "HTTP" / "HTTPS"
- (BOOL)isValid;

@end

/** Global settings, persisted in the *host app's* NSUserDefaults (naturally per-app). */
@interface PPPSettings : NSObject

+ (instancetype)shared;

@property (nonatomic, assign) BOOL enabled;             // "使用代理" master switch
@property (nonatomic, assign) BOOL socketHookEnabled;  // low-level connect() redirection (experimental, default OFF)
@property (nonatomic, assign) BOOL blockQUIC;          // fail UDP/443 to force TCP fallback
@property (nonatomic, assign) BOOL proxyCalls;         // reserved: proxy for call subsystems
/** Experimental: route AVFoundation (AVURLAsset/AVPlayer) media through our
 *  NSURLSession via AVAssetResourceLoaderDelegate. Needed for apps whose video
 *  stack bypasses both connectionProxyDictionary and the BSD socket hook.
 *  Default OFF — installs no AVFoundation hooks at all when disabled. */
@property (nonatomic, assign) BOOL videoRelayEnabled;
/** Experimental: enlarge the NSURLSession connection pool to relieve the
 *  "a batch of requests stalls, then all of them complete at once" pattern.
 *  CFNetwork allows ~6 concurrent connections per host; with an HTTP CONNECT
 *  proxy, slow/failing telemetry domains occupy tunnels and everything behind
 *  them queues up. Default OFF — changes no behaviour unless enabled. */
@property (nonatomic, assign) BOOL connectionTuningEnabled;
/** Experimental: fail requests to known slow telemetry / ad / AI domains
 *  BEFORE they are sent. Checked in -[NSURLSessionTask resume], so a matched
 *  request never opens an HTTP CONNECT tunnel or occupies a slot in the
 *  proxy's upstream queue. This — not the per-host connection pool — is what
 *  addresses the "a batch stalls then everything completes at once" pattern.
 *  Default OFF; editable comma-separated host list. */
@property (nonatomic, assign) BOOL requestBlockEnabled;
/** Comma / newline separated lowercase host fragments (substring match). */
@property (nonatomic, copy)   NSString *blockedHosts;
@property (nonatomic, assign) BOOL verboseLogging;     // record per-connection Debug/Trace lines
@property (nonatomic, assign) BOOL observationEnabled; // passive connect/DNS/request watchdog (toggle off after debugging)
/** Second CONNECT target for the latency probe. Baseline is fixed to www.google.com.
 *  Set it to the host that feels slow (e.g. api.twitter.com) to compare. */
@property (nonatomic, copy)   NSString *probeHost;
@property (nonatomic, strong) NSMutableArray<PPPProxyProfile *> *profiles;
@property (nonatomic, assign) NSInteger activeIndex;

@property (nonatomic, readonly, nullable) PPPProxyProfile *activeProfile;

/** Dictionary for NSURLSessionConfiguration.connectionProxyDictionary.
 *  Returns nil when disabled or the active profile is incomplete. */
- (nullable NSDictionary *)connectionProxyDictionary;

- (void)addProfile:(PPPProxyProfile *)profile;
- (void)removeProfileAtIndex:(NSInteger)index;
- (void)reload;
- (void)save;

/** Republish an immutable runtime snapshot for the network hot path.
 *  Must be called on the main thread after any in-memory change. */
- (void)publish;

@end

NS_ASSUME_NONNULL_END
