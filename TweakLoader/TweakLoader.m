#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#import "../LiveContainer/utils.h"

#pragma mark - 模块 dlopen 失败重签重试
// 模块因签名/库验证载入失败时，用宿主证书 ZSign 重签后重试
// 一次（模块自动签名开着时）。LiveProcess 下 Dyld 钩子先行
// 重试，这里靠「签名已有效就跳过」避免重复签；非 LiveProcess
// 没有钩子，这里是唯一的运行时兜底。任何一步失败都回到原始
// dlopen 失败，模块保持未载入（fail-closed），日志进
// Documents/Logs/ZCSS.log。

// ZSigner 在 ZSign.dylib 里运行时加载，这里只声明用到的类方法
// （签名与 ZSign/zsigner.h 一致），不链接 ZSign。
@interface NSObject (ZCResignZSigner)
+ (void)signMachOPathArr:(NSArray<NSString *> *)machoPathArr bundleId:(NSString *)bundleId cert:(NSData *)key
                    pass:(NSString *)pass completionHandler:(void (^)(BOOL success, NSError *error))completionHandler;
@end

static void zcTweakLog(NSString *message) {
    void (*logFn)(NSString *) = dlsym(RTLD_DEFAULT, "ZCWriteDiagnosticLog");
    if (logFn) {
        logFn(message);
    } else {
        NSLog(@"[TweakLoader] %@", message);
    }
}

static BOOL zcTweakAutoSignEnabled(void) {
    id value = [NSUserDefaults.lcSharedDefaults objectForKey:@"ZCTweakAutoSign"];
    return value ? [value boolValue] : YES;
}

static BOOL zcIsLibraryValidationError(const char *error) {
    if (!error) return NO;
    static const char *markers[] = {
        "sandbox blocked mmap", "code signature", "team id",
        "library load denied", "not valid for use in process",
        "mapping process and mapped file",
    };
    for (size_t i = 0; i < sizeof(markers) / sizeof(markers[0]); i++) {
        if (strcasestr(error, markers[i])) return YES;
    }
    return NO;
}

// 宿主二进制的 checkCodeSignature（F_CHECK_LV）：签名对本进程
// 已有效时重签帮不上忙。查不到符号时按无效处理，走重签尝试。
static BOOL zcSignatureValidForProcess(NSString *path) {
    bool (*checkFn)(const char *) = dlsym(RTLD_DEFAULT, "checkCodeSignature");
    if (!checkFn) return NO;
    return checkFn(path.UTF8String);
}

static BOOL zcLoadZSign(void) {
    static BOOL loaded = NO;
    static BOOL failed = NO;
    if (loaded) return YES;
    if (failed) return NO;
    NSString *base = NSUserDefaults.lcMainBundle.bundlePath;
    if (!base.length) {
        zcTweakLog(@"tweak-autosign: ZSign load skipped (host bundle path unavailable)");
        failed = YES;
        return NO;
    }
    NSString *path = NSUserDefaults.isLiveProcess
        ? [base stringByAppendingPathComponent:@"../../Frameworks/ZSign.dylib"]
        : [base stringByAppendingPathComponent:@"Frameworks/ZSign.dylib"];
    void *handle = dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    if (!handle || (uint64_t)handle > 0xf00000000000) {
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: ZSign load failed path=%@ err=%s", path, dlerror() ?: "(null)"]);
        failed = YES;
        return NO;
    }
    loaded = YES;
    return YES;
}

// 预检 p12（SecPKCS12Import 经 dlsym 取，TweakLoader 不链
// Security）：ZSign 的 InitSimple 失败时完成回调派到主队列，
// 构造器正跑在主线程等信号量会死锁；预检通过后不会再因密码/
// 证书损坏失败。
static BOOL zcCertificateUsable(NSData *certData, NSString *password) {
    typedef int32_t (*SecPKCS12ImportFn)(const void *, const void *, void **);
    SecPKCS12ImportFn importFn = (SecPKCS12ImportFn)dlsym(RTLD_DEFAULT, "SecPKCS12Import");
    if (!importFn) return YES;
    void *imported = NULL;
    NSDictionary *options = @{@"passphrase": password};
    int32_t status = importFn((__bridge const void *)certData, (__bridge const void *)options, &imported);
    if (imported) CFRelease(imported);
    return status == 0;
}

// 2.0.0.6 签名硬化：尝试次数按文件身份（路径+大小+mtime）
// 持久化，签名开始前先落盘；同一内容最多签 2 次，之后标记
// sign-failed 跳过。进程在签名中途被杀也计数，杜绝跨启动循环。
static NSString *zcSignAttemptsPath(void) {
    NSString *home = NSHomeDirectory();
    if (!home.length) return nil;
    NSString *dir = [home stringByAppendingPathComponent:@"Library/Caches"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"ZCTweakSignAttempts.plist"];
}

static NSString *zcSignIdentity(NSString *path, NSDictionary *attrs) {
    return [NSString stringWithFormat:@"%@|%llu|%.0f", path, attrs.fileSize,
            attrs.fileModificationDate.timeIntervalSince1970];
}

static NSMutableDictionary *zcLoadSignAttempts(void) {
    NSString *p = zcSignAttemptsPath();
    NSDictionary *stored = p ? [NSDictionary dictionaryWithContentsOfFile:p] : nil;
    return stored ? stored.mutableCopy : [NSMutableDictionary dictionary];
}

static void zcSaveSignAttempts(NSDictionary *attempts) {
    NSString *p = zcSignAttemptsPath();
    if (p) [attempts writeToFile:p atomically:YES];
}

// 清理同目录下其他进程遗留的 .zc-signing-* 临时文件。
static void zcSweepSigningTemps(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *ownSuffix = [NSString stringWithFormat:@".zc-signing-%d-", getpid()];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name containsString:@".zc-signing-"] && ![name containsString:ownSuffix]) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        }
    }
}

static BOOL zcResignTweakFile(NSString *path) {
    if (zcSignatureValidForProcess(path)) {
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: signature valid, LV failure elsewhere path=%@", path]);
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (!attrs || attrs.fileSize > 256 * 1024 * 1024) {
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign skipped (stat/size) path=%@", path]);
        return NO;
    }
    zcSweepSigningTemps(path);
    NSString *identity = zcSignIdentity(path, attrs);
    NSMutableDictionary *attempts = zcLoadSignAttempts();
    NSUInteger priorAttempts = [attempts[identity] unsignedIntegerValue];
    if (priorAttempts >= 2) {
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: sign-failed (attempts exhausted) path=%@", path]);
        return NO;
    }
    NSData *certData = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCertificateData"];
    NSString *password = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCertificatePassword"];
    if (!certData.length || !password.length) {
        zcTweakLog(@"tweak-autosign: resign skipped (certificate missing)");
        return NO;
    }
    if (!zcCertificateUsable(certData, password)) {
        zcTweakLog(@"tweak-autosign: resign skipped (certificate import failed)");
        return NO;
    }
    if (!zcLoadZSign()) return NO;

    // 尝试先落盘（2.0.0.6）：进程在签名中途被杀也计数。
    attempts[identity] = @(priorAttempts + 1);
    zcSaveSignAttempts(attempts);

    // 签名本体：签副本、原子替换、清临时文件。任何路径都删
    // 临时文件，包括超时。
    BOOL (^performResign)(void) = ^BOOL {
        static int tempCounter = 0;
        NSString *tempPath = [path stringByAppendingFormat:@".zc-signing-%d-%d", getpid(), tempCounter++];
        [fm removeItemAtPath:tempPath error:nil];
        NSError *copyError = nil;
        if (![fm copyItemAtPath:path toPath:tempPath error:&copyError]) {
            zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign copy failed path=%@ err=%@", path, copyError.localizedDescription ?: @"unknown"]);
            return NO;
        }
        chmod(tempPath.fileSystemRepresentation, 0755);

        Class signerClass = NSClassFromString(@"ZSigner");
        if (!signerClass) {
            zcTweakLog(@"tweak-autosign: resign failed (ZSigner class missing)");
            [fm removeItemAtPath:tempPath error:nil];
            return NO;
        }
        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        __block BOOL signOK = NO;
        __block NSError *signError = nil;
        [signerClass signMachOPathArr:@[tempPath]
            bundleId:NSUserDefaults.lcMainBundle.bundleIdentifier
            cert:certData pass:password
            completionHandler:^(BOOL success, NSError *error) {
                signOK = success;
                signError = error;
                dispatch_semaphore_signal(semaphore);
            }];
        long waitResult = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)));
        if (waitResult != 0) {
            zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign timed out path=%@", path]);
            [fm removeItemAtPath:tempPath error:nil];
            return NO;
        }
        if (!signOK) {
            zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign failed path=%@ err=%@", path, signError.localizedDescription ?: @"unknown"]);
            [fm removeItemAtPath:tempPath error:nil];
            return NO;
        }
        if (rename(tempPath.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
            zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign replace failed path=%@ errno=%d", path, errno]);
            [fm removeItemAtPath:tempPath error:nil];
            return NO;
        }
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resigned at load path=%@", path]);
        return YES;
    };

    // 主线程绝不等签名（2.0.0.6）：构造器/场景恢复在主线程上，
    // 信号量等待会卡死恢复。主线程只把签名丢到后台，本次载入
    // 按失败返回，客体照常启动，下次启动模块已签好。
    if ([NSThread isMainThread]) {
        zcTweakLog([NSString stringWithFormat:@"tweak-autosign: resign deferred off main thread path=%@", path]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            performResign();
        });
        return NO;
    }
    return performResign();
}

static NSMutableSet<NSString *> *zcResignAttemptedPaths(void) {
    static NSMutableSet<NSString *> *attempted = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        attempted = [NSMutableSet set];
    });
    return attempted;
}

static NSString *loadTweakAtURL(NSURL *url) {
    NSString *tweakPath = url.path;
    NSString *tweak = tweakPath.lastPathComponent;
    if (![tweakPath hasSuffix:@".dylib"] && ![tweakPath hasSuffix:@".framework"]) {
        return nil;
    }
    if ([tweakPath hasSuffix:@".framework"]) {
        NSURL* infoPlistURL = [url URLByAppendingPathComponent:@"Info.plist"];
        NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfURL:infoPlistURL];
        NSString* binary = infoDict[@"CFBundleExecutable"];
        if(!binary || ![binary isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"Unable to load %@: Unable to read Info.Plist", tweak];
        }
        tweakPath = [[url URLByAppendingPathComponent:binary] path];
    }
    
    void *handle = dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    const char *error = dlerror();
    if (!handle && error && zcIsLibraryValidationError(error) && zcTweakAutoSignEnabled()
        && ![zcResignAttemptedPaths() containsObject:tweakPath]) {
        [zcResignAttemptedPaths() addObject:tweakPath];
        if (zcResignTweakFile(tweakPath)) {
            handle = dlopen(tweakPath.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
            error = dlerror();
            if (handle) {
                zcTweakLog([NSString stringWithFormat:@"tweak-autosign: loaded after resign %@", tweak]);
            }
        }
    }
    if (handle) {
        NSLog(@"Loaded tweak %@", tweak);
        return nil;
    } else if (error) {
        NSLog(@"Error: %s", error);
        return @(error);
    } else {
        NSLog(@"Error: dlopen(%@): Unknown error because dlerror() returns NULL", tweak);
        return [NSString stringWithFormat:@"dlopen(%@): unknown error, handle is NULL", tweakPath];
    }
}

static void loadTweaksRecursively(NSURL *folderURL, NSMutableArray *errors) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:folderURL includingPropertiesForKeys:@[NSURLIsDirectoryKey] options:0 error:nil];
    for (NSURL *fileURL in items) {
        NSString *name = fileURL.lastPathComponent;
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled tweak %@", name);
            continue;
        }
        NSNumber *isDirectory = nil;
        [fileURL getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
        // a .framework is a directory but loads as a single tweak
        if (isDirectory.boolValue && ![name hasSuffix:@".framework"]) {
            loadTweaksRecursively(fileURL, errors);
        } else {
            NSString *error = loadTweakAtURL(fileURL);
            if (error) {
                [errors addObject:error];
            }
        }
    }
}

static void showDlerrAlert(NSString *error) {
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Failed to load tweaks" message:error preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        UIPasteboard.generalPasteboard.string = error;
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = 1000;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

 __attribute__((constructor))
static void TweakLoaderConstructor() {
    const char *tweakFolderC = getenv("LC_GLOBAL_TWEAKS_FOLDER");
    if (!tweakFolderC) {
        NSLog(@"No global tweaks folder set, skipping tweaks");
        return;
    }
    NSString *globalTweakFolder = @(tweakFolderC);
    unsetenv("LC_GLOBAL_TWEAKS_FOLDER");
    
    if([NSUserDefaults.guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        // don't load any tweak since tweakloader is loaded after all initializers
        NSLog(@"Skip loading tweaks");
        return;
    }
    
    NSMutableArray *errors = [NSMutableArray new];
    
    NSArray<NSURL *> *globalTweaks = [NSFileManager.defaultManager contentsOfDirectoryAtURL:[NSURL fileURLWithPath:globalTweakFolder]
    includingPropertiesForKeys:@[] options:0 error:nil];
    NSString *tweakFolderName = NSUserDefaults.guestAppInfo[@"LCTweakFolder"];
    
    if([globalTweaks count] <= 1 && tweakFolderName.length == 0) {
        // nothing to load
        return;
    }

    // Load CydiaSubstrate
    const char *lcMainBundlePath;
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    char substratePath[PATH_MAX];
    snprintf(substratePath, sizeof(substratePath), "%s/Frameworks/CydiaSubstrate.framework/CydiaSubstrate", lcMainBundlePath);
    dlopen(substratePath, RTLD_LAZY | RTLD_GLOBAL);
    const char *substrateError = dlerror();
    if (substrateError) {
        [errors addObject:@(substrateError)];
    }

    // Load global tweaks
    NSLog(@"Loading tweaks from the global folder");

    for (NSURL *fileURL in globalTweaks) {
        NSString *name = fileURL.lastPathComponent;
        if ([name isEqualToString:@"TweakLoader.dylib"]) {
            // skip loading myself
            continue;
        }
        if ([name hasSuffix:@".disabled"]) {
            NSLog(@"Skipping disabled global tweak %@", name);
            continue;
        }
        NSString *error = loadTweakAtURL(fileURL);
        if (error) {
            [errors addObject:error];
        }
    }

    // Load selected tweak folder, recursively
    if (tweakFolderName.length > 0) {
        NSLog(@"Loading tweaks from the selected folder");
        NSString *tweakFolder = [globalTweakFolder stringByAppendingPathComponent:tweakFolderName];
        loadTweaksRecursively([NSURL fileURLWithPath:tweakFolder], errors);
    }

    if (errors.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *error = [errors componentsJoinedByString:@"\n"];
            showDlerrAlert(error);
        });
    }
}
