//
//  Dyld.m
//  LiveContainer
//
//  Created by s s on 2025/2/7.
//
#include <dlfcn.h>
#include <stdlib.h>
#include <sys/mman.h>
#import "../../litehook/src/litehook.h"
#import "LCMachOUtils.h"
#include "mach_excServer.h"
#import "../utils.h"
#import "../LCSharedUtils.h"
#import "../dyld_bypass_validation.h"
#import "../../ZSign/zsigner.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>

// iOS SDK 的 Security 框架不带 SecCode.h（代码签名 API 只在
// macOS SDK 头文件里），符号在 iOS Security 框架里可链接，这里
// 手工声明用到的部分。
typedef const struct __SecStaticCode *SecStaticCodeRef;
typedef const struct __SecRequirement *SecRequirementRef;
typedef uint32_t SecCSFlags;
enum {
    kSecCSDefaultFlags = 0,
    kSecCSSigningInformation = 1 << 1,
};
extern OSStatus SecStaticCodeCreateWithPath(CFURLRef path, SecCSFlags flags, SecStaticCodeRef *staticCode);
extern OSStatus SecCodeCheckValidity(SecStaticCodeRef staticCode, SecCSFlags flags, SecRequirementRef requirement);
extern OSStatus SecCodeCopySigningInformation(SecStaticCodeRef code, SecCSFlags flags, CFDictionaryRef *information);
extern const CFStringRef kSecCodeInfoTeamIdentifier;
#include <string.h>
#include <sys/stat.h>
@import Darwin;
@import Foundation;
@import MachO;

typedef uint32_t dyld_platform_t;

typedef struct {
    dyld_platform_t platform;
    uint32_t        version;
} dyld_build_version_t;

uint32_t lcImageIndex = 0;
uint32_t appMainImageIndex = 0;
void* appExecutableHandle = 0;
bool hookedDlopen = false;
// JITLess dlopen 重签重试状态（DyldHooksInit 时捕获，见下方
// 「JITLess dlopen 重签重试」一节）。
static NSString *zcGuestBundlePath;
static NSString *zcGuestHomePath;
static NSString *zcTweakRootPath;
static BOOL zcTweakAutoSignEnabled = YES;
static NSString *zcSignCachePath;
static NSString *zcStandardizedResolvedPath(NSString *path);
extern void ZCWriteDiagnosticLog(NSString *message);
static NSMutableSet<NSString *> *zcSignAttemptedPaths;
static int zcSignAttemptsThisLaunch;
static int zcDlopenFailureLogsThisLaunch;
static os_unfair_lock zcSignLock = OS_UNFAIR_LOCK_INIT;
// 重签进行中标志（跨线程）：重签期间任何线程的 LV 失败都不再
// 进重签路径，避免 ZSign 后台线程 dlopen 时与持锁等待的钩子
// 线程互等。
static volatile int zcSignInProgress;
bool tweakLoaderLoaded = false;
bool appExecutableFileTypeOverwritten = false;
const char* lcMainBundlePath = NULL;

void* (*orig_dlopen)(const char *path, int mode) = dlopen;
void* (*orig_dlsym)(void * __handle, const char * __symbol) = dlsym;
uint32_t (*orig_dyld_image_count)(void) = _dyld_image_count;
const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index) = _dyld_get_image_header;
intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index) = _dyld_get_image_vmaddr_slide;
const char* (*orig_dyld_get_image_name)(uint32_t image_index) = _dyld_get_image_name;
int (*orig_fcntl)(int fildes, int cmd, void *param) = 0;

uint32_t guestAppSdkVersion = 0;
uint32_t guestAppSdkVersionSet = 0;
bool (*orig_dyld_program_sdk_at_least)(void* dyldPtr, dyld_build_version_t version);
uint32_t (*orig_dyld_get_program_sdk_version)(void* dyldPtr);

mach_port_t excPort;
void *exception_handler(void *unused);

static void ensureBreakpointExceptionHandler(void) {
    if (excPort) return;

    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &excPort);
    mach_port_insert_right(mach_task_self(), excPort, excPort, MACH_MSG_TYPE_MAKE_SEND);
    pthread_t thread;
    pthread_create(&thread, NULL, exception_handler, NULL);
}

static void overwriteAppExecutableFileType(void) {
    struct mach_header_64* appImageMachOHeader = (struct mach_header_64*) orig_dyld_get_image_header(appMainImageIndex);
    kern_return_t kret = builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, sizeof(appImageMachOHeader), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(kret != KERN_SUCCESS) {
        NSLog(@"[LC] failed to change appImageMachOHeader to rw");
    } else {
        NSLog(@"[LC] changed appImageMachOHeader to rw");
        appImageMachOHeader->filetype = MH_EXECUTE;
        builtin_vm_protect(mach_task_self(), (vm_address_t)appImageMachOHeader, sizeof(appImageMachOHeader), false,  PROT_READ);
    }
}

static inline int translateImageIndex(int origin) {
    if(origin == lcImageIndex) {
        if(!appExecutableFileTypeOverwritten) {
            overwriteAppExecutableFileType();
            appExecutableFileTypeOverwritten = true;
        }
        
        return appMainImageIndex;
    }
    
    return origin;
}

void* hook_dlsym(void * __handle, const char * __symbol) {
    if(__handle == (void*)RTLD_MAIN_ONLY) {
        if(strcmp(__symbol, MH_EXECUTE_SYM) == 0) {
            if(!appExecutableFileTypeOverwritten) {
                overwriteAppExecutableFileType();
                appExecutableFileTypeOverwritten = true;
            }
            return (void*)orig_dyld_get_image_header(appMainImageIndex);
        }
        __handle = appExecutableHandle;
    } else if (__handle != (void*)RTLD_SELF && __handle != (void*)RTLD_NEXT) {
        void* ans = orig_dlsym(__handle, __symbol);
        if(!ans) {
            return 0;
        }
        for(int i = 0; i < gRebindCount; i++) {
            global_rebind rebind = gRebinds[i];
            if(ans == rebind.replacee) {
                return rebind.replacement;
            }
        }
        return ans;
    }
    
    __attribute__((musttail)) return orig_dlsym(__handle, __symbol);
}

uint32_t hook_dyld_image_count(void) {
    return orig_dyld_image_count() - 1 - (uint32_t)tweakLoaderLoaded;
}

const struct mach_header* hook_dyld_get_image_header(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_header(translateImageIndex(image_index));
}

intptr_t hook_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_vmaddr_slide(translateImageIndex(image_index));
}

const char* hook_dyld_get_image_name(uint32_t image_index) {
    __attribute__((musttail)) return orig_dyld_get_image_name(translateImageIndex(image_index));
}

void hideLiveContainerImageCallback(const struct mach_header* header, intptr_t vmaddr_slide) {
    Dl_info info;
    dladdr(header, &info);
    if(!strncmp(info.dli_fname, lcMainBundlePath, strlen(lcMainBundlePath)) || strstr(info.dli_fname, "/procursus/") != 0) {
        char fakePath[PATH_MAX];
        snprintf(fakePath, sizeof(fakePath), "/usr/lib/%p.dylib", header);
        kern_return_t ret = vm_protect(mach_task_self(), (vm_address_t)info.dli_fname, PATH_MAX, false, PROT_READ | PROT_WRITE);
        if(ret != KERN_SUCCESS) {
            os_thread_self_restrict_tpro_to_rw();
        }
        strcpy((char *)info.dli_fname, fakePath);
        if(ret != KERN_SUCCESS) {
            os_thread_self_restrict_tpro_to_ro();
        }
    }
}

void* getDSCAddr(void) {
    task_dyld_info_data_t dyldInfo;
    
    uint32_t count = TASK_DYLD_INFO_COUNT;
    task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
    return (void*)infos->sharedCacheBaseAddress;
}

void* getCachedSymbol(NSString* symbolName, mach_header_u* header) {
    NSDictionary* symbolOffsetDict = [NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"][symbolName];
    if(!symbolOffsetDict) {
        return NULL;
    }
    NSData* cachedSymbolUUID = symbolOffsetDict[@"uuid"];
    if(!cachedSymbolUUID) {
        return NULL;
    }
    const uint8_t* uuid = LCGetMachOUUID(header);
    if(!uuid || memcmp(uuid, [cachedSymbolUUID bytes], 16)) {
        return NULL;
    }
    
    return (void*)header + [symbolOffsetDict[@"offset"] unsignedLongLongValue];
}

void saveCachedSymbol(NSString* symbolName, mach_header_u* header, uint64_t offset) {
    NSMutableDictionary* allSymbolOffsetDict = [[NSUserDefaults.lcSharedDefaults objectForKey:@"symbolOffsetCache"] mutableCopy];
    if(!allSymbolOffsetDict) {
        allSymbolOffsetDict = [[NSMutableDictionary alloc] init];
    }
    
    allSymbolOffsetDict[symbolName] = @{
        @"uuid": [NSData dataWithBytes:LCGetMachOUUID(header) length:16],
        @"offset": @(offset),
    };
    [NSUserDefaults.lcSharedDefaults setObject:allSymbolOffsetDict forKey:@"symbolOffsetCache"];
}

bool hook_dyld_program_sdk_at_least(void* dyldApiInstancePtr, dyld_build_version_t version) {
    // we are targeting ios, so we hard code 2
    if(version.platform == 0xffffffff){
        return version.version <= guestAppSdkVersionSet;
    } else if (version.platform != 1){
        return version.version <= guestAppSdkVersion;
    } else {
        return false;
    }
}

uint32_t hook_dyld_get_program_sdk_version(void* dyldApiInstancePtr) {
    return guestAppSdkVersion;
}


bool performHookDyldApi(const char* functionName, uint32_t adrpOffset, void** origFunction, void* hookFunction) {
    
    uint32_t* baseAddr = dlsym(RTLD_DEFAULT, functionName);
    assert(baseAddr != 0);
    uint32_t* adrpInstPtr = baseAddr + adrpOffset;

    // find the following instruction pattern: 1 adrp + 2 ldr
    // adrp    x8, 0x1e6cf0000
    // ldr     x0, [x8, #0x30]  {dyld4::gAPIs}
    // ldr     x16, [x0]
    
    static long adrpExtraOffset = -1;
    if(adrpExtraOffset == -1) {
        // let't hope the function is not longer than 200 instructions
        uint32_t* end = baseAddr + 200;
        for(uint32_t* cur = adrpInstPtr;cur < end;++cur) {
            if ((*cur & 0x9f000000) != 0x90000000) {
                continue;
            }
            if ((*(cur+1) & 0xFFC00000) != 0xF9400000) {
                continue;
            }
            if ((*(cur+2) & 0xFFC00000) != 0xF9400000) {
                continue;
            }
            adrpExtraOffset = cur - adrpInstPtr;
            break;
        }
        assert(adrpExtraOffset != -1);
    }
    
    adrpInstPtr += adrpExtraOffset;

    void* gdyldPtr = (void*)aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    
    assert(gdyldPtr != 0);
    assert(*(void**)gdyldPtr != 0);
    void* vtablePtr = **(void***)gdyldPtr;
    
    void* vtableFunctionPtr = 0;
    uint32_t* movInstPtr = adrpInstPtr + 6;

    if((*movInstPtr & 0x7F800000) == 0x52800000) {
        // arm64e, mov imm + add + ldr
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0) >> 5;
        vtableFunctionPtr = vtablePtr + imm16;
    } else if ((*movInstPtr & 0xFFE00C00) == 0xF8400C00) {
        // arm64e, ldr immediate Pre-index 64bit
        uint32_t imm9 = (*movInstPtr & 0x1FF000) >> 12;
        vtableFunctionPtr = vtablePtr + imm9;
    } else {
        // arm64
        uint32_t* ldrInstPtr2 = adrpInstPtr + 3;
        assert((*ldrInstPtr2 & 0xBFC00000) == 0xB9400000);
        uint32_t size2 = (*ldrInstPtr2 & 0xC0000000) >> 30;
        uint32_t imm12_2 = (*ldrInstPtr2 & 0x3FFC00) >> 10;
        vtableFunctionPtr = vtablePtr + (imm12_2 << size2);
    }

    
    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *origFunction = (void*)*(void**)vtableFunctionPtr;
    *(uint64_t*)vtableFunctionPtr = (uint64_t)hookFunction;
    builtin_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_ro();
    }
    return true;
}

bool initGuestSDKVersionInfo(void) {
    void* dyldBase = getDyldBase();
    // it seems Apple is constantly changing findVersionSetEquivalent's signature so we directly search sVersionMap instead
    uint32_t* versionMapPtr = getCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase);
    // check if the cached pointer is valid in case dyld is swapped by Dopamine. #1454
    if(!versionMapPtr || versionMapPtr[0] != 0x07db0901) {
#if !TARGET_OS_SIMULATOR
        const char* dyldPath = "/usr/lib/dyld";
#else
        const char* dyldPath = "/usr/lib/dyld_sim";
#endif
        uint64_t offset = 0;
        if(@available(iOS 27.0, *)) {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld311sVersionMapE");
        } else {
            offset = LCFindSymbolOffset(dyldPath, "__ZN5dyld3L11sVersionMapE");
        }
        assert(offset);
        versionMapPtr = dyldBase + offset;
        saveCachedSymbol(@"__ZN5dyld3L11sVersionMapE", dyldBase, offset);
    }
    
    assert(versionMapPtr);
    // however sVersionMap's struct size is also unknown, but we can figure it out
    // we assume the size is 10K so we won't need to change this line until maybe iOS 40
    uint32_t* versionMapEnd = versionMapPtr + 2560;
    // ensure the first is versionSet and the third is iOS version (5.0.0)
    assert(versionMapPtr[0] == 0x07db0901 && versionMapPtr[2] == 0x00050000);
    // get struct size. we assume size is smaller then 128. appearently Apple won't have so many platforms
    uint32_t size = 0;
    for(int i = 1; i < 128; ++i) {
        // find the next versionSet (for 6.0.0)
        if(versionMapPtr[i] == 0x07dc0901) {
            size = i;
            break;
        }
    }
    assert(size);
    
    NSOperatingSystemVersion currentVersion = [[NSProcessInfo processInfo] operatingSystemVersion];
    uint32_t maxVersion = ((uint32_t)currentVersion.majorVersion << 16) | ((uint32_t)currentVersion.minorVersion << 8);
    
    uint32_t candidateVersion = 0;
    uint32_t candidateVersionEquivalent = 0;
    uint32_t newVersionSetVersion = 0;
    for(uint32_t* nowVersionMapItem = versionMapPtr; nowVersionMapItem < versionMapEnd; nowVersionMapItem += size) {
        newVersionSetVersion = nowVersionMapItem[2];
        if (newVersionSetVersion > guestAppSdkVersion) { break; }
        candidateVersion = newVersionSetVersion;
        candidateVersionEquivalent = nowVersionMapItem[0];
        if(newVersionSetVersion >= maxVersion) { break; }
    }
    
    if (newVersionSetVersion == 0xffffffff && candidateVersion == 0) {
        candidateVersionEquivalent = newVersionSetVersion;
    }

    guestAppSdkVersionSet = candidateVersionEquivalent;
    
    return true;
}

#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
void DyldHookLoadableIntoProcess(void) {
    uint32_t *patchAddr = (uint32_t *)litehook_find_symbol(getDyldBase(), "__ZNK6mach_o6Header19loadableIntoProcessENS_8PlatformE7CStringb");
    size_t patchSize = sizeof(uint32_t[2]);

    kern_return_t kret;
    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    assert(kret == KERN_SUCCESS);

    patchAddr[0] = 0xD2800020; // mov x0, #1
    patchAddr[1] = 0xD65F03C0; // ret

    kret = builtin_vm_protect(mach_task_self(), (vm_address_t)patchAddr, patchSize, false, PROT_READ | PROT_EXEC);
    assert(kret == KERN_SUCCESS);
}
#endif

void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion) {
    // iterate through loaded images and find LiveContainer it self
    int imageCount = _dyld_image_count();
    for(int i = 0; i < imageCount; ++i) {
        const struct mach_header* currentImageHeader = _dyld_get_image_header(i);
        if(currentImageHeader->filetype == MH_EXECUTE) {
            lcImageIndex = i;
            break;
        }
    }
    
    if(NSUserDefaults.isLiveProcess) {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.fileSystemRepresentation;
    } else {
        lcMainBundlePath = NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation;
    }
    orig_dyld_get_image_header = _dyld_get_image_header;
    
    // hook dlsym to solve RTLD_MAIN_ONLY, hook other functions to hide LiveContainer itself
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlsym, hook_dlsym, nil);
    if(hideLiveContainer) {
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_image_count, hook_dyld_image_count, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_header, hook_dyld_get_image_header, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_vmaddr_slide, hook_dyld_get_image_vmaddr_slide, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_name, hook_dyld_get_image_name, nil);
        _dyld_register_func_for_add_image((void (*)(const struct mach_header *, intptr_t))hideLiveContainerImageCallback);
    }
    
    appExecutableFileTypeOverwritten = !hideLiveContainer;
    
    if(spoofSDKVersion) {
        guestAppSdkVersion = spoofSDKVersion;
        if(!initGuestSDKVersionInfo() ||
           !performHookDyldApi("dyld_program_sdk_at_least", 1, (void**)&orig_dyld_program_sdk_at_least, hook_dyld_program_sdk_at_least) ||
           !performHookDyldApi("dyld_get_program_sdk_version", 0, (void**)&orig_dyld_get_program_sdk_version, hook_dyld_get_program_sdk_version)) {
            return;
        }
    }
    
    hookedDlopen = hookDlopen;
    if(hookDlopen) {
        // 重签重试的允许范围：客体自己的包与容器。此刻
        // NSBundle.mainBundle 已是客体包、HOME 已切到客体容器。
        zcGuestBundlePath = [NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath stringByStandardizingPath];
        const char *home = getenv("HOME");
        if (home) {
            zcGuestHomePath = [@(home).stringByResolvingSymlinksInPath stringByStandardizingPath];
            zcSignCachePath = [zcGuestHomePath stringByAppendingPathComponent:@"Library/Caches/ZCJitlessSignCache.plist"];
        }
        // 模块目录（LCBootstrap 在钩子初始化前已 setenv）也是重签
        // 允许范围：模块 dlopen 失败时同样重签重试。模块自动签名
        // 开关关掉时只跳过模块目录，客体包内文件不受影响。
        const char *tweakRoot = getenv("LC_GLOBAL_TWEAKS_FOLDER");
        if (tweakRoot) {
            zcTweakRootPath = zcStandardizedResolvedPath(@(tweakRoot));
        }
        id autoSignValue = [NSUserDefaults.lcSharedDefaults objectForKey:@"ZCTweakAutoSign"];
        zcTweakAutoSignEnabled = autoSignValue ? [autoSignValue boolValue] : YES;
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: tweakRoot=%@ tweakAutoSign=%d", zcTweakRootPath ?: @"(nil)", zcTweakAutoSignEnabled]);
        zcSignAttemptedPaths = [NSMutableSet set];
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dlopen, jitless_hook_dlopen, nil);
    }
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    DyldHookLoadableIntoProcess();
#endif
}

void* getGuestAppHeader(void) {
    return (void*)orig_dyld_get_image_header(appMainImageIndex);
}

#pragma mark - Fix black screen
#if !TARGET_OS_SIMULATOR
#define HOOK_LOCK_1ST_ARG void *ptr,
#else
#define HOOK_LOCK_1ST_ARG
#endif
static void *lockPtrToIgnore;
static mach_port_t tidToIgnore;
void hook_libdyld_os_unfair_recursive_lock_lock_with_options(HOOK_LOCK_1ST_ARG void* lock, uint32_t options) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_lock_with_options(lock, options);
    }
}
void hook_libdyld_os_unfair_recursive_lock_unlock(HOOK_LOCK_1ST_ARG void* lock) {
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        os_unfair_recursive_lock_unlock(lock);
    }
}

bool hook_libdyld_os_unfair_recursive_lock_trylock(HOOK_LOCK_1ST_ARG void* lock) {
    if(!lockPtrToIgnore) lockPtrToIgnore = lock;
    if(lock != lockPtrToIgnore || tidToIgnore != mach_thread_self()) {
        return os_unfair_recursive_lock_trylock(lock);
    }
    return true;
}

static void* findDyldSymbolWithCache(NSString* symbolName, void** ptrStorage) {
    if(*ptrStorage) {
        return *ptrStorage;
    }
    void *dyldBase = getDyldBase();
    *ptrStorage = getCachedSymbol(symbolName, dyldBase);
    if(!*ptrStorage) {
        void *dyldBase = getDyldBase();
        uint64_t offset = LCFindSymbolOffset("/usr/lib/dyld", symbolName.UTF8String);
        *ptrStorage = dyldBase + offset;
        saveCachedSymbol(symbolName, dyldBase, offset);
    }
    return *ptrStorage;
}

// return index of that function in vtable
int searchVtable(void** vtable, void *func) {
    for(int i = 0; i < 100; ++i) {
        if(vtable[i] == func) {
            return i;
        }
    }
    return -1;
}

void *dlopen_nolock(const char *path, int mode) {
    tidToIgnore = mach_thread_self();
    const char *libdyldPath = "/usr/lib/system/libdyld.dylib";
    mach_header_u *libdyldHeader = LCGetLoadedImageHeader(0, libdyldPath);
    assert(libdyldHeader != NULL);
#if !TARGET_OS_SIMULATOR
    NSString *lockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_lock_with_options";
    NSString *unlockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_unlock_with_options";
    NSString *tryLockPtrName = @"dyld4::LibSystemHelpers::os_unfair_recursive_lock_trylock";
    void **lockPtr = getCachedSymbol(lockPtrName, libdyldHeader);
    void **unlockPtr = getCachedSymbol(unlockPtrName, libdyldHeader);
    void **trylockPtr = 0;
    bool shouldPatchTrylock = false;
    if(@available(iOS 26.5, *)) {
        shouldPatchTrylock = true;
        trylockPtr = getCachedSymbol(tryLockPtrName, libdyldHeader);
    }
    
    if(!unlockPtr || !lockPtr || (shouldPatchTrylock && !trylockPtr)) {
        void **vtableLibSystemHelpers = litehook_find_dsc_symbol(libdyldPath, "__ZTVN5dyld416LibSystemHelpersE");
        
        if(!lockPtr) {
            void *lockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers42os_unfair_recursive_lock_lock_with_optionsEP26os_unfair_recursive_lock_s24os_unfair_lock_options_t");
            int lockOffset = searchVtable(vtableLibSystemHelpers, lockFunc);
            NSCAssert(lockOffset != -1, @"dyld has changed: lockOffset not found in vtable");
            lockPtr = vtableLibSystemHelpers + lockOffset;
            saveCachedSymbol(lockPtrName, libdyldHeader, (uintptr_t)lockPtr - (uintptr_t)libdyldHeader);
        }
        
        if(!unlockPtr) {
            void *unlockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers31os_unfair_recursive_lock_unlockEP26os_unfair_recursive_lock_s");
            int unlockOffset = searchVtable(vtableLibSystemHelpers, unlockFunc);
            NSCAssert(unlockOffset != -1, @"dyld has changed: unlockOffset not found in vtable");
            unlockPtr = vtableLibSystemHelpers + unlockOffset;
            saveCachedSymbol(unlockPtrName, libdyldHeader, (uintptr_t)unlockPtr - (uintptr_t)libdyldHeader);
        }
        
        if(shouldPatchTrylock && !trylockPtr) {
            // after 26.5b2 dyld4::RuntimeLocks::couldDlopenLock is added and called when dlopen is called with RTLD_NO_LOAD,
            // which calls os_unfair_recursive_lock_trylock, so we should also hook that
            void *tryLockFunc = litehook_find_dsc_symbol(libdyldPath, "__ZNK5dyld416LibSystemHelpers32os_unfair_recursive_lock_trylockEP26os_unfair_recursive_lock_s");
            int trylockOffset = searchVtable(vtableLibSystemHelpers, tryLockFunc);
            // in case people use b1, we don't use NSCAssert here
            if(trylockOffset != -1) {
                trylockPtr = vtableLibSystemHelpers + trylockOffset;
                saveCachedSymbol(tryLockPtrName, libdyldHeader, (uintptr_t)trylockPtr - (uintptr_t)libdyldHeader);
            } else {
                NSLog(@"dyld has changed: trylockOffset not found in vtable");
                shouldPatchTrylock = false;
            }
        }
    }
    
    kern_return_t ret;
    mach_vm_address_t vtablePageStart = (mach_vm_address_t)((uint64_t)lockPtr & ~(16384 - 1));
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    bool tproUnlocked = ret != KERN_SUCCESS;
    if(tproUnlocked) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    void *origLockPtr = *lockPtr, *origUnlockPtr = *unlockPtr, *origTryLockPtr = 0;
    *lockPtr = hook_libdyld_os_unfair_recursive_lock_lock_with_options;
    *unlockPtr = hook_libdyld_os_unfair_recursive_lock_unlock;
    if(shouldPatchTrylock) {
        origTryLockPtr = *trylockPtr;
        *trylockPtr = hook_libdyld_os_unfair_recursive_lock_trylock;
    }
    
    builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(tproUnlocked) {
        os_thread_self_restrict_tpro_to_ro();
    }
    
    void *result;
    if(hookedDlopen) {
        result = jitless_hook_dlopen(path, mode);
    } else {
        result = dlopen(path, mode);
    }
    
    ret = builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ | PROT_WRITE);
    tproUnlocked = ret != KERN_SUCCESS;
    if(tproUnlocked) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *lockPtr = origLockPtr;
    *unlockPtr = origUnlockPtr;
    if(shouldPatchTrylock) {
        *trylockPtr = origTryLockPtr;
    }
    
    builtin_vm_protect(mach_task_self(), vtablePageStart, 16384, false, PROT_READ);
    if(tproUnlocked) {
        os_thread_self_restrict_tpro_to_ro();
    }
#else
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_lock_with_options, hook_libdyld_os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, os_unfair_recursive_lock_unlock, hook_libdyld_os_unfair_recursive_lock_unlock, nil);
    void *result = dlopen(path, mode);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_lock_with_options, os_unfair_recursive_lock_lock_with_options, nil);
    litehook_rebind_symbol(libdyldHeader, hook_libdyld_os_unfair_recursive_lock_unlock, os_unfair_recursive_lock_unlock, nil);
#endif
    return result;
}

#pragma mark - Workaround `file system sandbox blocked mmap()`
// when using multitask app in private container, we need to temporarily hook dyld's mmap
void *exception_handler(void *unused) {
    mach_msg_server(mach_exc_server, sizeof(union __RequestUnion__catch_mach_exc_subsystem), excPort, MACH_MSG_OPTION_NONE);
    abort();
}

// 客体诊断日志与 LCBootstrap 共用 Documents/Logs/ZCSS.log。
extern void ZCWriteDiagnosticLog(NSString *message);

#pragma mark - JITLess dlopen 重签重试
// 客体懒加载的包内模块（抖音等）若没被安装期签名覆盖（漏签、
// 运行时解包的新文件），dlopen 会被库验证拒绝。这里在钩子里
// 识别库验证类失败，对客体自己包/容器内的文件用 ZSign 以宿主
// 证书重签后重试一次。重签在断点钩子状态恢复之后做（不带着
// 改过的线程调试状态跑 OpenSSL），签副本再原子改名替换原文件，
// 任何一步失败都回到原始失败（fail-closed）。结果按文件哈希
// 缓存（客体 Library/Caches/ZCJitlessSignCache.plist），同一
// 文件内容不重复签、不重复失败重试。

static NSString *zcSHA256HexOfFile(NSString *path) {
    FILE *file = fopen(path.fileSystemRepresentation, "rb");
    if (!file) return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    uint8_t buffer[64 * 1024];
    size_t read;
    while ((read = fread(buffer, 1, sizeof(buffer), file)) > 0) {
        CC_SHA256_Update(&context, buffer, (CC_LONG)read);
    }
    BOOL ok = ferror(file) == 0;
    fclose(file);
    if (!ok) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static BOOL zcIsLibraryValidationError(const char *error) {
    if (!error) return NO;
    static const char *markers[] = {
        "code signature", "team id", "library load denied",
        "not valid for use in process", "mapping process and mapped file",
    };
    for (size_t i = 0; i < sizeof(markers) / sizeof(markers[0]); i++) {
        if (strcasestr(error, markers[i])) return YES;
    }
    return NO;
}

static void zcLogDlopenFailure(const char *path, const char *error, BOOL isLibraryValidation) {
    // 库验证类失败全记（排查目标）；其余失败限量，避免客体探活
    // 式 dlopen 把日志刷爆。
    if (!isLibraryValidation && zcDlopenFailureLogsThisLaunch >= 20) return;
    if (zcDlopenFailureLogsThisLaunch >= 50) return;
    zcDlopenFailureLogsThisLaunch++;
    ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: dlopen failed path=%s lv=%d err=%s",
        path ?: "(null)", isLibraryValidation, error ?: "(null)"]);
}

static NSString *zcStandardizedResolvedPath(NSString *path) {
    return [path.stringByResolvingSymlinksInPath stringByStandardizingPath];
}

static BOOL zcPathInsideRoot(NSString *path, NSString *root) {
    if (!root.length) return NO;
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

static BOOL zcPathInsideAllowedRoots(NSString *path) {
    for (NSString *root in @[zcGuestBundlePath ?: @"", zcGuestHomePath ?: @"", zcTweakRootPath ?: @""]) {
        if (zcPathInsideRoot(path, root)) {
            return YES;
        }
    }
    return NO;
}

static BOOL zcIsRegularFile(NSString *path) {
    BOOL isDirectory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDirectory] && !isDirectory;
}

// 把 dlopen 的入参解析成具体文件路径；解析不了（裸文件名等）
// 返回 nil，不做重签尝试。
static NSString *zcResolveCandidatePath(const char *usedPath, void *callerAddr) {
    if (!usedPath) return nil;
    NSString *path = @(usedPath);
    NSString *execDir = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
    if ([path hasPrefix:@"@executable_path/"]) {
        if (!execDir.length) return nil;
        path = [execDir stringByAppendingPathComponent:[path substringFromIndex:17]];
    } else if ([path hasPrefix:@"@loader_path/"]) {
        struct dl_info info;
        if (!callerAddr || !dladdr(callerAddr, &info) || !info.dli_fname) return nil;
        path = [@(info.dli_fname).stringByDeletingLastPathComponent
            stringByAppendingPathComponent:[path substringFromIndex:13]];
    } else if ([path hasPrefix:@"@rpath/"]) {
        NSString *rest = [path substringFromIndex:7];
        NSString *candidate = nil;
        for (NSString *base in @[zcGuestBundlePath.length ? [zcGuestBundlePath stringByAppendingPathComponent:@"Frameworks"] : @"",
                                 execDir.length ? [execDir stringByAppendingPathComponent:@"../Frameworks"] : @"",
                                 execDir ?: @""]) {
            if (!base.length) continue;
            NSString *full = zcStandardizedResolvedPath([base stringByAppendingPathComponent:rest]);
            if (zcIsRegularFile(full)) {
                candidate = full;
                break;
            }
        }
        if (!candidate) return nil;
        path = candidate;
    } else if (![path hasPrefix:@"/"]) {
        if (![path containsString:@"/"]) return nil;
        char cwd[PATH_MAX];
        if (!getcwd(cwd, sizeof(cwd))) return nil;
        path = [@(cwd) stringByAppendingPathComponent:path];
    }
    path = zcStandardizedResolvedPath(path);
    return zcIsRegularFile(path) ? path : nil;
}

static NSMutableDictionary *zcLoadSignCache(void) {
    if (!zcSignCachePath) return [NSMutableDictionary dictionary];
    NSDictionary *stored = [NSDictionary dictionaryWithContentsOfFile:zcSignCachePath];
    return stored ? stored.mutableCopy : [NSMutableDictionary dictionary];
}

static void zcSaveSignCache(NSDictionary *cache) {
    if (!zcSignCachePath) return;
    [cache writeToFile:zcSignCachePath atomically:YES];
}

static void zcRecordSignCache(NSMutableDictionary *cache, NSString *path, NSString *inputHash,
                              NSString *outputHash, NSString *result, NSDictionary *attrs) {
    cache[path] = @{
        @"inputHash": inputHash ?: @"",
        @"outputHash": outputHash ?: @"",
        @"result": result,
        @"size": @(attrs.fileSize),
        @"mtime": @(attrs.fileModificationDate.timeIntervalSince1970),
        @"date": [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]],
    };
    zcSaveSignCache(cache);
}

// 2.0.0.6 签名硬化：尝试次数按内容哈希持久化，签名开始前先落盘。
// 进程在签名中途被杀也算一次尝试，同一内容最多签 2 次，之后
// 标记 sign-failed 跳过，绝不让签名循环卡住启动/场景恢复。
static NSUInteger zcSignAttemptsForHash(NSDictionary *entry, NSString *inputHash) {
    if (![entry[@"inputHash"] isEqualToString:inputHash]) return 0;
    return [entry[@"attempts"] unsignedIntegerValue];
}

static void zcRecordSignAttempt(NSMutableDictionary *cache, NSString *path, NSString *inputHash,
                                NSUInteger attempts, NSDictionary *attrs) {
    cache[path] = @{
        @"inputHash": inputHash ?: @"",
        @"outputHash": @"",
        @"result": @"attempting",
        @"attempts": @(attempts),
        @"size": @(attrs.fileSize),
        @"mtime": @(attrs.fileModificationDate.timeIntervalSince1970),
        @"date": [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]],
    };
    zcSaveSignCache(cache);
}

// 清理同目录下其他进程遗留的 .zc-signing-* 临时文件（本次进程的
// 正在用，不删）。签名超时/被杀的残留靠它收尾。
static void zcSweepSigningTemps(NSString *candidate) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = candidate.stringByDeletingLastPathComponent;
    NSString *ownSuffix = [NSString stringWithFormat:@".zc-signing-%d-", getpid()];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if ([name containsString:@".zc-signing-"] && ![name containsString:ownSuffix]) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        }
    }
}

// 文件签名已有效且团队与宿主一致时，重签帮不上忙（失败另有
// 原因），直接跳过。SecCode 查不了时返回 NO，走重签尝试。
static BOOL zcSignatureAlreadyValidForHostTeam(NSString *path) {
    if (!path.length) {
        return NO;
    }
    SecStaticCodeRef code = NULL;
    NSURL *url = [NSURL fileURLWithPath:path];
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &code) != errSecSuccess || !code) {
        return NO;
    }
    BOOL valid = SecCodeCheckValidity(code, kSecCSDefaultFlags, NULL) == errSecSuccess;
    NSString *team = nil;
    if (valid) {
        CFDictionaryRef info = NULL;
        if (SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess && info) {
            team = [(__bridge NSDictionary *)info objectForKey:(__bridge NSString *)kSecCodeInfoTeamIdentifier];
            CFRelease(info);
        }
    }
    CFRelease(code);
    NSString *hostTeam = LCSharedUtils.teamIdentifier;
    return valid && hostTeam.length && [team isEqualToString:hostTeam];
}

static BOOL zcLoadZSign(void) {
    static BOOL loaded = NO;
    static BOOL failed = NO;
    if (loaded) return YES;
    if (failed) return NO;
    NSString *base = NSUserDefaults.lcMainBundle.bundlePath;
    if (!base.length) {
        ZCWriteDiagnosticLog(@"jitless: ZSign load skipped (host bundle path unavailable)");
        failed = YES;
        return NO;
    }
    NSString *path = NSUserDefaults.isLiveProcess
        ? [base stringByAppendingPathComponent:@"../../Frameworks/ZSign.dylib"]
        : [base stringByAppendingPathComponent:@"Frameworks/ZSign.dylib"];
    void *handle = orig_dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
    if (!handle || (uint64_t)handle > 0xf00000000000) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: ZSign load failed path=%@ err=%s", path, dlerror() ?: "(null)"]);
        failed = YES;
        return NO;
    }
    loaded = YES;
    return YES;
}

static void* zc_dlopen_once(const char *path, int mode, void *callerAddr,
                            char *resolvedBuf, size_t resolvedBufSize, const char **usedPathOut);

// 已持 zcSignLock。返回重试后的句柄；任何失败返回 NULL。
static void* zcResignAndRetry(NSString *candidate, int mode, void *callerAddr, const char *originalError) {
    if (zcSignAttemptsThisLaunch >= 8) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (launch attempt cap) path=%@", candidate]);
        return NULL;
    }
    char resolvedBuf[PATH_MAX];
    const char *usedPath = NULL;
    if ([zcSignAttemptedPaths containsObject:candidate]) {
        // 本次启动已尝试过：别的线程可能刚签好，先白重试一次。
        void *handle = zc_dlopen_once(candidate.UTF8String, mode, callerAddr, resolvedBuf, sizeof(resolvedBuf), &usedPath);
        if (handle) {
            ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: dlopen ok after earlier resign path=%@", candidate]);
        } else {
            zcLogDlopenFailure(candidate.UTF8String, dlerror(), YES);
        }
        return handle;
    }
    [zcSignAttemptedPaths addObject:candidate];
    zcSignAttemptsThisLaunch++;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:candidate error:nil];
    if (!attrs || attrs.fileSize > 256 * 1024 * 1024) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (stat/size) path=%@", candidate]);
        return NULL;
    }
    NSString *inputHash = zcSHA256HexOfFile(candidate);
    if (!inputHash) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (hash failed) path=%@", candidate]);
        return NULL;
    }
    NSMutableDictionary *cache = zcLoadSignCache();
    NSDictionary *entry = cache[candidate];
    if ([entry[@"outputHash"] isEqualToString:inputHash]) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: already ZC-signed, still failing path=%@ err=%s", candidate, originalError ?: "(null)"]);
        return NULL;
    }
    if ([entry[@"inputHash"] isEqualToString:inputHash] && [entry[@"result"] isEqualToString:@"failed"]) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign previously failed for same content path=%@", candidate]);
        return NULL;
    }
    // 尝试上限（2.0.0.6）：同一内容最多签 2 次。尝试在签名开始前
    // 落盘，进程中途被杀也计数，杜绝跨启动签名循环。
    NSUInteger priorAttempts = zcSignAttemptsForHash(entry, inputHash);
    if (priorAttempts >= 2) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: sign-failed (attempts exhausted) path=%@", candidate]);
        zcRecordSignCache(cache, candidate, inputHash, @"", @"failed", attrs);
        return NULL;
    }
    zcSweepSigningTemps(candidate);
    if (zcSignatureAlreadyValidForHostTeam(candidate)) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: signature valid for host team, LV failure elsewhere path=%@ err=%s", candidate, originalError ?: "(null)"]);
        zcRecordSignCache(cache, candidate, inputHash, @"", @"failed", attrs);
        return NULL;
    }
    NSData *certData = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCCertificateData"];
    NSString *password = LCSharedUtils.certificatePassword;
    if (!certData.length || !password.length) {
        ZCWriteDiagnosticLog(@"jitless: resign skipped (certificate missing)");
        return NULL;
    }
    // 预检 p12：ZSign 的 InitSimple 失败时完成回调会派到主队列，
    // 若钩子正跑在主线程上等信号量会死锁。预检通过后 InitSimple
    // 不会再因密码/证书损坏失败，完成回调在后台线程触发。
    CFArrayRef imported = NULL;
    NSDictionary *importOptions = @{(__bridge id)kSecImportExportPassphrase: password};
    OSStatus importStatus = SecPKCS12Import((__bridge CFDataRef)certData, (__bridge CFDictionaryRef)importOptions, &imported);
    if (imported) CFRelease(imported);
    if (importStatus != errSecSuccess) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (certificate import failed status=%d)", (int)importStatus]);
        return NULL;
    }
    if (!zcLoadZSign()) return NULL;

    // 尝试先落盘（2.0.0.6）：进程在签名中途被杀也计数。
    zcRecordSignAttempt(cache, candidate, inputHash, priorAttempts + 1, attrs);

    // 签名本体：签副本、原子替换、记缓存、清临时文件。任何路径
    // 都删临时文件；超时也删（后台若仍在写已删除路径，只会得到
    // 一个新残留，下次启动清扫收尾，绝不留置堆积）。
    BOOL (^performResign)(void) = ^BOOL {
        NSMutableDictionary *signCache = zcLoadSignCache();
        static int tempCounter = 0;
        NSString *tempPath = [candidate stringByAppendingFormat:@".zc-signing-%d-%d", getpid(), tempCounter++];
        [fm removeItemAtPath:tempPath error:nil];
        NSError *copyError = nil;
        if (![fm copyItemAtPath:candidate toPath:tempPath error:&copyError]) {
            ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign copy failed path=%@ err=%@", candidate, copyError.localizedDescription ?: @"unknown"]);
            zcRecordSignCache(signCache, candidate, inputHash, @"", @"failed", attrs);
            return NO;
        }
        chmod(tempPath.fileSystemRepresentation, 0755);

        Class signerClass = NSClassFromString(@"ZSigner");
        if (!signerClass) {
            ZCWriteDiagnosticLog(@"jitless: resign failed (ZSigner class missing)");
            [fm removeItemAtPath:tempPath error:nil];
            zcRecordSignCache(signCache, candidate, inputHash, @"", @"failed", attrs);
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
            ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign timed out path=%@", candidate]);
            [fm removeItemAtPath:tempPath error:nil];
            zcRecordSignCache(signCache, candidate, inputHash, @"", @"failed", attrs);
            return NO;
        }
        if (!signOK) {
            ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign failed path=%@ err=%@", candidate, signError.localizedDescription ?: @"unknown"]);
            [fm removeItemAtPath:tempPath error:nil];
            zcRecordSignCache(signCache, candidate, inputHash, @"", @"failed", attrs);
            return NO;
        }
        if (rename(tempPath.fileSystemRepresentation, candidate.fileSystemRepresentation) != 0) {
            ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign replace failed path=%@ errno=%d", candidate, errno]);
            [fm removeItemAtPath:tempPath error:nil];
            zcRecordSignCache(signCache, candidate, inputHash, @"", @"failed", attrs);
            return NO;
        }
        NSString *outputHash = zcSHA256HexOfFile(candidate) ?: @"";
        NSDictionary *newAttrs = [fm attributesOfItemAtPath:candidate error:nil] ?: attrs;
        zcRecordSignCache(signCache, candidate, inputHash, outputHash, @"signed", newAttrs);
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resigned path=%@ size=%llu", candidate, newAttrs.fileSize]);
        return YES;
    };

    // 主线程绝不等签名（2.0.0.6）：场景恢复在主线程上，信号量
    // 等待会把恢复卡死。主线程只把签名丢到后台，本次载入按失败
    // 返回，客体照常启动（模块缺席），下次启动模块已签好。
    if ([NSThread isMainThread]) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign deferred off main thread path=%@", candidate]);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            performResign();
        });
        return NULL;
    }

    if (!performResign()) {
        return NULL;
    }

    void *handle = zc_dlopen_once(candidate.UTF8String, mode, callerAddr, resolvedBuf, sizeof(resolvedBuf), &usedPath);
    if (handle) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: dlopen ok after resign path=%@", candidate]);
    } else {
        zcLogDlopenFailure(candidate.UTF8String, dlerror(), YES);
    }
    return handle;
}

static void* zc_dlopen_once(const char *path, int mode, void *callerAddr,
                            char *resolvedBuf, size_t resolvedBufSize, const char **usedPathOut) {
    searchDyldFunctions();
    if (!excPort) {
        ensureBreakpointExceptionHandler();
    }

    // save old thread states
    exception_mask_t mask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t masksCnt = 1;
    exception_handler_t handler = excPort;
    exception_behavior_t behavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t flavor = ARM_THREAD_STATE64;
    arm_debug_state64_t origDebugState;
    mach_port_t thread = mach_thread_self();
    thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);
    assert(masksCnt == 1);

    // hook dyld's mmap
    arm_debug_state64_t hookDebugState = origDebugState;
    hookDebugState.__bvr[0] = (uint64_t)orig_dyld_mmap;
    hookDebugState.__bcr[0] = 0x1e5;
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);

    // fixup @loader_path since we cannot use musttail here
    void *result;
    struct dl_info info;
    if (path && !strncmp(path, "@loader_path/", 13) && dladdr(callerAddr, &info)) {
        snprintf(resolvedBuf, resolvedBufSize, "%s/%s", dirname((char *)info.dli_fname), path + 13);
        if (usedPathOut) *usedPathOut = resolvedBuf;
        result = orig_dlopen(resolvedBuf, mode);
    } else {
        if (usedPathOut) *usedPathOut = path;
        result = orig_dlopen(path, mode);
    }

    // restore old thread states
    thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origDebugState, ARM_DEBUG_STATE64_COUNT);
    thread_swap_exception_ports(thread, mask, handler, behavior, flavor, &mask, &masksCnt, &handler, &behavior, &flavor);

    return result;
}

void* jitless_hook_dlopen(const char *path, int mode) {
    void *callerAddr = __builtin_return_address(0);
    char resolvedBuf[PATH_MAX];
    const char *usedPath = NULL;
    void *result = zc_dlopen_once(path, mode, callerAddr, resolvedBuf, sizeof(resolvedBuf), &usedPath);
    if (result) return result;

    // 先把原始错误抄下来，后面的文件/签名操作会清掉 dlerror。
    const char *error = dlerror();
    char errorCopy[1024];
    snprintf(errorCopy, sizeof(errorCopy), "%s", error ?: "");
    BOOL isLibraryValidation = zcIsLibraryValidationError(errorCopy);
    zcLogDlopenFailure(usedPath ?: path, errorCopy, isLibraryValidation);

    if (!isLibraryValidation || __atomic_load_n(&zcSignInProgress, __ATOMIC_ACQUIRE) || !path || (mode & RTLD_NOLOAD)) {
        return NULL;
    }
    NSString *candidate = zcResolveCandidatePath(usedPath, callerAddr);
    if (!candidate) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (path unresolved) path=%s", usedPath ?: "(null)"]);
        return NULL;
    }
    if (!zcPathInsideAllowedRoots(candidate)) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (outside guest bundle/container) path=%@", candidate]);
        return NULL;
    }
    if (!zcTweakAutoSignEnabled && zcPathInsideRoot(candidate, zcTweakRootPath)) {
        ZCWriteDiagnosticLog([NSString stringWithFormat:@"jitless: resign skipped (tweak auto-sign off) path=%@", candidate]);
        return NULL;
    }
    os_unfair_lock_lock(&zcSignLock);
    __atomic_store_n(&zcSignInProgress, 1, __ATOMIC_RELEASE);
    result = zcResignAndRetry(candidate, mode, callerAddr, errorCopy);
    __atomic_store_n(&zcSignInProgress, 0, __ATOMIC_RELEASE);
    os_unfair_lock_unlock(&zcSignLock);
    return result;
}

void* jitless_hook_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset) {
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    // only handle mapping __TEXT segment from fd outside of permitted path
    if (map != MAP_FAILED || !(prot & PROT_EXEC) || fd < 0) return map;
    
    // to get around `file system sandbox blocked mmap()` we temporarily move it to permitted path
    char filePath[PATH_MAX];
    if (fcntl(fd, F_GETPATH, filePath) != 0) return map;
    char newTmpPath[PATH_MAX];
    sprintf(newTmpPath, "%s/Documents/.fd%d.dylib", getenv("LP_HOME_PATH"), fd);
    rename(filePath, newTmpPath);
    map = __mmap(addr, len, prot, flags, fd, offset);
    rename(newTmpPath, filePath);
    
    return map;
}

static void *machOChainedFixupsValidLinkedit;
static void *machOHeaderValidLinkeditStructure;
static void *machoErrorCtor;

void bypass_linkedit_checks(void (^block)(void)) {
    void *validLinkedit = findDyldSymbolWithCache(@"__ZNK6mach_o13ChainedFixups13validLinkeditEybNSt3__14spanIKNS_13MappedSegmentELm18446744073709551615EEEb", &machOChainedFixupsValidLinkedit);
    // #1743：除 chained fixups 的 linkedit 检查外，iOS 27 还查
    // Header 的 linkedit 结构（字符串池对齐等），一并下断点绕过。
    void *validLinkeditStructure = findDyldSymbolWithCache(@"__ZNK6mach_o6Header22validStructureLinkeditERKNS_6PolicyEy", &machOHeaderValidLinkeditStructure);
    arm_debug_state64_t origValidLinkeditDebugState = {0};
    exception_mask_t validLinkeditMask = EXC_MASK_BREAKPOINT;
    mach_msg_type_number_t validLinkeditMasksCnt = 1;
    exception_handler_t validLinkeditHandler = excPort;
    exception_behavior_t validLinkeditBehavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t validLinkeditFlavor = ARM_THREAD_STATE64;
    mach_port_t thread = mach_thread_self();
    if(validLinkedit) {
        ensureBreakpointExceptionHandler();
        validLinkeditHandler = excPort;
        thread_get_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, &(mach_msg_type_number_t){ARM_DEBUG_STATE64_COUNT});
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
        assert(validLinkeditMasksCnt == 1);

        arm_debug_state64_t hookDebugState = origValidLinkeditDebugState;
        hookDebugState.__bvr[1] = (uint64_t)validLinkedit;
        hookDebugState.__bcr[1] = 0x1e5;
        if (validLinkeditStructure) {
            hookDebugState.__bvr[2] = (uint64_t)validLinkeditStructure;
            hookDebugState.__bcr[2] = 0x1e5;
        }
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);
    }

    block();
    
    if(validLinkedit) {
        thread_set_state(thread, ARM_DEBUG_STATE64, (thread_state_t)&origValidLinkeditDebugState, ARM_DEBUG_STATE64_COUNT);
        thread_swap_exception_ports(thread, validLinkeditMask, validLinkeditHandler, validLinkeditBehavior, validLinkeditFlavor, &validLinkeditMask, &validLinkeditMasksCnt, &validLinkeditHandler, &validLinkeditBehavior, &validLinkeditFlavor);
    }
}

void bypass_os_variant_has_internal_content(void (^block)(void)) {
#if !TARGET_OS_SIMULATOR
    const char *libsystem_darwinPath = "/usr/lib/system/libsystem_darwin.dylib";
    mach_header_u *libsystem_darwinHeader = LCGetLoadedImageHeader(0, libsystem_darwinPath);
    NSString *internalRelTypeName = @"_internal_release_type";
    uint32_t *internalRelTypePtr = getCachedSymbol(internalRelTypeName, libsystem_darwinHeader);
    if (!internalRelTypePtr) {
        internalRelTypePtr = litehook_find_dsc_symbol(libsystem_darwinPath, internalRelTypeName.UTF8String);
        uint64_t offset = (uint64_t)((void*)internalRelTypePtr - (void*)libsystem_darwinHeader);
        saveCachedSymbol(internalRelTypeName, libsystem_darwinHeader, offset);
    }
    
    uint32_t orig = *internalRelTypePtr;
    *internalRelTypePtr = 3;
#endif
    
    // Bypass iOS 16's +[SpringBoardUI load] crash
    Class xctest = objc_allocateClassPair(NSObject.class, "XCTestConfiguration", 0);
    if (xctest) objc_registerClassPair(xctest);
    
    block();
    
    if (xctest) objc_disposeClassPair(xctest);
#if !TARGET_OS_SIMULATOR
    *internalRelTypePtr = orig;
#endif
}

kern_return_t catch_mach_exception_raise_state( mach_port_t exception_port, exception_type_t exception, const mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, const thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    arm_thread_state64_t *old = (arm_thread_state64_t *)old_state;
    arm_thread_state64_t *new = (arm_thread_state64_t *)new_state;
    uint64_t pc = arm_thread_state64_get_pc(*old);
    // TODO: merge with dyld bypass?
    if(pc == (uint64_t)orig_dyld_mmap) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        arm_thread_state64_set_pc_fptr(*new, jitless_hook_mmap);
        return KERN_SUCCESS;
    } else if (pc == (uint64_t)machOChainedFixupsValidLinkedit || pc == (uint64_t)machOHeaderValidLinkeditStructure) {
        *new = *old;
        *new_stateCnt = old_stateCnt;
        static char emptyValidLinkeditBuffer[100] = "Create an issue on LiveContainer GitHub if you see this.";
        void (*ctor)(void* self, char* msg) = (void (*)(void*, char*))findDyldSymbolWithCache(@"__ZN6mach_o5ErrorC1EPKcz", &machoErrorCtor);
        ctor((void *)old->__x[8], emptyValidLinkeditBuffer);
        // not sure if this offset will change again
        *(uint8_t *)(((void *)old->__x[8]) + 0xa0) = 0;
        arm_thread_state64_set_pc_presigned_fptr(*new, arm_thread_state64_get_lr_fptr(*old) ?: (void *)arm_thread_state64_get_lr(*old));
        return KERN_SUCCESS;
    }
    NSLog(@"[DyldLVBypass] Unknown breakpoint at pc: %p", (void*)pc);
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt) {
    abort();
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception, mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, thread_state_t old_state, mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    abort();
}
