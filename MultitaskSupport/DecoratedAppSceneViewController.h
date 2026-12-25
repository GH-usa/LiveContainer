#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

API_AVAILABLE(ios(16.0))
@interface DecoratedAppSceneViewController : UIViewController<AppSceneViewControllerDelegate>
@property(nonatomic) AppSceneViewController* appSceneVC;
@property(nonatomic) UIStackView *view;
@property(nonatomic) UINavigationBar *navigationBar;
@property(nonatomic) UINavigationItem *navigationItem;
@property(nonatomic) UIView *resizeHandle;
@property(nonatomic) UIView* contentView;

@property(nonatomic) BOOL isMaximized;
/// Whether the window fills a half of an iPhone's split screen.
@property(nonatomic, readonly) BOOL isPhoneSplit;
@property(nonatomic) CGFloat scaleRatio;
/// Whether the card switcher has borrowed this window. While it has, the
/// window's place on screen is the switcher's card to set, so scene
/// settings updates must not re-frame the window or move its safe area
/// until the switcher gives it back.
@property(nonatomic) BOOL switcherBorrowed;
/// The switcher gives the window back: frame management resumes and the
/// window settles at its own place again.
- (void)switcherDidRestore;
/// The container the window's app runs in.
@property(nonatomic, readonly) NSString *dataUUID;
/// Which half of the screen the window is snapped to (an LCWindowSnapSlot),
/// or none while it floats.
@property(nonatomic, readonly) NSInteger snapSlot;
/// Whether the window is tucked into the side of the screen, as macOS tucks
/// away Picture in Picture, with a tab at the edge that brings it back.
@property(nonatomic, readonly) BOOL isStashed;
/// Whether closing this window was asked for: its guest is ending and
/// the window is on its way out, so nothing may raise it again.
@property(nonatomic, readonly) BOOL isAppTerminationRequested;
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC;
/// Closes the window, ending its app, as its red dot does.
- (void)closeWindow;
/// Closes with no morph or snapshot (2.0.0.120):
/// close-all's background windows leave at once
/// under the front window's morph instead of
/// every window morphing/snapshotting together,
/// which flashed black over the desktop.
- (void)closeWindowInstant;
/// Toggles between full screen and a floating window, as its green
/// button does. The dock's split-screen long press un-maximizes a
/// window before snapping it into a half on iPad.
- (void)maximizeWindow;
- (void)minimizeWindow;
/// Minimizes into the dock with no shrink picture: the card
/// switcher already moved the windows itself, so switching
/// from a card must not stack the anchor animation on top
/// of the card's own expansion (2.0.0.97).
- (void)minimizeWindowWithoutAnimation;
/// Brings a minimized window back out of its anchor icon, the way it
/// went in.
- (void)restoreFromDock;
/// Shows the window where it stands, with no grow out of
/// its anchor icon: its card already expanded into place
/// (2.0.0.97).
- (void)restoreWithoutAnimation;
/// The same, over a given duration: switching from another window
/// grows faster so it covers that window sooner (2.0.0.96).
- (void)restoreFromDockWithDuration:(NSTimeInterval)duration;
- (void)minimizeWindowPiP;
- (void)unminimizeWindowPiP;
- (void)updateVerticalConstraints;
/// Re-asserts the scene's insets for the current layout,
/// so a host chrome change reaches the guest at once
/// instead of at the next resize (2.0.0.30).
- (void)refreshSceneInsets;
/// Shows the floating window controls of a full-screen window for a few
/// seconds; does nothing to a window that isn't full screen.
- (void)revealWindowControls;
/// Shows them for a status bar tap on its leading half, and says whether it
/// did, so the tap doesn't also scroll the app to the top.
- (BOOL)revealWindowControlsForStatusBarTap:(UIAction *)action;
/// Called by LCWindowSnapManager: the window moves into a half of the
/// screen, at `frame`.
- (void)didSnapToSlot:(NSInteger)slot frame:(CGRect)frame;
/// Called by LCWindowSnapManager: the window left its half and floats
/// again, back where it was before it snapped when `restoresFrame`.
- (void)didLeaveSnapRestoringFrame:(BOOL)restoresFrame;
/// Called by LCWindowSnapManager: the window is in the other half now, as
/// the halves swapped, or its half's corners turned with the screen.
- (void)didMoveToSnapSlot:(NSInteger)slot;
/// Called by LCWindowSnapManager on iPhone: the window fills a half of the
/// split screen, at `frame`, coming out of the dock if it was in it.
- (void)didEnterPhoneSplitSlot:(NSInteger)slot frame:(CGRect)frame;
/// Called by LCWindowSnapManager on iPhone: the window fills the screen
/// again, out of the split screen.
- (void)didLeavePhoneSplitAnimated:(BOOL)animated;
/// Brings a tucked-away window back onto the screen, against the side it
/// was tucked into.
- (void)unstashAnimated:(BOOL)animated;
/// Puts a tucked-away window against its side again, as when the screen
/// rotates.
- (void)restash;
@property(nonatomic, copy) void (^pidAvailableHandler)(NSNumber *pid, NSError *error);
@end

