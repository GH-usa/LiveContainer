//
//  ZCJITSpawner.m
//  LiveContainer
//

#import "ZCJITSpawner.h"
#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import <Security/Security.h>
#include <errno.h>
#include <signal.h>

// iOS SDK 的 Security 框架不带 SecCode.h，手工声明用到的部分
// （同 LCMachOUtils.m）。
typedef const struct __SecStaticCode *SecStaticCodeRef;
typedef uint32_t SecCSFlags;
enum {
    kSecCSDefaultFlags = 0,
    kSecCSSigningInformation = 1 << 1,
};
extern OSStatus SecStaticCodeCreateWithPath(CFURLRef path, SecCSFlags flags, SecStaticCodeRef *staticCode);
extern OSStatus SecCodeCopySigningInformation(SecStaticCodeRef code, SecCSFlags flags, CFDictionaryRef *information);
extern const CFStringRef kSecCodeInfoTeamIdentifier;

extern void ZCSSLog(NSString *message);

static NSString *ZCJITDocumentsPath(void);

// StikJIT's own log (2.0.0.29): every spawner line also
// lands in Documents/Logs/StikJIT.log, so all zContainer
// logs sit in one folder under stable names. Capped like
// ZCSS.log: past 256KB the older half goes.
static void ZCJITAppendLogFile(NSString *message) {
    NSString *logs = [ZCJITDocumentsPath() stringByAppendingPathComponent:@"Logs"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [logs stringByAppendingPathComponent:@"StikJIT.log"];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;
    unsigned long long size = [handle seekToEndOfFile];
    if (size > 256 * 1024) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        NSData *tail = [data subdataWithRange:NSMakeRange(data.length / 2, data.length - data.length / 2)];
        [handle truncateFileAtOffset:0];
        [handle writeData:tail];
        [handle seekToEndOfFile];
    }
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [formatter stringFromDate:NSDate.date], message];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
}

static void ZCJITLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void ZCJITLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    ZCSSLog([NSString stringWithFormat:@"[ZC] JITBuiltin %@", message]);
    ZCJITAppendLogFile(message);
}

static NSString *ZCJITDocumentsPath(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome) {
        return [@(lcHome) stringByAppendingPathComponent:@"Documents"];
    }
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

// The payload copy's home (2.0.0.29): ZCModules/StikJIT,
// beside the module's data. Earlier builds seeded it into
// Tweaks, where module management listed it as a shell;
// the host migrates that copy here on first launch.
static NSString *ZCJITModulePath(void) {
    return [ZCJITDocumentsPath() stringByAppendingPathComponent:@"ZCModules/StikJIT/ZCJIT.framework"];
}

// The bundled module copy, in the host bundle's Frameworks/
// where install-time signing gives it the host team. From a
// guest process the main bundle is the guest's, and the host
// bundle sits two levels above the appex.
static NSString *ZCJITBundledModulePath(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    if ([bundlePath hasSuffix:@".appex"]) {
        bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    }
    return [bundlePath stringByAppendingPathComponent:@"Frameworks/ZCJIT.framework"];
}

// The signing team of a Mach-O file, for the payload log.
static NSString *ZCJITSigningTeam(NSString *path) {
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code) != errSecSuccess || !code) {
        return @"?";
    }
    CFDictionaryRef info = NULL;
    OSStatus status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    CFRelease(code);
    if (status != errSecSuccess || !info) {
        return @"?";
    }
    NSString *team = (__bridge NSString *)CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier);
    NSString *result = team.length ? team : @"adhoc";
    CFRelease(info);
    return result;
}

// The declaration version a payload sidecar names,
// or nil when unreadable.
static NSString *ZCJITSidecarVersion(NSString *sidecarPath) {
    NSData *data = [NSData dataWithContentsOfFile:sidecarPath];
    if (!data.length) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    NSString *version = obj[@"version"];
    return [version isKindOfClass:NSString.class] ? version : nil;
}

// Dotted version comparison: -1, 0 or 1.
static NSInteger ZCJITCompareVersions(NSString *a, NSString *b) {
    NSArray<NSString *> *pa = [a componentsSeparatedByString:@"."];
    NSArray<NSString *> *pb = [b componentsSeparatedByString:@"."];
    NSUInteger count = MAX(pa.count, pb.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger x = i < pa.count ? pa[i].integerValue : 0;
        NSInteger y = i < pb.count ? pb[i].integerValue : 0;
        if (x != y) return x < y ? -1 : 1;
    }
    return 0;
}

// Which payload binary the helper loads. The bundled copy
// wins whenever it exists (2.0.0.22): the LiveProcess appex
// sandbox refuses to mmap code out of Documents no matter
// who signed it — the seeded Documents copy is a byte copy
// of the host-team-signed bundled one, so the team check
// 2.0.0.21 gated on passed it and the sandbox blocked the
// load anyway (2.0.0.21 device failure). Code inside the
// app bundle's Frameworks/ loads, as the translator's
// bundled fallback proved on device. The Documents copy
// serves only when the bundled one is missing; ZCJIT
// updates ride zContainer releases, so the bundled copy is
// never the stale one.
//
// The payload has its own online channel now
// (2.0.0.50), so the Documents copy can be the newer
// one: when its declaration version is past the
// bundled copy's, it goes first. The appex already
// falls back to the bundled payload when a Documents
// dlopen is refused, so preferring the newer copy
// can never strand an attach — worst case the
// bundled payload runs, as before, and the log says
// which one loaded.
static NSString *ZCJITResolvedPayloadPath(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *bundledBinary = [ZCJITBundledModulePath() stringByAppendingPathComponent:@"ZCJIT"];
    NSString *documentsBinary = [ZCJITModulePath() stringByAppendingPathComponent:@"ZCJIT"];
    NSString *hostTeam = LCSharedUtils.teamIdentifier ?: @"?";
    if ([fm fileExistsAtPath:bundledBinary] && [fm fileExistsAtPath:documentsBinary]) {
        NSString *bundledSidecar = [[ZCJITBundledModulePath() stringByDeletingLastPathComponent]
            .stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@"ZCJIT.framework.module.json"];
        NSString *documentsSidecar = [[ZCJITModulePath() stringByDeletingLastPathComponent]
            stringByAppendingPathComponent:@"ZCJIT.framework.module.json"];
        NSString *bundledVersion = ZCJITSidecarVersion(bundledSidecar);
        NSString *documentsVersion = ZCJITSidecarVersion(documentsSidecar);
        if (bundledVersion && documentsVersion &&
            ZCJITCompareVersions(documentsVersion, bundledVersion) > 0) {
            ZCJITLog(@"payload chosen=documents-updated version=%@ bundled=%@ path=%@ team=%@ hostTeam=%@",
                     documentsVersion, bundledVersion, documentsBinary,
                     ZCJITSigningTeam(documentsBinary), hostTeam);
            return documentsBinary;
        }
    }
    if ([fm fileExistsAtPath:bundledBinary]) {
        ZCJITLog(@"payload chosen=bundled path=%@ team=%@ hostTeam=%@ documentsTeam=%@",
                 bundledBinary, ZCJITSigningTeam(bundledBinary), hostTeam,
                 [fm fileExistsAtPath:documentsBinary] ? ZCJITSigningTeam(documentsBinary) : @"missing");
        return bundledBinary;
    }
    ZCJITLog(@"payload chosen=documents path=%@ team=%@ hostTeam=%@ (bundled missing)",
             documentsBinary, ZCJITSigningTeam(documentsBinary), hostTeam);
    return documentsBinary;
}

static BOOL ZCJITFileIsRPPairing(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return NO;
    id obj = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = obj;
    return dict[@"private_key"] != nil && dict[@"public_key"] != nil && dict[@"identifier"] != nil;
}

static NSData *ZCJITBookmarkForPath(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
    return [url bookmarkDataWithOptions:(1 << 11) includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
}

static NSMutableSet<NSExtension *> *ZCJITActiveExtensions(void) {
    static NSMutableSet<NSExtension *> *active = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        active = [NSMutableSet set];
    });
    return active;
}

@interface ZCJITAttachObserver : NSObject
@property (nonatomic, copy) void (^onAttached)(void);
@property (nonatomic, assign) CFNotificationName darwinName;
@end

@implementation ZCJITAttachObserver
- (void)dealloc {
    if (_darwinName) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, _darwinName, NULL);
        CFRelease(_darwinName);
        _darwinName = NULL;
    }
}
@end

static void ZCJITDarwinAttachCallback(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
    (void)center;
    (void)name;
    (void)object;
    (void)userInfo;
    ZCJITAttachObserver *obs = (__bridge ZCJITAttachObserver *)observer;
    if (obs.onAttached) {
        obs.onAttached();
    }
}

/// Deletes one attach's result and progress scratch files
/// after the helper finished and its result was consumed.
static void ZCJITCleanupResultFiles(NSString *resultPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:resultPath error:nil];
    [fm removeItemAtPath:[resultPath stringByAppendingString:@".progress"] error:nil];
}

/// Bounds result-*.json(.progress) scratch in the StikJIT
/// data folder: the newest few stay (a just-finished
/// attach's files may still be read), anything older than
/// an hour goes. Runs before each attach; the launch sweep
/// in ZCModulesMigration covers the rest.
static void ZCJITSweepStaleResults(NSString *zcjitDir) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:zcjitDir error:nil] ?: @[];
    NSMutableArray<NSDictionary *> *results = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"result-"] && [name hasSuffix:@".json"]) {
            NSString *path = [zcjitDir stringByAppendingPathComponent:name];
            NSDate *modified = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate] ?: [NSDate distantPast];
            [results addObject:@{@"path": path, @"modified": modified}];
        }
    }
    [results sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"modified"] compare:a[@"modified"]];
    }];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-3600];
    NSUInteger kept = 0;
    for (NSDictionary *entry in results) {
        BOOL fresh = [entry[@"modified"] compare:cutoff] == NSOrderedDescending;
        if (fresh && kept < 3) {
            kept++;
            continue;
        }
        ZCJITCleanupResultFiles(entry[@"path"]);
    }
    // Progress files whose result already went.
    for (NSString *name in names) {
        if ([name hasSuffix:@".progress"]) {
            NSString *path = [zcjitDir stringByAppendingPathComponent:name];
            NSDate *modified = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate] ?: [NSDate distantPast];
            if ([modified compare:cutoff] != NSOrderedDescending) {
                [fm removeItemAtPath:path error:nil];
            }
        }
    }
}

@implementation ZCJITSpawner

+ (BOOL)moduleAvailable {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *binary = [ZCJITModulePath() stringByAppendingPathComponent:@"ZCJIT"];
    if ([fm fileExistsAtPath:binary]) {
        return YES;
    }
    // The bundled copy serves when the seed is missing; the
    // disabled marker still gates it in attach.
    NSString *bundled = [ZCJITBundledModulePath() stringByAppendingPathComponent:@"ZCJIT"];
    return [fm fileExistsAtPath:bundled];
}

+ (BOOL)moduleDisabled {
    NSString *disabled = [ZCJITModulePath() stringByAppendingString:@".disabled"];
    return [NSFileManager.defaultManager fileExistsAtPath:disabled];
}

// The module's data home under ZCModules/ (2.0.0.25);
// the pre-.25 ZCJIT/ and StikJIT/ locations stay readable
// as fallbacks until the launch migration has run.
+ (NSString *)stikJITDataPath {
    return [ZCJITDocumentsPath() stringByAppendingPathComponent:@"ZCModules/StikJIT"];
}

+ (NSString *)ddiDirectoryPath {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *current = [[self stikJITDataPath] stringByAppendingPathComponent:@"DDI"];
    if ([fm fileExistsAtPath:current]) {
        return current;
    }
    NSString *legacy = [ZCJITDocumentsPath() stringByAppendingPathComponent:@"ZCJIT/DDI"];
    if ([fm fileExistsAtPath:legacy]) {
        return legacy;
    }
    return current;
}

+ (BOOL)forceScriptSetting {
    NSString *path = [[self stikJITDataPath] stringByAppendingPathComponent:@"settings.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) {
        path = [ZCJITDocumentsPath() stringByAppendingPathComponent:@"ZCJIT/settings.json"];
        data = [NSData dataWithContentsOfFile:path];
    }
    if (!data.length) return YES;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([obj isKindOfClass:NSDictionary.class] && obj[@"forceScript"] != nil) {
        return [obj[@"forceScript"] boolValue];
    }
    return YES;
}

+ (NSString *)pairingFilePathWithSource:(NSString **)sourceOut {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *documents = ZCJITDocumentsPath();
    NSString *ssDocs = [documents stringByAppendingPathComponent:@"SideStore/Documents"];
    NSArray<NSArray<NSString *> *> *candidates = @[
        @[[documents stringByAppendingPathComponent:@"ZCModules/StikJIT/pairingFile.plist"], @"ZCModules/StikJIT/pairingFile.plist"],
        @[[documents stringByAppendingPathComponent:@"StikJIT/pairingFile.plist"], @"Documents/StikJIT/pairingFile.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"], @"SideStore/Documents/PairingFile_RemoteRP.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"], @"SideStore/Documents/ALTPairingFile.mobiledevicepairing"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"], @"SideStore/Documents/PairingFile_Lockdown.plist"],
    ];
    NSString *fallback = nil;
    NSString *fallbackSource = nil;
    for (NSArray<NSString *> *entry in candidates) {
        NSString *path = entry[0];
        if (![fm fileExistsAtPath:path]) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] == 0) continue;
        if (ZCJITFileIsRPPairing(path)) {
            if (sourceOut) *sourceOut = entry[1];
            return path;
        }
        if (!fallback) {
            fallback = path;
            fallbackSource = entry[1];
        }
    }
    if (sourceOut) *sourceOut = fallbackSource;
    return fallback;
}

+ (NSString *)liveProcessBundleIdentifier {
    NSURL *plugins = NSBundle.mainBundle.builtInPlugInsURL;
    if (!plugins) {
        // Inside a guest process the main bundle is the guest's;
        // the host bundle sits two levels above the appex.
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if ([bundlePath hasSuffix:@".appex"]) {
            NSString *appPath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            plugins = [[NSBundle bundleWithPath:appPath] builtInPlugInsURL];
        }
    }
    NSURL *liveProcessURL = [plugins URLByAppendingPathComponent:@"LiveProcess.appex"];
    return [NSBundle bundleWithURL:liveProcessURL].bundleIdentifier;
}

+ (NSString *)attachToPID:(pid_t)pid
             scriptBase64:(NSString *)scriptBase64
              forceScript:(BOOL)forceScript
              interactive:(BOOL)interactive
                 progress:(void (^)(NSString *line))progress {
    BOOL interrupted = NO;
    NSString *error = [self attachOnceToPID:pid scriptBase64:scriptBase64 forceScript:forceScript interactive:interactive prepareOnly:NO interrupted:&interrupted progress:progress];
    if (error && interrupted) {
        // The helper process died before answering: one
        // fresh spawn, as a person tapping again would get.
        ZCJITLog(@"attach helper interrupted pid=%d; retrying once", pid);
        [NSThread sleepForTimeInterval:1.0];
        error = [self attachOnceToPID:pid scriptBase64:scriptBase64 forceScript:forceScript interactive:interactive prepareOnly:NO interrupted:&interrupted progress:progress];
    }
    if (error && ([error containsString:@"vAttach"] || [error containsString:@"E96"])) {
        // vAttach E96 (2.0.0.31): debugserver refused the
        // attach. After guest crash churn the pid can be
        // stale (the guest died before the attach landed)
        // or the debug channel can still hold the previous
        // session. A live pid gets one retry once the
        // channel settles; a dead one is reported as what
        // it is instead of a bare E96.
        BOOL alive = kill(pid, 0) == 0 || errno == EPERM;
        ZCJITLog(@"attach vAttach failed pid=%d alive=%d; %@", pid, alive, alive ? @"retrying once" : @"guest process is gone");
        if (alive) {
            [NSThread sleepForTimeInterval:1.0];
            error = [self attachOnceToPID:pid scriptBase64:scriptBase64 forceScript:forceScript interactive:interactive prepareOnly:NO interrupted:&interrupted progress:progress];
            if (error && ([error containsString:@"vAttach"] || [error containsString:@"E96"])) {
                error = @"JIT 附加失败（E96）：调试通道被占用或客体状态异常，已重试一次仍失败。请重新打开应用再试。";
            }
        } else {
            error = @"JIT 附加失败（E96）：客体进程已退出，附加无从进行。重新打开应用即可。";
        }
    }
    return error;
}

+ (void)warmUp {
    if (![self moduleAvailable]) {
        return;
    }
    NSString *pairingSource = nil;
    if (![self pairingFilePathWithSource:&pairingSource]) {
        ZCJITLog(@"warmup skipped (no pairing file)");
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL interrupted = NO;
        NSString *error = [self attachOnceToPID:0 scriptBase64:nil forceScript:NO interactive:NO prepareOnly:YES interrupted:&interrupted progress:^(NSString *line) {
            ZCJITLog(@"warmup %@", line);
        }];
        ZCJITLog(@"warmup %@", error ? [NSString stringWithFormat:@"failed: %@", error] : @"ready");
    });
}

+ (NSString *)attachOnceToPID:(pid_t)pid
                 scriptBase64:(NSString *)scriptBase64
                  forceScript:(BOOL)forceScript
                  interactive:(BOOL)interactive
                  prepareOnly:(BOOL)prepareOnly
                  interrupted:(BOOL *)interrupted
                     progress:(void (^)(NSString *line))progress {
    if (interrupted) *interrupted = NO;
    if (@available(iOS 17.4, *)) {
    } else {
        return @"StikJIT 需要 iOS 17.4 或更高版本，可切回 StikDebug。";
    }
    if (!prepareOnly && pid <= 0) {
        return @"StikJIT 目标 PID 无效。";
    }
    if (![self moduleAvailable]) {
        return [self moduleDisabled]
            ? @"StikJIT 模块已禁用。请在 JIT 设置里启用 StikJIT，或切回 StikDebug。"
            : @"StikJIT 模块不存在。请在 JIT 设置页恢复StikJIT 模块，或切回 StikDebug。";
    }
    NSString *pairingSource = nil;
    NSString *pairingPath = [self pairingFilePathWithSource:&pairingSource];
    if (!pairingPath) {
        return @"未找到配对文件。请先在 SideStore 里完成配对，或在 JIT 设置页导入配对文件。";
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *documents = ZCJITDocumentsPath();
    NSString *tweaksDir = [documents stringByAppendingPathComponent:@"Tweaks"];
    NSString *zcjitDir = [self stikJITDataPath];
    NSString *ddiDir = [self ddiDirectoryPath];
    [fm createDirectoryAtPath:ddiDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *liveProcessID = [self liveProcessBundleIdentifier];
    if (!liveProcessID.length) {
        return @"未找到 LiveProcess 扩展，StikJIT 无法启动。请保留扩展重装 zContainer。";
    }
    NSError *extError = nil;
    NSExtension *ext = [NSExtension extensionWithIdentifier:liveProcessID error:&extError];
    if (!ext) {
        return [NSString stringWithFormat:@"LiveProcess 扩展加载失败：%@。可切回 StikDebug。", extError.localizedDescription ?: @"未知错误"];
    }

    NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
    for (NSString *dir in @[tweaksDir, zcjitDir, pairingPath.stringByDeletingLastPathComponent]) {
        NSData *bookmark = ZCJITBookmarkForPath(dir);
        if (bookmark) {
            [bookmarks addObject:bookmark];
        }
    }
    if (!bookmarks.count) {
        return @"StikJIT 无法取得模块目录的访问书签。可切回 StikDebug。";
    }

    // Result files are per-attach scratch: sweep stale ones
    // before starting so they never accumulate (2.0.0.25).
    ZCJITSweepStaleResults(zcjitDir);
    NSString *resultPath = [zcjitDir stringByAppendingPathComponent:prepareOnly ? @"result-warmup.json" : [NSString stringWithFormat:@"result-%d.json", pid]];
    [fm removeItemAtPath:resultPath error:nil];
    [fm removeItemAtPath:[resultPath stringByAppendingString:@".progress"] error:nil];

    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    userInfo[@"customPayloadDylib"] = ZCJITResolvedPayloadPath();
    userInfo[@"customPayloadEntry"] = @"ZCJITMain";
    userInfo[@"bookmarks"] = bookmarks;
    userInfo[@"lcHomePath"] = documents.stringByDeletingLastPathComponent;
    userInfo[@"targetPID"] = @(pid);
    if (scriptBase64.length) {
        userInfo[@"scriptBase64"] = scriptBase64;
    }
    userInfo[@"forceScript"] = @(forceScript);
    userInfo[@"pairingPath"] = pairingPath;
    userInfo[@"ddiDir"] = ddiDir;
    userInfo[@"returnOnAttach"] = @(interactive);
    userInfo[@"prepareOnly"] = @(prepareOnly);
    userInfo[@"resultPath"] = resultPath;

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = userInfo;

    ZCJITLog(@"attach start pid=%d interactive=%d forceScript=%d script=%@ pairing=%@",
             pid, interactive, forceScript, scriptBase64.length ? @"custom" : @"universal", pairingSource ?: @"?");

    __block NSDictionary *completedResult = nil;
    __block NSError *completedError = nil;
    __block BOOL finished = NO;
    NSLock *doneLock = [NSLock new];
    BOOL onMainThread = NSThread.isMainThread;
    dispatch_semaphore_t sem = onMainThread ? nil : dispatch_semaphore_create(0);

    void (^signalDone)(NSDictionary *, NSError *) = ^(NSDictionary *res, NSError *err) {
        [doneLock lock];
        if (finished) {
            [doneLock unlock];
            return;
        }
        finished = YES;
        completedResult = res;
        completedError = err;
        [doneLock unlock];
        if (onMainThread) {
            CFRunLoopStop(CFRunLoopGetMain());
        } else {
            dispatch_semaphore_signal(sem);
        }
    };

    ZCJITAttachObserver *attachObserver = nil;
    if (interactive) {
        attachObserver = [ZCJITAttachObserver new];
        NSString *notifStr = [NSString stringWithFormat:@"app.reiko.zcontainer.jitbuiltin.attached.%d", pid];
        CFStringRef cfName = (CFStringRef)CFBridgingRetain(notifStr);
        attachObserver.darwinName = cfName;
        attachObserver.onAttached = ^{
            signalDone(@{@"success": @YES, @"attached": @YES, @"stage": @"attached_async"}, nil);
        };
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)attachObserver,
                                        ZCJITDarwinAttachCallback, cfName, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        NSMutableSet *active = ZCJITActiveExtensions();
        @synchronized (active) {
            [active addObject:ext];
        }
    }

    __weak NSExtension *weakExt = ext;
    [ext setRequestCompletionBlock:^(NSUUID *uuid, NSArray *extensionItems) {
        (void)uuid;
        if (interactive) {
            NSMutableSet *active = ZCJITActiveExtensions();
            @synchronized (active) {
                [active removeObject:weakExt];
            }
        }
        NSExtensionItem *first = [extensionItems.firstObject isKindOfClass:NSExtensionItem.class] ? extensionItems.firstObject : nil;
        NSDictionary *res = [first.userInfo isKindOfClass:NSDictionary.class] ? first.userInfo : @{@"success": @YES};
        ZCJITLog(@"helper completed pid=%d success=%d stage=%@", pid, [res[@"success"] boolValue], res[@"stage"] ?: @"?");
        // The payload's own log lines ride the result;
        // keep them in StikJIT.log instead of dropping
        // them with the result file (2.0.0.29).
        for (id entry in ([res[@"logs"] isKindOfClass:NSArray.class] ? res[@"logs"] : @[])) {
            if ([entry isKindOfClass:NSString.class]) {
                ZCJITAppendLogFile([NSString stringWithFormat:@"payload: %@", entry]);
            }
        }
        signalDone(res, nil);
        // The helper is done and its result consumed: its
        // scratch files go (2.0.0.25).
        ZCJITCleanupResultFiles(resultPath);
    }];
    [ext setRequestCancellationBlock:^(NSUUID *uuid, NSError *jitError) {
        (void)uuid;
        if (interactive) {
            NSMutableSet *active = ZCJITActiveExtensions();
            @synchronized (active) {
                [active removeObject:weakExt];
            }
        }
        NSDictionary *res = [jitError.userInfo[@"zcJITResult"] isKindOfClass:NSDictionary.class] ? jitError.userInfo[@"zcJITResult"] : nil;
        ZCJITLog(@"helper cancelled pid=%d error=%@", pid, jitError.localizedDescription ?: @"?");
        signalDone(res, jitError);
        ZCJITCleanupResultFiles(resultPath);
    }];
    [ext setRequestInterruptionBlock:^(NSUUID *uuid) {
        (void)uuid;
        if (interactive) {
            NSMutableSet *active = ZCJITActiveExtensions();
            @synchronized (active) {
                [active removeObject:weakExt];
            }
        }
        NSError *interruptErr = [NSError errorWithDomain:@"ZCJIT" code:2
                                                userInfo:@{NSLocalizedDescriptionKey: @"StikJIT 辅助进程意外退出。可切回 StikDebug。"}];
        if (interrupted) *interrupted = YES;
        ZCJITLog(@"helper interrupted pid=%d", pid);
        signalDone(nil, interruptErr);
        ZCJITCleanupResultFiles(resultPath);
    }];

    [ext beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        if (!uuid) {
            NSError *startErr = [NSError errorWithDomain:@"ZCJIT" code:3
                                                userInfo:@{NSLocalizedDescriptionKey: @"StikJIT 辅助进程启动失败。可切回 StikDebug。"}];
            signalDone(nil, startErr);
        }
    }];

    // Wait for the attach (interactive) or the helper's result,
    // forwarding its progress lines meanwhile. The bound is
    // 90s with a 35s stall limit (2.0.0.46): the old 240s
    // bound matched the guest's own wait, so a dead tunnel
    // (no Wi-Fi, loopback down) left a black window and a
    // blocked launch queue for four minutes. The host
    // pre-downloads the DDI through its engine before
    // attaching, so a healthy attach answers in seconds;
    // a helper that stops reporting progress is stuck, and
    // failing fast lets the guest exit and the person retry.
    NSString *progressPath = [resultPath stringByAppendingString:@".progress"];
    NSUInteger progressOffset = 0;
    CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime deadline = startTime + 90;
    CFAbsoluteTime lastProgressTime = startTime;
    NSString *lastProgressLine = nil;
    BOOL stalled = NO;
    while (!finished && CFAbsoluteTimeGetCurrent() < deadline) {
        if (onMainThread) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.5, false);
        } else {
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)));
        }
        NSData *data = [NSData dataWithContentsOfFile:progressPath];
        if (data.length > progressOffset) {
            NSData *chunk = [data subdataWithRange:NSMakeRange(progressOffset, data.length - progressOffset)];
            progressOffset = data.length;
            lastProgressTime = CFAbsoluteTimeGetCurrent();
            NSString *text = [[NSString alloc] initWithData:chunk encoding:NSUTF8StringEncoding];
            for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
                if (line.length) {
                    lastProgressLine = line;
                    if (progress) {
                        progress(line);
                    }
                }
            }
        }
        if (!finished && CFAbsoluteTimeGetCurrent() - lastProgressTime > 35) {
            stalled = YES;
            break;
        }
    }
    attachObserver = nil;

    if (!finished) {
        ZCJITLog(@"attach %@ pid=%d lastProgress=%@", stalled ? @"stalled" : @"timeout", pid, lastProgressLine ?: @"(none)");
        // A late helper write recreates its file; the next
        // attach's sweep bounds it.
        ZCJITCleanupResultFiles(resultPath);
        return stalled
            ? @"StikJIT 附着无响应（隧道或本地网络可能未通）。请确认回环/VPN 已连接、开发者模式已开启后重试，或切回 StikDebug。"
            : @"StikJIT 附着超时。请确认 LocalDevVPN 已连接、开发者模式已开启，或切回 StikDebug。";
    }
    if (completedResult) {
        if ([completedResult[@"success"] boolValue]) {
            ZCJITLog(@"attach ok pid=%d stage=%@", pid, completedResult[@"stage"] ?: @"?");
            return nil;
        }
        NSString *error = [completedResult[@"error"] isKindOfClass:NSString.class] ? completedResult[@"error"] : @"StikJIT 失败。";
        ZCJITLog(@"attach failed pid=%d stage=%@ error=%@", pid, completedResult[@"stage"] ?: @"?", error);
        return error;
    }
    NSString *error = completedError.localizedDescription ?: @"StikJIT 失败。";
    ZCJITLog(@"attach failed pid=%d error=%@", pid, error);
    return error;
}

@end
