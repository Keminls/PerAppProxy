#import "PPPSettings.h"

#ifndef PPPRuntimeConfig_h
#define PPPRuntimeConfig_h

NS_ASSUME_NONNULL_BEGIN

/**
 * Builds the CFNetwork proxy dictionary for one profile.
 *
 * HTTP and HTTPS are two independent groups in CFNetwork: setting only one
 * leaves the other scheme connecting directly. A plain HTTP CONNECT proxy is
 * used for both, so both groups must be filled. SOCKS5 covers every scheme
 * with a single group.
 */
FOUNDATION_EXPORT NSDictionary * _Nullable PPPProxyDictionaryForProfile(PPPProxyProfile *profile,
                                                                        BOOL enabled);

/**
 * Immutable, thread-safe snapshot of the active configuration.
 *
 * The connect() hook runs on arbitrary network threads while the settings
 * panel mutates PPPSettings.profiles on the main thread. Reading the mutable
 * settings object there races and crashes. Every hot-path read goes through
 * +current instead, which returns a retained immutable copy.
 */
@interface PPPRuntimeConfig : NSObject

@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) BOOL socketHookEnabled;
@property (nonatomic, readonly) BOOL blockQUIC;
@property (nonatomic, readonly) BOOL verboseLogging;
@property (nonatomic, readonly) BOOL observationEnabled;
@property (nonatomic, readonly) BOOL videoRelayEnabled;
@property (nonatomic, readonly) BOOL connectionTuningEnabled;
@property (nonatomic, readonly) BOOL requestBlockEnabled;
/** Pre-parsed, lowercased host fragments; immutable so -resume can read it
 *  from any thread without a lock or mutation. */
@property (nonatomic, readonly, copy) NSArray<NSString *> *blockedHostPatterns;

@property (nonatomic, readonly) BOOL proxyValid;
@property (nonatomic, readonly) PPPProxyType proxyType;
@property (nonatomic, readonly, copy) NSString *host;
@property (nonatomic, readonly) NSInteger port;
@property (nonatomic, readonly, copy) NSString *username;
@property (nonatomic, readonly, copy) NSString *password;

/** Pre-built NSURLSession dictionary (nil when disabled / incomplete). */
@property (nonatomic, readonly, copy, nullable) NSDictionary *proxyDictionary;

+ (instancetype)current;
+ (void)publishFromSettings:(PPPSettings *)settings;

/** Standalone snapshot for probing a specific (possibly inactive) profile. */
+ (instancetype)testConfigWithProfile:(PPPProxyProfile *)profile;

/**
 * YES when the most recent publish changed the effective proxy parameters
 * (enabled / type / host / port / credentials). NSURLSession copies the proxy
 * dictionary when the session is created, so such a change cannot affect
 * sessions that already exist. Callers should tell the user to restart the
 * app, or to enable low-level redirection (which reads +current on every
 * connect() and therefore takes effect immediately).
 */
FOUNDATION_EXPORT BOOL PPPConfigChangedOnLastPublish(void);

@end

NS_ASSUME_NONNULL_END

#endif /* PPPRuntimeConfig_h */
