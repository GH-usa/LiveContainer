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
typedef CFStringRef (*ZCCTFontCopyPostScriptNameFn)(ZCCTFontRef);
typedef CFTypeID (*ZCCTFontGetTypeIDFn)(void);
typedef Boolean (*ZCCTFontGetGlyphsForCharactersFn)(ZCCTFontRef, const UniChar *, uint16_t *, CFIndex);
typedef Boolean (*ZCCTFontManagerRegisterFontsForURLFn)(CFURLRef, uint32_t, CFErrorRef *);
typedef CFArrayRef (*ZCCTFontManagerCreateFontDescriptorsFromURLFn)(CFURLRef);

static ZCCTFontCreateWithNameFn zcCTFontCreateWithName = NULL;
static ZCCTFontCreateWithFontDescriptorFn zcCTFontCreateWithFontDescriptor = NULL;
static ZCCTFontDescriptorCreateWithAttributesFn zcCTFontDescriptorCreateWithAttributes = NULL;
static ZCCTFontDescriptorCopyAttributeFn zcCTFontDescriptorCopyAttribute = NULL;
static ZCCTFontCopyFamilyNameFn zcCTFontCopyFamilyName = NULL;
static ZCCTFontCopyPostScriptNameFn zcCTFontCopyPostScriptName = NULL;
static ZCCTFontGetTypeIDFn zcCTFontGetTypeID = NULL;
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
    zcCTFontCopyPostScriptName = (ZCCTFontCopyPostScriptNameFn)dlsym(ct, "CTFontCopyPostScriptName");
    zcCTFontGetTypeID = (ZCCTFontGetTypeIDFn)dlsym(ct, "CTFontGetTypeID");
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

// Whether a created font really is the replacement
// family, not CoreText's silent system fallback for a
// name it could not resolve.
static BOOL zcFontIsReplacement(ZCCTFontRef font) {
    if (!font) return NO;
    if (zcCTFontGetTypeID && CFGetTypeID(font) != zcCTFontGetTypeID()) return NO;
    NSString *family = (__bridge_transfer NSString *)zcCTFontCopyFamilyName(font);
    if (!family.length) return NO;
    if ([family hasPrefix:@".SFUI"] || [family hasPrefix:@".AppleSystemUIFont"]
        || [family isEqualToString:@"Helvetica"] || [family isEqualToString:@"Times New Roman"]) {
        return NO;
    }
    return YES;
}

static ZCCTFontRef zcReplacementCTFont(CGFloat size, CGFloat weight, BOOL italic) {
    ZCCTFontDescriptorRef descriptor = zcReplacementDescriptor(weight, italic);
    if (!descriptor) return NULL;
    ZCCTFontRef font = zcCTFontCreateWithFontDescriptor(descriptor, size, NULL);
    CFRelease(descriptor);
    if (!zcFontIsReplacement(font)) {
        if (font) CFRelease(font);
        return NULL;
    }
    // Hand out a fully realized font (2.0.0.58): the
    // descriptor-created font reached SwiftUI's text
    // layout as a bare __NSCFType that does not answer
    // -pointSize, crashing the host. Re-creating by
    // PostScript name yields the same kind of font
    // CoreText itself returns for a named font.
    if (zcCTFontCopyPostScriptName) {
        NSString *postScript = (__bridge_transfer NSString *)zcCTFontCopyPostScriptName(font);
        if (postScript.length) {
            ZCCTFontRef realized = zcCTFontCreateWithName((__bridge CFStringRef)postScript, size, NULL);
            if (zcFontIsReplacement(realized)) {
                CFRelease(font);
                font = realized;
            } else if (realized) {
                CFRelease(realized);
            }
        }
    }
    // One log line the first time a replacement is
    // actually handed out (2.0.0.57), so a device
    // log can tell "hooks active but never hit"
    // from "replacements flowing".
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        zcFontLog([NSString stringWithFormat:@"first replacement served family=%@", zcReplacementFamily ?: @"(null)"]);
    });
    return font;
}

// A true UIFont in the replacement family, made by
// UIFont's own factory from a UIFontDescriptor
// (2.0.0.58): returning the CTFont itself crashed
// SwiftUI layout with -[__NSCFType pointSize]. The
// result is proven to be a UIFont answering pointSize
// at the asked size; anything else is nil and the
// caller falls back to the original system font — a
// bad font must never crash the host.
static id zcReplacementUIFont(CGFloat size, CGFloat weight, BOOL italic) {
    @try {
        Class fontClass = objc_getClass("UIFont");
        Class descriptorClass = objc_getClass("UIFontDescriptor");
        if (!fontClass || !descriptorClass) return nil;
        NSMutableDictionary *traits = [NSMutableDictionary dictionary];
        traits[@"NSCTFontWeightTrait"] = @(weight);
        if (italic) {
            traits[@"NSCTFontSymbolicTrait"] = @(1u << 0);
        }
        NSDictionary *attrs = @{
            @"NSFontFamilyAttribute": zcReplacementFamily,
            @"NSCTFontTraitsAttribute": traits,
        };
        id descriptor = ((id (*)(id, SEL, id))objc_msgSend)(descriptorClass, @selector(fontDescriptorWithFontAttributes:), attrs);
        if (!descriptor) return nil;
        SEL factory = @selector(fontWithDescriptor:size:);
        if ([fontClass respondsToSelector:@selector(zc_hook_fontWithDescriptor:size:)]) {
            factory = @selector(zc_hook_fontWithDescriptor:size:);
        }
        id font = ((id (*)(id, SEL, id, CGFloat))objc_msgSend)(fontClass, factory, descriptor, size);
        if (!font || ![font isKindOfClass:fontClass]) return nil;
        if (![font respondsToSelector:@selector(pointSize)]) return nil;
        CGFloat pointSize = ((CGFloat (*)(id, SEL))objc_msgSend)(font, @selector(pointSize));
        if (pointSize <= 0) return nil;
        if (size > 0 && fabs(pointSize - size) > 0.01) return nil;
        NSString *family = ((NSString * (*)(id, SEL))objc_msgSend)(font, @selector(familyName));
        if (!family.length || [family hasPrefix:@".SFUI"] || [family hasPrefix:@".AppleSystemUIFont"]
            || [family isEqualToString:@"Helvetica"] || [family isEqualToString:@"Times New Roman"]) {
            return nil;
        }
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            zcFontLog([NSString stringWithFormat:@"first UIFont replacement served family=%@ class=%@", family, NSStringFromClass([font class])]);
        });
        return font;
    } @catch (NSException *exception) {
        zcFontLog([NSString stringWithFormat:@"UIFont replacement failed: %@", exception]);
        return nil;
    }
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
        @try {
            id familyValue = (__bridge_transfer id)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSFontFamilyAttribute"));
            NSString *family = [familyValue isKindOfClass:NSString.class] ? familyValue : nil;
            NSString *postScript = nil;
            if (!family) {
                id nameValue = (__bridge_transfer id)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSFontNameAttribute"));
                postScript = [nameValue isKindOfClass:NSString.class] ? nameValue : nil;
            }
            // SwiftUI's system fonts arrive as descriptors
            // carrying a UI usage instead of a family or
            // name (2.0.0.57): without this, the host's
            // SwiftUI interface kept the system font while
            // UIKit factories were replaced.
            id usageValue = (__bridge_transfer id)zcCTFontDescriptorCopyAttribute(descriptor, CFSTR("NSCTFontUIUsageAttribute"));
            NSString *usage = [usageValue isKindOfClass:NSString.class] ? usageValue : nil;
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
        } @catch (NSException *exception) {
            zcFontLog([NSString stringWithFormat:@"CT descriptor hook failed: %@", exception]);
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
        @try {
            NSDictionary *attrs = ((NSDictionary * (*)(id, SEL))objc_msgSend)(descriptor, @selector(fontAttributes));
            if ([attrs isKindOfClass:NSDictionary.class]) {
                id familyValue = attrs[@"NSFontFamilyAttribute"];
                NSString *family = [familyValue isKindOfClass:NSString.class] ? familyValue : nil;
                NSString *postScript = ((NSString * (*)(id, SEL))objc_msgSend)(descriptor, @selector(postscriptName));
                id usageValue = attrs[@"NSCTFontUIUsageAttribute"];
                NSString *usage = [usageValue isKindOfClass:NSString.class] ? usageValue : nil;
                if (zcIsSystemFamily(family) || zcIsSystemFontName(postScript) || usage.length > 0) {
                    CGFloat weight = 0;
                    NSDictionary *traits = attrs[@"NSCTFontTraitsAttribute"];
                    if ([traits isKindOfClass:NSDictionary.class]) {
                        NSNumber *weightValue = traits[@"NSCTFontWeightTrait"];
                        if ([weightValue isKindOfClass:NSNumber.class]) weight = weightValue.doubleValue;
                    }
                    uint32_t symbolic = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, @selector(symbolicTraits));
                    BOOL italic = (symbolic & (1u << 0)) != 0;
                    id font = zcReplacementUIFont(fontSize, weight, italic);
                    if (font) return font;
                }
            }
        } @catch (NSException *exception) {
            zcFontLog([NSString stringWithFormat:@"UIFont descriptor hook failed: %@", exception]);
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
    @try {
        Class fontClass = objc_getClass("UIFont");
        if (!fontClass || ![original isKindOfClass:fontClass]) return nil;
        if (![original respondsToSelector:@selector(pointSize)]) return nil;
        CGFloat size = ((CGFloat (*)(id, SEL))objc_msgSend)(original, @selector(pointSize));
        if (size <= 0) return nil;
        id descriptor = ((id (*)(id, SEL))objc_msgSend)(original, @selector(fontDescriptor));
        CGFloat weight = 0;
        BOOL italic = NO;
        if (descriptor) {
            NSDictionary *attrs = ((NSDictionary * (*)(id, SEL))objc_msgSend)(descriptor, @selector(fontAttributes));
            if ([attrs isKindOfClass:NSDictionary.class]) {
                NSDictionary *traits = attrs[@"NSCTFontTraitsAttribute"];
                if ([traits isKindOfClass:NSDictionary.class]) {
                    NSNumber *weightValue = traits[@"NSCTFontWeightTrait"];
                    if ([weightValue isKindOfClass:NSNumber.class]) weight = weightValue.doubleValue;
                }
            }
            uint32_t symbolic = ((uint32_t (*)(id, SEL))objc_msgSend)(descriptor, @selector(symbolicTraits));
            italic = (symbolic & (1u << 0)) != 0;
        }
        return zcReplacementUIFont(size, weight, italic);
    } @catch (NSException *exception) {
        zcFontLog([NSString stringWithFormat:@"preferred font replacement failed: %@", exception]);
        return nil;
    }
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
// A marker written at launch and cleared once the scene is active
// with the font running. If a launch finds the marker still armed,
// the previous run died before proving the font: run this launch
// without the font and retry on the next (2.0.0.59). Two unproven
// deaths in a row park the font until the setting changes. The
// pre-.59 guard disabled the font forever once tripped — the
// disabled run never cleared the marker, and re-applying the same
// font kept the same hash, so one crash (or the intentional
// restart after applying) locked the font out for good. An
// intentional restart now clears the marker before exiting
// (applyAndRestart), and restoring the default clears it too, so
// only a genuine unproven death counts.

static NSString *zcFontGuardPath(void) {
    NSString *home = NSHomeDirectory();
    if (!home.length) return nil;
    NSString *dir = [home stringByAppendingPathComponent:@"Library/Caches"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"ZCFontGuard.plist"];
}

static void zcFontGuardWrite(NSString *path, NSString *configHash, NSString *state, NSInteger failures) {
    [@{@"hash": configHash, @"state": state, @"failures": @(failures),
       @"ts": @([[NSDate date] timeIntervalSince1970])} writeToFile:path atomically:YES];
}

// Clears the marker three seconds after the scene becomes active:
// the run proved the font (or proved the app runs fine without
// it), so the next launch starts clean.
static void zcFontGuardClearOnActive(NSString *path) {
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
}

static BOOL zcFontGuardAllows(NSString *configHash) {
    NSString *path = zcFontGuardPath();
    if (!path) return YES;
    NSDictionary *marker = [NSDictionary dictionaryWithContentsOfFile:path];
    BOOL sameConfig = marker && [marker[@"hash"] isEqualToString:configHash];
    NSString *state = sameConfig ? marker[@"state"] : nil;
    NSInteger failures = sameConfig ? [marker[@"failures"] integerValue] : 0;
    if ([state isEqualToString:@"off"]) {
        zcFontLog(@"font parked after repeated unproven deaths, disabled until setting changes");
        return NO;
    }
    if ([state isEqualToString:@"armed"] || (sameConfig && !state)) {
        // The previous run armed the guard and never proved the
        // font (a pre-.59 marker has no state and counts the
        // same). Sit this launch out; retry next launch, and
        // park after two unproven deaths.
        failures += 1;
        if (failures >= 2) {
            zcFontGuardWrite(path, configHash, @"off", failures);
            zcFontLog(@"previous runs died before scene active twice, font parked until setting changes");
            return NO;
        }
        zcFontGuardWrite(path, configHash, @"retry", failures);
        zcFontLog(@"previous run died before scene active, font off this launch, retrying next");
        return NO;
    }
    // No marker, a changed setting, or a retry after a clean
    // font-off run: arm the guard and run the font.
    zcFontGuardWrite(path, configHash, @"armed", failures);
    zcFontGuardClearOnActive(path);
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
        if (!family.length) {
            // Default restored: the crash guard's marker
            // belongs to a font that is no longer chosen;
            // clear it so choosing a font again starts
            // clean (2.0.0.59).
            NSString *guardPath = zcFontGuardPath();
            if (guardPath) [NSFileManager.defaultManager removeItemAtPath:guardPath error:nil];
            return;
        }
        zcFontActivate(family, fileName, @"host");
    }
}
