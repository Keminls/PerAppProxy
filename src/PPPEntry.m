#import "PPPProxyEngine.h"
#import "PPPSocketHook.h"
#import "PPPGestureTrigger.h"
#import "PPPAVRelay.h"
#import "PPPSettings.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "PPPVersion.h"

#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>

/**
 * dylib constructor.
 *
 * TrollFools path: dyld loads us via LC_LOAD_DYLIB before the app's main().
 * LiveContainer path: TweakLoader dlopen()s us before jumping to the guest
 * entry point. Either way we install hooks before the app creates sessions.
 *
 * Deliberately NO dependency on CydiaSubstrate / libhooker / ElleKit.
 */
__attribute__((constructor))
static void PPPInitialize(void) {
    @autoreleasepool {
        // An uncaught ObjC exception before main() aborts the host app with no
        // useful trace. Swallow it and log instead: a partially-initialised
        // tweak must never be the reason an app "crashes on launch".
        @try {
            NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
            if (!bundleID.length) return; // app extension / non-UI process

            // First log line carries the exact build. Keep the C string
            // referenced so `strings | grep PerAppProxy/` shows the version.
            PPPLogWrite(PPPLogLevelInfo, @"init", @"%s starting in %@",
                        PPPVersionCString(), bundleID);

            [[PPPSettings shared] reload];   // also publishes the runtime snapshot
            [PPPProxyEngine install];
            [PPPSocketHook install];
            PPPAVRelayInstall();   // no-op unless 「视频代理转发」 is enabled

            PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
            PPPLogWrite(PPPLogLevelInfo, @"init",
                        @"PerAppProxy %@ ready | enabled=%d socket=%d quic=%d type=%@ %@:%ld | TCP代理=%@ QUIC阻断=%@ DNS=%@ 域名短路=%@",
                        PPPFullVersionString(), cfg.enabled, cfg.socketHookEnabled, cfg.blockQUIC,
                        PPPNameForProxyType(cfg.proxyType), cfg.host, (long)cfg.port,
                        (cfg.enabled && cfg.socketHookEnabled) ? @"开" : @"关",
                        (cfg.enabled && cfg.blockQUIC) ? @"开" : @"关",
                        (cfg.enabled && cfg.socketHookEnabled)
                            ? @"代理远端(域名还原)" : @"本机(CFNetwork)",
                        (cfg.enabled && cfg.requestBlockEnabled) ? @"开" : @"关");

            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    [PPPGestureTrigger install];
                    PPPLogWrite(PPPLogLevelInfo, @"init",
                                @"gesture installed | iOS %@ | 双指长按打开设置面板",
                                [[UIDevice currentDevice] systemVersion]);
                } @catch (NSException *exception) {
                    NSLog(@"[PerAppProxy][E] gesture init exception: %@", exception);
                }
            });

            // Coverage check: a 0 count is the decisive clue for apps whose
            // proxy dictionary works but low-level redirection does nothing.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
                @autoreleasepool {
                    @try {
                        PPPRuntimeConfig *now = [PPPRuntimeConfig current];
                        if (!now.enabled || !now.observationEnabled) return;
                        if (PPPLogObservedConnectCount() == 0) {
                            PPPLogWrite(PPPLogLevelWarning, @"diag",
                                        @"启动 12 秒内未捕获到任何 BSD connect()（DNS %lu 次）：本 App 很可能走 CFNetwork / Network.framework，系统库连接符号未被 fishhook 覆盖。→「低级 Socket 重定向」与「阻断 QUIC」对它基本不生效，代理仅由 NSURLSession 代理字典提供；请对照 Ping 双探针与请求最终耗时日志排查代理服务端。（若这段时间 App 未发起网络请求可忽略）",
                                        (unsigned long)PPPLogDNSQueryCount());
                        }
                    } @catch (NSException *exception) { (void)exception; }
                }
            });
        } @catch (NSException *exception) {
            NSLog(@"[PerAppProxy][E] init exception (tweak disabled for this launch): %@",
                  exception);
        }
    }
}
