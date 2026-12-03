#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "PPPSocketHook.h"

#include <pthread.h>

#pragma mark - Proxy dictionary

NSDictionary *PPPProxyDictionaryForProfile(PPPProxyProfile *p, BOOL enabled) {
    if (!enabled || !p || ![p isValid]) return nil;

    NSString *host = [p.host stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSNumber *port = @(p.port);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];

    if (p.type == PPPProxyTypeSOCKS5) {
        d[@"SOCKSEnable"] = @1;
        d[@"SOCKSProxy"]  = host;
        d[@"SOCKSPort"]   = port;
    } else {
        // HTTP CONNECT proxies serve both http:// and https://. CFNetwork
        // reads HTTPEnable for http requests and HTTPSEnable for https ones;
        // filling only one of them silently bypasses the proxy for the other,
        // which is why an all-HTTPS app (YouTube) appeared to ignore HTTP
        // proxies entirely.
        d[@"HTTPEnable"]  = @1;
        d[@"HTTPProxy"]   = host;
        d[@"HTTPPort"]    = port;
        d[@"HTTPSEnable"] = @1;
        d[@"HTTPSProxy"]  = host;
        d[@"HTTPSPort"]   = port;
    }

    if (p.username.length) {
        d[@"Username"]            = p.username;
        d[@"HTTPProxyUsername"]   = p.username;
        d[@"HTTPSProxyUsername"]  = p.username;
        d[@"SOCKSProxyUsername"]  = p.username;
    }
    if (p.password.length) {
        d[@"Password"]            = p.password;
        d[@"HTTPProxyPassword"]   = p.password;
        d[@"HTTPSProxyPassword"]  = p.password;
        d[@"SOCKSProxyPassword"]  = p.password;
    }

    // Stop PAC / WPAD from overriding our explicit settings.
    d[@"ProxyAutoConfigEnable"]    = @0;
    d[@"ProxyAutoDiscoveryEnable"] = @0;
    return [d copy];
}

#pragma mark - Snapshot

@interface PPPRuntimeConfig ()
@property (nonatomic, readwrite) BOOL enabled;
@property (nonatomic, readwrite) BOOL socketHookEnabled;
@property (nonatomic, readwrite) BOOL blockQUIC;
@property (nonatomic, readwrite) BOOL verboseLogging;
@property (nonatomic, readwrite) BOOL observationEnabled;
@property (nonatomic, readwrite) BOOL videoRelayEnabled;
@property (nonatomic, readwrite) BOOL connectionTuningEnabled;
@property (nonatomic, readwrite) BOOL requestBlockEnabled;
@property (nonatomic, readwrite, copy) NSArray<NSString *> *blockedHostPatterns;
@property (nonatomic, readwrite) BOOL proxyValid;
@property (nonatomic, readwrite) PPPProxyType proxyType;
@property (nonatomic, readwrite, copy) NSString *host;
@property (nonatomic, readwrite) NSInteger port;
@property (nonatomic, readwrite, copy) NSString *username;
@property (nonatomic, readwrite, copy) NSString *password;
@property (nonatomic, readwrite, copy, nullable) NSDictionary *proxyDictionary;
@end

static pthread_mutex_t g_configLock = PTHREAD_MUTEX_INITIALIZER;
static PPPRuntimeConfig *g_config = nil;
static NSString *g_lastProxySignature = nil;
static BOOL g_lastPublishChanged = NO;

/** Split "a.com, b.com\nc.com" into lowercased, trimmed, non-empty fragments.
 *  Runs on publish (main thread) only; the result is copied into an immutable
 *  snapshot so -resume never parses or mutates it. */
static NSArray<NSString *> *PPPParseBlockedHosts(NSString *raw) {
    if (!raw.length) return @[];
    NSArray *parts = [raw componentsSeparatedByCharactersInSet:
                      [NSCharacterSet characterSetWithCharactersInString:@",;\n\r\t "]];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:parts.count];
    for (NSString *part in parts) {
        NSString *t = [[part lowercaseString] stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 3) [out addObject:t];
    }
    return [out copy];
}

@implementation PPPRuntimeConfig

- (instancetype)initEmpty {
    if ((self = [super init])) {
        _enabled = NO;
        _socketHookEnabled = NO;
        _blockQUIC = YES;
        _verboseLogging = NO;
        _observationEnabled = YES;
        _videoRelayEnabled = NO;
        _connectionTuningEnabled = NO;
        _requestBlockEnabled = NO;
        _blockedHostPatterns = @[];
        _proxyValid = NO;
        _proxyType = PPPProxyTypeSOCKS5;
        _host = @"";
        _port = 0;
        _username = @"";
        _password = @"";
        _proxyDictionary = nil;
    }
    return self;
}

+ (instancetype)current {
    // NOTE: no dispatch_once here. -[PPPSettings reload] publishes a snapshot
    // during dyld initialisation, BEFORE the first +current call. A one-time
    // initialiser would overwrite that published config with an empty one and
    // silently disable the proxy until the user saved again.
    pthread_mutex_lock(&g_configLock);
    if (!g_config) g_config = [[PPPRuntimeConfig alloc] initEmpty];
    PPPRuntimeConfig *snapshot = g_config;  // strong local retains under ARC
    pthread_mutex_unlock(&g_configLock);
    return snapshot;
}

+ (instancetype)testConfigWithProfile:(PPPProxyProfile *)profile {
    PPPRuntimeConfig *c = [[PPPRuntimeConfig alloc] initEmpty];
    c.enabled = YES;
    c.proxyValid = [profile isValid];
    c.proxyType = profile.type;
    c.host = [profile.host stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    c.port = profile.port;
    c.username = profile.username ?: @"";
    c.password = profile.password ?: @"";
    return c;
}

+ (void)publishFromSettings:(PPPSettings *)settings {
    if (!settings) return;

    PPPRuntimeConfig *fresh = [[PPPRuntimeConfig alloc] initEmpty];
    PPPProxyProfile *profile = settings.activeProfile;   // main-thread callers only

    fresh.enabled           = settings.enabled;
    fresh.socketHookEnabled = settings.socketHookEnabled;
    fresh.blockQUIC         = settings.blockQUIC;
    fresh.verboseLogging    = settings.verboseLogging;
    fresh.observationEnabled = settings.observationEnabled;
    fresh.videoRelayEnabled = settings.videoRelayEnabled;
    fresh.connectionTuningEnabled = settings.connectionTuningEnabled;
    fresh.requestBlockEnabled = settings.requestBlockEnabled;
    fresh.blockedHostPatterns = PPPParseBlockedHosts(settings.blockedHosts);
    fresh.proxyType         = profile.type;
    fresh.host              = [profile.host stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    fresh.port              = profile.port;
    fresh.username          = profile.username ?: @"";
    fresh.password          = profile.password ?: @"";
    fresh.proxyValid        = [profile isValid];
    fresh.proxyDictionary   = PPPProxyDictionaryForProfile(profile, settings.enabled);

    // Signature covers only the parameters that end up in the NSURLSession
    // proxy dictionary. socketHookEnabled / blockQUIC are read live by the
    // connect() hook, so toggling them never needs a session rebuild.
    NSString *signature = [NSString stringWithFormat:
                           @"%d|%@|%@|%ld|%@|%@",
                           fresh.enabled, PPPNameForProxyType(fresh.proxyType),
                           fresh.host, (long)fresh.port,
                           fresh.username, fresh.password];

    pthread_mutex_lock(&g_configLock);
    BOOL changed = g_lastProxySignature &&
                   ![g_lastProxySignature isEqualToString:signature];
    g_config = fresh;
    g_lastProxySignature = [signature copy];
    g_lastPublishChanged = changed;
    pthread_mutex_unlock(&g_configLock);

    if (PPPLogIsVerbose() != settings.verboseLogging) {
        PPPLogSetVerbose(settings.verboseLogging);
    }
    PPPSocketHookInvalidateCache();

    PPPLogWrite(PPPLogLevelInfo, @"cfg",
                @"published: enabled=%d socket=%d quic=%d type=%@ host=%@ port=%ld valid=%d",
                fresh.enabled, fresh.socketHookEnabled, fresh.blockQUIC,
                PPPNameForProxyType(fresh.proxyType), fresh.host,
                (long)fresh.port, fresh.proxyValid);
    PPPLogWrite(PPPLogLevelInfo, @"cfg",
                @"能力: TCP代理=%@ QUIC阻断=%@ DNS=%@ 观测=%@ 视频转发=%@ 连接池调优=%@ 域名短路=%@ verbose=%d",
                (fresh.enabled && fresh.socketHookEnabled) ? @"开" : @"关",
                (fresh.enabled && fresh.blockQUIC) ? @"开" : @"关",
                (fresh.enabled && fresh.socketHookEnabled)
                    ? @"代理远端(域名还原)" : @"本机(CFNetwork)",
                fresh.observationEnabled ? @"开" : @"关",
                fresh.videoRelayEnabled ? @"开" : @"关",
                fresh.connectionTuningEnabled ? @"开" : @"关",
                (fresh.enabled && fresh.requestBlockEnabled)
                    ? [NSString stringWithFormat:@"开(%lu条)",
                       (unsigned long)fresh.blockedHostPatterns.count] : @"关",
                fresh.verboseLogging);
    if (fresh.enabled && fresh.proxyType == PPPProxyTypeSOCKS5 &&
        !fresh.socketHookEnabled) {
        PPPLogWrite(PPPLogLevelWarning, @"cfg",
                    @"SOCKS5 未启用低级重定向：连接由 CFNetwork 的 SOCKSEnable 处理，DNS 在本机解析（不以 ATYP=DOMAIN 交给代理远端），Cronet/QUIC 请求也不受代理字典约束。若页面或视频打不开，请开启「低级 Socket 重定向」或改用 HTTP 代理类型。");
    }
    if (changed) {
        PPPLogWrite(PPPLogLevelWarning, @"cfg",
                    @"代理参数已变更：已建立的 NSURLSession 仍持有创建时的代理字典，切换不会即时生效。请重启应用（停用/启用插件）让会话重建；或开启「低级 Socket 重定向」，connect() 层每次读取当前配置，可即时生效。");
    }
}

BOOL PPPConfigChangedOnLastPublish(void) {
    pthread_mutex_lock(&g_configLock);
    BOOL changed = g_lastPublishChanged;
    pthread_mutex_unlock(&g_configLock);
    return changed;
}

@end
