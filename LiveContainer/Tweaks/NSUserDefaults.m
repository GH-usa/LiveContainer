//
//  NSUserDefaults.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//

#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import "../../litehook/src/litehook.h"
#include "Tweaks.h"
@import ObjectiveC;
@import MachO;

BOOL hook_return_false(void) {
    return NO;
}

void swizzle2(Class class, SEL originalAction, Class class2, SEL swizzledAction) {
    Method m1 = class_getInstanceMethod(class2, swizzledAction);
    class_addMethod(class, swizzledAction, method_getImplementation(m1), method_getTypeEncoding(m1));
    method_exchangeImplementations(class_getInstanceMethod(class, originalAction), class_getInstanceMethod(class, swizzledAction));
}

NSURL* appContainerURL = 0;
NSString* appContainerPath = 0;

// LCBootstrap.m 的诊断日志（Documents/Logs/ZCSS.log），供客体语言
// 继承留痕，真机可核对种入/尊重哪条路。
extern void ZCSSLog(NSString *message);

void NUDGuestHooksInit(void) {
    appContainerPath = [NSString stringWithUTF8String:getenv("HOME")];
    appContainerURL = [NSURL URLWithString:appContainerPath];

    // ZC: 先在偏好源被移除前抓系统偏好语言。客体启动会移除全局偏好
    // 源，之后 NSLocale/CFPreferences 都读不到系统 AppleLanguages，
    // 「自动」语言的客体因此拿不到系统语言、带 zh-Hans.lproj 也回退
    // 英文（如 Husk）。这里先留一份，后面种回客体域。
    NSArray<NSString *> *systemLanguages = nil;
    CFPropertyListRef globalLanguages = CFPreferencesCopyValue(CFSTR("AppleLanguages"), kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (globalLanguages && CFGetTypeID(globalLanguages) == CFArrayGetTypeID() && CFArrayGetCount((CFArrayRef)globalLanguages) > 0) {
        systemLanguages = CFBridgingRelease(globalLanguages);
    } else {
        if (globalLanguages) {
            CFRelease(globalLanguages);
        }
        systemLanguages = [NSLocale preferredLanguages];
    }
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    // fix for macOS host
    method_setImplementation(class_getInstanceMethod(NSClassFromString(@"CFPrefsPlistSource"), @selector(_isSharedInTheiOSSimulator)), (IMP)hook_return_false);
#endif

    Class CFPrefsPlistSourceClass = NSClassFromString(@"CFPrefsPlistSource");

    swizzle2(CFPrefsPlistSourceClass, @selector(initWithDomain:user:byHost:containerPath:containingPreferences:), CFPrefsPlistSource2.class, @selector(hook_initWithDomain:user:byHost:containerPath:containingPreferences:));
#pragma clang diagnostic pop
    
    Class CFXPreferencesClass = NSClassFromString(@"_CFXPreferences");
    NSMutableDictionary* sources = object_getIvar([CFXPreferencesClass copyDefaultPreferences], class_getInstanceVariable(CFXPreferencesClass, "_sources"));

    [sources removeObjectForKey:@"C/A//B/L"];
    [sources removeObjectForKey:@"C/C//*/L"];
    
    // replace _CFPrefsCurrentAppIdentifierCache so kCFPreferencesCurrentApplication refers to the guest app
    const char* coreFoundationPath = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    mach_header_u* coreFoundationHeader = LCGetLoadedImageHeader(2, coreFoundationPath);
    
#if !TARGET_OS_SIMULATOR
    CFStringRef* _CFPrefsCurrentAppIdentifierCache = getCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader);
    if(!_CFPrefsCurrentAppIdentifierCache) {
        _CFPrefsCurrentAppIdentifierCache = litehook_find_dsc_symbol(coreFoundationPath, "__CFPrefsCurrentAppIdentifierCache");
        uint64_t offset = (uint64_t)((void*)_CFPrefsCurrentAppIdentifierCache - (void*)coreFoundationHeader);
        saveCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader, offset);
    }
    [NSUserDefaults.lcUserDefaults _setIdentifier:(__bridge NSString*)CFStringCreateCopy(nil, *_CFPrefsCurrentAppIdentifierCache)];
    *_CFPrefsCurrentAppIdentifierCache = (__bridge CFStringRef)NSUserDefaults.lcGuestAppId;
#else
    // FIXME: for now we skip overwriting _CFPrefsCurrentAppIdentifierCache on simulator, since there is no way to find private symbol
#endif
    
    NSUserDefaults* newStandardUserDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"whatever"];
    [newStandardUserDefaults _setIdentifier:NSUserDefaults.lcGuestAppId];
    NSUserDefaults.standardUserDefaults = newStandardUserDefaults;

#if !TARGET_OS_SIMULATOR
    // 把语言表同步进 CFBundle 的用户语言全局量，客体 bundle 的
    // preferredLocalizations 才认。CFBridgingRetain 是有意泄漏：
    // 全局量进程级常驻，不能随 ARC 局部量释放而悬空。
    void (^applyUserLanguages)(NSArray<NSString *> *) = ^(NSArray<NSString *> *languages) {
        if (languages.count == 0) {
            return;
        }
        CFMutableArrayRef* _CFBundleUserLanguages = getCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader);
        if(!_CFBundleUserLanguages) {
            _CFBundleUserLanguages = litehook_find_dsc_symbol(coreFoundationPath, "__CFBundleUserLanguages");
            uint64_t offset = (uint64_t)((void*)_CFBundleUserLanguages - (void*)coreFoundationHeader);
            saveCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader, offset);
        }
        *_CFBundleUserLanguages = (CFMutableArrayRef)CFBridgingRetain([languages mutableCopy]);
    };

    NSString* selectedLanguage = NSUserDefaults.guestAppInfo[@"LCSelectedLanguage"];
    if(selectedLanguage) {
        [newStandardUserDefaults setObject:@[selectedLanguage] forKey:@"AppleLanguages"];
        // 记下宿主写的值：切回「自动」时据此判断客体域里的
        // AppleLanguages 是宿主旧值（可覆盖）还是客体自设（须尊重）。
        [newStandardUserDefaults setObject:@[selectedLanguage] forKey:@"LCAppleLanguagesHostValue"];
        applyUserLanguages(@[selectedLanguage]);
        ZCSSLog([NSString stringWithFormat:@"guest language mode=selected langs=%@", selectedLanguage]);
    } else {
        // 自动：继承系统语言。LC 原逻辑在这里删掉 AppleLanguages 且
        // 不动 _CFBundleUserLanguages，全局偏好源移除后 CFBundle 拿
        // 不到系统语言，带本地化的客体也回退英文。改为种入系统偏好
        // 语言；客体域已有 AppleLanguages 且与宿主上次种入值不同，
        // 视为客体/用户自设（客体自带语言设置、iOS 按应用语言），
        // 尊重其值只同步 CFBundle。
        CFPropertyListRef guestLanguagesRef = CFPreferencesCopyValue(CFSTR("AppleLanguages"), (__bridge CFStringRef)NSUserDefaults.lcGuestAppId, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        NSArray<NSString *> *guestLanguages = guestLanguagesRef ? CFBridgingRelease(guestLanguagesRef) : nil;
        NSArray<NSString *> *hostSeeded = [newStandardUserDefaults objectForKey:@"LCAppleLanguagesHostValue"];
        BOOL guestCustomized = guestLanguages.count > 0 && ![guestLanguages isEqual:hostSeeded];
        if (guestCustomized) {
            applyUserLanguages(guestLanguages);
            ZCSSLog([NSString stringWithFormat:@"guest language mode=auto-respect langs=%@", [guestLanguages componentsJoinedByString:@","]]);
        } else if (systemLanguages.count > 0) {
            [newStandardUserDefaults setObject:systemLanguages forKey:@"AppleLanguages"];
            [newStandardUserDefaults setObject:systemLanguages forKey:@"LCAppleLanguagesHostValue"];
            applyUserLanguages(systemLanguages);
            ZCSSLog([NSString stringWithFormat:@"guest language mode=auto-seed langs=%@", [systemLanguages componentsJoinedByString:@","]]);
        } else {
            [newStandardUserDefaults removeObjectForKey:@"AppleLanguages"];
            ZCSSLog(@"guest language mode=auto-none (no system languages)");
        }
    }
#endif
    
    // Create Library/Preferences folder in app's data folder in case it does not exist
    NSFileManager* fm = NSFileManager.defaultManager;
    NSURL* libraryPath = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].lastObject;
    NSURL* preferenceFolderPath = [libraryPath URLByAppendingPathComponent:@"Preferences"];
    if(![fm fileExistsAtPath:preferenceFolderPath.path]) {
        NSError* error;
        [fm createDirectoryAtPath:preferenceFolderPath.path withIntermediateDirectories:YES attributes:@{} error:&error];
    }
    
}

bool isAppleIdentifier(NSString* identifier) {
    // 全局 NSArray 字面量不是编译期常量，clang 21 起直接报错；
    // 改为函数内 dispatch_once 懒初始化，行为不变。
    static NSArray* appleIdentifierPrefixes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        appleIdentifierPrefixes = @[
            @"com.apple.",
            @"group.com.apple.",
            @"systemgroup.com.apple."
        ];
    });
    for(NSString* cur in appleIdentifierPrefixes) {
        if([identifier hasPrefix:cur]) {
            return true;
        }
    }
    return false;
}


@implementation CFPrefsPlistSource2
-(id)hook_initWithDomain:(CFStringRef)domain user:(CFStringRef)user byHost:(bool)host containerPath:(CFStringRef)containerPath containingPreferences:(id)arg5 {
    if(isAppleIdentifier((__bridge NSString*)domain)) {
        return [self hook_initWithDomain:domain user:user byHost:host containerPath:containerPath containingPreferences:arg5];
    }
    if(user == kCFPreferencesAnyUser) {
        user = kCFPreferencesCurrentUser;
    }
    return [self hook_initWithDomain:domain user:user byHost:host containerPath:(__bridge CFStringRef)appContainerPath containingPreferences:arg5];
}
@end
