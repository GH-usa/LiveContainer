//
//  ShortcutOpen.h
//  LiveContainerSwiftUI
//

#import <Foundation/Foundation.h>

/// Opening an app outside zContainer by its bundle ID, the
/// way the classic launch opens zContainer itself
/// (LCSharedUtils), for the built-in shortcuts.
@interface ZCShortcutOpen : NSObject

/// Opens the app with this bundle ID and reports on the main
/// queue whether it opened. An app that isn't installed
/// reports NO.
+ (void)openApplicationWithBundleIdentifier:(NSString *)bundleIdentifier
                                 completion:(void (^)(BOOL success))completion;

/// Whether an app with this bundle ID is installed.
+ (BOOL)isApplicationInstalledWithBundleIdentifier:(NSString *)bundleIdentifier;

@end
