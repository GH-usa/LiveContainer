//
//  ShortcutOpen.m
//  LiveContainerSwiftUI
//

#import "ShortcutOpen.h"
#import "UIKitPrivate.h"
#import <objc/runtime.h>

// LSApplicationWorkspace lists the installed apps as proxies;
// only the bundle ID is read from them.
@interface LSApplicationWorkspace (ZCShortcut)
- (NSArray *)allInstalledApplications;
@end

@interface LSApplicationProxy : NSObject
- (NSString *)bundleIdentifier;
@end

@implementation ZCShortcutOpen

+ (LSApplicationWorkspace *)workspace {
    // Looked up by name, as LCSharedUtils does, so the class
    // needs no link-time symbol.
    Class workspaceClass = objc_lookUpClass("LSApplicationWorkspace");
    return workspaceClass ? [workspaceClass defaultWorkspace] : nil;
}

+ (void)openApplicationWithBundleIdentifier:(NSString *)bundleIdentifier
                                 completion:(void (^)(BOOL success))completion {
    LSApplicationWorkspace *workspace = [self workspace];
    if (!workspace || !bundleIdentifier.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(NO);
        });
        return;
    }
    Class configurationClass = objc_lookUpClass("_LSOpenConfiguration");
    _LSOpenConfiguration *configuration = configurationClass ? [[configurationClass alloc] init] : nil;
    [workspace openApplicationWithBundleIdentifier:bundleIdentifier
                                     configuration:configuration
                                 completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(success);
        });
    }];
}

+ (BOOL)isApplicationInstalledWithBundleIdentifier:(NSString *)bundleIdentifier {
    LSApplicationWorkspace *workspace = [self workspace];
    if (!workspace || !bundleIdentifier.length ||
        ![workspace respondsToSelector:@selector(allInstalledApplications)]) {
        return NO;
    }
    for (LSApplicationProxy *proxy in [workspace allInstalledApplications]) {
        if ([proxy.bundleIdentifier isEqualToString:bundleIdentifier]) {
            return YES;
        }
    }
    return NO;
}

@end
