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
@property (nonatomic, assign) BOOL proxyCalls;         // reserved: proxy for call/streaming subsystems
@property (nonatomic, assign) BOOL verboseLogging;     // record per-connection Debug/Trace lines
/** Route AVFoundation media loads through our proxied NSURLSession.
 *  AVPlayer has its own network stack and ignores the session proxy
 *  dictionary, so video stays direct unless this is on. Default OFF:
 *  the rewrite touches a system class and must stay opt-in. */
@property (nonatomic, assign) BOOL videoRelayEnabled;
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
