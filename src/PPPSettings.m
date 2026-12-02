#import "PPPSettings.h"
#import "PPPLog.h"

NSString *PPPNameForProxyType(PPPProxyType type) {
    switch (type) {
        case PPPProxyTypeSOCKS5: return @"SOCKS5";
        case PPPProxyTypeHTTP:   return @"HTTP";
        case PPPProxyTypeHTTPS:  return @"HTTPS";
    }
    return @"SOCKS5";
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
    p.identifier = dict[@"id"] ?: [[NSUUID UUID] UUIDString];
    p.type = (PPPProxyType)[dict[@"type"] integerValue];
    p.host = dict[@"host"] ?: @"";
    p.port = dict[@"port"] ? [dict[@"port"] integerValue] : 7890;
    p.username = dict[@"username"] ?: @"";
    p.password = dict[@"password"] ?: @"";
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
}

- (void)save {
    [_defaults setBool:_enabled           forKey:[self keyFor:kEnabled]];
    [_defaults setBool:_socketHookEnabled forKey:[self keyFor:kSocket]];
    [_defaults setBool:_blockQUIC         forKey:[self keyFor:kQUIC]];
    [_defaults setBool:_proxyCalls        forKey:[self keyFor:kCalls]];
    [_defaults setInteger:_activeIndex    forKey:[self keyFor:kActive]];

    NSMutableArray *raw = [NSMutableArray arrayWithCapacity:_profiles.count];
    for (PPPProxyProfile *p in _profiles) {
        [raw addObject:[p dictionaryValue]];
    }
    [_defaults setObject:raw forKey:[self keyFor:kProfiles]];
    // NSUserDefaults writes asynchronously; synchronize makes the change visible
    // immediately to any code path that reads defaults on another thread.
    [_defaults synchronize];
    PPPLog(@"settings saved: enabled=%d socket=%d quic=%d active=%ld profiles=%lu",
           _enabled, _socketHookEnabled, _blockQUIC, (long)_activeIndex, (unsigned long)_profiles.count);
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
}

- (void)removeProfileAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_profiles.count || _profiles.count <= 1) return;
    [_profiles removeObjectAtIndex:index];
    if (_activeIndex >= (NSInteger)_profiles.count) {
        _activeIndex = (NSInteger)_profiles.count - 1;
    } else if (_activeIndex > index) {
        _activeIndex--;
    }
}

/**
 * Keys documented by CFNetwork / configuration-profile payloads:
 *   HTTPEnable / HTTPProxy / HTTPPort
 *   HTTPSEnable / HTTPSProxy / HTTPSPort
 *   SOCKSEnable / SOCKSProxy / SOCKSPort
 *   ProxyAutoConfigEnable / ProxyAutoDiscoveryEnable
 *   HTTPProxyUsername / HTTPProxyPassword, Username / Password (kCFProxy*Key)
 *
 * HTTP and HTTPS are two independent groups: enabling only one of them leaves the
 * other scheme connecting directly. For an ordinary HTTP CONNECT proxy we fill both.
 */
- (NSDictionary *)connectionProxyDictionary {
    if (!self.enabled) return nil;
    PPPProxyProfile *p = self.activeProfile;
    if (![p isValid]) return nil;

    NSString *host = [p.host stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSNumber *port = @(p.port);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];

    if (p.type == PPPProxyTypeSOCKS5) {
        d[@"SOCKSEnable"] = @1;
        d[@"SOCKSProxy"]  = host;
        d[@"SOCKSPort"]   = port;
    } else if (p.type == PPPProxyTypeHTTP) {
        d[@"HTTPEnable"]  = @1;
        d[@"HTTPProxy"]   = host;
        d[@"HTTPPort"]    = port;
    } else { // PPPProxyTypeHTTPS
        d[@"HTTPSEnable"] = @1;
        d[@"HTTPSProxy"]  = host;
        d[@"HTTPSPort"]   = port;
    }

    if (p.username.length) {
        d[@"Username"]          = p.username;
        d[@"HTTPProxyUsername"] = p.username;
        d[@"HTTPSProxyUsername"] = p.username;
        d[@"SOCKSProxyUsername"] = p.username;
    }
    if (p.password.length) {
        d[@"Password"]          = p.password;
        d[@"HTTPProxyPassword"] = p.password;
        d[@"HTTPSProxyPassword"] = p.password;
        d[@"SOCKSProxyPassword"] = p.password;
    }

    // Prevent PAC / WPAD from overriding our explicit settings.
    d[@"ProxyAutoConfigEnable"]    = @0;
    d[@"ProxyAutoDiscoveryEnable"] = @0;
    return d;
}

@end
