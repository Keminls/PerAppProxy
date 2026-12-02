#import "PPPProxyEngine.h"
#import "PPPSocketHook.h"
#import "PPPGestureTrigger.h"
#import "PPPSettings.h"
#import "PPPLog.h"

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

        [[PPPSettings shared] reload];
        [PPPProxyEngine install];
        [PPPSocketHook install];

        dispatch_async(dispatch_get_main_queue(), ^{
            [PPPGestureTrigger install];
            PPPLog(@"loaded into %@ | iOS %@ | two-finger long press opens settings",
                   bundleID, [[UIDevice currentDevice] systemVersion]);
        });
    }
}
