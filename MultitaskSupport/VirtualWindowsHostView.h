//
//  VirtualWindowsHostView.h
//  LiveContainer
//
//  Created by Duy Tran on 22/2/26.
//
@import UIKit;

/// Posted as a touch begins outside every window, on what's under them, so
/// the windows close their window controls, as iPadOS's close when something
/// else is touched.
extern NSNotificationName const LCVirtualWindowsTouchedOutsideNotification;

/// Posted when the set of windows changes — one added, removed, or raised,
/// or the host laid out at a new size — so the wallpaper's coverage check
/// can re-read how much of the desktop the windows cover without polling.
extern NSNotificationName const LCVirtualWindowsChangedNotification;

API_AVAILABLE(ios(16.0))
@interface VirtualWindowsHostView: UIView
@property(nonatomic) BOOL shouldForwardTapAction;
- (BOOL)handleStatusBarTapAction:(UIAction *)action;
/// Brings a window to the front for a touch on it. Unlike
/// bringSubviewToFront:, which the multitask dock uses, it leaves a
/// tucked-away window where it is.
- (void)raiseSubview:(UIView *)view;
@end
