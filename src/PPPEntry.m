#import "PPPProxyEngine.h"
#import "PPPSocketHook.h"
#import "PPPGestureTrigger.h"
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
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (!bundleID.length) return; // app extension / non-UI process

        // First log line carries the exact build. Keep the C string referenced
        // so `strings PerAppProxy.dylib | grep PerAppProxy/` shows the version.
        PPPLogWrite(PPPLogLevelInfo, @"init", @"%s starting in %@", PPPVersionCString(), bundleID);

        [[PPPSettings shared] reload];   // also publishes the runtime snapshot
        [PPPProxyEngine install];
        [PPPSocketHook install];

        PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
        PPPLogWrite(PPPLogLevelInfo, @"init",
                    @"PerAppProxy %@ ready | enabled=%d socket=%d quic=%d type=%@ %@:%ld",
                    PPPFullVersionString(), cfg.enabled, cfg.socketHookEnabled, cfg.blockQUIC,
                    PPPNameForProxyType(cfg.proxyType), cfg.host, (long)cfg.port);

        dispatch_async(dispatch_get_main_queue(), ^{
            [PPPGestureTrigger install];
            PPPLogWrite(PPPLogLevelInfo, @"init",
                        @"gesture installed | iOS %@ | 双指长按打开设置面板",
                        [[UIDevice currentDevice] systemVersion]);
        });
    }
}
