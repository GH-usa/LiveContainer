#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "LCZeusCertificate.h"
#import "ZCJITSpawner.h"
#import "UIKitPrivate.h"
#import "utils.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <objc/message.h>
#import <CommonCrypto/CommonDigest.h>

#include <dlfcn.h>
#include <string.h>
#include <execinfo.h>
#include <sys/stat.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

// 原始 JIT 能力：只看进程本身（越狱或 CS_DEBUGGED），与「忽略
// JIT」开关无关。库验证绕过与 32 位模拟的门控用它——开关开着
// 时调试器真附着了，JIT 就是可用的，不该被开关一票否决。
static BOOL rawJITDebugged(void) {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }

    // check csflags
    int flags = 0;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    // 开关存 App Group shared defaults：宿主设置页写的就是这份，
    // LiveProcess 客体也读得到（standard defaults 在客体里是
    // appex 自己的域，读不到宿主的开关）。
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    return rawJITDebugged();
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}


// 内置 SideStore 诊断日志：Documents/Logs/ZCSS.log（256KB 轮转）。
// 内嵌启动的每一步都留痕，真机失败时一份日志定位。
// 批量写（功耗审计 P2）：常驻 O_APPEND fd + 串行队列 + formatter
// 单例，攒满 4KB 或 1 秒 flush，进后台/终止强制 flush；连续重复
// 行合并计数；不再逐行 NSLog 双写（无 LC_HOME_PATH 时才走 NSLog，
// 那时没有文件可写）。与宿主 Swift 写者共用同一文件靠 O_APPEND
// 保证追加不交错。
static dispatch_queue_t ZCSSLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("zc.zcsslog", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}
static int ZCSSLogFD = -1;
static NSMutableData *ZCSSLogBuffer = nil;
static NSString *ZCSSLogLastMessage = nil;
static NSUInteger ZCSSLogRepeatCount = 0;
static NSUInteger ZCSSLogFlushGeneration = 0;
static BOOL ZCSSLogObserversInstalled = NO;

static NSString *ZCSSLogPath(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    if (!lcHome) {
        return nil;
    }
    NSString *documents = [@(lcHome) stringByAppendingPathComponent:@"Documents"];
    NSString *logs = [documents stringByAppendingPathComponent:@"Logs"];
    NSString *path = [logs stringByAppendingPathComponent:@"ZCSS.log"];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:logs withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *legacy = [documents stringByAppendingPathComponent:@"ZCSS.log"];
        if ([fm fileExistsAtPath:legacy]) {
            if (![fm fileExistsAtPath:path]) {
                [fm moveItemAtPath:legacy toPath:path error:nil];
            } else {
                NSData *legacyData = [NSData dataWithContentsOfFile:legacy];
                if (legacyData.length > 0) {
                    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
                    [handle seekToEndOfFile];
                    [handle writeData:legacyData];
                    [handle closeFile];
                }
                [fm removeItemAtPath:legacy error:nil];
            }
        }
    });
    return path;
}

static void ZCSSLogFlushLocked(void) {
    if (!ZCSSLogBuffer.length) {
        return;
    }
    NSString *path = ZCSSLogPath();
    if (!path) {
        [ZCSSLogBuffer setLength:0];
        return;
    }
    if (ZCSSLogFD >= 0) {
        struct stat info;
        if (fstat(ZCSSLogFD, &info) != 0 || info.st_nlink == 0 || info.st_size > 256 * 1024) {
            close(ZCSSLogFD);
            ZCSSLogFD = -1;
            if (info.st_size > 256 * 1024) {
                unlink(path.fileSystemRepresentation);
            }
        }
    }
    if (ZCSSLogFD < 0) {
        ZCSSLogFD = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (ZCSSLogFD < 0) {
            [ZCSSLogBuffer setLength:0];
            return;
        }
    }
    const uint8_t *bytes = ZCSSLogBuffer.bytes;
    NSUInteger remaining = ZCSSLogBuffer.length;
    while (remaining > 0) {
        ssize_t written = write(ZCSSLogFD, bytes, remaining);
        if (written <= 0) {
            break;
        }
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    [ZCSSLogBuffer setLength:0];
}

static void ZCSSLogAppendLineLocked(NSString *message) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
    });
    if (!ZCSSLogBuffer) {
        ZCSSLogBuffer = [NSMutableData data];
    }
    NSString *line = [NSString stringWithFormat:@"%@ [LCBootstrap] %@\n", [formatter stringFromDate:[NSDate date]], message];
    [ZCSSLogBuffer appendData:[line dataUsingEncoding:NSUTF8StringEncoding]];
}

static void ZCSSLogScheduleFlushLocked(void) {
    NSUInteger generation = ++ZCSSLogFlushGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), ZCSSLogQueue(), ^{
        if (generation == ZCSSLogFlushGeneration) {
            ZCSSLogFlushLocked();
        }
    });
}

// 非 static：NSUserDefaults.m 的客体语言继承也要往 ZCSS.log 留痕。
void ZCSSLog(NSString *message) {
    if (!ZCSSLogPath()) {
        NSLog(@"[ZCSS] %@", message);
        return;
    }
    dispatch_async(ZCSSLogQueue(), ^{
        if (!ZCSSLogObserversInstalled) {
            ZCSSLogObserversInstalled = YES;
            // Notification names as literals: LiveContainerShared must
            // not link UIKit (it loads at guest launch), so the
            // UIApplication* symbols stay unreferenced.
            for (NSNotificationName name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationWillTerminateNotification"]) {
                [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
                    dispatch_sync(ZCSSLogQueue(), ^{
                        ZCSSLogFlushLocked();
                    });
                }];
            }
        }
        // 连续重复行只计数，下一条不同行（或攒满 100 条）时补
        // 一行汇总，心跳类高频行不再刷满文件。
        if ([message isEqualToString:ZCSSLogLastMessage]) {
            ZCSSLogRepeatCount++;
            if (ZCSSLogRepeatCount >= 100) {
                ZCSSLogAppendLineLocked([NSString stringWithFormat:@"(previous line repeated %lu times)", (unsigned long)ZCSSLogRepeatCount]);
                ZCSSLogRepeatCount = 0;
                ZCSSLogFlushLocked();
            }
            return;
        }
        if (ZCSSLogRepeatCount > 0) {
            ZCSSLogAppendLineLocked([NSString stringWithFormat:@"(previous line repeated %lu times)", (unsigned long)ZCSSLogRepeatCount]);
            ZCSSLogRepeatCount = 0;
        }
        ZCSSLogLastMessage = [message copy];
        ZCSSLogAppendLineLocked(message);
        if (ZCSSLogBuffer.length >= 4096) {
            ZCSSLogFlushLocked();
        } else {
            ZCSSLogScheduleFlushLocked();
        }
    });
}

// 供 Dyld.m 的客体诊断共用同一份 ZCSS.log。
void ZCWriteDiagnosticLog(NSString *message) {
    ZCSSLog(message);
}

// Synchronous flush (2.0.0.63): the buffered log
// flushes on a one-second timer, so a launch that
// dies inside its first second leaves no trace —
// the 2.0.0.62 font crash produced a log with no
// 2.0.0.62 lines at all. Startup milestones and
// font decisions flush immediately.
void ZCFlushDiagnosticLog(void) {
    if (!ZCSSLogPath()) return;
    dispatch_sync(ZCSSLogQueue(), ^{
        ZCSSLogFlushLocked();
    });
}

// Preload fuse marker (2.0.0.6): main.c writes Library/preloadAttempted.txt
// before dlopening the preload queue. Reaching a live UI (desktop first
// frame, or a guest scene activation) clears it; a launch that dies or
// wedges before that leaves it for the next launch to fuse on.
void ZCClearPreloadAttemptMarker(void) {
    const char *home = getenv("LC_HOME_PATH") ?: getenv("HOME");
    if (!home) return;
    NSString *path = [NSString stringWithFormat:@"%s/Library/preloadAttempted.txt", home];
    if ([NSFileManager.defaultManager fileExistsAtPath:path]) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        ZCSSLog(@"[ZC] preload attempt marker cleared (launch reached live UI)");
    }
}

// Global-module quarantine (2.0.0.12, generalized from the
// 2.0.0.11 translator isolation): before the host assist
// dlopens a global module inside the SS guest, it records the
// attempt in Library/moduleAttempt-<name>.txt with the module
// file's identity (size + modification time). Reaching a live
// scene clears every marker. If a marker survives with the
// same identity, the previous attempt died with the process:
// skip that module this launch so SideStore always opens
// (renewal first). A replaced module file has a new identity
// and is tried again. A clean dlopen failure clears its own
// marker — it is not a crash.
static NSString *ZCModuleAttemptMarkerPath(NSString *moduleName) {
    const char *home = getenv("LC_HOME_PATH") ?: getenv("HOME");
    if (!home) return nil;
    return [NSString stringWithFormat:@"%s/Library/moduleAttempt-%@.txt", home, moduleName];
}

static void ZCClearModuleAttemptMarkers(void) {
    const char *home = getenv("LC_HOME_PATH") ?: getenv("HOME");
    if (!home) return;
    NSString *library = [NSString stringWithFormat:@"%s/Library", home];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *name in [fm contentsOfDirectoryAtPath:library error:nil]) {
        if ([name hasPrefix:@"moduleAttempt-"] && [name hasSuffix:@".txt"]) {
            [fm removeItemAtPath:[library stringByAppendingPathComponent:name] error:nil];
        }
    }
}

static NSString *ZCModuleFileIdentity(NSString *path) {
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    if (!attrs) return nil;
    return [NSString stringWithFormat:@"%llu:%.3f",
            attrs.fileSize,
            attrs.fileModificationDate.timeIntervalSince1970];
}

// The host bundle's Frameworks folder from wherever this
// process runs: in a LiveProcess guest the main bundle is
// LiveProcess.appex, two levels below the host bundle, so a
// plain bundlePath/Frameworks path names nothing there
// (2.0.0.21: TweakLoader silently never loaded in the
// SideStore window guest for exactly this reason).
static NSString *ZCHostFrameworksPath(void) {
    NSString *bundlePath = lcMainBundle.bundlePath;
    if ([bundlePath hasSuffix:@".appex"]) {
        return [bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent
                stringByAppendingPathComponent:@"Frameworks"];
    }
    return [bundlePath stringByAppendingPathComponent:@"Frameworks"];
}

// Whether a dlopen failure is the sandbox / library
// validation refusing the file's signature, as opposed to
// the module itself being broken.
static BOOL ZCIsSignatureRefusal(const char *error) {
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

// Loads the built-in SideStoreTranslator into the SS guest
// (2.0.0.29): the payload is the bundled Frameworks copy the
// install signed with the host team, loaded directly by the
// host assist — no Tweaks module file stands between. The
// Settings > General toggle (zc.translatorEnabled, on unless
// turned off) gates it, and the same quarantine as the
// global modules applies, so a translator that ever killed
// this guest is skipped on the next launch and SideStore
// still opens (renewal first). The table still comes from
// Documents; only the payload's home changed.
static void ZCLoadBuiltInTranslatorIntoSideStoreGuest(void) {
    id enabled = [lcUserDefaults objectForKey:@"zc.translatorEnabled"];
    if (enabled && ![enabled boolValue]) {
        ZCSSLog(@"[ZC] translator builtin skipped (disabled in settings)");
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *modulePath = [ZCHostFrameworksPath() stringByAppendingPathComponent:@"SideStoreTranslator.dylib"];
    if (![fm fileExistsAtPath:modulePath]) {
        ZCSSLog(@"[ZC] translator builtin missing at Frameworks/SideStoreTranslator.dylib, skipped");
        return;
    }
    NSString *identity = ZCModuleFileIdentity(modulePath);
    NSString *markerPath = ZCModuleAttemptMarkerPath(@"SideStoreTranslator");
    NSString *attempted = markerPath ? [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil] : nil;
    if (identity && attempted && [attempted isEqualToString:identity]) {
        ZCSSLog([NSString stringWithFormat:@"[ZC] module quarantine: skipped SideStoreTranslator.dylib (previous attempt did not complete) identity=%@", identity]);
        return;
    }
    if (identity && markerPath) {
        [identity writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    void *existing = dlopen(modulePath.UTF8String, RTLD_LAZY|RTLD_NOLOAD);
    void *handle = dlopen(modulePath.UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    const char *dlError = handle ? NULL : dlerror();
    ZCSSLog([NSString stringWithFormat:@"[ZC] module inject guest=builtinSideStore module=SideStoreTranslator.dylib builtin=1 preloaded=%d dlopen=%@%@",
             existing ? 1 : 0, handle ? @"ok" : @"failed",
             dlError ? [NSString stringWithFormat:@" err=%s", dlError] : @""]);
    if (!handle && markerPath) {
        [fm removeItemAtPath:markerPath error:nil];
    }
}

// Loads the user's global modules into the SS guest. The SS
// guest carries dontInjectTweakLoader=YES, so TweakLoader
// skips global modules and the classic-launch preload chain
// misses LiveProcess / multitasking launches; the host assist
// loads them explicitly, each under the quarantine above.
// Fail-closed per module: any failure just leaves that module
// out of SideStore.
static void ZCLoadGlobalModulesIntoSideStoreGuest(NSString *tweakFolder) {
    if (!tweakFolder.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *entries = [[fm contentsOfDirectoryAtPath:tweakFolder error:nil]
        sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *entry in entries) {
        NSString *modulePath = nil;
        NSString *moduleName = nil;
        if ([entry hasSuffix:@".dylib"]) {
            modulePath = [tweakFolder stringByAppendingPathComponent:entry];
            moduleName = entry.stringByDeletingPathExtension;
        } else if ([entry hasSuffix:@".framework"]) {
            moduleName = entry.stringByDeletingPathExtension;
            modulePath = [[tweakFolder stringByAppendingPathComponent:entry] stringByAppendingPathComponent:moduleName];
        } else {
            continue;
        }
        // The translator is built in (2.0.0.29) and loads
        // from the bundle above; a same-named file someone
        // copied into Tweaks must not load a second copy
        // over it.
        if ([entry isEqualToString:@"SideStoreTranslator.dylib"]) continue;
        NSString *disabledPath = [[tweakFolder stringByAppendingPathComponent:entry] stringByAppendingString:@".disabled"];
        if ([fm fileExistsAtPath:disabledPath]) continue;
        if (![fm fileExistsAtPath:modulePath]) continue;
        NSString *identity = ZCModuleFileIdentity(modulePath);
        NSString *markerPath = ZCModuleAttemptMarkerPath(moduleName);
        NSString *attempted = markerPath ? [NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil] : nil;
        if (identity && attempted && [attempted isEqualToString:identity]) {
            ZCSSLog([NSString stringWithFormat:@"[ZC] module quarantine: skipped %@ (previous attempt did not complete) identity=%@", entry, identity]);
            continue;
        }
        if (identity && markerPath) {
            [identity writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        void *existing = dlopen(modulePath.UTF8String, RTLD_LAZY|RTLD_NOLOAD);
        void *handle = dlopen(modulePath.UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        const char *dlError = handle ? NULL : dlerror();
        ZCSSLog([NSString stringWithFormat:@"[ZC] module inject guest=builtinSideStore module=%@ preloaded=%d dlopen=%@%@",
                 entry, existing ? 1 : 0, handle ? @"ok" : @"failed",
                 dlError ? [NSString stringWithFormat:@" err=%s", dlError] : @""]);
        if (!handle && ZCIsSignatureRefusal(dlError)) {
            // The seeded copy carries the build team's
            // signature until something re-signs it with the
            // host team, and re-signing needs a certificate
            // the host may not hold. The bundled copy in
            // Frameworks/ was signed with the host team when
            // the app was installed, so it loads in this
            // appex either way (2.0.0.21). Same module bytes;
            // the table still comes from Documents.
            NSString *bundledPath = [ZCHostFrameworksPath() stringByAppendingPathComponent:entry];
            if ([entry hasSuffix:@".framework"]) {
                bundledPath = [bundledPath stringByAppendingPathComponent:moduleName];
            }
            if ([fm fileExistsAtPath:bundledPath]) {
                handle = dlopen(bundledPath.UTF8String, RTLD_LAZY|RTLD_GLOBAL);
                const char *fallbackError = handle ? NULL : dlerror();
                ZCSSLog([NSString stringWithFormat:@"[ZC] module inject guest=builtinSideStore module=%@ fallback=bundled dlopen=%@%@",
                         entry, handle ? @"ok" : @"failed",
                         fallbackError ? [NSString stringWithFormat:@" err=%s", fallbackError] : @""]);
            }
        }
        if (!handle && markerPath) {
            [fm removeItemAtPath:markerPath error:nil];
        }
    }
}

// The launch cover windows (2.0.0.8, first-frame dismissal
// 2.0.0.9), held until they come down. See the install calls in
// invokeAppMain (guest) and LiveContainerMain (host return).
static id ZCGuestCoverWindow = nil;
static BOOL ZCGuestCoverDown = NO;
static id ZCGuestCoverScene = nil;
static BOOL ZCGuestCoverActivated = NO;
static NSInteger ZCGuestCoverReadyPolls = 0;
static NSTimeInterval ZCGuestCoverUpAt = 0;
static BOOL ZCGuestCoverContentLogged = NO;

static id ZCHostCoverWindow = nil;
static BOOL ZCHostCoverDown = NO;
static id ZCHostCoverScene = nil;
static BOOL ZCHostCoverActivated = NO;
static BOOL ZCHostCoverDesktopFrame = NO;
static NSInteger ZCHostCoverReadyPolls = 0;
static NSTimeInterval ZCHostCoverUpAt = 0;
static BOOL ZCHostCoverContentLogged = NO;
static BOOL ZCHostCoverFromWallpaper = NO;

// The desktop snapshot the Home Screen saved before the swap
// (2.0.0.10), for a scene of `sceneSize` points; nil when none
// fits, and the cover keeps the wallpaper.
static id ZCDesktopSnapshotImageForScene(id scene) {
    @try {
        Class imageClass = NSClassFromString(@"UIImage");
        if (!imageClass || !lcAppGroupPath.length) {
            return nil;
        }
        id coordinateSpace = ((id (*)(id, SEL))objc_msgSend)(scene, @selector(coordinateSpace));
        CGRect sceneBounds = ((CGRect (*)(id, SEL))objc_msgSend)(coordinateSpace, @selector(bounds));
        // One snapshot per orientation (2.0.0.31): read the
        // file matching this scene's shape first, so a
        // landscape capture can't evict the portrait desktop
        // a portrait cold start needs. Any saved snapshot
        // stands (2.0.0.32): the cover fills the screen
        // aspect-fill either way, and a slightly off-shape
        // desktop beats a black cover — the .31 rejection
        // left cold starts black whenever the metadata and
        // the settling scene disagreed. The other
        // orientation's file is the last resort.
        BOOL sceneLandscape = sceneBounds.size.width > sceneBounds.size.height;
        NSArray *names = sceneLandscape
            ? @[@"DesktopSnapshotLandscape", @"DesktopSnapshot"]
            : @[@"DesktopSnapshot", @"DesktopSnapshotLandscape"];
        for (NSString *base in names) {
            // A snapshot saved before the current
            // wallpaper was written shows the previous
            // wallpaper (2.0.0.83): covering a cold
            // start with it flashes that wallpaper
            // before the desktop lands. The wallpaper
            // picture's write time is the freshness
            // line; a snapshot older than it is
            // skipped and the cover falls back to the
            // current wallpaper below.
            NSString *metadataPath0 = [lcAppGroupPath stringByAppendingPathComponent:[base stringByAppendingString:@".json"]];
            NSData *metadataData0 = [NSData dataWithContentsOfFile:metadataPath0];
            NSDictionary *metadata0 = metadataData0 ? [NSJSONSerialization JSONObjectWithData:metadataData0 options:0 error:nil] : nil;
            double savedAt = [metadata0[@"timestamp"] doubleValue];
            NSArray *supportDirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
            NSString *wallpaperPath = supportDirs.firstObject ? [supportDirs.firstObject stringByAppendingPathComponent:@"Wallpaper.jpg"] : nil;
            NSDate *wallpaperAt = wallpaperPath.length
                ? [[NSFileManager defaultManager] attributesOfItemAtPath:wallpaperPath error:nil][NSFileModificationDate]
                : nil;
            if (savedAt > 0 && wallpaperAt && savedAt < wallpaperAt.timeIntervalSince1970) {
                ZCSSLog([NSString stringWithFormat:@"[ZC] desktop snapshot %@ stale (older than current wallpaper), skipping", base]);
                continue;
            }
            NSString *imagePath = [lcAppGroupPath stringByAppendingPathComponent:[base stringByAppendingString:@".png"]];
            id image = ((id (*)(id, SEL, id))objc_msgSend)(imageClass, @selector(imageWithContentsOfFile:), imagePath);
            if (image) {
                NSString *metadataPath = [lcAppGroupPath stringByAppendingPathComponent:[base stringByAppendingString:@".json"]];
                NSData *metadataData = [NSData dataWithContentsOfFile:metadataPath];
                NSDictionary *metadata = metadataData ? [NSJSONSerialization JSONObjectWithData:metadataData options:0 error:nil] : nil;
                ZCSSLog([NSString stringWithFormat:@"[ZC] desktop snapshot loaded %@ snapshot=%.0fx%.0f scene=%.0fx%.0f", base, [metadata[@"width"] doubleValue], [metadata[@"height"] doubleValue], sceneBounds.size.width, sceneBounds.size.height]);
                return image;
            }
        }
        ZCSSLog([NSString stringWithFormat:@"[ZC] desktop snapshot missing scene=%.0fx%.0f", sceneBounds.size.width, sceneBounds.size.height]);
        return nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSString *ZCCoverSceneID(id scene) {
    @try {
        id session = ((id (*)(id, SEL))objc_msgSend)(scene, @selector(session));
        return ((id (*)(id, SEL))objc_msgSend)(session, @selector(persistentIdentifier)) ?: @"?";
    } @catch (__unused NSException *exception) {
        return @"?";
    }
}

static void ZCFadeOutCoverWindow(id window) {
    Class viewClass = NSClassFromString(@"UIView");
    if (!viewClass) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), YES);
        return;
    }
    ((void (*)(id, SEL, double, void (^)(void), void (^)(BOOL)))objc_msgSend)(
        viewClass, @selector(animateWithDuration:animations:completion:), 0.15,
        ^{
            ((void (*)(id, SEL, double))objc_msgSend)(window, @selector(setAlpha:), 0.0);
        },
        ^(__unused BOOL finished) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), YES);
        });
}

static void ZCRemoveGuestLaunchCover(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ZCGuestCoverDown || !ZCGuestCoverWindow) {
            return;
        }
        ZCGuestCoverDown = YES;
        id window = ZCGuestCoverWindow;
        ZCGuestCoverWindow = nil;
        ZCGuestCoverScene = nil;
        ZCFadeOutCoverWindow(window);
        ZCSSLog([NSString stringWithFormat:@"[ZC] guest launch cover down reason=%@ elapsed=%.3f t=%.3f", reason, [NSDate date].timeIntervalSince1970 - ZCGuestCoverUpAt, [NSDate date].timeIntervalSince1970]);
    });
}

// A disconnect before the cover's frame arrived orphans the
// window; the cover reinstalls on the scene's return instead
// of staying down for the rest of the swap (2.0.0.10).
static void ZCGuestCoverSceneDisconnected(id scene) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ZCGuestCoverDown || scene != ZCGuestCoverScene) {
            return;
        }
        ((void (*)(id, SEL, BOOL))objc_msgSend)(ZCGuestCoverWindow, @selector(setHidden:), YES);
        ZCGuestCoverWindow = nil;
        ZCGuestCoverScene = nil;
        ZCGuestCoverActivated = NO;
        ZCGuestCoverReadyPolls = 0;
        // Bisect gate (2.0.0.14): no reinstall after a
        // disconnect. The 2.0.0.9 cover stayed down; the
        // re-arm is a 2.0.0.10 addition inside the death
        // window, and a missing cover only risks a flash.
        ZCGuestCoverDown = YES;
        ZCSSLog(@"[ZC] guest launch cover scene disconnected, staying down");
    });
}

static void ZCRemoveHostLaunchCover(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ZCHostCoverDown || !ZCHostCoverWindow) {
            return;
        }
        ZCHostCoverDown = YES;
        id window = ZCHostCoverWindow;
        ZCHostCoverWindow = nil;
        ZCHostCoverScene = nil;
        ZCFadeOutCoverWindow(window);
        ZCSSLog([NSString stringWithFormat:@"[ZC] host launch cover down reason=%@ elapsed=%.3f t=%.3f", reason, [NSDate date].timeIntervalSince1970 - ZCHostCoverUpAt, [NSDate date].timeIntervalSince1970]);
        ZCFlushDiagnosticLog();
    });
}

static void ZCHostCoverSceneDisconnected(id scene) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ZCHostCoverDown || scene != ZCHostCoverScene) {
            return;
        }
        ((void (*)(id, SEL, BOOL))objc_msgSend)(ZCHostCoverWindow, @selector(setHidden:), YES);
        ZCHostCoverWindow = nil;
        ZCHostCoverScene = nil;
        ZCHostCoverActivated = NO;
        ZCHostCoverReadyPolls = 0;
        // Bisect gate (2.0.0.14): no reinstall after a
        // disconnect, as the guest cover.
        ZCHostCoverDown = YES;
        ZCSSLog(@"[ZC] host launch cover scene disconnected, staying down");
    });
}

// Whether the scene is foreground-active right now, read
// fresh each poll: a latched activation flag survives the
// resign cycle that orphans covers (2.0.0.10).
static BOOL ZCCoverSceneIsActive(id scene) {
    if (!scene) {
        return NO;
    }
    @try {
        long state = ((long (*)(id, SEL))objc_msgSend)(scene, @selector(activationState));
        return state == 0; // UISceneActivationStateForegroundActive
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

// Whether the scene shows a real, laid-out content window
// under the cover: a visible window in this scene, below the
// cover's level, whose root view has real bounds. Window
// existence alone released covers onto unrendered content
// (2.0.0.10). The guest Home button's window stands at the
// cover's own level and does not count.
static BOOL ZCCoverSceneShowsContent(id scene, id coverWindow) {
    if (!scene) {
        return NO;
    }
    @try {
        NSArray *windows = ((id (*)(id, SEL))objc_msgSend)(scene, @selector(windows));
        for (id window in windows) {
            if (window == coverWindow) {
                continue;
            }
            BOOL hidden = ((BOOL (*)(id, SEL))objc_msgSend)(window, @selector(isHidden));
            double alpha = ((double (*)(id, SEL))objc_msgSend)(window, @selector(alpha));
            double level = ((double (*)(id, SEL))objc_msgSend)(window, @selector(windowLevel));
            id root = ((id (*)(id, SEL))objc_msgSend)(window, @selector(rootViewController));
            if (hidden || alpha <= 0 || level >= 2000 || !root) {
                continue;
            }
            id rootView = ((id (*)(id, SEL))objc_msgSend)(root, @selector(view));
            CGRect rootBounds = ((CGRect (*)(id, SEL))objc_msgSend)(rootView, @selector(bounds));
            if (rootBounds.size.width > 0 && rootBounds.size.height > 0) {
                return YES;
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return NO;
}

// The cover comes down only once the content under it has
// actually rendered: scene active, a content window visible,
// held for two consecutive polls (about two frames at 60Hz and
// then some). The 2.0.0.8 cover left 0.3s after activation
// whether or not the guest had drawn, and the gap showed
// SpringBoard. A five-second cap still fails open.
static void ZCPollGuestCover(void) {
    if (ZCGuestCoverDown || !ZCGuestCoverWindow) {
        return;
    }
    BOOL showsContent = ZCCoverSceneShowsContent(ZCGuestCoverScene, ZCGuestCoverWindow);
    if (showsContent && !ZCGuestCoverContentLogged) {
        ZCGuestCoverContentLogged = YES;
        ZCSSLog([NSString stringWithFormat:@"[ZC] guest content window visible t=%.3f", [NSDate date].timeIntervalSince1970]);
    }
    if (ZCGuestCoverActivated && ZCCoverSceneIsActive(ZCGuestCoverScene) && showsContent) {
        if (++ZCGuestCoverReadyPolls >= 2) {
            ZCRemoveGuestLaunchCover(@"first-frame");
            return;
        }
    } else {
        ZCGuestCoverReadyPolls = 0;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ZCPollGuestCover();
    });
}

static void ZCPollHostCover(void) {
    if (ZCHostCoverDown || !ZCHostCoverWindow) {
        return;
    }
    // Keep the cover image pinned to the window's
    // real bounds on every poll (2.0.0.83): the
    // connect-time frame and the one activation
    // re-pin could both read a zero or unsettled
    // bounds, leaving the cover image at a zero
    // frame over the black window — the occasional
    // cold start that showed black, then the
    // wallpaper when the cover came down.
    @try {
        CGRect coverBounds = ((CGRect (*)(id, SEL))objc_msgSend)(ZCHostCoverWindow, @selector(bounds));
        if (coverBounds.size.width > 0 && coverBounds.size.height > 0) {
            id root = ((id (*)(id, SEL))objc_msgSend)(ZCHostCoverWindow, @selector(rootViewController));
            id rootView = root ? ((id (*)(id, SEL))objc_msgSend)(root, @selector(view)) : nil;
            NSArray *subviews = rootView ? ((id (*)(id, SEL))objc_msgSend)(rootView, @selector(subviews)) : nil;
            for (id subview in subviews) {
                CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(subview, @selector(frame));
                if (!CGRectEqualToRect(frame, coverBounds)) {
                    ((void (*)(id, SEL, CGRect))objc_msgSend)(subview, @selector(setFrame:), coverBounds);
                }
            }
        }
    } @catch (__unused NSException *exception) {
    }
    BOOL showsContent = ZCCoverSceneShowsContent(ZCHostCoverScene, ZCHostCoverWindow);
    if (showsContent && !ZCHostCoverContentLogged) {
        ZCHostCoverContentLogged = YES;
        ZCSSLog([NSString stringWithFormat:@"[ZC] host content window visible t=%.3f", [NSDate date].timeIntervalSince1970]);
    }
    BOOL active = ZCHostCoverActivated && ZCCoverSceneIsActive(ZCHostCoverScene);
    NSTimeInterval elapsed = [NSDate date].timeIntervalSince1970 - ZCHostCoverUpAt;
    // The system's glass tint （色调更深） rides in on the scene's
    // trait collection a beat after activation; revealing the
    // desktop before it lands shows clear glass flipping to
    // tinted (2.0.0.31). The cover stays until the trait
    // collection stops changing, so the flip happens under the
    // snapshot, which already carries the settled look.
    static NSUInteger ZCHostCoverTraitHash = 0;
    static NSInteger ZCHostCoverTraitStablePolls = 0;
    NSUInteger traitHash = 0;
    @try {
        id traits = ((id (*)(id, SEL))objc_msgSend)(ZCHostCoverScene, @selector(traitCollection));
        traitHash = traits ? (NSUInteger)((NSUInteger (*)(id, SEL))objc_msgSend)(traits, @selector(hash)) : 0;
    } @catch (__unused NSException *exception) {
        traitHash = 0;
    }
    if (traitHash != 0 && traitHash == ZCHostCoverTraitHash) {
        ZCHostCoverTraitStablePolls++;
    } else {
        ZCHostCoverTraitHash = traitHash;
        ZCHostCoverTraitStablePolls = 0;
    }
    BOOL traitsSettled = ZCHostCoverTraitStablePolls >= 4 || traitHash == 0;
    // The desktop's presented-frame signal is the release
    // (2.0.0.10); a visible window alone only stands in after
    // 2.5s, when the signal itself must have been lost.
    BOOL contentReady = (ZCHostCoverDesktopFrame && active && showsContent && traitsSettled) ||
        (elapsed > 2.5 && active && showsContent);
    if (contentReady) {
        if (++ZCHostCoverReadyPolls >= 2) {
            ZCRemoveHostLaunchCover(ZCHostCoverDesktopFrame ? @"desktop-frame" : @"fallback");
            return;
        }
    } else {
        ZCHostCoverReadyPolls = 0;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ZCPollHostCover();
    });
}

// The default wallpaper (2.0.0.73): since 2.0.0.72 it ships as
// a loose HEIC at the bundle root, which imageNamed: does not
// resolve — the .72 desktop and covers came up black. Load it
// by explicit bundle path instead, and leave the path and the
// outcome in ZCSS.log either way, so the next black screen
// names its own cause.
static id ZCDefaultWallpaperImage(void) {
    Class imageClass = NSClassFromString(@"UIImage");
    Class deviceClass = NSClassFromString(@"UIDevice");
    if (!imageClass) {
        ZCSSLog(@"[ZC] default wallpaper load failed: UIImage unavailable");
        return nil;
    }
    id device = deviceClass ? ((id (*)(id, SEL))objc_msgSend)(deviceClass, @selector(currentDevice)) : nil;
    long idiom = device ? ((long (*)(id, SEL))objc_msgSend)(device, @selector(userInterfaceIdiom)) : 0;
    NSString *name = idiom == 1 ? @"DefaultWallpaperPad" : @"DefaultWallpaperPhone";
    NSBundle *bundle = lcMainBundle ?: NSBundle.mainBundle;
    NSString *path = [bundle pathForResource:name ofType:@"heic"];
    if (!path.length) {
        ZCSSLog([NSString stringWithFormat:@"[ZC] default wallpaper load failed: %@.heic not found in bundle %@", name, bundle.bundlePath]);
        return nil;
    }
    id image = ((id (*)(id, SEL, id))objc_msgSend)(imageClass, @selector(imageWithContentsOfFile:), path);
    if (!image) {
        ZCSSLog([NSString stringWithFormat:@"[ZC] default wallpaper load failed: %@ did not decode", path]);
        return nil;
    }
    ZCSSLog([NSString stringWithFormat:@"[ZC] default wallpaper loaded %@", path]);
    return image;
}

__attribute__((unused)) static void ZCInstallGuestLaunchCover(void) {
    // LiveProcess guests render inside the host's scene; there is
    // no first frame of their own to cover.
    if (isLiveProcess) {
        return;
    }
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneWillConnectNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (ZCGuestCoverWindow || ZCGuestCoverDown) {
            return;
        }
        @try {
            id scene = note.object;
            id session = ((id (*)(id, SEL))objc_msgSend)(scene, @selector(session));
            NSString *role = ((id (*)(id, SEL))objc_msgSend)(session, @selector(role));
            if (![role isEqualToString:@"UIWindowSceneSessionRoleApplication"]) {
                return;
            }
            Class windowClass = NSClassFromString(@"UIWindow");
            Class viewControllerClass = NSClassFromString(@"UIViewController");
            Class colorClass = NSClassFromString(@"UIColor");
            if (!windowClass || !viewControllerClass || !colorClass) {
                return;
            }
            id window = ((id (*)(id, SEL, id))objc_msgSend)([windowClass alloc], @selector(initWithWindowScene:), scene);
            // Above the guest's own windows (alert level + 1, as
            // the guest Home button's window stands), never key:
            // the guest keeps the keyboard and first responder.
            ((void (*)(id, SEL, double))objc_msgSend)(window, @selector(setWindowLevel:), 2001.0);
            id black = ((id (*)(id, SEL))objc_msgSend)(colorClass, @selector(blackColor));
            ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setBackgroundColor:), black);

            id controller = ((id (*)(id, SEL))objc_msgSend)([viewControllerClass alloc], @selector(init));
            id view = ((id (*)(id, SEL))objc_msgSend)(controller, @selector(view));
            ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setBackgroundColor:), black);
            {
                // Every classic launch lands on the wallpaper
                // launch screen, so every guest's cover is the
                // wallpaper: launch screen, cover and guest meet
                // without a seam (2.0.0.9; SideStore-only before).
                Class imageViewClass = NSClassFromString(@"UIImageView");
                id image = ZCDefaultWallpaperImage();
                if (image && imageViewClass) {
                    id imageView = ((id (*)(id, SEL, id))objc_msgSend)([imageViewClass alloc], @selector(initWithImage:), image);
                    // ScaleAspectFill, flexible width and height.
                    ((void (*)(id, SEL, long))objc_msgSend)(imageView, @selector(setContentMode:), 2);
                    ((void (*)(id, SEL, unsigned long))objc_msgSend)(imageView, @selector(setAutoresizingMask:), 18);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(imageView, @selector(setClipsToBounds:), YES);
                    ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(addSubview:), imageView);
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setRootViewController:), controller);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), NO);
                    // Geometry pinned once the window is in its
                    // scene (2.0.0.10).
                    ((void (*)(id, SEL))objc_msgSend)(view, @selector(layoutIfNeeded));
                    CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(view, @selector(bounds));
                    ((void (*)(id, SEL, CGRect))objc_msgSend)(imageView, @selector(setFrame:), bounds);
                } else {
                    // No wallpaper to show: the system
                    // background, following light and dark,
                    // instead of a black cover (2.0.0.73).
                    id systemBackground = ((id (*)(id, SEL))objc_msgSend)(colorClass, @selector(systemBackgroundColor));
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setBackgroundColor:), systemBackground);
                    ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setBackgroundColor:), systemBackground);
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setRootViewController:), controller);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), NO);
                }
            }
            ZCGuestCoverWindow = window;
            ZCGuestCoverScene = scene;
            if (ZCGuestCoverUpAt == 0) {
                ZCGuestCoverUpAt = [NSDate date].timeIntervalSince1970;
            }
            ZCSSLog([NSString stringWithFormat:@"[ZC] guest launch cover up sideStore=%d scene=%@ t=%.3f", isSideStore, ZCCoverSceneID(scene), [NSDate date].timeIntervalSince1970]);
            ZCPollGuestCover();
            // Hard cap: whatever the guest does, the cover is down
            // five seconds after it first went up, reinstalls
            // included.
            NSTimeInterval remaining = 5 - ([NSDate date].timeIntervalSince1970 - ZCGuestCoverUpAt);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(remaining, 0.1) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ZCRemoveGuestLaunchCover(@"timeout");
            });
        } @catch (NSException *exception) {
            ZCSSLog([NSString stringWithFormat:@"[ZC] guest launch cover failed: %@", exception]);
            ZCGuestCoverWindow = nil;
            ZCGuestCoverDown = YES;
        }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidActivateNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        // The scene is live; the poll takes the cover down once
        // the guest's own first content is under it.
        ZCGuestCoverActivated = YES;
        ZCSSLog([NSString stringWithFormat:@"[ZC] guest scene activated scene=%@ t=%.3f", ZCCoverSceneID(note.object), [NSDate date].timeIntervalSince1970]);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidDisconnectNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        ZCGuestCoverSceneDisconnected(note.object);
    }];
}

// The host return cover (2.0.0.9): coming back from a guest is
// the same process swap in reverse, and the desktop needs the
// same first-frame cover the guest gets. Installed once per
// host process; dismissed on the desktop's first frame (the
// springboard posts ZCDesktopFirstFrame after its first layout),
// with the window-visible poll as fallback and a five-second
// cap. Cold starts get the same cover — the launch screen hands
// over to it seamlessly.
static void ZCInstallHostLaunchCover(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:@"ZCDesktopFirstFrame" object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        ZCHostCoverDesktopFrame = YES;
        ZCSSLog([NSString stringWithFormat:@"[ZC] desktop presented-frame signal received t=%.3f", [NSDate date].timeIntervalSince1970]);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneWillConnectNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (ZCHostCoverWindow || ZCHostCoverDown) {
            return;
        }
        @try {
            id scene = note.object;
            id session = ((id (*)(id, SEL))objc_msgSend)(scene, @selector(session));
            NSString *role = ((id (*)(id, SEL))objc_msgSend)(session, @selector(role));
            if (![role isEqualToString:@"UIWindowSceneSessionRoleApplication"]) {
                return;
            }
            Class windowClass = NSClassFromString(@"UIWindow");
            Class viewControllerClass = NSClassFromString(@"UIViewController");
            Class colorClass = NSClassFromString(@"UIColor");
            if (!windowClass || !viewControllerClass || !colorClass) {
                return;
            }
            id window = ((id (*)(id, SEL, id))objc_msgSend)([windowClass alloc], @selector(initWithWindowScene:), scene);
            ((void (*)(id, SEL, double))objc_msgSend)(window, @selector(setWindowLevel:), 2001.0);
            id black = ((id (*)(id, SEL))objc_msgSend)(colorClass, @selector(blackColor));
            ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setBackgroundColor:), black);
            id controller = ((id (*)(id, SEL))objc_msgSend)([viewControllerClass alloc], @selector(init));
            id view = ((id (*)(id, SEL))objc_msgSend)(controller, @selector(view));
            ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setBackgroundColor:), black);
            BOOL fromSnapshot = NO;
            {
                Class imageClass = NSClassFromString(@"UIImage");
                Class imageViewClass = NSClassFromString(@"UIImageView");
                // The desktop as it was left, when a snapshot
                // fits this scene (2.0.0.10); the wallpaper
                // otherwise.
                id image = ZCDesktopSnapshotImageForScene(scene);
                fromSnapshot = image != nil;
                if (!image && imageClass) {
                    // The person's own wallpaper before the
                    // halo (2.0.0.27): the saved JPEG (a
                    // video's poster stands for the video)
                    // is what the desktop will show, so the
                    // cover never flashes the default
                    // wallpaper on a cold start.
                    NSArray *supportDirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
                    NSString *wallpaperPath = supportDirs.firstObject ? [supportDirs.firstObject stringByAppendingPathComponent:@"Wallpaper.jpg"] : nil;
                    if (wallpaperPath.length) {
                        image = ((id (*)(id, SEL, id))objc_msgSend)(imageClass, @selector(imageWithContentsOfFile:), wallpaperPath);
                        ZCHostCoverFromWallpaper = image != nil;
                        if (!image) {
                            ZCSSLog([NSString stringWithFormat:@"[ZC] host cover wallpaper unreadable at %@", wallpaperPath]);
                        }
                    }
                }
                if (!image) {
                    // The default wallpaper by explicit
                    // bundle path (2.0.0.73); the loader
                    // logs the path and the outcome, so a
                    // cover with no image names its cause
                    // instead of just reporting black.
                    image = ZCDefaultWallpaperImage();
                }
                if (image && imageViewClass) {
                    id imageView = ((id (*)(id, SEL, id))objc_msgSend)([imageViewClass alloc], @selector(initWithImage:), image);
                    ((void (*)(id, SEL, long))objc_msgSend)(imageView, @selector(setContentMode:), 2);
                    ((void (*)(id, SEL, unsigned long))objc_msgSend)(imageView, @selector(setAutoresizingMask:), 18);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(imageView, @selector(setClipsToBounds:), YES);
                    ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(addSubview:), imageView);
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setRootViewController:), controller);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), NO);
                    ((void (*)(id, SEL))objc_msgSend)(view, @selector(layoutIfNeeded));
                    CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(view, @selector(bounds));
                    ((void (*)(id, SEL, CGRect))objc_msgSend)(imageView, @selector(setFrame:), bounds);
                } else {
                    // No image at all: the system
                    // background, following light and dark,
                    // instead of a black cover (2.0.0.73).
                    id systemBackground = ((id (*)(id, SEL))objc_msgSend)(colorClass, @selector(systemBackgroundColor));
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setBackgroundColor:), systemBackground);
                    ((void (*)(id, SEL, id))objc_msgSend)(view, @selector(setBackgroundColor:), systemBackground);
                    ((void (*)(id, SEL, id))objc_msgSend)(window, @selector(setRootViewController:), controller);
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(window, @selector(setHidden:), NO);
                }
            }
            ZCHostCoverWindow = window;
            ZCHostCoverScene = scene;
            if (ZCHostCoverUpAt == 0) {
                ZCHostCoverUpAt = [NSDate date].timeIntervalSince1970;
            }
            ZCSSLog([NSString stringWithFormat:@"[ZC] host launch cover up snapshot=%d wallpaper=%d scene=%@ t=%.3f", fromSnapshot, ZCHostCoverFromWallpaper, ZCCoverSceneID(scene), [NSDate date].timeIntervalSince1970]);
            ZCPollHostCover();
            NSTimeInterval remaining = 5 - ([NSDate date].timeIntervalSince1970 - ZCHostCoverUpAt);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(remaining, 0.1) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ZCRemoveHostLaunchCover(@"timeout");
            });
        } @catch (NSException *exception) {
            ZCSSLog([NSString stringWithFormat:@"[ZC] host launch cover failed: %@", exception]);
            ZCHostCoverWindow = nil;
            ZCHostCoverDown = YES;
        }
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidActivateNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        ZCHostCoverActivated = YES;
        // The scene's geometry settles after connect
        // (2.0.0.32): pin the cover image to the window
        // again now that the bounds are real, so a
        // connect-time zero frame can't leave the cover
        // black.
        @try {
            if (ZCHostCoverWindow && !ZCHostCoverDown) {
                id root = ((id (*)(id, SEL))objc_msgSend)(ZCHostCoverWindow, @selector(rootViewController));
                id rootView = root ? ((id (*)(id, SEL))objc_msgSend)(root, @selector(view)) : nil;
                CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(ZCHostCoverWindow, @selector(bounds));
                NSArray *subviews = rootView ? ((id (*)(id, SEL))objc_msgSend)(rootView, @selector(subviews)) : nil;
                for (id subview in subviews) {
                    ((void (*)(id, SEL, CGRect))objc_msgSend)(subview, @selector(setFrame:), bounds);
                }
            }
        } @catch (__unused NSException *exception) {
        }
        ZCSSLog([NSString stringWithFormat:@"[ZC] host scene activated scene=%@ t=%.3f", ZCCoverSceneID(note.object), [NSDate date].timeIntervalSince1970]);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidDisconnectNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        ZCHostCoverSceneDisconnected(note.object);
    }];
}

// Built-in JIT (2.0.0.19 trial): when the guest needs JIT and
// Settings chose the built-in enabler, attach before the guest's
// main runs. Classic guests attach from this process (the helper
// is a separate LiveProcess, so no self-debug deadlock); window
// guests wait here for the host's PID attach, so the guest main
// never races ahead of its debugger. Fail-closed: a guest that
// asked for JIT does not start without it. Verification reads
// the raw CS_DEBUGGED flag, not checkJITEnabled: the
// ignore-JIT switch governs waiting, not whether an attach that
// already happened counts.
static NSString* ZCBuiltInJITAttachIfNeeded(NSDictionary *guestInfo, NSString *selectedApp, NSString *bundlePath) {
    BOOL needsJIT = [guestInfo[@"isJITNeeded"] boolValue] || [guestInfo[@"is32bit"] boolValue];
    // forceJIT launches name the guest in shared
    // defaults at launch-key time; the plist flag alone misses them.
    NSString *forceGuest = [NSUserDefaults.lcSharedDefaults stringForKey:@"ZCBuiltInJITForceGuest"];
    if (forceGuest.length && [forceGuest isEqualToString:selectedApp]) {
        needsJIT = YES;
        [NSUserDefaults.lcSharedDefaults removeObjectForKey:@"ZCBuiltInJITForceGuest"];
    }
    if (!needsJIT || rawJITDebugged()) {
        return nil;
    }
    id enablerValue = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCJITEnablerType"];
    NSInteger enabler = enablerValue ? [enablerValue integerValue] : 7;
    if (enabler != 8) {
        return nil;
    }
    if (![ZCJITSpawner moduleAvailable]) {
        return @"StikJIT 模块不存在或已禁用。请在 JIT 设置页恢复StikJIT 模块，或切回 StikDebug。";
    }
    NSString *script = guestInfo[@"jitLaunchScriptJs"];
    if (![script isKindOfClass:NSString.class]) {
        script = nil;
    }
    BOOL forceScript = script.length > 0 || [guestInfo[@"is32bit"] boolValue] || [ZCJITSpawner forceScriptSetting];
    if (isLiveProcess) {
        // Window guest: the host attaches by PID as soon as the
        // PID is known; wait for CS_DEBUGGED here so the guest
        // main starts debugged. The host writes a failure
        // marker the moment its attach fails (2.0.0.46), so
        // this wait ends with the host's reason instead of
        // sitting black until the outer bound: a dead tunnel
        // used to hold the window (and the launch queue
        // behind it) for the full four minutes.
        ZCSSLog([NSString stringWithFormat:@"[ZC] JITBuiltin window guest waiting for host attach pid=%d", getpid()]);
        NSString *hostFailure = nil;
        for (int i = 0; i < 2400 && !rawJITDebugged(); i++) {
            NSDictionary *marker = [NSUserDefaults.lcSharedDefaults dictionaryForKey:@"ZCBuiltInJITAttachFailed"];
            if ([marker[@"pid"] intValue] == getpid()) {
                hostFailure = [marker[@"reason"] isKindOfClass:NSString.class] ? marker[@"reason"] : nil;
                [NSUserDefaults.lcSharedDefaults removeObjectForKey:@"ZCBuiltInJITAttachFailed"];
                break;
            }
            usleep(100 * 1000);
        }
        if (!rawJITDebugged()) {
            if (hostFailure.length) {
                ZCSSLog([NSString stringWithFormat:@"[ZC] JITBuiltin window guest attach failed fast pid=%d: %@", getpid(), hostFailure]);
                return [NSString stringWithFormat:@"StikJIT 附着失败：%@", hostFailure];
            }
            return @"StikJIT 未能附着到客体进程。请确认 LocalDevVPN 已连接、开发者模式已开启，或切回 StikDebug。详情见 ZCSS.log 的 [ZC] JITBuiltin 行。";
        }
        ZCSSLog([NSString stringWithFormat:@"[ZC] JITBuiltin window guest debugged pid=%d", getpid()]);
        return nil;
    }
    NSString *error = [ZCJITSpawner attachToPID:getpid()
                                   scriptBase64:script
                                    forceScript:forceScript
                                    interactive:(script.length > 0 || forceScript)
                                       progress:^(NSString *line) {
        ZCSSLog([NSString stringWithFormat:@"[ZC] JITBuiltin %@", line]);
    }];
    if (error) {
        return [NSString stringWithFormat:@"StikJIT 附着失败：%@", error];
    }
    if (!rawJITDebugged()) {
        return @"StikJIT 附着后未确认调试状态，已停止启动。可切回 StikDebug。";
    }
    return nil;
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCWaitForDebugger"]) {
        sleep(100);
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JIT-less mode is required since iOS 26, and it needs the certificate that signed this app. Install this app with Zeus and let it use Zeus's certificate, or import a certificate in Settings.";
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use zContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = nil;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    if(isSideStore) {
        ZCSSLog([NSString stringWithFormat:@"launch builtin SideStore bundle=%@ liveProcess=%d", bundlePath ?: @"(nil)", isLiveProcess]);
    }

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }

    if (!isSideStore) {
        NSString *jitError = ZCBuiltInJITAttachIfNeeded(guestAppInfo, selectedApp, bundlePath);
        if (jitError) {
            return jitError;
        }
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = taskSelf ? SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error) : NULL;
        if (taskSelf) CFRelease(taskSelf);
        if (error) CFRelease(error);
        if (value && CFGetTypeID(value) != CFStringGetTypeID()) {
            CFRelease(value);
            value = NULL;
        }
        if (value) {
            NSString *entStr = (__bridge_transfer NSString *)value;
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        // Keep the bundle scheme when the handoff value
        // is missing (2.0.0.29): a rapid switch can
        // consume it before this guest reads it, and a
        // nil scheme crashed the container lock write.
        NSString* hostUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        if(hostUrlScheme) {
            lcAppUrlScheme = hostUrlScheme;
        }
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // 库验证绕过只看原始 CS_DEBUGGED：调试器附着时进程本就能载
    // 任意代码，绕过与「忽略 JIT」开关无关（开关只决定要不要等
    // JIT）。iOS 26+ 绕过内部直接返回，门控仍按原始标志走。
    bool isJitEnabled = checkJITEnabled();
    bool rawJit = rawJITDebugged();
    if (rawJit) {
        init_bypassDyldLibValidation();
    }

    // The executable path is used right below, so check it first
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        NSString* reason = err.localizedDescription;
                        NSString* message = @"Bookmark resolution failed or unable to access the container. You might need to readd the data storage.";
                        return reason ? [NSString stringWithFormat:@"%@ %@", message, reason] : message;
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
            if(!newHomePath.length) {
                newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
            }
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
        ZCSSLog([NSString stringWithFormat:@"SideStore home=%@", newHomePath]);

        // 配对文件播种：SideStore 经 minimuxer 向 lockdown 取 UDID，
        // 前提是客体 Documents 里有配对文件。全新容器没有配对文件
        // 时 SS 启动会弹导入提示，用户跳过后 UDID 获取直接失败。
        // 宿主 Documents（文件 App 可见）里放了配对文件时，这里在
        // SS 主程序运行前拷进客体 Documents；客体已有且不旧于宿主
        // 副本时不覆盖，用户在 SS 内导入的配对文件优先保留。
        {
            NSFileManager *pfm = NSFileManager.defaultManager;
            NSString *ssDocs = [newHomePath stringByAppendingPathComponent:@"Documents"];
            [pfm createDirectoryAtPath:ssDocs withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableArray<NSString *> *pairingSources = [NSMutableArray arrayWithObject:docPath];
            NSURL *pairingGroupURL = LCSharedUtils.appGroupID.length
                ? [pfm containerURLForSecurityApplicationGroupIdentifier:LCSharedUtils.appGroupID] : nil;
            if (pairingGroupURL) {
                [pairingSources addObject:pairingGroupURL.path];
            }
            for (NSString *name in @[@"PairingFile_Lockdown.plist", @"PairingFile_RemoteRP.plist", @"ALTPairingFile.mobiledevicepairing"]) {
                NSString *src = nil;
                for (NSString *dir in pairingSources) {
                    NSString *candidate = [dir stringByAppendingPathComponent:name];
                    if ([pfm fileExistsAtPath:candidate]) {
                        src = candidate;
                        break;
                    }
                }
                NSString *dst = [ssDocs stringByAppendingPathComponent:name];
                if (!src) {
                    if (![pfm fileExistsAtPath:dst]) {
                        ZCSSLog([NSString stringWithFormat:@"pairing seed %@ source missing, guest has none", name]);
                    }
                    continue;
                }
                NSDictionary *srcAttrs = [pfm attributesOfItemAtPath:src error:nil];
                NSDictionary *dstAttrs = [pfm attributesOfItemAtPath:dst error:nil];
                if (dstAttrs && [dstAttrs.fileModificationDate compare:srcAttrs.fileModificationDate] != NSOrderedAscending) {
                    continue;
                }
                [pfm removeItemAtPath:dst error:nil];
                NSError *copyError = nil;
                BOOL copied = [pfm copyItemAtPath:src toPath:dst error:&copyError];
                ZCSSLog([NSString stringWithFormat:@"pairing seed %@ copied=%d err=%@",
                    name, copied, copyError.localizedDescription ?: @"(null)"]);
            }
        }
        // VPN 隧道探针不在启动前置里跑（同步等待会拉长变身黑屏），
        // 改由 SideStoreHooks 在 SS 场景激活后执行。
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    if(isSideStore) {
        // SideStore 容器预建：CoreData 存储在 App Group 容器的
        // Database/ 下（altstoreSharedDirectory），客体侧的
        // Application Support/Preferences 一并建好。目录缺失是
        // 「no persistent stores」类启动失败的根源，先建再进。
        NSArray *ssDirList = @[@"Library/Application Support", @"Library/Preferences", @"Library/Caches", @"Documents", @"tmp"];
        for (NSString *dir in ssDirList) {
            [fm createDirectoryAtPath:[newHomePath stringByAppendingPathComponent:dir] withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSURL *groupURL = [fm containerURLForSecurityApplicationGroupIdentifier:LCSharedUtils.appGroupID];
        if(groupURL) {
            [fm createDirectoryAtPath:[[groupURL.path stringByAppendingPathComponent:@"Database"] stringByAppendingPathComponent:@"."] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[groupURL.path stringByAppendingPathComponent:@"Backups"] withIntermediateDirectories:YES attributes:nil error:nil];
        }
        ZCSSLog([NSString stringWithFormat:@"SideStore container prebuilt home=%@ group=%@", newHomePath, groupURL.path ?: @"(nil)"]);
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    // 客体启动诊断一行：开关取值（shared）、原始调试标志与
    // dlopen 钩子状态，真机排查先看这行。
    ZCSSLog([NSString stringWithFormat:@"guest launch diag bundle=%@ liveProcess=%d sideStore=%d hookDlopen=%d cert=%d ignoreJIT(shared)=%d waitDebugger(shared)=%d csDebugged=%d jitEnabled=%d",
        lcGuestAppId ?: selectedApp ?: @"(unknown)", isLiveProcess, isSideStore, hookDlopen,
        LCSharedUtils.certificatePassword != nil,
        [NSUserDefaults.lcSharedDefaults boolForKey:@"LCIgnoreJITOnLaunch"],
        [NSUserDefaults.lcSharedDefaults boolForKey:@"LCWaitForDebugger"],
        rawJit, isJitEnabled]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        // 32 位模拟真需要 JIT 能力，按原始调试标志判，不受
        // 「忽略 JIT」开关影响（开关开着但调试器附着时可用）。
        if (!rawJit) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle && LCSharedUtils.appGroupPath) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/LiveContainer/Applications/%@", LCSharedUtils.appGroupPath.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    // Preload executable to bypass RT_NOLOAD
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if([guestAppInfo[@"dontInjectTweakLoader"] boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([ZCHostFrameworksPath() stringByAppendingPathComponent:@"TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        // ZCHostFrameworksPath, not bundlePath/Frameworks:
        // in the window guest the main bundle is the appex
        // and that path names nothing, which left
        // TweakLoader silently unloaded there (2.0.0.21).
        void *tweakLoader = dlopen([ZCHostFrameworksPath() stringByAppendingPathComponent:@"TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        ZCSSLog([NSString stringWithFormat:@"[ZC] module inject guest=builtinSideStore tweakloader=%@ liveprocess=%d",
                 tweakLoader ? @"ok" : @"failed", isLiveProcess ? 1 : 0]);
        // Global modules load explicitly under quarantine
        // (TweakLoader skips them for this guest). The
        // built-in translator goes first, from the bundle
        // (2.0.0.29).
        ZCLoadBuiltInTranslatorIntoSideStoreGuest();
        ZCLoadGlobalModulesIntoSideStoreGuest(tweakFolder);
    }

    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }

    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Guest scene activation clears the preload fuse marker: the
    // guest reached live UI, so this launch is healthy. Literal
    // notification name: this framework must not link UIKit.
    [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidActivateNotification" object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        ZCClearPreloadAttemptMarker();
        // Module quarantine: reaching a live scene means every
        // module loaded for this guest survived; clear the
        // attempt markers.
        ZCClearModuleAttemptMarkers();
    }];

    // Guests open directly (2.0.0.58, Jonny): no
    // launch cover over their first frames. The
    // host return cover below stays — that is
    // zContainer's own side of the swap.

    // 屏幕常亮 (2.0.0.58): a classic guest is the app
    // process, so it holds the screen awake itself
    // when the master switch and its own pick are on.
    // Window guests are the host's business (the host
    // sets the same flag by the window in front).
    if (!isLiveProcess) {
        BOOL keepAwake = [NSUserDefaults.lcSharedDefaults boolForKey:@"ZCKeepScreenAwake"]
            && (isSideStore
                ? [NSUserDefaults.lcSharedDefaults boolForKey:@"ZCKeepAwake.sideStore"]
                : [guestAppInfo[@"zcKeepScreenAwake"] boolValue]);
        if (keepAwake) {
            [NSNotificationCenter.defaultCenter addObserverForName:@"UISceneDidActivateNotification" object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
                Class applicationClass = NSClassFromString(@"UIApplication");
                id application = applicationClass ? ((id (*)(id, SEL))objc_msgSend)(applicationClass, @selector(sharedApplication)) : nil;
                if (application) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(application, @selector(setIdleTimerDisabled:), YES);
                }
            }];
        }
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    // Settings and the app groups of apps inside, kept before zContainer had its
    // app group, move into the group before anything below, the UI or a guest app
    // reads them.
    if(!isLiveProcess) {
        [LCSharedUtils migrateSharedDefaultsIfNeeded];
    }
    // 开发者开关（忽略 JIT / 等待调试器）存 App Group shared
    // defaults，宿主设置页与 LiveProcess 客体读同一份。旧版存
    // 在宿主 standard defaults 里，客体读不到：宿主启动时把已存
    // 储的值迁过去一次（shared 已有存储值则不覆盖；迁移在
    // registerDefaults 之前做，objectForKey 读到的才是真存储值，
    // 不是注册默认值）。
    if(!isLiveProcess) {
        for (NSString *key in @[@"LCIgnoreJITOnLaunch", @"LCWaitForDebugger"]) {
            id stored = [lcUserDefaults objectForKey:key];
            if (stored && ![lcSharedDefaults objectForKey:key]) {
                [lcSharedDefaults setObject:stored forKey:key];
            }
        }
    }
    // 开发者选项默认开启：启动 app 时忽略 JIT（shared，客体同
    // 读）、向 ZC 加载模块（standard，仅宿主自用）。registerDefaults
    // 只填未存储的键，用户改过的选择不受影响。
    [lcSharedDefaults registerDefaults:@{
        @"LCIgnoreJITOnLaunch": @YES,
        @"LCWaitForDebugger": @NO,
    }];
    [lcUserDefaults registerDefaults:@{
        @"LCLoadTweaksToSelf": @YES,
    }];
    // 多任务与静默切换默认开启（Jonny 2026-12-18）：单窗口模式、
    // 自动结束画中画、跳过终止提示、终止后自动重新启动、静默切
    // 换 app 默认开；默认以多任务模式启动、默认最大化多任务窗口
    // 默认开（宿主 standard，设置页同域）；快捷栏宽度默认 75。
    // 底部窗口栏与重定向 URL 保持默认关。registerDefaults 只填
    // 未存储的键，用户已改过的选择不受影响。
    [lcSharedDefaults registerDefaults:@{
        @"LCMaxOneAppOnStage": @YES,
        @"LCAutoEndPiP": @YES,
        @"LCSkipTerminatedScreen": @YES,
        @"LCRestartTerminatedApp": @YES,
        @"LCSwitchAppWithoutAsking": @YES,
        @"LCDockWidth": @75,
    }];
    [lcUserDefaults registerDefaults:@{
        @"LCLaunchInMultitaskMode": @YES,
        @"LCLaunchMultitaskMaximized": @YES,
        @"LCSwitchAppWithoutAsking": @YES,
    }];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    // Preload fuse (2.0.0.6): main.c sets ZC_PRELOAD_FUSED when the
    // previous launch's preload attempt never completed. The queue is
    // already dropped by main.c; the fuse must never swallow a launch
    // the user just asked for (2.0.0.11): a fresh `selected` (written
    // within two minutes, the same window the stale check below uses)
    // still launches its guest — above all SideStore, whose renewal
    // path must never be blocked by a wedged preload. Only a launch
    // with no fresh selection lands on the desktop.
    BOOL preloadFused = getenv("ZC_PRELOAD_FUSED") != NULL;
    if (preloadFused) {
        NSString *fusedSelected = [lcUserDefaults stringForKey:@"selected"];
        NSNumber *fusedWrittenAt = [lcUserDefaults objectForKey:@"selectedWrittenAt"];
        NSTimeInterval fusedAge = fusedWrittenAt ? [[NSDate date] timeIntervalSince1970] - fusedWrittenAt.doubleValue : -1;
        BOOL fusedFresh = fusedSelected.length && ![fusedSelected isEqualToString:@"ui"] && fusedWrittenAt && fusedAge >= 0 && fusedAge <= 120;
        if (fusedFresh) {
            ZCSSLog([NSString stringWithFormat:@"[ZC] preload fuse tripped: skipped preload queue, honoring fresh selected=%@ (age=%.0fs)", fusedSelected, fusedAge]);
            preloadFused = NO;
        } else {
            [lcUserDefaults removeObjectForKey:@"selected"];
            [lcUserDefaults removeObjectForKey:@"selectedContainer"];
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
            [lcUserDefaults removeObjectForKey:@"selectedWrittenAt"];
            ZCSSLog(@"[ZC] preload fuse tripped: skipped preload queue, landing on desktop");
        }
    }

    NSString *selectedApp = preloadFused ? nil : [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = preloadFused ? nil : [lcUserDefaults stringForKey:@"selectedContainer"];
    // Stale launch recovery (2.0.0.6, LC freshness pattern): a
    // `selected` that cannot prove it was written for this launch
    // cycle must not drag a cold launch back into a guest. Writes
    // from 2.0.0.6 carry selectedWrittenAt; a missing stamp on the
    // SideStore launch (the 2.0.0.5 stuck state) or a stamp older
    // than two minutes is stale: clear the launch signals and land
    // on the desktop. The launch-extension handoff below keeps its
    // own 3-second window; LiveProcess receives its selection from
    // the host directly and is exempt.
    if (selectedApp && !isLiveProcess && ![selectedApp isEqualToString:@"ui"]) {
        NSNumber *writtenAt = [lcUserDefaults objectForKey:@"selectedWrittenAt"];
        NSTimeInterval age = writtenAt ? [[NSDate date] timeIntervalSince1970] - writtenAt.doubleValue : -1;
        BOOL stale = writtenAt ? (age < 0 || age > 120) : [selectedApp isEqualToString:@"builtinSideStore"];
        if (stale) {
            ZCSSLog([NSString stringWithFormat:@"[ZC] recovery: stale selected=%@ ignored (age=%.0fs), landing on desktop", selectedApp, age]);
            [lcUserDefaults removeObjectForKey:@"selected"];
            [lcUserDefaults removeObjectForKey:@"selectedContainer"];
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
            [lcUserDefaults removeObjectForKey:@"selectedWrittenAt"];
            selectedApp = nil;
            selectedContainer = nil;
        }
    }
    NSString *launchUrl = nil;
    BOOL selectedFromLaunchExtension = NO;
    do {
        if(preloadFused) break;
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedFromLaunchExtension = YES;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);

    // SideStore opens that arrive by handoff — the share
    // extension's LCLaunchExtension keys above, or a guest's app
    // switch writing `selected` — used to fall into the transform
    // below, so sharing an IPA to SideStore opened it classic
    // even with window mode on: the desktop path
    // (LCUtils.openSideStore) was never reached on a cold start.
    // With window mode on, land on the desktop instead and let
    // that path open SideStore in its LiveProcess window. The
    // open URL waits in the app group for HomeRouter to take
    // once; a launch-extension handoff also launched this
    // process with its livecontainer-launch URL, which the UI's
    // onOpenURL routes to the same opener, and openSideStore
    // drops the duplicate. Window mode off, or no SideStore
    // framework, keeps the classic transform below, double
    // LS-open and all.
    BOOL ssWindowMode = [lcSharedDefaults objectForKey:@"ZCSSWindowMode"] ? [lcSharedDefaults boolForKey:@"ZCSSWindowMode"] : YES;
    BOOL ssFrameworkExists = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    if (!isLiveProcess && ssWindowMode && ssFrameworkExists && [selectedApp isEqualToString:@"builtinSideStore"]) {
        if (launchUrl) {
            [lcSharedDefaults setObject:launchUrl forKey:@"ZCPendingSideStoreLaunchURL"];
        } else {
            [lcSharedDefaults removeObjectForKey:@"ZCPendingSideStoreLaunchURL"];
        }
        [lcSharedDefaults setObject:[NSDate date] forKey:@"ZCPendingSideStoreLaunchDate"];
        ZCSSLog([NSString stringWithFormat:@"[ZC] SideStore %@ open deferred to desktop window mode", selectedFromLaunchExtension ? @"handoff" : @"guest-switch"]);
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"selectedWrittenAt"];
        // The legacy open-SideStore key below would re-arm the
        // transform with no selection; this open supersedes it.
        [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        selectedApp = nil;
        selectedContainer = nil;
        launchUrl = nil;
    }

    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }

    // Host return cover (2.0.0.9): this process will show the
    // desktop, so cover the swap until the desktop's first frame.
    if (!selectedApp && !isLiveProcess) {
        ZCInstallHostLaunchCover();
    }

    // UDID channel (2.0.0.9): guests read the device UDID from
    // the shared defaults' ZCDeviceUDID. SideStore publishes the
    // paired UDID there; the manually entered JIT UDID fills in
    // until it does.
    if (!isLiveProcess) {
        NSString *manualUDID = [lcSharedDefaults stringForKey:@"LCDeviceUDID"];
        if (manualUDID.length >= 20 && ![lcSharedDefaults stringForKey:@"ZCDeviceUDID"]) {
            [lcSharedDefaults setObject:manualUDID forKey:@"ZCDeviceUDID"];
        }
    }
    
    // Take in the certificate Zeus put inside this app, before the UI or a guest
    // app looks for one. The extensions read it from the app group instead.
    if(!isLiveProcess) {
        [LCZeusCertificate moveCertificateOutOfStandardDefaults];
        [LCZeusCertificate importIfNeeded];
    }

    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        }
        // Consume-once (2.0.0.6): this legacy key has no writer in the
        // tree; honoring it without clearing made every launch enter
        // SideStore forever. Clear it whenever read.
        [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
    }

    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        [lcUserDefaults removeObjectForKey:@"selectedWrittenAt"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    if (!LiveContainerSwiftUIHandle) {
        // 2.0.0.100: on iOS 17.5.1 the UI framework failed
        // to load (strong-linked SwiftUICore, iOS 18+) and
        // the unchecked dlsym below jumped through a null
        // main. Log dlerror to disk and exit cleanly
        // instead of calling a null pointer. NSCAssert is
        // compiled out (NS_BLOCK_ASSERTIONS), so it never
        // guarded this.
        const char *loadError = dlerror();
        ZCSSLog([NSString stringWithFormat:@"[ZC] FATAL LiveContainerSwiftUI dlopen failed: %s", loadError ?: "unknown"]);
        ZCFlushDiagnosticLog();
        return 1;
    }
    // Desktop UI is loading: this launch is healthy, clear the preload
    // fuse marker so the next launch preloads normally.
    ZCClearPreloadAttemptMarker();

    // Per-step durations (2.0.0.10): the wallpaper dwell after
    // a guest swap is this synchronous stretch, so each step
    // reports its cost and the expensive ones can move behind
    // the desktop's first frame later. The signing sweep and
    // the translator cleanup stay ahead of the TweakLoader
    // load — both keep files the loader would otherwise pick
    // up — but their cost is now on the record.
    NSTimeInterval zcBootstrapStepAt = [NSDate date].timeIntervalSince1970;
    ZCSSLog([NSString stringWithFormat:@"[ZC] host process entry t=%.3f", zcBootstrapStepAt]);
    ZCFlushDiagnosticLog();
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
        if(!sideStoreHandle) {
            ZCSSLog([NSString stringWithFormat:@"SideStoreSupport load failed in UI process: %s", dlerror() ?: "unknown"]);
        }
        ZCSSLog([NSString stringWithFormat:@"[ZC] bootstrap step SideStoreSupport dlopen %.3fs", [NSDate date].timeIntervalSince1970 - zcBootstrapStepAt]);
        zcBootstrapStepAt = [NSDate date].timeIntervalSince1970;
        // 签名临时文件清扫（2.0.0.6）：签名超时/被杀遗留的
        // .zc-signing-* 在宿主启动时清掉，不堆积、不被当模块载入。
        {
            NSFileManager *sweepFM = NSFileManager.defaultManager;
            NSString *sweepDoc = [sweepFM URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            NSMutableArray<NSString *> *sweepRoots = [NSMutableArray array];
            if (sweepDoc) [sweepRoots addObject:[sweepDoc stringByAppendingPathComponent:@"Tweaks"]];
            NSURL *sweepGroup = [sweepFM containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            if (sweepGroup) [sweepRoots addObject:[sweepGroup.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"]];
            NSUInteger swept = 0;
            for (NSString *root in sweepRoots) {
                NSDirectoryEnumerator *enumerator = [sweepFM enumeratorAtPath:root];
                for (NSString *rel in enumerator) {
                    if ([rel.lastPathComponent containsString:@".zc-signing-"]) {
                        if ([sweepFM removeItemAtPath:[root stringByAppendingPathComponent:rel] error:nil]) swept++;
                    }
                }
            }
            if (swept > 0) {
                ZCSSLog([NSString stringWithFormat:@"[ZC] swept %lu signing temp file(s) at launch", (unsigned long)swept]);
            }
        }
        ZCSSLog([NSString stringWithFormat:@"[ZC] bootstrap step signing temp sweep %.3fs", [NSDate date].timeIntervalSince1970 - zcBootstrapStepAt]);
        zcBootstrapStepAt = [NSDate date].timeIntervalSince1970;
    }
    
    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
        ZCSSLog([NSString stringWithFormat:@"[ZC] bootstrap step TweakLoader dlopen %.3fs", [NSDate date].timeIntervalSince1970 - zcBootstrapStepAt]);
        zcBootstrapStepAt = [NSDate date].timeIntervalSince1970;
    }

    ZCSSLog([NSString stringWithFormat:@"[ZC] bootstrap handing to SwiftUI main t=%.3f", [NSDate date].timeIntervalSince1970]);
    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    if (!LiveContainerSwiftUIMain) {
        const char *symError = dlerror();
        ZCSSLog([NSString stringWithFormat:@"[ZC] FATAL LiveContainerSwiftUI main dlsym failed: %s", symError ?: "unknown"]);
        ZCFlushDiagnosticLog();
        return 1;
    }
    return LiveContainerSwiftUIMain();

}

#ifdef DEBUG
int callAppMain(int argc, char *argv[], char *envp[]) {
    assert(appMain != NULL);
    __attribute__((musttail)) return appMain(argc, argv, envp);
}
#endif
