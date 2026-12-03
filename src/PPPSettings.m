#import "PPPSettings.h"
#import "PPPLog.h"
#import "PPPRuntimeConfig.h"

NSString *PPPNameForProxyType(PPPProxyType type) {
    switch (type) {
        case PPPProxyTypeSOCKS5: return @"SOCKS5";
        case PPPProxyTypeHTTP:   return @"HTTP";
        case PPPProxyTypeHTTPS:  return @"HTTPS";
    }
    return @"SOCKS5";
}

#pragma mark - Defensive decoding

/** NSUserDefaults can hold stale or corrupted values from an older build.
 *  Never let a non-string reach code that sends it Objective-C string
 *  messages — that was a common source of an EXC_BAD_ACCESS when the panel
 *  opened. */
static NSString *PPPStringValue(id value) {
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : @"";
}

static NSInteger PPPIntegerValue(id value, NSInteger fallback) {
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value integerValue];
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value integerValue];
    return fallback;
}

#pragma mark - PPPProxyProfile

@implementation PPPProxyProfile

+ (instancetype)blank {
    PPPProxyProfile *p = [[PPPProxyProfile alloc] init];
    p.identifier = [[NSUUID UUID] UUIDString];
    p.type = PPPProxyTypeSOCKS5;
    p.host = @"";
    p.port = 7890;
    p.username = @"";
    p.password = @"";
    return p;
}

+ (instancetype)profileWithDictionary:(NSDictionary *)dict {
    PPPProxyProfile *p = [[PPPProxyProfile alloc] init];
    if (![dict isKindOfClass:[NSDictionary class]]) dict = @{};

    p.identifier = PPPStringValue(dict[@"id"]);
    if (!p.identifier.length) p.identifier = [[NSUUID UUID] UUIDString];

    NSInteger type = PPPIntegerValue(dict[@"type"], PPPProxyTypeSOCKS5);
    if (type < PPPProxyTypeSOCKS5 || type > PPPProxyTypeHTTPS) type = PPPProxyTypeSOCKS5;
    p.type = (PPPProxyType)type;

    p.host     = PPPStringValue(dict[@"host"]);
    p.port     = PPPIntegerValue(dict[@"port"], 7890);
    p.username = PPPStringValue(dict[@"username"]);
    p.password = PPPStringValue(dict[@"password"]);
    return p;
}

- (NSDictionary *)dictionaryValue {
    return @{
        @"id":       self.identifier ?: @"",
        @"type":     @(self.type),
        @"host":     self.host ?: @"",
        @"port":     @(self.port),
        @"username": self.username ?: @"",
        @"password": self.password ?: @"",
    };
}

- (NSString *)displayAddress {
    NSString *h = self.host.length ? self.host : @"未设置";
    return [NSString stringWithFormat:@"%@:%ld", h, (long)self.port];
}

- (NSString *)typeName {
    return PPPNameForProxyType(self.type);
}

- (BOOL)isValid {
    NSString *h = [self.host stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return h.length > 0 && self.port > 0 && self.port <= 65535;
}

@end

#pragma mark - PPPSettings

static NSString * const kEnabled   = @"PPP.enabled";
static NSString * const kSocket   = @"PPP.socketHookEnabled";
static NSString * const kQUIC     = @"PPP.blockQUIC";
static NSString * const kCalls    = @"PPP.proxyCalls";
static NSString * const kVideoRelay = @"PPP.videoRelayEnabled";
static NSString * const kTuning   = @"PPP.connectionTuningEnabled";
static NSString * const kBlockEnabled = @"PPP.requestBlockEnabled";
static NSString * const kBlockedHosts = @"PPP.blockedHosts";
static NSString * const kVerbose  = @"PPP.verboseLogging";
static NSString * const kObserve = @"PPP.observationEnabled";
static NSString * const kProbeHost = @"PPP.probeHost";

/** Hosts proven by the dev.20 X/Twitter log to hang (grok.com, 24.1s) or
 *  fail-and-retry (firebase / crashlytics / ad / analytics), occupying HTTP
 *  CONNECT tunnels. Substring match, so "doubleclick" also covers the
 *  -cn.net variant. Deliberately conservative: no business domains. */
static NSString * const kDefaultBlockedHosts =
    @"grok.com, firebaselogging-pa.googleapis.com, crashlyticsreports-pa.googleapis.com, "
    @"app-analytics-services.com, doubleclick, googlesyndication, google-analytics, "
    @"app-measurement.com, firebaseinstallations, crashlytics";
static NSString * const kProfiles = @"PPP.profiles";
static NSString * const kActive   = @"PPP.activeIndex";

@implementation PPPSettings {
    NSUserDefaults *_defaults;
    NSString *_keyPrefix;
}

/** LiveContainer can host several guest apps in a single process, where
 *  standardUserDefaults may be shared. Namespace every key with the main
 *  bundle id so a global tweak folder cannot leak one app's proxy config. */
- (NSString *)keyFor:(NSString *)name {
    return _keyPrefix.length ? [_keyPrefix stringByAppendingString:name] : name;
}

+ (instancetype)shared {
    static PPPSettings *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[PPPSettings alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _defaults = [NSUserDefaults standardUserDefaults];
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"PerAppProxy";
        NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
        NSString *safe = [[bundleID componentsSeparatedByCharactersInSet:[allowed invertedSet]]
                          componentsJoinedByString:@"."];
        _keyPrefix = [NSString stringWithFormat:@"PPP.%@.", safe.length ? safe : @"PerAppProxy"];
        [self reload];
    }
    return self;
}

- (void)reload {
    // Defaults: proxy OFF until the user configures a valid profile.
    _enabled            = [_defaults objectForKey:[self keyFor:kEnabled]] ? [_defaults boolForKey:[self keyFor:kEnabled]] : NO;
    _socketHookEnabled  = [_defaults objectForKey:[self keyFor:kSocket]]  ? [_defaults boolForKey:[self keyFor:kSocket]]  : NO;
    _blockQUIC          = [_defaults objectForKey:[self keyFor:kQUIC]]    ? [_defaults boolForKey:[self keyFor:kQUIC]]    : YES;
    _proxyCalls         = [_defaults objectForKey:[self keyFor:kCalls]]   ? [_defaults boolForKey:[self keyFor:kCalls]]   : NO;
    // Experimental: OFF by default. Turning it on installs AVFoundation
    // hooks; leaving it off keeps the dylib byte-for-byte passive for media.
    _videoRelayEnabled  = [_defaults objectForKey:[self keyFor:kVideoRelay]] ? [_defaults boolForKey:[self keyFor:kVideoRelay]] : NO;
    _connectionTuningEnabled = [_defaults objectForKey:[self keyFor:kTuning]] ? [_defaults boolForKey:[self keyFor:kTuning]] : NO;
    _requestBlockEnabled = [_defaults objectForKey:[self keyFor:kBlockEnabled]] ? [_defaults boolForKey:[self keyFor:kBlockEnabled]] : NO;
    NSString *storedBlocked = PPPStringValue([_defaults objectForKey:[self keyFor:kBlockedHosts]]);
    _blockedHosts = storedBlocked.length ? storedBlocked : kDefaultBlockedHosts;
    _verboseLogging     = [_defaults objectForKey:[self keyFor:kVerbose]] ? [_defaults boolForKey:[self keyFor:kVerbose]] : NO;
    // Diagnostics are ON by default while we are chasing the X stall; the
    // panel has a switch to turn them off once the issue is understood.
    _observationEnabled = [_defaults objectForKey:[self keyFor:kObserve]] ? [_defaults boolForKey:[self keyFor:kObserve]] : YES;
    // Empty = "auto": the Ping probe picks the slowest / most-failed host from
    // the current diagnostics run. The old default (api.twitter.com) was the
    // FASTEST domain and produced two false-negative comparisons, so treat a
    // stored "api.twitter.com" as auto as well (users can still type it back).
    NSString *storedProbe = PPPStringValue([_defaults objectForKey:[self keyFor:kProbeHost]]);
    _probeHost = storedProbe.length ? storedProbe : @"";
    _activeIndex        = [_defaults objectForKey:[self keyFor:kActive]]  ? [_defaults integerForKey:[self keyFor:kActive]] : 0;

    NSArray *stored = [_defaults arrayForKey:[self keyFor:kProfiles]];
    NSMutableArray *list = [NSMutableArray array];
    for (id item in stored) {
        if ([item isKindOfClass:[NSDictionary class]]) {
            [list addObject:[PPPProxyProfile profileWithDictionary:item]];
        }
    }
    if (list.count == 0) {
        [list addObject:[PPPProxyProfile blank]];
    }
    _profiles = list;
    if (_activeIndex < 0 || _activeIndex >= (NSInteger)_profiles.count) {
        _activeIndex = 0;
    }
    [self publish];
}

- (void)publish {
    [PPPRuntimeConfig publishFromSettings:self];
}

- (void)save {
    [_defaults setBool:_enabled           forKey:[self keyFor:kEnabled]];
    [_defaults setBool:_socketHookEnabled forKey:[self keyFor:kSocket]];
    [_defaults setBool:_blockQUIC         forKey:[self keyFor:kQUIC]];
    [_defaults setBool:_proxyCalls        forKey:[self keyFor:kCalls]];
    [_defaults setBool:_videoRelayEnabled forKey:[self keyFor:kVideoRelay]];
    [_defaults setBool:_connectionTuningEnabled forKey:[self keyFor:kTuning]];
    [_defaults setBool:_requestBlockEnabled forKey:[self keyFor:kBlockEnabled]];
    [_defaults setObject:(_blockedHosts ?: @"") forKey:[self keyFor:kBlockedHosts]];
    [_defaults setBool:_verboseLogging    forKey:[self keyFor:kVerbose]];
    [_defaults setBool:_observationEnabled forKey:[self keyFor:kObserve]];
    [_defaults setObject:(_probeHost ?: @"") forKey:[self keyFor:kProbeHost]];
    [_defaults setInteger:_activeIndex    forKey:[self keyFor:kActive]];

    NSMutableArray *raw = [NSMutableArray arrayWithCapacity:_profiles.count];
    for (PPPProxyProfile *p in _profiles) {
        [raw addObject:[p dictionaryValue]];
    }
    [_defaults setObject:raw forKey:[self keyFor:kProfiles]];
    // NSUserDefaults writes asynchronously; synchronize makes the change visible
    // immediately to any code path that reads defaults on another thread.
    [_defaults synchronize];
    PPPLog(@"settings saved: enabled=%d socket=%d quic=%d verbose=%d obs=%d video=%d tune=%d block=%d active=%ld profiles=%lu probe=%@ hosts=%@",
           _enabled, _socketHookEnabled, _blockQUIC, _verboseLogging,
           _observationEnabled, _videoRelayEnabled, _connectionTuningEnabled,
           _requestBlockEnabled,
           (long)_activeIndex, (unsigned long)_profiles.count, _probeHost ?: @"",
           _blockedHosts ?: @"");
    [self publish];
}

- (PPPProxyProfile *)activeProfile {
    if (_activeIndex >= 0 && _activeIndex < (NSInteger)_profiles.count) {
        return _profiles[_activeIndex];
    }
    return _profiles.firstObject;
}

- (void)addProfile:(PPPProxyProfile *)profile {
    [_profiles addObject:profile];
    _activeIndex = (NSInteger)_profiles.count - 1;
    [self publish];
}

- (void)removeProfileAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_profiles.count || _profiles.count <= 1) return;
    [_profiles removeObjectAtIndex:index];
    if (_activeIndex >= (NSInteger)_profiles.count) {
        _activeIndex = (NSInteger)_profiles.count - 1;
    } else if (_activeIndex > index) {
        _activeIndex--;
    }
    [self publish];
}

/** Delegates to the single source of truth so NSURLSession hooks and the
 *  runtime snapshot can never disagree about the dictionary contents. */
- (NSDictionary *)connectionProxyDictionary {
    return PPPProxyDictionaryForProfile(self.activeProfile, self.enabled);
}

@end
