#import "LCHomeButtonController.h"
#import "LCAppDeparture.h"
#import "LCHomeButtonViewController.h"
#import "LCHomeButtonWindow.h"
#import "LCSharedUtils.h"
#import "../../LiveContainer/utils.h"
#include <notify.h>

// How long the app gets to finish what it does on entering the background,
// such as saving, before zContainer opens and the app's process ends.
static const NSTimeInterval LCHomeButtonSaveTime = 0.3;
// How long to wait for zContainer to open before giving the app back.
static const NSTimeInterval LCHomeButtonLeaveTimeout = 4;

@interface LCHomeButtonController ()
@property (nonatomic, nullable) LCHomeButtonWindow *window;
@property (nonatomic, nullable) LCHomeButtonViewController *buttonController;
@property (nonatomic) LCAppDeparture *departure;
@property (nonatomic) BOOL isLeaving;
// Set when the host acknowledges a multitasking goHome tap: the tap
// landed, so the leave timeout must not bounce the guest back.
@property (nonatomic) BOOL goHomeAcknowledged;
@property (nonatomic) BOOL closeAllAcknowledged;
@property (nonatomic) BOOL selfHealScheduled;
@end

static void LCHomeButtonGoHomeAck(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    LCHomeButtonController *controller = (__bridge LCHomeButtonController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        controller.goHomeAcknowledged = YES;
        controller.isLeaving = NO;
    });
}

@implementation LCHomeButtonController

+ (LCHomeButtonController *)sharedController {
    static LCHomeButtonController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        controller = [[LCHomeButtonController alloc] init];
    });
    return controller;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _departure = [[LCAppDeparture alloc] init];
    }
    return self;
}

- (void)start {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(sceneDidActivate:) name:UISceneDidActivateNotification object:nil];
    [center addObserver:self selector:@selector(windowDidBecomeVisible:) name:UIWindowDidBecomeVisibleNotification object:nil];
    [self watchScreenTouches];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge void *)self,
                                    LCHomeButtonGoHomeAck,
                                    CFSTR("com.kdt.livecontainer.goHomeAck"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}

// A touch anywhere on screen brings the hidden button back. The
// button's own window passes touches through, so the touches are
// watched where the app receives them: UIApplication's sendEvent,
// exchanged once. In LiveProcess guests UIKit+GuestHooks swizzles
// sendEvent too; the two chain either way round — this hook keeps
// the implementation it found and calls through to it, and an
// exchange after it lands on this implementation the same way.
static void (*LCHomeButtonOrigSendEvent)(UIApplication *, SEL, UIEvent *) = NULL;

static void LCHomeButtonSendEvent(UIApplication *app, SEL cmd, UIEvent *event) {
    if (LCHomeButtonOrigSendEvent) {
        LCHomeButtonOrigSendEvent(app, cmd, event);
    }
    if (event.type != UIEventTypeTouches) {
        return;
    }
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseBegan) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [LCHomeButtonController.sharedController screenTouched];
            });
            return;
        }
    }
}

- (void)watchScreenTouches {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method method = class_getInstanceMethod(UIApplication.class, @selector(sendEvent:));
        if (method) {
            LCHomeButtonOrigSendEvent = (void (*)(UIApplication *, SEL, UIEvent *))method_getImplementation(method);
            method_setImplementation(method, (IMP)LCHomeButtonSendEvent);
        }
    });
}

- (void)screenTouched {
    [self.buttonController showButton];
}

static void LCHomeButtonCloseAllAck(CFNotificationCenterRef center, void *observer,
                                     CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    LCHomeButtonController *controller = (__bridge LCHomeButtonController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        controller.closeAllAcknowledged = YES;
        [controller goBackToZContainer];
    });
}

// Long-press: close every app and go back to the desktop. The host
// closes its multitasking windows on this notification and
// acknowledges once its scene is forward and the windows are gone;
// this guest then leaves the way a tap does (2.0.0.7: relaunching
// before the host settled flashed SpringBoard). Classic guests
// have no host listener, so a short timeout falls through to the
// plain leave.
- (void)closeAllApps {
    if (self.isLeaving) {
        return;
    }
    self.closeAllAcknowledged = NO;
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge void *)self,
                                    LCHomeButtonCloseAllAck,
                                    CFSTR("com.kdt.livecontainer.closeAllAck"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    notify_post("com.kdt.livecontainer.closeAllApps");
    __weak LCHomeButtonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LCHomeButtonController *controller = weakSelf;
        if (!controller || controller.closeAllAcknowledged) {
            return;
        }
        [controller goBackToZContainer];
    });
}

// The button moves to the screen the person is using.
- (void)sceneDidActivate:(NSNotification *)notification {
    if ([notification.object isKindOfClass:UIWindowScene.class] && [self isOwnScreen:notification.object]) {
        // A minimized multitasking guest coming back
        // (2.0.0.49): the desktop-snapshot cover the
        // Home tap faded in is still over the window,
        // and showInScene rightly does nothing for the
        // scene it already sits in — lift the cover
        // here instead.
        if (self.goHomeAcknowledged) {
            self.goHomeAcknowledged = NO;
            [self.buttonController fadeBackIn];
        }
        [self showSoonInScene:notification.object];
    }
}

// Whether a scene is on the iPhone's or iPad's own screen, rather than an
// external display an app shows video or slides on, where the button would
// leave the iPhone with no way back to zContainer.
- (BOOL)isOwnScreen:(UIWindowScene *)scene {
    return [scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication];
}

// Screens often come up before the app has put its window on them, so the
// button waits for the app's first window before it shows.
- (void)windowDidBecomeVisible:(NSNotification *)notification {
    UIWindow *window = notification.object;
    if (![window isKindOfClass:UIWindow.class] || window == self.window || self.window.windowScene) {
        return;
    }
    UIWindowScene *scene = window.windowScene;
    if (scene && [self isOwnScreen:scene] && (scene.activationState == UISceneActivationStateForegroundActive ||
                  scene.activationState == UISceneActivationStateForegroundInactive)) {
        [self showSoonInScene:scene];
    }
}

// Shows the button once the app is done with the change it is making to its
// windows, rather than in the middle of it.
- (void)showSoonInScene:(UIWindowScene *)scene {
    __weak LCHomeButtonController *weakSelf = self;
    __weak UIWindowScene *weakScene = scene;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene *laterScene = weakScene;
        if (laterScene) {
            [weakSelf showInScene:laterScene];
        }
    });
}

// Whether the app has put a window with content on the screen. The button's
// window takes its orientation and status bar from that window. The windows
// UIKit keeps for the keyboard sit far above the app's and don't count.
- (BOOL)appHasWindowInScene:(UIWindowScene *)scene {
    for (UIWindow *window in scene.windows) {
        if (window != self.window && !window.hidden && window.rootViewController &&
            window.windowLevel < UIWindowLevelStatusBar) {
            return YES;
        }
    }
    return NO;
}

- (void)showInScene:(UIWindowScene *)scene {
    @try {
        if (self.window.windowScene == scene) {
            // Self-heal (2.0.0.57): a button window
            // left hidden or rootless in the live
            // scene used to stay lost until the
            // scene changed. Rebuild it in place.
            if (self.window.hidden || !self.window.rootViewController) {
                self.window = nil;
                self.buttonController = nil;
            } else {
                return;
            }
        }
        if (![self appHasWindowInScene:scene]) {
            return;
        }
        if (self.window) {
            self.window.windowScene = scene;
            self.window.hidden = NO;
            return;
        }

        LCHomeButtonViewController *buttonController = [[LCHomeButtonViewController alloc] init];
        __weak LCHomeButtonController *weakSelf = self;
        buttonController.pressHandler = ^{
            [weakSelf goBackToZContainer];
        };
        buttonController.longPressHandler = ^{
            [weakSelf closeAllApps];
        };
        buttonController.doublePressHandler = ^{
            notify_post("com.kdt.livecontainer.openTaskSwitcher");
        };
        LCHomeButtonWindow *window = [[LCHomeButtonWindow alloc] initWithWindowScene:scene];
        window.windowLevel = UIWindowLevelAlert + 1;
        window.backgroundColor = UIColor.clearColor;
        window.rootViewController = buttonController;
        self.buttonController = buttonController;
        self.window = window;
        window.hidden = NO;
        [self scheduleSelfHeal];
    } @catch (NSException *exception) {
        NSLog(@"[LC] The Home button couldn't show: %@", exception);
    }
}

// The button validates itself on a slow timer
// while its scene is foreground (2.0.0.57): a
// window torn down under it is rebuilt without
// waiting for a scene change.
- (void)scheduleSelfHeal {
    if (self.selfHealScheduled) {
        return;
    }
    self.selfHealScheduled = YES;
    __weak LCHomeButtonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LCHomeButtonController *strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        strongSelf.selfHealScheduled = NO;
        UIWindowScene *scene = strongSelf.window.windowScene;
        if (scene && scene.activationState == UISceneActivationStateForegroundActive) {
            [strongSelf showInScene:scene];
            [strongSelf scheduleSelfHeal];
        }
    });
}

// Opens zContainer again with no app chosen, after covering the app in black
// and telling it that it is going to the background, as pressing Home would,
// so it can save. zContainer's launch ends this process as soon as iOS has
// zContainer open; if it's still here a few seconds later, opening didn't
// work, so the app comes back to the foreground.
- (void)goBackToZContainer {
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (self.isLeaving || ![sharedUtils respondsToSelector:@selector(launchToGuestAppWithClassicMode:)]) {
        return;
    }
    self.isLeaving = YES;
    self.goHomeAcknowledged = NO;
    // Multitasking guests only minimize (2.0.0.49):
    // the quick bar's Home minimizes and the window
    // waits, but this button also announced a fake
    // backgrounding and cleared the selection, and
    // SideStore answered the announcement by ending
    // its foreground run — its window died and the
    // next tap transformed afresh. A window guest
    // needs no departure theatre: the host hides the
    // window, the guest's real scene lifecycle does
    // the rest, and the tap means exactly what the
    // quick bar's Home means.
    if (NSUserDefaults.isLiveProcess) {
        __weak LCHomeButtonController *weakSelf = self;
        [self.buttonController fadeOutWithCompletion:^{
            notify_post("com.kdt.livecontainer.goHome");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LCHomeButtonLeaveTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCHomeButtonController *controller = weakSelf;
                controller.isLeaving = NO;
                // Acknowledged: the host minimized the
                // window; the cover lifts when the
                // scene activates again. Unacknowledged:
                // nothing happened, so the guest simply
                // gets its screen back — it never left.
                if (!controller.goHomeAcknowledged) {
                    [controller.buttonController fadeBackIn];
                }
            });
        }];
        return;
    }
    __weak LCHomeButtonController *weakSelf = self;
    [self.buttonController fadeOutWithCompletion:^{
        NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults;
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults synchronize];
        [weakSelf.departure leave];
        // Open zContainer right after the background turn instead
        // of waiting out the save delay first (2.0.0.7): the open
        // roundtrip itself gives the app's main-queue save work
        // its turn, and the host scene is already coming forward
        // when this process ends, so SpringBoard never shows.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LCHomeButtonSaveTime * 0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf openZContainerWith:sharedUtils];
        });
    }];
}

- (void)openZContainerWith:(Class)sharedUtils {
    // Multitasking guests (2.0.0.6): the host is already in front, so
    // opening it is a no-op and the classic relaunch never lands.
    // Ask the host to minimize every window instead, and treat its
    // acknowledgement as the tap landing.
    if (NSUserDefaults.isLiveProcess) {
        notify_post("com.kdt.livecontainer.goHome");
    } else {
        @try {
            [sharedUtils launchToGuestAppWithClassicMode:0];
        } @catch (NSException *exception) {
            NSLog(@"[LC] zContainer couldn't open: %@", exception);
        }
    }
    __weak LCHomeButtonController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LCHomeButtonLeaveTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LCHomeButtonController *controller = weakSelf;
        controller.isLeaving = NO;
        // The host minimized the windows: the tap landed, stay left.
        // Only an unacknowledged tap bounces back to the guest.
        if (controller.goHomeAcknowledged) {
            return;
        }
        [controller.departure comeBack];
        [controller.buttonController fadeBackIn];
    });
}

@end

// Shows the Home button in apps zContainer runs itself, once Settings >
// Appearance turns it on for apps, which it isn't until then, unless the app's
// settings turn it off. Classic and LiveProcess guests alike: lcGuestAppId
// is set for both before TweakLoader loads, and it alone keeps the button
// out of zContainer's own screens, which have no app chosen and draw their
// own Home button. The switch lives in the shared (app group) defaults so
// guests can read what Settings wrote; builds before it moved there wrote
// the host's standard defaults, which are read as a fallback until the
// shared value exists.
//
// SideStore always keeps its button (2.0.0.9): the switch governs
// the desktop, Settings and other apps, but SideStore needs the
// exit path regardless — without the button there is no way back
// from it. The per-app hide flag still applies. The one exception
// is SideStore in a multitasking window (2.0.0.75): the window's
// own controls and the dock are the way back there, so the button
// only floats over the signing UI. Classic (single-window)
// SideStore keeps it, as does every other guest either way.
__attribute__((constructor))
static void LCHomeButtonInit(void) {
    if (!NSUserDefaults.lcGuestAppId) {
        return;
    }
    BOOL isSideStore = NSUserDefaults.isSideStore ||
        [NSUserDefaults.lcGuestAppId isEqualToString:@"builtinSideStore"] ||
        [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.SideStore.SideStore"];
    // Multitasking guests run in a LiveProcess; classic guests
    // take over the host process. That is the whole signal.
    // Multitask guests never show it (2.0.0.106,
    // Jonny): the dock is the way back there. Single-
    // window guests follow the switch below, except
    // SideStore, which always keeps its button.
    if (NSUserDefaults.isLiveProcess) {
        return;
    }
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    BOOL showsButton = isSideStore ||
        ([shared objectForKey:@"LCShowHomeButtonInApps"]
            ? [shared boolForKey:@"LCShowHomeButtonInApps"]
            : [NSUserDefaults.lcUserDefaults boolForKey:@"LCShowHomeButtonInApps"]);
    if (!showsButton) {
        return;
    }
    if ([NSUserDefaults.guestAppInfo[@"hideHomeButton"] boolValue]) {
        return;
    }
    [LCHomeButtonController.sharedController start];
}
