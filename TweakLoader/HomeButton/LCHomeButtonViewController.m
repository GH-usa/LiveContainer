#import "LCHomeButtonViewController.h"
#import "LCHomeButtonPlacement.h"
#import "LCHomeButtonView.h"
#import <objc/message.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// One line in ZCSS.log when the default wallpaper can't load
// (2.0.0.73): the launch covers in LCBootstrap log the same
// way, so a cover that falls back to the system background
// names its cause in the one log file.
static void LCHomeButtonLogWallpaperFailure(NSString *path, NSString *name, NSString *bundlePath) {
    NSString *message = path.length
        ? [NSString stringWithFormat:@"[ZC] home button cover: default wallpaper load failed: %@ did not decode", path]
        : [NSString stringWithFormat:@"[ZC] home button cover: default wallpaper load failed: %@.heic not found in bundle %@", name, bundlePath ?: NSBundle.mainBundle.bundlePath];
    NSLog(@"%@", message);
    const char *home = getenv("LC_HOME_PATH");
    if (!home) {
        return;
    }
    NSString *logPath = [NSString stringWithFormat:@"%s/Documents/Logs/ZCSS.log", home];
    int fd = open(logPath.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd < 0) {
        return;
    }
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [formatter stringFromDate:[NSDate date]], message];
    const char *bytes = line.UTF8String;
    if (bytes) {
        write(fd, bytes, strlen(bytes));
    }
    close(fd);
}

// The space between the button and the edges of the screen's safe area.
static const CGFloat LCHomeButtonEdgeMargin = 6;
// How long the button stays on screen after the last touch before it
// hides itself; touching the screen brings it back.
static const NSTimeInterval LCHomeButtonHideDelay = 5;
// How far a flung button carries on, in seconds of its speed when let go.
static const CGFloat LCHomeButtonFlingCarry = 0.12;

@interface LCHomeButtonViewController ()
@property (nonatomic) LCHomeButtonView *button;
// Where the button was moved to, or nil while it rests in its first place,
// which follows an iPad as it's turned.
@property (nonatomic, nullable) LCHomeButtonPlacement *placement;
// The cover view over the app while zContainer opens.
@property (nonatomic, nullable) UIView *cover;
@property (nonatomic) BOOL isDragging;
@property (nonatomic) BOOL suppressNextPress;
@property (nonatomic, nullable) dispatch_block_t pendingPress;
// Where the finger holds the button, from the button's center.
@property (nonatomic) CGPoint dragOffset;
// Counts touches, so a dimming planned before the last touch doesn't happen.
@property (nonatomic) NSUInteger dimmingGeneration;
@end

@implementation LCHomeButtonViewController

- (void)loadView {
    UIView *view = [[UIView alloc] init];
    view.backgroundColor = UIColor.clearColor;
    self.view = view;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.placement = [LCHomeButtonPlacement savedPlacement];

    LCHomeButtonView *button = [[LCHomeButtonView alloc] initWithFrame:CGRectZero];
    [button addTarget:self action:@selector(buttonTouchedDown) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(buttonPressed) forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:self action:@selector(buttonLetGo) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [button addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(buttonDragged:)]];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(buttonLongPressed:)];
    longPress.minimumPressDuration = 0.5;
    [button addGestureRecognizer:longPress];
    [self.view addSubview:button];
    self.button = button;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // The button may have been moved on another surface while
    // this guest was covered; the shared placement wins on every
    // appearance (2.0.0.9).
    if (!self.isDragging) {
        LCHomeButtonPlacement *saved = [LCHomeButtonPlacement savedPlacement];
        if (saved) {
            self.placement = saved;
        }
        [self.view setNeedsLayout];
    }
    [self dimSoon];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!self.isDragging) {
        self.button.center = [self.currentPlacement centerInArea:self.restingArea];
    }
}

// Turning an iPad all the way round keeps the view's size, so it isn't laid
// out again on its own, but the first place moves to the other side.
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    } completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        [self.view setNeedsLayout];
    }];
}

// Where the button rests: where it was moved to, or else its first place,
// which on an iPad is beside the iPad's Home button as it's turned now.
- (LCHomeButtonPlacement *)currentPlacement {
    return self.placement ?: [LCHomeButtonPlacement firstPlacementForInterfaceOrientation:self.currentInterfaceOrientation];
}

// Which way the screen shows the app now.
- (UIInterfaceOrientation)currentInterfaceOrientation {
    UIWindowScene *scene = self.view.window.windowScene;
    if (!scene) {
        return UIInterfaceOrientationPortrait;
    }
    if (@available(iOS 16.0, *)) {
        return scene.effectiveGeometry.interfaceOrientation;
    }
    return scene.interfaceOrientation;
}

// The area the button's center rests in: the one area every
// surface computes (2.0.0.9) — the button's reach inset on the
// sides, from the safe-area top, stopping the host-published
// clearance short of the bottom, so the same placement lands on
// the same screen point here, on the desktop and in Settings.
- (CGRect)restingArea {
    CGFloat inset = LCHomeButtonView.diameter / 2 + LCHomeButtonEdgeMargin;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGSize size = self.view.bounds.size;
    CGFloat top = safe.top + inset;
    CGFloat bottom = size.height - [LCHomeButtonPlacement bottomClearanceWithSafeBottom:safe.bottom];
    CGRect area = CGRectMake(inset, top, MAX(size.width - inset * 2, 0), MAX(bottom - top, 0));
    if (CGRectIsNull(area) || CGRectIsEmpty(area)) {
        return CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 0, 0);
    }
    return area;
}

#pragma mark Touches

- (void)buttonTouchedDown {
    [self brighten];
}

- (void)buttonLetGo {
    [self dimSoon];
}

- (void)buttonLongPressed:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    if (self.pendingPress) { dispatch_block_cancel(self.pendingPress); self.pendingPress = nil; }
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (self.longPressHandler) {
        self.longPressHandler();
    }
}

- (void)buttonPressed {
    // A drag that ends on the button must not also count as a press
    // (2.0.0.6): the pan's end sets this, the press swallows it.
    if (self.suppressNextPress) {
        self.suppressNextPress = NO;
        [self dimSoon];
        return;
    }
    [self dimSoon];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    // Double tap opens the card switcher (2.0.0.106);
    // single waits 0.3s, as the dock home button's does.
    if (self.pendingPress) {
        dispatch_block_cancel(self.pendingPress);
        self.pendingPress = nil;
        if (self.doublePressHandler) self.doublePressHandler();
        return;
    }
    __weak __typeof__(self) weakSelf = self;
    dispatch_block_t work = dispatch_block_create(0, ^{
        weakSelf.pendingPress = nil;
        if (weakSelf.pressHandler) weakSelf.pressHandler();
    });
    self.pendingPress = work;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), work);
}

// Follows the finger, then lets the button settle against the edge nearest
// to where it was going when let go.
- (void)buttonDragged:(UIPanGestureRecognizer *)pan {
    CGPoint finger = [pan locationInView:self.view];
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            self.isDragging = YES;
            self.dragOffset = CGPointMake(self.button.center.x - finger.x, self.button.center.y - finger.y);
            [self brighten];
            break;
        case UIGestureRecognizerStateChanged: {
            CGFloat radius = LCHomeButtonView.diameter / 2;
            CGRect bounds = CGRectInset(self.view.bounds, radius, radius);
            CGFloat x = finger.x + self.dragOffset.x;
            CGFloat y = finger.y + self.dragOffset.y;
            self.button.center = CGPointMake(MIN(MAX(x, CGRectGetMinX(bounds)), CGRectGetMaxX(bounds)),
                                             MIN(MAX(y, CGRectGetMinY(bounds)), CGRectGetMaxY(bounds)));
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            self.isDragging = NO;
            self.suppressNextPress = YES;
            CGPoint velocity = [pan velocityInView:self.view];
            CGPoint heading = CGPointMake(self.button.center.x + velocity.x * LCHomeButtonFlingCarry,
                                          self.button.center.y + velocity.y * LCHomeButtonFlingCarry);
            CGRect area = self.restingArea;
            self.placement = [LCHomeButtonPlacement placementNearestToPoint:heading inArea:area];
            [self.placement save];
            CGPoint target = [self.placement centerInArea:area];
            [UIView animateWithDuration:0.45
                                  delay:0
                 usingSpringWithDamping:0.78
                  initialSpringVelocity:0
                                options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                self.button.center = target;
            } completion:nil];
            [self dimSoon];
            break;
        }
        default:
            break;
    }
}

#pragma mark Dimming

- (void)brighten {
    self.dimmingGeneration += 1;
    [UIView animateWithDuration:0.15
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self.button.alpha = 1;
    } completion:nil];
}

- (void)dimSoon {
    NSUInteger generation = ++self.dimmingGeneration;
    __weak LCHomeButtonViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LCHomeButtonHideDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LCHomeButtonViewController *controller = weakSelf;
        if (!controller || controller.dimmingGeneration != generation || controller.isDragging || controller.button.isTracking) {
            return;
        }
        [UIView animateWithDuration:0.3
                              delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            controller.button.alpha = 0;
        } completion:^(BOOL finished) {
            if (controller.dimmingGeneration == generation) {
                controller.button.hidden = YES;
            }
        }];
    });
}

// Brings the button back after it hid itself, and starts its hide
// countdown again. Called when a touch lands anywhere on screen.
- (void)showButton {
    if (self.cover) {
        return;
    }
    self.button.hidden = NO;
    [self brighten];
    [self dimSoon];
}

#pragma mark Going back to zContainer

- (void)fadeOutWithCompletion:(void (^)(void))completion {
    [self.cover removeFromSuperview];
    UIView *cover = [[UIView alloc] initWithFrame:self.view.bounds];
    cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    cover.backgroundColor = UIColor.blackColor;
    // Every exit lands on zContainer's desktop; covering with
    // the desktop snapshot the Home Screen saved before the
    // swap keeps the exit one fade from snapshot to desktop
    // (2.0.0.10). Without a snapshot that fits, the wallpaper
    // stands in, as before. The wallpaper image lives in the
    // host bundle: the main bundle is the guest's here, so
    // resolve the host's from LCSharedUtils' framework inside
    // the app bundle.
    {
        UIImage *image = nil;
        Class sharedUtilsClass = NSClassFromString(@"LCSharedUtils");
        NSString *groupID = sharedUtilsClass ? [sharedUtilsClass performSelector:@selector(appGroupID)] : nil;
        NSURL *groupURL = groupID.length ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
        if (groupURL) {
            NSData *metadataData = [NSData dataWithContentsOfFile:[groupURL.path stringByAppendingPathComponent:@"DesktopSnapshot.json"]];
            NSDictionary *metadata = metadataData ? [NSJSONSerialization JSONObjectWithData:metadataData options:0 error:nil] : nil;
            double width = [metadata[@"width"] doubleValue];
            double height = [metadata[@"height"] doubleValue];
            if (width > 0 && height > 0 && fabs(width - self.view.bounds.size.width) <= 1 && fabs(height - self.view.bounds.size.height) <= 1) {
                image = [UIImage imageWithContentsOfFile:[groupURL.path stringByAppendingPathComponent:@"DesktopSnapshot.png"]];
            }
        }
        if (!image) {
            // The default wallpaper by explicit bundle path
            // (2.0.0.73): since 2.0.0.72 it is a loose HEIC
            // at the host bundle root, which imageNamed:
            // does not resolve — in either bundle.
            NSString *name = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
                ? @"DefaultWallpaperPad" : @"DefaultWallpaperPhone";
            Class sharedUtils = NSClassFromString(@"LCSharedUtils");
            NSString *frameworkPath = sharedUtils ? [NSBundle bundleForClass:sharedUtils].bundlePath : nil;
            NSString *appPath = frameworkPath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            NSBundle *hostBundle = appPath.length ? [NSBundle bundleWithPath:appPath] : nil;
            NSString *wallpaperPath = [hostBundle pathForResource:name ofType:@"heic"]
                ?: [NSBundle.mainBundle pathForResource:name ofType:@"heic"];
            image = wallpaperPath.length ? [UIImage imageWithContentsOfFile:wallpaperPath] : nil;
            if (!image) {
                LCHomeButtonLogWallpaperFailure(wallpaperPath, name, hostBundle.bundlePath);
            }
        }
        if (!image) {
            // No snapshot and no wallpaper: the system
            // background, following light and dark, instead
            // of black (2.0.0.73).
            cover.backgroundColor = UIColor.systemBackgroundColor;
        }
        if (image) {
            UIImageView *wallpaper = [[UIImageView alloc] initWithImage:image];
            wallpaper.contentMode = UIViewContentModeScaleAspectFill;
            wallpaper.frame = cover.bounds;
            wallpaper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            wallpaper.clipsToBounds = YES;
            [cover addSubview:wallpaper];
        }
    }
    cover.alpha = 0;
    [self.view addSubview:cover];
    self.cover = cover;
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        cover.alpha = 1;
    } completion:^(BOOL finished) {
        completion();
    }];
}

- (void)fadeBackIn {
    UIView *cover = self.cover;
    self.cover = nil;
    [UIView animateWithDuration:0.25 animations:^{
        cover.alpha = 0;
    } completion:^(BOOL finished) {
        [cover removeFromSuperview];
    }];
    [self showButton];
}

#pragma mark Leaving the screen to the app

// The view controller of the app's main window that UIKit asks about the
// screen: the key window's (or else the first ordinary window's) root view
// controller, or the one it presents over everything.
- (nullable UIViewController *)appViewController {
    UIWindow *ownWindow = self.viewIfLoaded.window;
    UIWindow *appWindow = nil;
    for (UIWindow *window in ownWindow.windowScene.windows) {
        if (window == ownWindow || window.hidden || !window.rootViewController) {
            continue;
        }
        if (window.isKeyWindow) {
            appWindow = window;
            break;
        }
        if (!appWindow && window.windowLevel <= UIWindowLevelNormal) {
            appWindow = window;
        }
    }
    UIViewController *controller = appWindow.rootViewController;
    while (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) {
        controller = controller.presentedViewController;
    }
    return controller == self ? nil : controller;
}

// The view controller that decides the app's orientations, which UIKit finds
// with a private method of the root view controller when it has it.
- (nullable UIViewController *)appOrientationViewController {
    UIWindow *ownWindow = self.viewIfLoaded.window;
    UIViewController *controller = nil;
    for (UIWindow *window in ownWindow.windowScene.windows) {
        if (window != ownWindow && !window.hidden && window.isKeyWindow) {
            controller = window.rootViewController;
            break;
        }
    }
    if (!controller) {
        return self.appViewController;
    }
    SEL decider = NSSelectorFromString(@"_viewControllerForSupportedInterfaceOrientations");
    if ([controller respondsToSelector:decider]) {
        id found = ((id (*)(id, SEL))objc_msgSend)(controller, decider);
        if ([found isKindOfClass:UIViewController.class]) {
            controller = found;
        }
    }
    return controller == self ? nil : controller;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    UIInterfaceOrientationMask orientations = 0;
    @try {
        orientations = self.appOrientationViewController.supportedInterfaceOrientations;
    } @catch (NSException *exception) {
        orientations = 0;
    }
    // UIKit rejects an empty set of orientations.
    return orientations ?: UIInterfaceOrientationMaskAll;
}

- (UIViewController *)childViewControllerForStatusBarStyle {
    return self.appViewController;
}

- (UIViewController *)childViewControllerForStatusBarHidden {
    return self.appViewController;
}

- (UIViewController *)childViewControllerForHomeIndicatorAutoHidden {
    return self.appViewController;
}

- (UIViewController *)childViewControllerForScreenEdgesDeferringSystemGestures {
    return self.appViewController;
}

@end
