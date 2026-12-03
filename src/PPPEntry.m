#import "PPPProxyEngine.h"
#import "PPPSocketHook.h"
#import "PPPGestureTrigger.h"
#import "PPPAVRelay.h"
#import "PPPCrashGuard.h"
#import "PPPMediaServer.h"
#import "PPPSettings.h"
#import "PPPRuntimeConfig.h"
#import "PPPLog.h"
#import "PPPVersion.h"

#import <UIKit/UIKit.h>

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
        // Install first. Everything past this point can be killed by the system
        // (jetsam), by a Swift assertion (SIGTRAP/SIGILL) or by an escaped ObjC
        // exception; without this the next launch has no idea which it was.
        PPPCrashGuardInstall();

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

            // A jetsam / watchdog kill is SIGKILL: the crash guard cannot see
            // it, which is why "opening a video closes the app" arrived with
            // no [crash] section at all. The media path leaves breadcrumbs
            // instead; show what the previous launch reached.
            NSString *trace = PPPMediaServerPreviousTrace();
            if (trace.length) {
                PPPLogWrite(PPPLogLevelInfo, @"video",
                            @"上次运行的媒体链路最后几步（SIGKILL 也能留下）：\n%@", trace);
            }

            [[PPPSettings shared] reload];   // also publishes the runtime snapshot
            [PPPProxyEngine install];
            [PPPSocketHook install];

            // No-op unless the user enabled video relay: AVFoundation media
            // loads do not honour the session proxy dictionary, so video is
            // the one thing a proxy dictionary alone can never fix.
            PPPAVRelayInstall();

            PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
            PPPLogWrite(PPPLogLevelInfo, @"init",
                        @"PerAppProxy %@ ready | enabled=%d socket=%d quic=%d type=%@ %@:%ld | TCP代理=%@ QUIC阻断=%@ DNS=%@",
                        PPPFullVersionString(), cfg.enabled, cfg.socketHookEnabled, cfg.blockQUIC,
                        PPPNameForProxyType(cfg.proxyType), cfg.host, (long)cfg.port,
                        (cfg.enabled && cfg.socketHookEnabled) ? @"开" : @"关",
                        (cfg.enabled && cfg.blockQUIC) ? @"开" : @"关",
                        (cfg.enabled && cfg.socketHookEnabled)
                            ? @"代理远端(域名还原)" : @"本机(CFNetwork)");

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
        } @catch (NSException *exception) {
            NSLog(@"[PerAppProxy][E] init exception (tweak disabled for this launch): %@",
                  exception);
        }
    }
}
