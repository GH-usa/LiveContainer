//
//  NSURLSessionConfiguration+GuestHooks.m
//  LiveContainer
//
//  Created by Duy Tran on 27/6/26.
//
#import "utils.h"
#import "LCSharedUtils.h"
#import <objc/message.h>
#include <notify.h>
// No UIKit import: this file links into LiveContainerShared,
// which must not load UIKit at launch. The background-task
// assertion below reaches UIApplication dynamically, as
// LCSharedUtils' cover does.

// Background downloads in guests (2.0.0.10). A guest's background
// URLSession transfers run in nsurlsessiond under zContainer's
// identity, so they survive the guest process — but their events
// come back to whichever process zContainer is at the time, and
// the host desktop process knows nothing about the guest's
// sessions. These hooks record which guest owns each background
// session (in the shared defaults, where the host reads it) and
// signal when the guest has finished handling a session's
// events, so the host can route a background relaunch back to
// the owning guest instead of stranding the download.

static NSString *const LCBackgroundSessionOwnersKey = @"LCBackgroundSessionOwners";
static NSString *const LCBackgroundSessionFinishedKey = @"LCBackgroundSessionFinished";
static NSString *const LCBackgroundSessionFinishedNotification = @"com.kdt.livecontainer.backgroundSessionEventsFinished";

static NSString *LCGuestFolderName(void) {
    // The guest bundle sits in Applications/<folder>/<App>.app.
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    return bundlePath.stringByDeletingLastPathComponent.lastPathComponent;
}

static NSString *LCGuestContainerName(void) {
    // The guest home is the container folder itself.
    return NSHomeDirectory().lastPathComponent;
}

static void LCRecordBackgroundSessionOwner(NSString *identifier) {
    if (!identifier.length || !NSUserDefaults.lcGuestAppId) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    NSMutableDictionary *owners = [[defaults dictionaryForKey:LCBackgroundSessionOwnersKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    owners[identifier] = @{
        @"folder": LCGuestFolderName() ?: @"",
        @"container": LCGuestContainerName() ?: @"",
        @"bundleId": NSUserDefaults.lcGuestAppId ?: @"",
        @"liveProcess": @(NSUserDefaults.isLiveProcess),
        @"updatedAt": @([[NSDate date] timeIntervalSince1970]),
    };
    [defaults setObject:owners forKey:LCBackgroundSessionOwnersKey];
    // The guest is alive and recreating its session, so the
    // host's classic-relaunch guard for it can stand down.
    NSMutableDictionary *relaunchMarks = [[defaults dictionaryForKey:@"LCBackgroundSessionRelaunchAt"] mutableCopy];
    if (relaunchMarks[identifier]) {
        [relaunchMarks removeObjectForKey:identifier];
        [defaults setObject:relaunchMarks forKey:@"LCBackgroundSessionRelaunchAt"];
    }
}

static void LCNoteBackgroundSessionEventsFinished(NSString *identifier) {
    if (!identifier.length) {
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    NSMutableDictionary *finished = [[defaults dictionaryForKey:LCBackgroundSessionFinishedKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    finished[identifier] = @([[NSDate date] timeIntervalSince1970]);
    [defaults setObject:finished forKey:LCBackgroundSessionFinishedKey];
    notify_post(LCBackgroundSessionFinishedNotification.UTF8String);
}

// The delegate's own urlSessionDidFinishEventsForBackgroundURLSession:
// implementation, kept so the hook can call it after noting the
// finish. Keyed by delegate class name.
static NSMutableDictionary<NSString *, NSValue *> *LCOriginalFinishEventsIMPs;
static NSMutableSet<NSString *> *LCFinishEventsHookedClasses;

static void LCBackgroundSessionFinishEventsHook(id self, SEL _cmd, NSURLSession *session) {
    LCNoteBackgroundSessionEventsFinished(session.configuration.identifier);
    NSValue *original = LCOriginalFinishEventsIMPs[NSStringFromClass([self class])];
    if (original) {
        void (*call)(id, SEL, NSURLSession *) = (void (*)(id, SEL, NSURLSession *))original.pointerValue;
        call(self, _cmd, session);
    }
}

// Makes sure the delegate reports finished background-session
// events to the host, whether or not it implements the callback
// itself. Runs before the session is created, so URLSession's
// respondsToSelector check sees the method.
static void LCEnsureFinishEventsReporting(id delegate) {
    if (!delegate) {
        return;
    }
    Class delegateClass = [delegate class];
    NSString *className = NSStringFromClass(delegateClass);
    if ([LCFinishEventsHookedClasses containsObject:className]) {
        return;
    }
    [LCFinishEventsHookedClasses addObject:className];
    SEL selector = @selector(urlSessionDidFinishEventsForBackgroundURLSession:);
    // Hook only an implementation this class defines itself;
    // an inherited one stays untouched on its defining class,
    // and this class gets its own method that reports, then
    // calls the inherited implementation.
    Method directMethod = NULL;
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(delegateClass, &methodCount);
    for (unsigned int i = 0; i < methodCount; i++) {
        if (method_getName(methods[i]) == selector) {
            directMethod = methods[i];
            break;
        }
    }
    free(methods);
    Method inherited = class_getInstanceMethod(delegateClass, selector);
    if (inherited) {
        LCOriginalFinishEventsIMPs[className] = [NSValue valueWithPointer:(void *)method_getImplementation(inherited)];
    }
    if (directMethod) {
        method_setImplementation(directMethod, (IMP)LCBackgroundSessionFinishEventsHook);
    } else {
        class_addMethod(delegateClass, selector, (IMP)LCBackgroundSessionFinishEventsHook, "v@:@");
    }
}

@implementation NSURLSessionConfiguration(LiveContainerHook)
- (void)hook_encodeWithCoder:(NSCoder *)coder {
    // Fix background download failing in LiveProcess. We always overwrite sharedContainerIdentifier with ours.
    self.sharedContainerIdentifier = LCSharedUtils.appGroupID;
    [self hook_encodeWithCoder:coder];
}

+ (instancetype)hook_backgroundSessionConfigurationWithIdentifier:(NSString *)identifier {
    LCRecordBackgroundSessionOwner(identifier);
    return [self hook_backgroundSessionConfigurationWithIdentifier:identifier];
}
@end

@implementation NSURLSession(LiveContainerHook)
- (instancetype)hook_initWithConfiguration:(NSURLSessionConfiguration *)configuration delegate:(id)delegate delegateQueue:(NSOperationQueue *)queue {
    if (configuration.identifier.length) {
        LCRecordBackgroundSessionOwner(configuration.identifier);
        LCEnsureFinishEventsReporting(delegate);
    }
    return [self hook_initWithConfiguration:configuration delegate:delegate delegateQueue:queue];
}
@end

// A short background-task assertion when the guest leaves the
// foreground with background sessions recorded: long enough for
// the guest to persist download state and queue the next slice
// (which then runs in nsurlsessiond), never a keepalive loop.
// UIApplication is reached dynamically (see the import note).
static NSUInteger LCDownloadBackgroundTask = 0; // UIBackgroundTaskInvalid

static id LCSharedApplication(void) {
    Class applicationClass = NSClassFromString(@"UIApplication");
    return applicationClass ? ((id (*)(id, SEL))objc_msgSend)(applicationClass, @selector(sharedApplication)) : nil;
}

static void LCStartDownloadBackgroundTask(void) {
    if (LCDownloadBackgroundTask != 0) {
        return;
    }
    id application = LCSharedApplication();
    if (!application) {
        return;
    }
    LCDownloadBackgroundTask = ((NSUInteger (*)(id, SEL, id, void (^)(void)))objc_msgSend)(
        application, @selector(beginBackgroundTaskWithName:expirationHandler:), @"zContainer guest downloads", ^{
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(application, @selector(endBackgroundTask:), LCDownloadBackgroundTask);
            LCDownloadBackgroundTask = 0;
        });
}

static void LCEndDownloadBackgroundTask(void) {
    if (LCDownloadBackgroundTask == 0) {
        return;
    }
    id application = LCSharedApplication();
    if (application) {
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(application, @selector(endBackgroundTask:), LCDownloadBackgroundTask);
    }
    LCDownloadBackgroundTask = 0;
}

void NSURLSCGuestHooksInit(void) {
    LCOriginalFinishEventsIMPs = [NSMutableDictionary dictionary];
    LCFinishEventsHookedClasses = [NSMutableSet set];
    swizzle(NSURLSessionConfiguration.class, @selector(encodeWithCoder:), @selector(hook_encodeWithCoder:));
    swizzleClassMethod(NSURLSessionConfiguration.class, @selector(backgroundSessionConfigurationWithIdentifier:), @selector(hook_backgroundSessionConfigurationWithIdentifier:));
    swizzle(NSURLSession.class, @selector(initWithConfiguration:delegate:delegateQueue:), @selector(hook_initWithConfiguration:delegate:delegateQueue:));

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        // SideStore itself holds no background downloads
        // (2.0.0.14 bisect gate): the assertion exists for
        // download guests, and starting one inside the
        // SideStore process on every backgrounding — driven
        // by another guest's recorded sessions — is risk
        // without benefit there.
        if (NSUserDefaults.isSideStore) {
            return;
        }
        if ([NSUserDefaults.lcSharedDefaults dictionaryForKey:LCBackgroundSessionOwnersKey].count) {
            LCStartDownloadBackgroundTask();
        }
    }];
    [center addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) {
        LCEndDownloadBackgroundTask();
    }];
}
