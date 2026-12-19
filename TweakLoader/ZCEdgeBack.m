// ZCEdgeBack — edge swipe back inside guests (2.0.0.29, P2 guest side).
//
// Both screen edges act as Back, the way Android's edge gestures do:
// the edge the system already pops from keeps the system's own
// interactive pop (this component only watches), the opposite edge
// gets a mirror of that pop — a UIScreenEdgePanGestureRecognizer
// wired to the navigation controller's own interactive-pop targets,
// so UIKit scrubs and settles the transition exactly as it does for
// the built-in gesture. When the guest has nothing to pop, a
// committed swipe dismisses a presented screen, or, at the root,
// asks zContainer to minimize the guest (the Home button's goHome
// channel). Exactly one action per committed swipe; anything the
// detection below can't settle conclusively does nothing.
//
// Commit rule (MiYou's, device-proven): on release, inward
// translation past 15pt commits; dragging back under it cancels.
// No velocity rule, no on-screen animation of our own.
//
// Switches: the host pref "zc.edgeBack.enabled" in the shared
// (app group) defaults, on unless set off, read fresh at every
// decision so toggling takes effect without restarting the guest;
// the per-app "disableEdgeBack" flag in the app's LCAppInfo, beside
// hideHomeButton. SideStore is exempt entirely: it keeps the
// standalone behavior Jonny settled on 2026-12-18, and nothing here
// goes near the signing chain.

@import UIKit;
#import "LCSharedUtils.h"
#import "../LiveContainer/utils.h"
#import "HomeButton/LCAppDeparture.h"
#include <dlfcn.h>
#include <objc/runtime.h>
#include <notify.h>

// Inward travel on release that commits a discrete edge swipe.
static const CGFloat ZCEdgeBackCommitDistance = 15.0;
// Window chrome in multitasking (LiveProcess) guests: the title bar
// the host drags by, and the resize handle's grab zone in the
// bottom-right corner (44pt handle + 24pt grab). Edge swipes
// starting there belong to the window, not to Back.
static const CGFloat ZCEdgeBackTitleBarHeight = 44.0;
static const CGFloat ZCEdgeBackResizeZone = 68.0;
// How long to wait for zContainer to answer a minimize before
// giving the guest its foreground back (the Home button's timeout).
static const NSTimeInterval ZCEdgeBackLeaveTimeout = 4;
// The Home button opens zContainer this long after the background
// turn in classic guests, so the open roundtrip itself gives the
// app's save work its turn.
static const NSTimeInterval ZCEdgeBackClassicOpenDelay = 0.15;

static void ZCEdgeBackLog(NSString *message) {
    void (*logFn)(NSString *) = dlsym(RTLD_DEFAULT, "ZCWriteDiagnosticLog");
    if (logFn) {
        logFn([@"edge-back: " stringByAppendingString:message]);
    } else {
        NSLog(@"[ZCEdgeBack] %@", message);
    }
}

// The host switch, read at decision time: absent means on. The
// per-app flag wins over it, as hideHomeButton wins over the Home
// button's switch.
static BOOL ZCEdgeBackEnabled(void) {
    if ([NSUserDefaults.guestAppInfo[@"disableEdgeBack"] boolValue]) {
        return NO;
    }
    id value = [NSUserDefaults.lcSharedDefaults objectForKey:@"zc.edgeBack.enabled"];
    return value ? [value boolValue] : YES;
}

// What one resolution of the guest's screen stack settled. A
// resolution that can't name the top screen, or finds a transition
// already running, is inconclusive and commits nothing.
@interface ZCEdgeBackResolution : NSObject
@property (nonatomic) BOOL conclusive;
@property (nonatomic) BOOL canPop;          // a navigation stack with somewhere to go back to
@property (nonatomic) BOOL popEnabled;      // the guest left its interactive pop on
@property (nonatomic) BOOL mirrorActive;    // our mirror recognizer drives the pop
@property (nonatomic) UIRectEdge popEdge;   // the edge the system's pop uses (right in RTL)
@property (nonatomic, nullable) UINavigationController *navigationController;
@property (nonatomic, nullable) UIViewController *presentedTop; // topmost presented screen, if any
@end

@implementation ZCEdgeBackResolution
@end

// Per-recognizer memory of the resolution taken when the touch
// began: whether the guest could pop then decides who owns the
// swipe, so a pop the system completes mid-gesture can't be
// mistaken for reaching the root.
@interface ZCEdgeBackTouchState : NSObject
@property (nonatomic) ZCEdgeBackResolution *resolution;
@end

@implementation ZCEdgeBackTouchState
@end

static char ZCEdgeBackMirrorKey;
static char ZCEdgeBackMirrorSignatureKey;
static char ZCEdgeBackWindowInstalledKey;
static char ZCEdgeBackTouchStateKey;

@interface ZCEdgeBackController : NSObject <UIGestureRecognizerDelegate>
@property (class, nonatomic, readonly) ZCEdgeBackController *sharedController;
@property (nonatomic) LCAppDeparture *departure;
@property (nonatomic) BOOL isLeaving;
@property (nonatomic) BOOL goHomeAcknowledged;
- (void)start;
- (void)installMirrorOnNavigationController:(UINavigationController *)navigationController;
@end

// The interactive pop's target/action pairs, read from the
// recognizer's private target list. Returns nil when they can't be
// read, so the caller can fall back to a discrete pop.
static NSArray<NSArray *> *ZCEdgeBackPopTargets(UIGestureRecognizer *popRecognizer) {
    @try {
        id targets = [popRecognizer valueForKey:@"_targets"];
        if (![targets isKindOfClass:NSArray.class]) {
            return nil;
        }
        NSMutableArray<NSArray *> *pairs = [NSMutableArray array];
        for (id target in (NSArray *)targets) {
            Ivar targetIvar = class_getInstanceVariable([target class], "_target");
            Ivar actionIvar = class_getInstanceVariable([target class], "_action");
            if (!targetIvar || !actionIvar) {
                continue;
            }
            id receiver = object_getIvar(target, targetIvar);
            SEL action = (SEL)(uintptr_t)object_getIvar(target, actionIvar);
            if (receiver && action) {
                [pairs addObject:@[receiver, NSStringFromSelector(action)]];
            }
        }
        return pairs.count ? pairs : nil;
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"pop targets unreadable: %@", exception.reason ?: @"unknown"]);
        return nil;
    }
}

static NSString *ZCEdgeBackTargetsSignature(NSArray<NSArray *> *pairs) {
    NSMutableString *signature = [NSMutableString string];
    for (NSArray *pair in pairs) {
        [signature appendFormat:@"%p:%@;", pair[0], pair[1]];
    }
    return signature;
}

@implementation ZCEdgeBackController

+ (ZCEdgeBackController *)sharedController {
    static ZCEdgeBackController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        controller = [[ZCEdgeBackController alloc] init];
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

static void ZCEdgeBackGoHomeAck(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    ZCEdgeBackController *controller = (__bridge ZCEdgeBackController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        controller.goHomeAcknowledged = YES;
        controller.isLeaving = NO;
    });
}

- (void)start {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(sweepWindows) name:UIWindowDidBecomeVisibleNotification object:nil];
    [center addObserver:self selector:@selector(sweepWindows) name:UISceneDidActivateNotification object:nil];
    [center addObserver:self selector:@selector(sweepWindows) name:UIApplicationDidBecomeActiveNotification object:nil];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    (__bridge void *)self,
                                    ZCEdgeBackGoHomeAck,
                                    CFSTR("com.kdt.livecontainer.goHomeAck"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    dispatch_async(dispatch_get_main_queue(), ^{
        [self sweepWindows];
    });
    ZCEdgeBackLog([NSString stringWithFormat:@"started (enabled=%d, liveProcess=%d)",
                   ZCEdgeBackEnabled(), NSUserDefaults.isLiveProcess]);
}

#pragma mark - Mirror pop

// Gives the navigation controller a second edge recognizer, on the
// edge opposite its own pop, wired to the same targets so UIKit
// runs the interactive transition. Rebuilt whenever the pop's
// targets change; left alone while they hold. When the targets
// can't be copied the mirror stays out and the window observer
// falls back to a discrete pop on that edge.
- (void)installMirrorOnNavigationController:(UINavigationController *)navigationController {
    @try {
        UIScreenEdgePanGestureRecognizer *popRecognizer =
            (UIScreenEdgePanGestureRecognizer *)navigationController.interactivePopGestureRecognizer;
        if (!popRecognizer) {
            return;
        }
        UIRectEdge mirrorEdge = (popRecognizer.edges & UIRectEdgeRight) ? UIRectEdgeLeft : UIRectEdgeRight;
        NSArray<NSArray *> *pairs = ZCEdgeBackPopTargets(popRecognizer);
        if (!pairs) {
            // The handler the pop recognizer normally drives, named
            // directly: still UIKit's transition, still scrubbed.
            if ([navigationController respondsToSelector:@selector(handleNavigationTransition:)]) {
                pairs = @[@[navigationController, @"handleNavigationTransition:"]];
            } else {
                return;
            }
        }
        NSString *signature = ZCEdgeBackTargetsSignature(pairs);
        UIScreenEdgePanGestureRecognizer *existing =
            objc_getAssociatedObject(navigationController, &ZCEdgeBackMirrorKey);
        NSString *existingSignature =
            objc_getAssociatedObject(navigationController, &ZCEdgeBackMirrorSignatureKey);
        UIView *hostView = popRecognizer.view ?: navigationController.view;
        if (existing && existing.view == hostView && existing.edges == mirrorEdge &&
            [existingSignature isEqualToString:signature]) {
            return;
        }
        [existing.view removeGestureRecognizer:existing];
        UIScreenEdgePanGestureRecognizer *mirror =
            [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:pairs[0][0]
                                                              action:NSSelectorFromString(pairs[0][1])];
        for (NSUInteger i = 1; i < pairs.count; i++) {
            [mirror addTarget:pairs[i][0] action:NSSelectorFromString(pairs[i][1])];
        }
        mirror.edges = mirrorEdge;
        mirror.delegate = self;
        mirror.name = @"zc.edgeBack.mirror";
        [hostView addGestureRecognizer:mirror];
        objc_setAssociatedObject(navigationController, &ZCEdgeBackMirrorKey, mirror,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(navigationController, &ZCEdgeBackMirrorSignatureKey, signature,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        ZCEdgeBackLog([NSString stringWithFormat:@"mirror installed on %@ (edge=%lu)",
                       NSStringFromClass(navigationController.class), (unsigned long)mirrorEdge]);
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"mirror install failed: %@", exception.reason ?: @"unknown"]);
    }
}

#pragma mark - Window observers

// Both edges watched on every app window. The observers never take
// touches away from the guest (cancelsTouchesInView off, simultaneous
// with the system's pop): they only act when the guest had nothing
// to pop. Windows at status-bar level and above (keyboard, alerts
// the system owns) are left alone.
- (void)sweepWindows {
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) {
                continue;
            }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (![windowScene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) {
                continue;
            }
            for (UIWindow *window in windowScene.windows) {
                if (window.windowLevel >= UIWindowLevelStatusBar) {
                    continue;
                }
                if (objc_getAssociatedObject(window, &ZCEdgeBackWindowInstalledKey)) {
                    continue;
                }
                objc_setAssociatedObject(window, &ZCEdgeBackWindowInstalledKey, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                for (NSNumber *edgeNumber in @[@(UIRectEdgeLeft), @(UIRectEdgeRight)]) {
                    UIScreenEdgePanGestureRecognizer *observer =
                        [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(edgeObserverFired:)];
                    observer.edges = edgeNumber.unsignedIntegerValue;
                    observer.delegate = self;
                    observer.cancelsTouchesInView = NO;
                    observer.delaysTouchesBegan = NO;
                    observer.delaysTouchesEnded = NO;
                    observer.name = edgeNumber.unsignedIntegerValue == UIRectEdgeLeft
                        ? @"zc.edgeBack.left" : @"zc.edgeBack.right";
                    [window addGestureRecognizer:observer];
                }
            }
        }
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"window sweep failed: %@", exception.reason ?: @"unknown"]);
    }
}

#pragma mark - Resolution

// Walks from the window's root to the screen actually showing:
// through presented screens, navigation stacks and tab selections.
// Anything it can't name, or a transition already in flight, makes
// the resolution inconclusive.
- (ZCEdgeBackResolution *)resolveInWindow:(UIWindow *)window {
    ZCEdgeBackResolution *resolution = [[ZCEdgeBackResolution alloc] init];
    resolution.popEdge = UIRectEdgeLeft;
    UIViewController *top = window.rootViewController;
    if (!top) {
        return resolution;
    }
    UIViewController *presentedTop = nil;
    for (NSUInteger depth = 0; depth < 32; depth++) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
            presentedTop = top;
            continue;
        }
        if ([top isKindOfClass:UINavigationController.class]) {
            UIViewController *stackTop = [(UINavigationController *)top topViewController];
            if (!stackTop) {
                return resolution;
            }
            top = stackTop;
            continue;
        }
        if ([top isKindOfClass:UITabBarController.class]) {
            UIViewController *selected = [(UITabBarController *)top selectedViewController];
            if (!selected) {
                return resolution;
            }
            top = selected;
            continue;
        }
        if ([top isKindOfClass:UISplitViewController.class]) {
            // Back belongs to the detail column's stack.
            UIViewController *detail = [(UISplitViewController *)top viewControllers].lastObject;
            if (!detail) {
                return resolution;
            }
            top = detail;
            continue;
        }
        break;
    }
    if (!top.viewLoaded || top.view.window != window ||
        top.isBeingPresented || top.isBeingDismissed ||
        top.transitionCoordinator) {
        return resolution;
    }
    UINavigationController *navigationController = top.navigationController;
    if (!navigationController) {
        // A container that embeds its navigation stack as a child
        // instead of living inside one: take the visible child
        // stack, one level down, rather than call this the root.
        for (UIViewController *child in top.childViewControllers) {
            if ([child isKindOfClass:UINavigationController.class] &&
                child.viewLoaded && child.view.window == window) {
                navigationController = (UINavigationController *)child;
                break;
            }
        }
    }
    if (navigationController && navigationController.transitionCoordinator) {
        return resolution;
    }
    resolution.conclusive = YES;
    resolution.navigationController = navigationController;
    resolution.presentedTop = presentedTop;
    if (navigationController) {
        UIScreenEdgePanGestureRecognizer *popRecognizer =
            (UIScreenEdgePanGestureRecognizer *)navigationController.interactivePopGestureRecognizer;
        resolution.canPop = navigationController.viewControllers.count > 1;
        resolution.popEnabled = popRecognizer ? popRecognizer.enabled : NO;
        if (popRecognizer && (popRecognizer.edges & UIRectEdgeRight)) {
            resolution.popEdge = UIRectEdgeRight;
        }
        resolution.mirrorActive =
            objc_getAssociatedObject(navigationController, &ZCEdgeBackMirrorKey) != nil;
    }
    return resolution;
}

#pragma mark - Touch gating

// Whether the touch starts where Back may claim it: not on the
// window's own chrome in multitasking guests, and not on the side
// the Home indicator occupies in landscape, where the system
// gesture lives.
- (BOOL)touchMayBeginBack:(UITouch *)touch edge:(UIRectEdge)edge window:(UIWindow *)window {
    UIInterfaceOrientation orientation = window.windowScene.interfaceOrientation;
    if (orientation == UIInterfaceOrientationLandscapeLeft && edge == UIRectEdgeRight) {
        return NO;
    }
    if (orientation == UIInterfaceOrientationLandscapeRight && edge == UIRectEdgeLeft) {
        return NO;
    }
    if (!NSUserDefaults.isLiveProcess) {
        return YES;
    }
    CGPoint location = [touch locationInView:window];
    if (location.y < ZCEdgeBackTitleBarHeight) {
        return NO;
    }
    CGSize size = window.bounds.size;
    if (edge == UIRectEdgeRight &&
        location.x > size.width - ZCEdgeBackResizeZone &&
        location.y > size.height - ZCEdgeBackResizeZone) {
        return NO;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    @try {
        if (!ZCEdgeBackEnabled()) {
            return NO;
        }
        UIView *view = gestureRecognizer.view;
        UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
        if (!window) {
            return NO;
        }
        UIRectEdge edge = [(UIScreenEdgePanGestureRecognizer *)gestureRecognizer edges];
        if (![self touchMayBeginBack:touch edge:edge window:window]) {
            return NO;
        }
        ZCEdgeBackResolution *resolution = [self resolveInWindow:window];
        ZCEdgeBackTouchState *state = [[ZCEdgeBackTouchState alloc] init];
        state.resolution = resolution;
        objc_setAssociatedObject(gestureRecognizer, &ZCEdgeBackTouchStateKey, state,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BOOL isMirror = [gestureRecognizer.name isEqualToString:@"zc.edgeBack.mirror"];
        if (isMirror) {
            // The mirror only ever drives a pop the guest itself
            // allows: a stack to pop, its own pop left enabled.
            return resolution.conclusive && resolution.canPop && resolution.popEnabled;
        }
        if (edge != resolution.popEdge && resolution.conclusive && resolution.canPop &&
            resolution.popEnabled && resolution.mirrorActive) {
            // The mirror owns this swipe; the observer stays out so
            // the pop can't fire twice.
            return NO;
        }
        return YES;
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"touch gate failed: %@", exception.reason ?: @"unknown"]);
        return NO;
    }
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (!ZCEdgeBackEnabled()) {
        return NO;
    }
    if ([gestureRecognizer.name isEqualToString:@"zc.edgeBack.mirror"]) {
        ZCEdgeBackTouchState *state = objc_getAssociatedObject(gestureRecognizer, &ZCEdgeBackTouchStateKey);
        ZCEdgeBackResolution *resolution = state.resolution;
        return resolution && resolution.conclusive && resolution.canPop && resolution.popEnabled;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // Observers track alongside the system's own pop so the swipe
    // is still measured when the pop runs; against everything else
    // the edge pan keeps the precedence the system pop has.
    if ([gestureRecognizer.name hasPrefix:@"zc.edgeBack."] &&
        ![gestureRecognizer.name isEqualToString:@"zc.edgeBack.mirror"]) {
        UIView *view = gestureRecognizer.view;
        UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
        ZCEdgeBackResolution *resolution = window ? [self resolveInWindow:window] : nil;
        UIGestureRecognizer *popRecognizer =
            resolution.navigationController.interactivePopGestureRecognizer;
        return otherGestureRecognizer == popRecognizer;
    }
    return NO;
}

#pragma mark - Commit

- (void)edgeObserverFired:(UIScreenEdgePanGestureRecognizer *)gestureRecognizer {
    @try {
        if (gestureRecognizer.state != UIGestureRecognizerStateEnded) {
            return;
        }
        if (!ZCEdgeBackEnabled()) {
            return;
        }
        UIView *view = gestureRecognizer.view;
        UIWindow *window = [view isKindOfClass:UIWindow.class] ? (UIWindow *)view : view.window;
        if (!window) {
            return;
        }
        CGPoint translation = [gestureRecognizer translationInView:window];
        CGFloat inward = gestureRecognizer.edges == UIRectEdgeLeft ? translation.x : -translation.x;
        if (inward <= ZCEdgeBackCommitDistance) {
            return;
        }
        ZCEdgeBackTouchState *state = objc_getAssociatedObject(gestureRecognizer, &ZCEdgeBackTouchStateKey);
        ZCEdgeBackResolution *atTouch = state.resolution;
        if (!atTouch || !atTouch.conclusive) {
            ZCEdgeBackLog(@"commit skipped: stack at touch begin inconclusive");
            return;
        }
        if (atTouch.canPop) {
            // The guest could pop when the swipe began: the system's
            // pop (its own edge) or the mirror (the other) owned it,
            // finished or cancelled. Either way this observer does
            // nothing — except when the mirror couldn't be built,
            // where the pop happens here, once, on release.
            BOOL mirrorEdge = gestureRecognizer.edges != atTouch.popEdge;
            if (mirrorEdge && !atTouch.mirrorActive && atTouch.popEnabled) {
                ZCEdgeBackResolution *now = [self resolveInWindow:window];
                if (now.conclusive && now.canPop && now.popEnabled && !now.mirrorActive) {
                    ZCEdgeBackLog(@"commit: discrete pop (no mirror)");
                    [now.navigationController popViewControllerAnimated:YES];
                }
            }
            return;
        }
        // Nothing to pop when the swipe began. Confirm it still
        // holds — a push mid-swipe hands the screen back to the
        // guest — then dismiss a presented screen, or minimize.
        ZCEdgeBackResolution *now = [self resolveInWindow:window];
        if (!now.conclusive || now.canPop) {
            ZCEdgeBackLog(@"commit skipped: stack changed or inconclusive at release");
            return;
        }
        if (now.presentedTop) {
            ZCEdgeBackLog([NSString stringWithFormat:@"commit: dismiss %@",
                           NSStringFromClass(now.presentedTop.class)]);
            [now.presentedTop dismissViewControllerAnimated:YES completion:nil];
            return;
        }
        ZCEdgeBackLog(@"commit: minimize at root");
        [self minimizeGuest];
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"commit failed: %@", exception.reason ?: @"unknown"]);
    }
}

#pragma mark - Minimize

// The Home button's way back to zContainer, without the button:
// the app is told it is leaving so it can save, then a multitasking
// guest asks the host to minimize its windows (goHome, answered by
// goHomeAck) and a classic guest opens zContainer with no app
// chosen. An unanswered leave gives the app its foreground back.
- (void)minimizeGuest {
    if (self.isLeaving) {
        return;
    }
    self.isLeaving = YES;
    self.goHomeAcknowledged = NO;
    [self.departure leave];
    if (NSUserDefaults.isLiveProcess) {
        notify_post("com.kdt.livecontainer.goHome");
    } else {
        NSUserDefaults *defaults = NSUserDefaults.lcUserDefaults;
        [defaults removeObjectForKey:@"selected"];
        [defaults removeObjectForKey:@"selectedContainer"];
        [defaults synchronize];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ZCEdgeBackClassicOpenDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            Class sharedUtils = NSClassFromString(@"LCSharedUtils");
            if ([sharedUtils respondsToSelector:@selector(launchToGuestAppWithClassicMode:)]) {
                @try {
                    [sharedUtils launchToGuestAppWithClassicMode:0];
                } @catch (NSException *exception) {
                    ZCEdgeBackLog([NSString stringWithFormat:@"zContainer couldn't open: %@",
                                   exception.reason ?: @"unknown"]);
                }
            }
        });
    }
    __weak ZCEdgeBackController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ZCEdgeBackLeaveTimeout * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ZCEdgeBackController *controller = weakSelf;
        if (!controller) {
            return;
        }
        controller.isLeaving = NO;
        if (controller.goHomeAcknowledged) {
            return;
        }
        ZCEdgeBackLog(@"minimize unanswered: guest comes back");
        [controller.departure comeBack];
    });
}

@end

#pragma mark - Install points

@implementation UINavigationController (ZCEdgeBack)

- (void)zcEdgeBack_viewDidLoad {
    [self zcEdgeBack_viewDidLoad];
    [ZCEdgeBackController.sharedController installMirrorOnNavigationController:self];
}

- (void)zcEdgeBack_viewWillAppear:(BOOL)animated {
    [self zcEdgeBack_viewWillAppear:animated];
    [ZCEdgeBackController.sharedController installMirrorOnNavigationController:self];
}

@end

static void ZCEdgeBackSwizzle(Class cls, SEL original, SEL replacement) {
    Method originalMethod = class_getInstanceMethod(cls, original);
    Method replacementMethod = class_getInstanceMethod(cls, replacement);
    if (originalMethod && replacementMethod) {
        method_exchangeImplementations(originalMethod, replacementMethod);
    }
}

__attribute__((constructor))
static void ZCEdgeBackInit(void) {
    @try {
        if (!NSUserDefaults.lcGuestAppId) {
            return;
        }
        // SideStore keeps its standalone behavior (Jonny, 2026-12-18):
        // no edge back, no exceptions, signing chain untouched.
        BOOL isSideStore = NSUserDefaults.isSideStore ||
            [NSUserDefaults.lcGuestAppId isEqualToString:@"builtinSideStore"] ||
            [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.SideStore.SideStore"];
        if (isSideStore) {
            return;
        }
        if ([NSUserDefaults.guestAppInfo[@"disableEdgeBack"] boolValue]) {
            ZCEdgeBackLog(@"disabled for this app (disableEdgeBack)");
            return;
        }
        ZCEdgeBackSwizzle(UINavigationController.class, @selector(viewDidLoad),
                          @selector(zcEdgeBack_viewDidLoad));
        ZCEdgeBackSwizzle(UINavigationController.class, @selector(viewWillAppear:),
                          @selector(zcEdgeBack_viewWillAppear:));
        [ZCEdgeBackController.sharedController start];
    } @catch (NSException *exception) {
        ZCEdgeBackLog([NSString stringWithFormat:@"init failed: %@", exception.reason ?: @"unknown"]);
    }
}
