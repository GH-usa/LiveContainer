//
//  main.m
//  LiveProcess
//
//  Created by Duy Tran on 3/5/25.
//

#import <dlfcn.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import "../LiveContainer/utils.h"
#import "../LiveContainer/Tweaks/Tweaks.h"
#import "../SideStoreSupport/XPCServer.h"

@interface LiveProcessHandler : NSObject<NSExtensionRequestHandling>
@end
@implementation LiveProcessHandler
static NSExtensionContext *extensionContext;
static NSDictionary *retrievedAppInfo;
+ (NSExtensionContext *)extensionContext {
    return extensionContext;
}

+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    extensionContext = context;
    retrievedAppInfo = [context.inputItems.firstObject userInfo];
    // Return control to LiveContainerMain
    CFRunLoopStop(CFRunLoopGetMain());
}
@end

extern int LiveContainerMain(int argc, char *argv[]);
static char **_envp, **_apple = NULL;
int LiveProcessMain(int argc, char *argv[]) {
    // Let NSExtensionContext initialize, once it's done it will call CFRunLoopStop
    CFRunLoopRun();
    // Ensure app info is delivered
    NSDictionary *appInfo = LiveProcessHandler.retrievedAppInfo;
    NSCAssert(appInfo, @"Failed to retrieve app info");
    
    // The home path and the security-scoped bookmarks resolve
    // before the custom payload branch: a payload (the built-in
    // JIT module) lives under the host's Documents/Tweaks, which
    // this extension process can only reach through the bookmarks
    // the host issued for it.
    setenv("LP_HOME_PATH", getenv("HOME"), 1);
    const char *overrideHomePath = [appInfo[@"lcHomePath"] fileSystemRepresentation];
    if(overrideHomePath) setenv("LC_HOME_PATH", overrideHomePath, 1);

    bool access = false;
    NSArray* bookmarks = appInfo[@"bookmarks"];
    NSMutableArray<NSURL *>* bookmarkedUrls = [NSMutableArray array];
    for(int i = 0; i < bookmarks.count; i++) {
        bool isStale = false;
        NSError* error = nil;
        NSURL *resolved = [NSURL URLByResolvingBookmarkData:bookmarks[i] options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        if (resolved) {
            [bookmarkedUrls addObject:resolved];
            access = [resolved startAccessingSecurityScopedResource];
        }
    }

    // Check if we received a request to execute a custom payload
    NSString *customPayloadDylib = appInfo[@"customPayloadDylib"];
    if(customPayloadDylib) {
        void *handle = dlopen(customPayloadDylib.fileSystemRepresentation, RTLD_LAZY);
        if (!handle) {
            // The appex sandbox refuses to mmap code out of
            // Documents whoever signed it (2.0.0.22): retry
            // with the same framework from the host bundle's
            // Frameworks/, which loads.
            NSArray<NSString *> *parts = customPayloadDylib.pathComponents;
            if (parts.count >= 2) {
                NSString *bundlePath = NSBundle.mainBundle.bundlePath;
                if ([bundlePath hasSuffix:@".appex"]) {
                    bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
                }
                NSString *bundledPayload = [[bundlePath stringByAppendingPathComponent:@"Frameworks"]
                    stringByAppendingPathComponent:[NSString pathWithComponents:@[parts[parts.count - 2], parts[parts.count - 1]]]];
                if (![bundledPayload isEqualToString:customPayloadDylib] &&
                    [NSFileManager.defaultManager fileExistsAtPath:bundledPayload]) {
                    NSLog(@"[ZC] custom payload dlopen failed at %@ (%s); retrying bundled %@", customPayloadDylib, dlerror() ?: "?", bundledPayload);
                    handle = dlopen(bundledPayload.fileSystemRepresentation, RTLD_LAZY);
                    if (handle) {
                        customPayloadDylib = bundledPayload;
                    }
                }
            }
        }
        NSString *customPayloadEntry = appInfo[@"customPayloadEntry"];
        int (*payloadEntry)(int, char **, char **, char **) = (handle && customPayloadEntry) ? dlsym(handle, customPayloadEntry.UTF8String) : NULL;
        if (!payloadEntry) {
            const char *dlError = dlerror();
            NSString *message = [NSString stringWithFormat:@"Failed to load custom payload at %@: %s", customPayloadDylib, dlError ?: "entry point missing"];
            NSLog(@"[ZC] %@", message);
            [LiveProcessHandler.extensionContext cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: message}]];
            return 1;
        }
        return payloadEntry(argc, argv, _envp, _apple);
    }

    NSLog(@"Retrieved app info: %@", appInfo);
    // Pass selected app info to user defaults
    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [lcUserDefaults setObject:appInfo[@"hostUrlScheme"] forKey:@"hostUrlScheme"];
    [lcUserDefaults setObject:appInfo[@"launchAppUrlScheme"] forKey:@"launchAppUrlScheme"];
    [lcUserDefaults setObject:appInfo[@"selected"] forKey:@"selected"];
    [lcUserDefaults setObject:appInfo[@"selectedContainer"] forKey:@"selectedContainer"];

    if ([appInfo[@"selected"] isEqualToString:@"builtinSideStore"]) {
        if(access && bookmarkedUrls.count > 0) {
            [lcUserDefaults setObject:bookmarkedUrls.firstObject.path forKey:@"specifiedSideStoreContainerPath"];
        }
        // No module preload here (2.0.0.20): the translator
        // decides at load time whether it is inside the
        // built-in SideStore, from the bootstrap's isSideStore
        // state, which LiveContainerMain has not set yet at
        // this point. Loading it here ran its constructor in
        // the wrong context and its hooks stayed inert for
        // the whole window session. The bootstrap loads the
        // global modules into the SideStore guest itself,
        // after that state is set (LCBootstrap.m).
        NSXPCListenerEndpoint* endpoint = appInfo[@"endpoint"];
        if(endpoint) {
            NSXPCConnection* connection = [[NSXPCConnection alloc] initWithListenerEndpoint:endpoint];
            connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshServer)];
            connection.interruptionHandler = ^{
                NSLog(@"[ZCSS] SideStore XPC interrupted");
            };
            [connection activate];
            NSObject<RefreshServer>* proxy = [connection remoteObjectProxy];
            LiveProcessSideStoreHandler.shared.server = proxy;
            LiveProcessSideStoreHandler.shared.connection = connection;
        }
    }

    return LiveContainerMain(argc, argv);
}

// this is our fake UIApplicationMain called from _xpc_objc_uimain (xpc_main)
__attribute__((visibility("default")))
int UIApplicationMain(int argc, char * argv[], NSString * principalClassName, NSString * delegateClassName) {
    return LiveProcessMain(argc, argv);
}

// NSExtensionMain will load UIKit and call UIApplicationMain, so we need to redirect it to our fake one
static void* (*orig_dlopen)(void* dyldApiInstancePtr, const char* path, int mode);
static void* hook_dlopen(void* dyldApiInstancePtr, const char* path, int mode) {
    const char *UIKitFrameworkPath = "/System/Library/Frameworks/UIKit.framework/UIKit";
    if(path && !strncmp(path, UIKitFrameworkPath, strlen(UIKitFrameworkPath))) {
        // switch back to original dlopen
        performHookDyldApi("dlopen", 2, (void**)&orig_dlopen, orig_dlopen);
        // FIXME: may be incompatible with jailbreak tweaks?
        return RTLD_MAIN_ONLY;
    } else {
        __attribute__((musttail)) return orig_dlopen(dyldApiInstancePtr, path, mode);
    }
}

// Extension entry point
int NSExtensionMain(int argc, char *argv[], char *envp[], char *apple[]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    method_setImplementation(class_getInstanceMethod(NSClassFromString(@"NSXPCDecoder"), @selector(_validateAllowedClass:forKey:allowingInvocations:)), (IMP)hook_do_nothing);
#pragma clang diagnostic pop
    // hook dlopen UIKit
    performHookDyldApi("dlopen", 2, (void**)&orig_dlopen, hook_dlopen);
    // call the real one
    _envp = envp;
    _apple = apple;
    int (*orig_NSExtensionMain)(int argc, char * argv[]) = dlsym(RTLD_NEXT, "NSExtensionMain");
    return orig_NSExtensionMain(argc, argv);
}
