#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <string.h>
#import "utils.h"
#import "ZCFontEngine.h"
#import "../litehook/src/litehook.h"

// This library must not link UIKit (it loads at launch in processes
// where UIKit must stay unloaded), so UIFont is reached entirely
// through the Objective-C runtime: the class is looked up by name,
// replacement methods are added with class_addMethod, and descriptor
// values are read with objc_msgSend. CoreText is likewise resolved
// with dlsym. Any missing piece means "no font hooks", never a load
// failure.

// MARK: - CoreText access

typedef const struct __CTFont *ZCCTFontRef;
typedef const struct __CTFontDescriptor *ZCCTFontDescriptorRef;

typedef ZCCTFontRef (*ZCCTFontCreateWithNameFn)(CFStringRef, CGFloat, const void *);
typedef ZCCTFontRef (*ZCCTFontCreateWithFontDescriptorFn)(ZCCTFontDescriptorRef, CGFloat, const void *);
typedef ZCCTFontDescriptorRef (*ZCCTFontDescriptorCreateWithAttributesFn)(CFDictionaryRef);
typedef CFTypeRef (*ZCCTFontDescriptorCopyAttributeFn)(ZCCTFontDescriptorRef, CFStringRef);
typedef CFStringRef (*ZCCTFontCopyFamilyNameFn)(ZCCTFontRef);
typedef Boolean (*ZCCTFontGetGlyphsForCharactersFn)(ZCCTFontRef, const UniChar *, uint16_t *, CFIndex);
typedef Boolean (*ZCCTFontManagerRegisterFontsForURLFn)(CFURLRef, uint32_t, CFErrorRef *);
typedef CFArrayRef (*ZCCTFontManagerCreateFontDescriptorsFromURLFn)(CFURLRef);

static ZCCTFontCreateWithNameFn zcCTFontCreateWithName = NULL;
static ZCCTFontCreateWithFontDescriptorFn zcCTFontCreateWithFontDescriptor = NULL;
static ZCCTFontDescriptorCreateWithAttributesFn zcCTFontDescriptorCreateWithAttributes = NULL;
static ZCCTFontDescriptorCopyAttributeFn zcCTFontDescriptorCopyAttribute = NULL;
static ZCCTFontCopyFamilyNameFn zcCTFontCopyFamilyName = NULL;
static ZCCTFontGetGlyphsForCharactersFn zcCTFontGetGlyphsForCharacters = NULL;
static ZCCTFontManagerRegisterFontsForURLFn zcCTFontManagerRegisterFontsForURL = NULL;
static ZCCTFontManagerCreateFontDescriptorsFromURLFn zcCTFontManagerCreateFontDescriptorsFromURL = NULL;

static BOOL zcFontResolveCoreText(void) {
    static BOOL resolved = NO;
    static BOOL ok = NO;
    if (resolved) return ok;
    resolved = YES;
    void *ct = dlopen("/System/Library/Frameworks/CoreText.framework/CoreText", RTLD_LAZY | RTLD_GLOBAL);
    if (!ct) return NO;
    zcCTFontCreateWithName = (ZCCTFontCreateWithNameFn)dlsym(ct, "CTFontCreateWithName");
    zcCTFontCreateWithFontDescriptor = (ZCCTFontCreateWithFontDescriptorFn)dlsym(ct, "CTFontCreateWithFontDescriptor");
    zcCTFontDescriptorCreateWithAttributes = (ZCCTFontDescriptorCreateWithAttributesFn)dlsym(ct, "CTFontDescriptorCreateWithAttributes");
    zcCTFontDescriptorCopyAttribute = (ZCCTFontDescriptorCopyAttributeFn)dlsym(ct, "CTFontDescriptorCopyAttribute");
    zcCTFontCopyFamilyName = (ZCCTFontCopyFamilyNameFn)dlsym(ct, "CTFontCopyFamilyName");
    zcCTFontGetGlyphsForCharacters = (ZCCTFontGetGlyphsForCharactersFn)dlsym(ct, "CTFontGetGlyphsForCharacters");
    zcCTFontManagerRegisterFontsForURL = (ZCCTFontManagerRegisterFontsForURLFn)dlsym(ct, "CTFontManagerRegisterFontsForURL");
    zcCTFontManagerCreateFontDescriptorsFromURL = (ZCCTFontManagerCreateFontDescriptorsFromURLFn)dlsym(ct, "CTFontManagerCreateFontDescriptorsFromURL");
    ok = zcCTFontCreateWithName && zcCTFontCreateWithFontDescriptor
        && zcCTFontDescriptorCreateWithAttributes && zcCTFontDescriptorCopyAttribute
        && zcCTFontCopyFamilyName && zcCTFontManagerRegisterFontsForURL;
    return ok;
}

static void zcFontLog(NSString *message) {
    void (*logFn)(NSString *) = dlsym(RTLD_DEFAULT, "ZCWriteDiagnosticLog");
    NSString *line = [@"zcfont: " stringByAppendingString:message];
    if (logFn) {
        logFn(line);
    } else {
        NSLog(@"[ZCFont] %@", line);
    }
}

// MARK: - System font family whitelist

static NSSet<NSString *> *zcSystemFamilies(void) {
    static NSSet<NSString *> *families = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        families = [NSSet setWithArray:@[
            @".SFUIText", @".SFUIDisplay", @".AppleSystemUIFont",
            @".SFNSText", @".SFNSDisplay",
            @"SF Pro Text", @"SF Pro Display",
            @"PingFang SC", @"PingFang TC", @"PingFang HK",
            @"Heiti SC", @"Heiti TC", @"STHeiti",
            @"Helvetica", @"Helvetica Neue",
        ]];
    });
    return families;
}

static NSArray<NSString *> *zcSystemNamePrefixes(void) {
    static NSArray<NSString *> *prefixes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[
            @".SFUI", @".SFNS", @".AppleSystemUIFont",
            @"PingFangSC-", @"PingFangTC-", @"PingFangHK-",
            @"HeitiSC-", @"HeitiTC-", @"STHeitiSC-", @"STHeitiTC-",
            @"HelveticaNeue", @"Helvetica-",
        ];
    });
    return prefixes;
}

static BOOL zcIsSystemFamily(NSString *family) {
    return family.length > 0 && [zcSystemFamilies() containsObject:family];
}

static BOOL zcIsSystemFontName(NSString *name) {
    if (!name.length) return NO;
    if (zcIsSystemFamily(name)) return YES;
    for (NSString *prefix in zcSystemNamePrefixes()) {
        if ([name hasPrefix:prefix]) return YES;
    }
    return [name isEqualToString:@"Helvetica"] || [name isEqualToString:@"HelveticaNeue"];
}

// Weight (UIFontWeight scale) and italic hinted by a PostScript name.
static void zcTraitsFromFontName(NSString *name, CGFloat *outWeight, BOOL *outItalic) {
    *outWeight = 0;
    *outItalic = NO;
    if (!name.length) return;
    NSString *lower = name.lowercaseString;
    *outItalic = [lower containsString:@"italic"] || [lower containsString:@"oblique"];
    if ([lower containsString:@"ultralight"]) *outWeight = -0.8;
    else if ([lower containsString:@"thin"]) *outWeight = -0.6;
    else if ([lower containsString:@"light"]) *outWeight = -0.4;
    else if ([lower containsString:@"medium"]) *outWeight = 0.23;
    else if ([lower containsString:@"semibold"] || [lower containsString:@"demibold"]) *outWeight = 0.3;
    else if ([lower containsString:@"extrabold"]) *outWeight = 0.5;
    else if ([lower containsString:@"heavy"]) *outWeight = 0.56;
    else if ([lower containsString:@"black"]) *outWeight = 0.62;
    else if ([lower containsString:@"bold"]) *outWeight = 0.4;
}

// MARK: - Replacement state (immutable once installed)

static NSString *zcReplacementFamily = nil;
static BOOL zcFontActive = NO;

static ZCCTFontDescriptorRef zcReplacementDescriptor(CGFloat weight, BOOL italic) {
    NSMutableDictionary *traits = [NSMutableDictionary dictionary];
    traits[@"NSCTFontWeightTrait"] = @(weight);
    if (italic) {
        // kCTFontItalicTrait
        traits[@"NSCTFontSymbolicTrait"] = @(1u << 0);
    }
    NSDictionary *attrs = @{
        @"NSFontFamilyAttribute": zcReplacementFamily,
        @"NSCTFontTraitsAttribute": traits,
    };
    return zcCTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
}

static ZCCTFontRef zcReplacementCTFont(CGFloat size, CGFloat weight, BOOL italic) {
    ZCCTFontDescriptorRef descriptor = zcReplacementDescriptor(weight, italic);
    if (!descriptor) return NULL;
    ZCCTFontRef font = zcCTFontCreateWithFontDescriptor(descriptor, size, NULL);
    CFRelease(descriptor);
    if (font) {
        // One log line the first time a replacement is
        // actually handed out (2.0.0.57), so a device
        // log can tell "hooks active but never hit"
        // from "replacements flowing".
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            zcFontLog([NSString stringWithFormat:@"first replacement served family=%@", zcReplacementFamily ?: @"(null)"]);
        });
    }
    return font;
}

// A UIFont in the replacement family (CTFont and UIFont are toll-free
// bridged), or nil when it cannot be made. Callers fall back to the
// original font on nil — a system font factory must never hand back nil.
static id zcReplacementUIFont(CGFloat size, CGFloat weight, BOOL italic) {
    ZCCTFontRef ctFont = zcReplacementCTFont(size, weight, italic);
    if (!ctFont) return nil;
    return (__bridge_transfer id)ctFont;
}

// MARK: - CoreText hooks

static ZCCTFontCreateWithNameFn zcOrigCTFontCreateWithName = NULL;
static ZCCTFontCreateWithFontDescriptorFn zcOrigCTFontCreateWithFontDescriptor = NULL;

static ZCCTFontRef zcHookCTFontCreateWithName(CFStringRef name, CGFloat size, const void *matrix) {
    if (zcFontActive && name) {
        NSString *fontName = (__bridge NSString *)name;
        if (zcIsSystemFontName(fontName)) {
            CGFloat weight = 0;
            BOOL italic = NO;
            zcTraitsFromFontName(fontName, &weight, &italic);
            ZCCTFontRef font = zcReplacementCTFont(size, weight, italic);
            if (font) return font;
        }
    }
    return zcOrigCTFontCreateWithName(name, size, matrix);
}

static ZCCTFontRef zcHookCTFontCreateWithFontDescriptor(ZCCTFontDescriptorRef descriptor, CGFloat size, const void *matrix) {
    if (zcFontActive && descriptor) {
        NSString *family = (__bridge_transfer NSString *)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSFontFamilyAttribute"));
        NSString *postScript = nil;
        if (!family) {
            postScript = (__bridge_transfer NSString *)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSFontNameAttribute"));
        }
        // SwiftUI's system fonts arrive as descriptors
        // carrying a UI usage instead of a family or
        // name (2.0.0.57): without this, the host's
        // SwiftUI interface kept the system font while
        // UIKit factories were replaced.
        NSString *usage = (__bridge_transfer NSString *)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSCTFontUIUsageAttribute"));
        BOOL system = zcIsSystemFamily(family) || zcIsSystemFontName(postScript) || usage.length > 0;
        if (system) {
            CGFloat weight = 0;
            BOOL italic = NO;
            NSDictionary *traits = (__bridge_transfer NSDictionary *)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSCTFontTraitsAttribute"));
            if ([traits isKindOfClass:NSDictionary.class]) {
                NSNumber *weightValue = traits[@"NSCTFontWeightTrait"];
                if ([weightValue isKindOfClass:NSNumber.class]) weight = weightValue.doubleValue;
                NSNumber *symbolic = traits[@"NSCTFontSymbolicTrait"];
                if ([symbolic isKindOfClass:NSNumber.class]) italic = (symbolic.unsignedIntValue & (1u << 0)) != 0;
            } else if (postScript) {
                zcTraitsFromFontName(postScript, &weight, &italic);
            }
            ZCCTFontRef font = zcReplacementCTFont(size, weight, italic);
            if (font) return font;
        }
    }
    return zcOrigCTFontCreateWithFontDescriptor(descriptor, size, matrix);
}

// MARK: - UIFont hooks (added with class_addMethod, then exchanged;
// after the exchange the zc_hook_ selector holds the original)

static id zcCallOriginal(id self, SEL hookSelector, SEL originalSelector) {
    (void)originalSelector;
    return ((id (*)(id, SEL))objc_msgSend)(self, hookSelector);
}

static id zcHookFontWithName(id self, SEL _cmd, NSString *fontName, CGFloat fontSize) {
    if (zcFontActive && zcIsSystemFontName(fontName)) {
        CGFloat weight = 0;
        BOOL italic = NO;
        zcTraitsFromFontName(fontName, &weight, &italic);
        id font = zcReplacementUIFont(fontSize, weight, italic);
        if (font) return font;
    }
    return ((id (*)(id, SEL, NSString *, CGFloat))objc_msgSend)(self, @selector(zc_hook_fontWithName:size:), fontName, fontSize);
}

static id zcHookFontWithDescriptor(id self, SEL _cmd, id descriptor, CGFloat fontSize) {
    if (zcFontActive && descriptor) {
        NSDictionary *attrs = ((NSDictionary * (*)(id, SEL))objc_msgSend)(descriptor, @selector(fontAttributes));
        NSString *family = attrs[@"NSFontFamilyAttribute"];
        NSString *postScript = ((NSString * (*)(id, SEL))objc_msgSend)(descriptor, @selector(postscriptName));
        NSString *usage = attrs[@"NSCTFontUIUsageAttribute"];
        if (zcIsSystemFamily(family) || zcIsSystemFontName(postScript) || usage.length > 0) {
            CGFloat weight = 0;
            NSDictionary *traits = attrs[@"NSCTFontTraitsAttribute"];
            NSNumber *weightValue = traits[@"NSCTFontWeightTrait"];
            if ([weightValue isKindOfClass:NSNumber.class]) weight = weightValue.doubleValue;
            uint32_t symbolic = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, @selector(symbolicTraits));
            BOOL italic = (symbolic & (1u << 0)) != 0;
            id font = zcReplacementUIFont(fontSize, weight, italic);
            if (font) return font;
        }
    }
    return ((id (*)(id, SEL, id, CGFloat))objc_msgSend)(self, @selector(zc_hook_fontWithDescriptor:size:), descriptor, fontSize);
}

static id zcHookSystemFontOfSizeWeight(id self, SEL _cmd, CGFloat fontSize, CGFloat weight) {
    if (zcFontActive) {
        id font = zcReplacementUIFont(fontSize, weight, NO);
        if (font) return font;
    }
    return ((id (*)(id, SEL, CGFloat, CGFloat))objc_msgSend)(self, @selector(zc_hook_systemFontOfSize:weight:), fontSize, weight);
}

static id zcHookSystemFontOfSize(id self, SEL _cmd, CGFloat fontSize) {
    if (zcFontActive) {
        id font = zcReplacementUIFont(fontSize, 0, NO);
        if (font) return font;
    }
    return ((id (*)(id, SEL, CGFloat))objc_msgSend)(self, @selector(zc_hook_systemFontOfSize:), fontSize);
}

static id zcHookBoldSystemFontOfSize(id self, SEL _cmd, CGFloat fontSize) {
    if (zcFontActive) {
        id font = zcReplacementUIFont(fontSize, 0.4, NO);
        if (font) return font;
    }
    return ((id (*)(id, SEL, CGFloat))objc_msgSend)(self, @selector(zc_hook_boldSystemFontOfSize:), fontSize);
}

static id zcHookItalicSystemFontOfSize(id self, SEL _cmd, CGFloat fontSize) {
    if (zcFontActive) {
        id font = zcReplacementUIFont(fontSize, 0, YES);
        if (font) return font;
    }
    return ((id (*)(id, SEL, CGFloat))objc_msgSend)(self, @selector(zc_hook_italicSystemFontOfSize:), fontSize);
}

static id zcHookRoundedSystemFontOfSizeWeight(id self, SEL _cmd, CGFloat fontSize, CGFloat weight) {
    if (zcFontActive) {
        id font = zcReplacementUIFont(fontSize, weight, NO);
        if (font) return font;
    }
    return ((id (*)(id, SEL, CGFloat, CGFloat))objc_msgSend)(self, @selector(zc_hook_roundedSystemFontOfSize:weight:), fontSize, weight);
}

// Dynamic Type: take the original font's size and weight, swap only the
// family, so text styles keep scaling with the user's setting.
static id zcReplacementForPreferredFont(id original) {
    if (!original) return nil;
    CGFloat size = ((CGFloat (*)(id, SEL))objc_msgSend)(original, @selector(pointSize));
    id descriptor = ((id (*)(id, SEL))objc_msgSend)(original, @selector(fontDescriptor));
    CGFloat weight = 0;
    BOOL italic = NO;
    if (descriptor) {
        NSDictionary *attrs = ((NSDictionary * (*)(id, SEL))objc_msgSend)(descriptor, @selector(fontAttributes));
        NSNumber *weightValue = attrs[@"NSCTFontTraitsAttribute"][@"NSCTFontWeightTrait"];
        if ([weightValue isKindOfClass:NSNumber.class]) weight = weightValue.doubleValue;
        uint32_t symbolic = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, @selector(symbolicTraits));
        italic = (symbolic & (1u << 0)) != 0;
    }
    return zcReplacementUIFont(size, weight, italic);
}

static id zcHookPreferredFontForTextStyle(id self, SEL _cmd, NSString *style) {
    id original = ((id (*)(id, SEL, NSString *))objc_msgSend)(self, @selector(zc_hook_preferredFontForTextStyle:), style);
    if (zcFontActive) {
        id font = zcReplacementForPreferredFont(original);
        if (font) return font;
    }
    return original;
}

static id zcHookPreferredFontForTextStyleTraits(id self, SEL _cmd, NSString *style, id traitCollection) {
    id original = ((id (*)(id, SEL, NSString *, id))objc_msgSend)(self, @selector(zc_hook_preferredFontForTextStyle:compatibleWithTraitCollection:), style, traitCollection);
    if (zcFontActive) {
        id font = zcReplacementForPreferredFont(original);
        if (font) return font;
    }
    return original;
}

static BOOL zcAddUIFontHook(Class meta, SEL original, SEL hook, IMP imp, const char *types) {
    if (!class_getClassMethod(objc_getClass("UIFont"), original)) return NO;
    if (!class_addMethod(meta, hook, imp, types)) return NO;
    Method originalMethod = class_getClassMethod(objc_getClass("UIFont"), original);
    Method hookMethod = class_getClassMethod(objc_getClass("UIFont"), hook);
    if (!originalMethod || !hookMethod) return NO;
    method_exchangeImplementations(originalMethod, hookMethod);
    return YES;
}

static void zcFontInstallHooks(void) {
    Class fontClass = objc_getClass("UIFont");
    if (fontClass) {
        Class meta = object_getClass(fontClass);
        zcAddUIFontHook(meta, @selector(fontWithName:size:), @selector(zc_hook_fontWithName:size:), (IMP)zcHookFontWithName, "@@:@d");
        zcAddUIFontHook(meta, @selector(fontWithDescriptor:size:), @selector(zc_hook_fontWithDescriptor:size:), (IMP)zcHookFontWithDescriptor, "@@:@d");
        zcAddUIFontHook(meta, @selector(systemFontOfSize:weight:), @selector(zc_hook_systemFontOfSize:weight:), (IMP)zcHookSystemFontOfSizeWeight, "@@:dd");
        zcAddUIFontHook(meta, @selector(systemFontOfSize:), @selector(zc_hook_systemFontOfSize:), (IMP)zcHookSystemFontOfSize, "@@:d");
        zcAddUIFontHook(meta, @selector(boldSystemFontOfSize:), @selector(zc_hook_boldSystemFontOfSize:), (IMP)zcHookBoldSystemFontOfSize, "@@:d");
        zcAddUIFontHook(meta, @selector(italicSystemFontOfSize:), @selector(zc_hook_italicSystemFontOfSize:), (IMP)zcHookItalicSystemFontOfSize, "@@:d");
        zcAddUIFontHook(meta, @selector(roundedSystemFontOfSize:weight:), @selector(zc_hook_roundedSystemFontOfSize:weight:), (IMP)zcHookRoundedSystemFontOfSizeWeight, "@@:dd");
        zcAddUIFontHook(meta, @selector(preferredFontForTextStyle:), @selector(zc_hook_preferredFontForTextStyle:), (IMP)zcHookPreferredFontForTextStyle, "@@:@");
        zcAddUIFontHook(meta, @selector(preferredFontForTextStyle:compatibleWithTraitCollection:), @selector(zc_hook_preferredFontForTextStyle:compatibleWithTraitCollection:), (IMP)zcHookPreferredFontForTextStyleTraits, "@@:@@");
    } else {
        zcFontLog(@"UIFont class unavailable, UIKit layer skipped");
    }

    zcOrigCTFontCreateWithName = zcCTFontCreateWithName;
    zcOrigCTFontCreateWithFontDescriptor = zcCTFontCreateWithFontDescriptor;
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)zcCTFontCreateWithName, (void *)zcHookCTFontCreateWithName, NULL);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)zcCTFontCreateWithFontDescriptor, (void *)zcHookCTFontCreateWithFontDescriptor, NULL);
}

// MARK: - Registration and validation

NSString *ZCFontLibraryPath(void) {
    // Resolve the group folder directly (2.0.0.57):
    // the lcAppGroupPath global is only set inside
    // LiveContainerMain, which runs after this
    // library's constructor — reading it here found
    // nil and every imported font was skipped while
    // built-in fonts (no file to register) worked.
    // LCSharedUtils computes the path itself and is
    // safe to ask this early.
    NSString *group = nil;
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils && [sharedUtils respondsToSelector:@selector(appGroupPath)]) {
        NSURL *url = [sharedUtils performSelector:@selector(appGroupPath)];
        group = url.path;
    }
    if (!group.length) {
        group = NSUserDefaults.lcAppGroupPath;
    }
    if (!group.length) return nil;
    return [[group stringByAppendingPathComponent:@"LiveContainer"] stringByAppendingPathComponent:@"ZCFonts"];
}

static BOOL zcFontHasCJK(ZCCTFontRef font) {
    if (!font || !zcCTFontGetGlyphsForCharacters) return NO;
    UniChar ch = 0x4E2D; // 中
    uint16_t glyph = 0;
    return zcCTFontGetGlyphsForCharacters(font, &ch, &glyph, 1) && glyph != 0;
}

BOOL ZCFontValidateFile(NSString *path, NSString **outFamily, BOOL *outHasCJK, NSError **error) {
    if (!zcFontResolveCoreText() || !zcCTFontManagerCreateFontDescriptorsFromURL) {
        if (error) *error = [NSError errorWithDomain:@"ZCFont" code:1 userInfo:@{NSLocalizedDescriptionKey: @"CoreText unavailable"}];
        return NO;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    CFErrorRef cfError = NULL;
    // kCTFontManagerScopeProcess = 1
    if (!zcCTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, 1, &cfError)) {
        if (error && cfError) *error = (__bridge_transfer NSError *)cfError;
        else if (cfError) CFRelease(cfError);
        return NO;
    }
    CFArrayRef descriptors = zcCTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (!descriptors || CFArrayGetCount(descriptors) == 0) {
        if (descriptors) CFRelease(descriptors);
        if (error) *error = [NSError errorWithDomain:@"ZCFont" code:2 userInfo:@{NSLocalizedDescriptionKey: @"No font faces in file"}];
        return NO;
    }
    ZCCTFontDescriptorRef first = (ZCCTFontDescriptorRef)CFArrayGetValueAtIndex(descriptors, 0);
    NSString *family = (__bridge_transfer NSString *)zcCTFontDescriptorCopyAttribute(first, CFSTR("NSFontFamilyAttribute"));
    BOOL hasCJK = NO;
    ZCCTFontRef font = zcCTFontCreateWithFontDescriptor(first, 12, NULL);
    if (font) {
        hasCJK = zcFontHasCJK(font);
        CFRelease(font);
    }
    CFRelease(descriptors);
    if (!family.length) {
        if (error) *error = [NSError errorWithDomain:@"ZCFont" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Font family unreadable"}];
        return NO;
    }
    if (outFamily) *outFamily = family;
    if (outHasCJK) *outHasCJK = hasCJK;
    return YES;
}

// Registers the configured font and proves a replacement font can be
// created from it. Returns the family to use, or nil (hooks stay off).
static NSString *zcFontPrepare(NSString *family, NSString *fileName) {
    if (!family.length) return nil;
    if (fileName.length) {
        NSString *library = ZCFontLibraryPath();
        if (!library.length) {
            zcFontLog(@"app group unavailable, font skipped");
            return nil;
        }
        NSString *path = [library stringByAppendingPathComponent:fileName.lastPathComponent];
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) {
            zcFontLog([NSString stringWithFormat:@"font file missing path=%@", path]);
            return nil;
        }
        CFErrorRef cfError = NULL;
        if (!zcCTFontManagerRegisterFontsForURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], 1, &cfError)) {
            NSError *error = cfError ? (__bridge_transfer NSError *)cfError : nil;
            zcFontLog([NSString stringWithFormat:@"register failed file=%@ err=%@", fileName, error.localizedDescription ?: @"unknown"]);
            return nil;
        }
    }
    ZCCTFontRef probe = zcCTFontCreateWithName((__bridge CFStringRef)family, 12, NULL);
    if (!probe) {
        zcFontLog([NSString stringWithFormat:@"family not found family=%@", family]);
        return nil;
    }
    NSString *actualFamily = (__bridge_transfer NSString *)zcCTFontCopyFamilyName(probe);
    BOOL hasCJK = zcFontHasCJK(probe);
    CFRelease(probe);
    // CTFontCreateWithName answers an unknown name
    // with a system fallback font instead of nil, so
    // the proof is that the created font is not the
    // fallback. An exact family match is not required
    // (2.0.0.57): the family stored at import comes
    // from the descriptor, while CTFontCopyFamilyName
    // may answer a localized family (LXGW WenKai vs
    // its Chinese family name) for the same face.
    BOOL isFallback = !actualFamily.length
        || [actualFamily hasPrefix:@".SFUI"]
        || [actualFamily hasPrefix:@".AppleSystemUIFont"]
        || [actualFamily isEqualToString:@"Helvetica"]
        || [actualFamily isEqualToString:@"Times New Roman"];
    if (isFallback && ![actualFamily isEqualToString:family]) {
        zcFontLog([NSString stringWithFormat:@"family not found want=%@ got=%@", family, actualFamily ?: @"(null)"]);
        return nil;
    }
    if (![actualFamily isEqualToString:family]) {
        zcFontLog([NSString stringWithFormat:@"family alias want=%@ got=%@", family, actualFamily ?: @"(null)"]);
    }
    zcFontLog([NSString stringWithFormat:@"prepared family=%@ file=%@ cjk=%@", family, fileName ?: @"(builtin)", hasCJK ? @"yes" : @"no"]);
    return family;
}

// MARK: - Crash guard
// A marker written at launch and cleared once the scene is active. If a
// launch finds its own marker still standing, the previous run died
// before reaching the screen: skip the font this time (and until the
// font setting changes), so a bad font can never trap an app in a
// crash loop.

static NSString *zcFontGuardPath(void) {
    NSString *home = NSHomeDirectory();
    if (!home.length) return nil;
    NSString *dir = [home stringByAppendingPathComponent:@"Library/Caches"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"ZCFontGuard.plist"];
}

static BOOL zcFontGuardAllows(NSString *configHash) {
    NSString *path = zcFontGuardPath();
    if (!path) return YES;
    NSDictionary *marker = [NSDictionary dictionaryWithContentsOfFile:path];
    if (marker && [marker[@"hash"] isEqualToString:configHash]) {
        zcFontLog(@"previous run died before scene active, font disabled until setting changes");
        return NO;
    }
    [@{@"hash": configHash, @"ts": @([[NSDate date] timeIntervalSince1970])} writeToFile:path atomically:YES];
    __block id observer = nil;
    void (^clear)(void) = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        });
    };
    observer = [[NSNotificationCenter defaultCenter] addObserverForName:@"UISceneDidActivateNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        [[NSNotificationCenter defaultCenter] removeObserver:observer];
        clear();
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        clear();
    }];
    return YES;
}

// MARK: - Entry points

static void zcFontActivate(NSString *family, NSString *fileName, NSString *scope) {
    if (!zcFontResolveCoreText()) {
        zcFontLog(@"CoreText symbols unavailable, font skipped");
        return;
    }
    NSString *hash = [NSString stringWithFormat:@"%@|%@", family ?: @"", fileName ?: @""];
    if (!zcFontGuardAllows(hash)) return;
    NSString *prepared = zcFontPrepare(family, fileName);
    if (!prepared) return;
    zcReplacementFamily = [prepared copy];
    zcFontInstallHooks();
    zcFontActive = YES;
    zcFontLog([NSString stringWithFormat:@"active scope=%@ family=%@", scope, prepared]);
}

__attribute__((constructor))
static void ZCFontEngineInit(void) {
    @autoreleasepool {
        NSString *guestId = NSUserDefaults.lcGuestAppId;
        if (guestId) {
            // Guest scope. Hard blacklist: SideStore (signing safety)
            // and the ZCDroid core guest never get font hooks.
            if (NSUserDefaults.isSideStore) return;
            if ([guestId hasPrefix:@"com.jonny.zcdroid"]) return;
            NSDictionary *info = NSUserDefaults.guestAppInfo;
            if ([info[@"dontInjectTweakLoader"] boolValue]) return;
            NSString *family = info[@"ZCFontName"];
            if (![family isKindOfClass:NSString.class] || !family.length) return;
            NSString *fileName = info[@"ZCFontFile"];
            if (![fileName isKindOfClass:NSString.class]) fileName = nil;
            zcFontActivate(family, fileName, guestId);
            return;
        }
        // Host scope: only the host app itself, never its extensions.
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if ([bundlePath.pathExtension isEqualToString:@"appex"]) return;
        NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
        NSString *family = [shared stringForKey:@"ZCFontHostName"];
        NSString *fileName = [shared stringForKey:@"ZCFontHostFile"];
        zcFontLog([NSString stringWithFormat:@"host config family=%@ file=%@", family ?: @"(none)", fileName ?: @"(none)"]);
        if (!family.length) return;
        zcFontActivate(family, fileName, @"host");
    }
}
