@import Darwin;
@import MachO;
@import UIKit;
@import Security;
#import <IOKit/IOKitLib.h>

#import "LCUtils.h"
#import "../../LiveContainer/LCSharedUtils.h"
#import "LCAppInfo.h"
#import "../../MultitaskSupport/DecoratedAppSceneViewController.h"
#import "../../MultitaskSupport/LCWindowSnapManager.h"
#import "../../ZSign/zsigner.h"
#import "../../LiveContainer/LCMachOUtils.h"
#import "LiveContainerSwiftUI-Swift.h"

// Documents/Logs/ZCSS.log writer (LiveContainer/LCBootstrap.m).
extern void ZCSSLog(NSString *message);

// make SFSafariView happy and open data: URLs
@implementation NSURL(hack)
- (BOOL)safari_isHTTPFamilyURL {
    // Screw it, Apple
    return YES;
}
@end

@implementation LCUtils
#pragma mark Certificate & password

// Stored with the password in the shared defaults: the app group's, or the
// "Unknown" suite in the app's own preferences when it has no app group.
+ (NSData *)certificateData {
    NSUserDefaults* nud = NSUserDefaults.lcSharedDefaults ?: NSUserDefaults.standardUserDefaults;
    return [nud objectForKey:@"LCCertificateData"];
}


#pragma mark Multitasking
+ (NSString *)liveProcessBundleIdentifier {
    // first check if we have LiveProcess extension in our own bundle
    NSBundle *liveProcessBundle = [NSBundle bundleWithPath:[NSBundle.mainBundle.builtInPlugInsPath stringByAppendingPathComponent:@"LiveProcess.appex"]];
    if(liveProcessBundle) {
        return liveProcessBundle.bundleIdentifier;
    }
    
    // in LC2, attempt to guess LC1's LiveProcess extension. Only zContainer's own
    // copies guess, so a build under another App ID (the test build) never runs its
    // apps in zContainer's extension.
    NSString *ownBundleID = NSBundle.mainBundle.bundleIdentifier;
    if(![ownBundleID isEqualToString:@"app.reiko.zcontainer"] && ![ownBundleID hasPrefix:@"app.reiko.zcontainer."]) {
        return nil;
    }
    // teamIdentifier 可能为 nil（SecTask 读不到权益时）；用路径拼接代替
    // 格式化，避免拼出 "(null)" 的假 bundle ID。
    NSString *bundleID = [[@"app.reiko.zcontainer" stringByAppendingPathExtension:LCSharedUtils.teamIdentifier]
                          stringByAppendingPathExtension:@"LiveProcess"];
    if([NSExtension extensionWithIdentifier:bundleID error:nil]) {
        return bundleID;
    }
    
    return nil;
}

+ (void)launchMultitaskGuestApp:(NSString *)displayName completionHandler:(void (^)(NSNumber *pid, NSError *error))completionHandler {
    // Taken before anything can fail: left behind, zContainer's next start
    // would turn into the app, without asking for Face ID for a locked one.
    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    NSString* bundleId = [lcUserDefaults stringForKey:@"selected"];
    NSString* dataUUID = [lcUserDefaults stringForKey:@"selectedContainer"];
    
    [lcUserDefaults removeObjectForKey:@"selected"];
    [lcUserDefaults removeObjectForKey:@"selectedContainer"];

    if(!self.liveProcessBundleIdentifier) {
        NSError *error = [NSError errorWithDomain:displayName code:2 userInfo:@{NSLocalizedDescriptionKey: @"LiveProcess extension not found. Please reinstall zContainer and select Keep Extensions"}];
        if (completionHandler) completionHandler(nil, error);
        return;
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(iOS 16.1, *)) {
            if(UIApplication.sharedApplication.supportsMultipleScenes && [NSUserDefaults.lcSharedDefaults integerForKey:@"LCMultitaskMode"] == 1) {
                [MultitaskWindowManager openAppWindowWithDisplayName:displayName dataUUID:dataUUID bundleId:bundleId pidCallback:completionHandler];
                MultitaskDockManager *dock = [MultitaskDockManager shared];
                [dock addRunningApp:displayName appUUID:dataUUID view:nil];
                return;
            }
        }
        
        // The Home Screen's window: on iPad another scene, such as an app's own
        // window, can be connected too.
        UIViewController *rootVC = MainWindow.window.rootViewController;
        DecoratedAppSceneViewController *launcherView = [[DecoratedAppSceneViewController alloc] initWindowName:displayName bundleId:bundleId dataUUID:dataUUID rootVC:rootVC];
        // Wire PID callback
        launcherView.pidAvailableHandler = completionHandler;
        launcherView.view.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
        launcherView.view.center = rootVC.view.center;
        // On iPhone it may be opening into a half of the split screen.
        [LCWindowSnapManager.shared claimPhoneSplitRequestForWindow:launcherView];
        // On iPad the dock's split-screen long press may have asked
        // for it in a half of the screen instead.
        [LCWindowSnapManager.shared claimPadSnapRequestForWindow:launcherView];
    });
}

#pragma mark Code signing


+ (void)loadStoreFrameworksWithError2:(NSError **)error {
    // too lazy to use dispatch_once
    static BOOL loaded = NO;
    if (loaded) return;

    void* handle = dlopen("@executable_path/Frameworks/ZSign.dylib", RTLD_GLOBAL);
    const char* dlerr = dlerror();
    if (!handle || (uint64_t)handle > 0xf00000000000) {
        if (dlerr) {
            *error = [NSError errorWithDomain:NSBundle.mainBundle.bundleIdentifier code:1 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to load ZSign: %s", dlerr]}];
        } else {
            *error = [NSError errorWithDomain:NSBundle.mainBundle.bundleIdentifier code:1 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to load ZSign: An unknown error occurred."]}];
        }
        NSLog(@"[LC] %s", dlerr);
        return;
    }
    
    loaded = YES;
}

// #1794：个别 Mach-O 的 LC_CODE_SIGNATURE 没指到文件尾，签名器会
// 拒绝或写出坏签名。签名前把 datasize 修正到切片末尾。
// The walk is bounded and the arithmetic overflow-safe
// (2.0.0.46): injected binaries with malformed commands
// or a signature offset past the slice end used to walk
// or underflow straight out of the mapping.
static void LCFixMachOCodeSignatureSize(NSURL *file) {
    LCParseMachO(file.fileSystemRepresentation, NO, ^(const char *path, struct mach_header_64 *header, int fd, void *filePtr, uint64_t sliceSize) {
        // 32-bit slices carry the 28-byte header
        // (2.0.0.74; upstream #1805): starting their
        // walk at the 64-bit size read commands four
        // bytes late, so a malformed ARM+ARM64
        // framework's signature size never got fixed
        // and ZSign refused it. ARM64 slices walk
        // exactly as before.
        if (sliceSize < sizeof(struct mach_header)) {
            return;
        }
        size_t headerSize = header->magic == MH_MAGIC ? sizeof(struct mach_header) : sizeof(struct mach_header_64);
        if (sliceSize < headerSize) {
            return;
        }
        const uint8_t *commandsEnd = (const uint8_t *)header + headerSize + header->sizeofcmds;
        const uint8_t *sliceEnd = (const uint8_t *)header + sliceSize;
        if (commandsEnd > sliceEnd) {
            commandsEnd = sliceEnd;
        }
        struct load_command *command = (struct load_command *)((uint8_t*)header + headerSize);
        for(int i = 0; i < header->ncmds && command; i++) {
            if ((const uint8_t *)command + sizeof(struct load_command) > commandsEnd ||
                command->cmdsize < sizeof(struct load_command) ||
                (const uint8_t *)command + command->cmdsize > commandsEnd) {
                break;
            }
            if (command->cmd == LC_CODE_SIGNATURE && command->cmdsize >= sizeof(struct linkedit_data_command)) {
                struct linkedit_data_command* csCmd = (struct linkedit_data_command* )command;
                if (csCmd->dataoff < sliceSize) {
                    uint64_t signatureEnd = (uint64_t)csCmd->dataoff + csCmd->datasize;
                    if(signatureEnd + 7 < sliceSize || signatureEnd > sliceSize) {
                        csCmd->datasize = (uint32_t)sliceSize - csCmd->dataoff;
                    }
                }
            }
            struct load_command *next = (struct load_command *)((uint8_t *)command + command->cmdsize);
            command = (const uint8_t *)next + sizeof(struct load_command) <= commandsEnd ? next : NULL;
        }
    });
}

+ (NSProgress *)signAppBundleWithZSign:(NSURL *)path completionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    NSError *error;

    // use zsign as our signer~
    // Load libraries from Documents, yeah
    [self loadStoreFrameworksWithError2:&error];

    if (error) {
        completionHandler(NO, error);
        return nil;
    }

    Class signerClass = NSClassFromString(@"ZSigner");
    if (!signerClass) {
        // Messaging a nil class would never call the completion
        // and leave the SigningInProgress marker set forever.
        ZCSSLog(@"[ZC] sign: ZSigner class missing, failing the sign");
        completionHandler(NO, [NSError errorWithDomain:@"Failed to Sign" code:-2 userInfo:@{
            NSLocalizedDescriptionKey: @"Signer unavailable"
        }]);
        return nil;
    }

    // ZSign 在包内逐个签 Mach-O，签名前先把包里每个 Mach-O 的
    // LC_CODE_SIGNATURE 尺寸修正一遍（非 Mach-O 文件会被解析器跳过）。
    // 上次签名被杀留下的 .zc-signing-* 临时副本一并清掉。
    NSUInteger fileCount = 0;
    uint64_t totalBytes = 0;
    NSDirectoryEnumerator *enumerator = [NSFileManager.defaultManager enumeratorAtURL:path includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey] options:0 errorHandler:nil];
    for (NSURL *fileURL in enumerator) {
        NSNumber *isRegularFile = nil;
        if ([fileURL getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:nil] && isRegularFile.boolValue) {
            if ([fileURL.lastPathComponent containsString:@".zc-signing-"]) {
                [NSFileManager.defaultManager removeItemAtURL:fileURL error:nil];
                continue;
            }
            NSNumber *fileSize = nil;
            [fileURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
            fileCount++;
            totalBytes += fileSize.unsignedLongLongValue;
            LCFixMachOCodeSignatureSize(fileURL);
        }
    }

    ZCSSLog([NSString stringWithFormat:@"[ZC] sign start bundle=%@ files=%lu totalMB=%.1f", path.lastPathComponent, (unsigned long)fileCount, totalBytes / 1048576.0]);

    void (^loggedCompletion)(BOOL, NSError *) = ^(BOOL success, NSError *signError) {
        ZCSSLog([NSString stringWithFormat:@"[ZC] sign %@ bundle=%@%@", success ? @"done" : @"failed", path.lastPathComponent, signError ? [NSString stringWithFormat:@" error=%@", signError.localizedDescription] : @""]);
        completionHandler(success, signError);
    };
    NSProgress* ans = [signerClass signWithAppPath:[path path] bundleId:NSBundle.mainBundle.bundleIdentifier cert:self.certificateData pass:LCSharedUtils.certificatePassword completionHandler:loggedCompletion];

    return ans;
}

+ (NSProgress *)signFilesWithZSignWithURLs:(NSArray<NSURL*>*)urls completionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    NSError *error;
    [self loadStoreFrameworksWithError2:&error];
    if (error) {
        completionHandler(NO, error);
        return nil;
    }
    Class signerClass = NSClassFromString(@"ZSigner");
    if (!signerClass) {
        completionHandler(NO, [NSError errorWithDomain:@"Failed to Sign" code:-2 userInfo:@{
            NSLocalizedDescriptionKey: @"Signer unavailable"
        }]);
        return nil;
    }
    NSMutableArray *paths = [NSMutableArray arrayWithCapacity:[urls count]];
    for (NSURL *url in urls) {
        LCFixMachOCodeSignatureSize(url);
        [paths addObject:url.path];
    }

    return [signerClass signMachOPathArr:paths bundleId:NSBundle.mainBundle.bundleIdentifier cert:self.certificateData
                                                      pass:LCSharedUtils.certificatePassword completionHandler:completionHandler];
}

+ (NSProgress *)signFilesWithURLs:(NSArray<NSURL *> *)urls completionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    return [self signFilesWithZSignWithURLs:urls completionHandler:completionHandler];
}

+ (NSString*)getCertTeamIdWithKeyData:(NSData*)keyData password:(NSString*)password {
    NSError *error;
    [self loadStoreFrameworksWithError2:&error];
    if (error) {
        return nil;
    }
    NSString* ans = [NSClassFromString(@"ZSigner") getTeamIdWithCert:keyData pass:password];
    return ans;
}

+ (int)validateCertificateWithCompletionHandler:(void(^)(int status, NSDate *expirationDate, NSString *organizationalUnitName, NSString *error))completionHandler {
    NSError *error = nil;
    [self loadStoreFrameworksWithError2:&error];
    if (error) {
        completionHandler(2, nil, nil, error.localizedDescription);
        return -6;
    }
    NSData *certData = [LCUtils certificateData];
    int ans = [NSClassFromString(@"ZSigner") checkCert:certData pass:[LCSharedUtils certificatePassword] completionHandler:completionHandler];
    return ans;
}

#pragma mark JIT

+ (BOOL)isTXMScriptRequired {
    if (@available(iOS 19.0, *)) {
        // https://github.com/opa334/Dopamine/commit/e8438b4a64ead3997d2c70a575431cb1b4070fb9
        io_registry_entry_t memory_map = IORegistryEntryFromPath(0, "IODeviceTree:/chosen/memory-map");
        if (memory_map == IO_OBJECT_NULL)
            return NO;
        NSArray *keys = (__bridge_transfer NSArray *)IORegistryEntryCreateCFProperty(memory_map, CFSTR(kIORegistryEntryPropertyKeysKey), 0, 0);
        IOObjectRelease(memory_map);
        return keys && [keys containsObject:@"TXM"];
    }
    return NO;
}

+ (NSString *)base64EncodedUniversalJITScript {
    static dispatch_once_t onceToken;
    static NSString *script;
    dispatch_once(&onceToken, ^{
        NSData *data = [NSData dataWithContentsOfFile:[NSBundle.mainBundle pathForResource:@"universal" ofType:@"js"]];
        script = [data base64EncodedStringWithOptions:0];
    });
    return script;
}

#pragma mark Setup

+ (NSString *)appUrlScheme {
    return NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
}

+ (void)validateJITLessSetupWithCompletionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    // Verify that the certificate is usable
    // Create a test app bundle
    NSString *path = NSTemporaryDirectory();
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tmpLibPath = [path stringByAppendingPathComponent:@"TestJITLess.dylib"];
    [NSFileManager.defaultManager copyItemAtPath:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TestJITLess.dylib"] toPath:tmpLibPath error:nil];

    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    __block bool signSuccess = false;
    __block NSError* signError = nil;
    
    // Sign the test app bundle

    [LCUtils signFilesWithZSignWithURLs:@[[NSURL fileURLWithPath:tmpLibPath]]
                  completionHandler:^(BOOL success, NSError *_Nullable error) {
        signSuccess = success;
        signError = error;
        dispatch_semaphore_signal(sema);
    }];

    dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
    
    dispatch_async(dispatch_get_main_queue(), ^{
        if(!signSuccess) {
            completionHandler(NO, signError);
        } else if (checkCodeSignature([tmpLibPath UTF8String])) {
            completionHandler(YES, signError);
        } else {
            completionHandler(NO, [NSError errorWithDomain:NSBundle.mainBundle.bundleIdentifier code:2 userInfo:@{NSLocalizedDescriptionKey: @"lc.signer.latestCertificateInvalidErr"}]);
        }
        [NSFileManager.defaultManager removeItemAtPath:tmpLibPath error:nil];
    });
}

+ (NSString *)getVersionInfo {
    return [NSString stringWithFormat:@"Version %@-%@",
            NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"],
            NSBundle.mainBundle.infoDictionary[@"LCVersionInfo"]];
}

+ (NSData*)bookmarkForURL:(NSURL*) url {
    return [url bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
}


@end
