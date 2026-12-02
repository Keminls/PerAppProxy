#import "PPPGestureTrigger.h"
#import "PPPProxyPanel.h"
#import "PPPLog.h"

#import <objc/runtime.h>

static const char kPPPGestureAttachedKey;

#pragma mark - Window hook

@interface UIWindow (PPPGestureHook)
- (void)ppp_makeKeyAndVisible;
@end

static void PPPAttachGestureToWindow(UIWindow *window);

@implementation UIWindow (PPPGestureHook)
- (void)ppp_makeKeyAndVisible {
    [self ppp_makeKeyAndVisible]; // swizzled -> original
    PPPAttachGestureToWindow(self);
}
@end

#pragma mark - Trigger

@interface PPPGestureTrigger () <UIGestureRecognizerDelegate>
@end

@implementation PPPGestureTrigger

+ (instancetype)shared {
    static PPPGestureTrigger *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[PPPGestureTrigger alloc] init];
    });
    return instance;
}

static void PPPAttachGestureToWindow(UIWindow *window) {
    if (!window) return;
    // Our own panel window sits above UIWindowLevelAlert; never attach to it.
    if (window.windowLevel >= UIWindowLevelAlert) return;
    if (objc_getAssociatedObject(window, &kPPPGestureAttachedKey)) return;

    UILongPressGestureRecognizer *gesture =
        [[UILongPressGestureRecognizer alloc] initWithTarget:[PPPGestureTrigger shared]
                                                     action:@selector(handleLongPress:)];
    gesture.numberOfTouchesRequired = 2;   // 双指
    gesture.numberOfTapsRequired = 0;
    gesture.minimumPressDuration = 0.55;
    gesture.allowableMovement = 20.0;
    gesture.cancelsTouchesInView = NO;     // do not break pinch/zoom in YouTube
    gesture.delaysTouchesBegan = NO;
    gesture.delaysTouchesEnded = NO;
    gesture.delegate = [PPPGestureTrigger shared];
    [window addGestureRecognizer:gesture];

    objc_setAssociatedObject(window, &kPPPGestureAttachedKey, gesture,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    PPPLog(@"two-finger long press recognised");
    [PPPProxyPanel present];
}

// Let the host app's own two-finger gestures (pinch to zoom, etc.) continue.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class windowClass = [UIWindow class];
        Method original = class_getInstanceMethod(windowClass, @selector(makeKeyAndVisible));
        Method replacement = class_getInstanceMethod(windowClass, @selector(ppp_makeKeyAndVisible));
        if (original && replacement) {
            method_exchangeImplementations(original, replacement);
        }

        [[NSNotificationCenter defaultCenter] addObserver:[PPPGestureTrigger shared]
                                                 selector:@selector(windowDidBecomeKey:)
                                                     name:UIWindowDidBecomeKeyNotification
                                                   object:nil];

        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                        PPPAttachGestureToWindow(window);
                    }
                }
            }
        }
        PPPLog(@"two-finger long press trigger installed");
    });
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    id object = notification.object;
    if ([object isKindOfClass:[UIWindow class]]) {
        PPPAttachGestureToWindow((UIWindow *)object);
    }
}

@end
