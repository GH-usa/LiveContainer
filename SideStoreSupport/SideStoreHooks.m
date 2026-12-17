//
//  SideStoreHooks.m
//  zContainer
//
//  内置 SideStore 的宿主侧适配：身份认领、App Group 重定向、源认领、
//  逃逸按钮、版本水印、通知转发与启动前检。SideStore 本体零改动，
//  全部适配在宿主侧。每个钩子都先验宿主接口存在，缺失则跳过并记
//  日志，适配层不把 SideStore 带崩。
//
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
#include "XPCServer.h"
#import <sys/sysctl.h>
#import <sys/utsname.h>
@import UserNotifications;
@import UIKit;
@import CoreData;

// 诊断日志：Documents/ZCSS.log（与 LCBootstrap 的 ZCSSLog 同路径、
// 同格式），真机失败时一份日志定位内嵌启动问题。256KB 轮转。
static void ZCSSLog(NSString *message) {
    const char *lcHome = getenv("LC_HOME_PATH");
    if (!lcHome) {
        NSLog(@"[ZCSS] %@", message);
        return;
    }
    NSString *path = [[@(lcHome) stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:@"ZCSS.log"];
    NSNumber *size = nil;
    [[NSURL fileURLWithPath:path] getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (size.longLongValue > 256 * 1024) {
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    NSString *line = [NSString stringWithFormat:@"%@ [SideStoreHooks] %@\n", [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]], message];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle) {
        [handle seekToEndOfFile];
        [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } else {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    NSLog(@"[ZCSS] %@", message);
}

@interface LCAuthorizedNotificationSettings : UNNotificationSettings
@end

@implementation LCAuthorizedNotificationSettings

- (UNAuthorizationStatus)authorizationStatus {
    return UNAuthorizationStatusAuthorized;
}

@end

static NSMutableDictionary<NSString *, UIWindow *> *SSVersionWindows;
static id SSSceneObserver;

@interface PassthroughWindow : UIWindow
@end

@implementation PassthroughWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
    return nil;
}

@end

@implementation UNUserNotificationCenter(SideStoreHooks)

- (void)lc_addNotificationRequest:(UNNotificationRequest*)request
            withCompletionHandler:(void (^)(NSError* error))completionHandler {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server addNotificationRequest:request];
    if (completionHandler) {
        completionHandler(nil);
    }
}

- (void)lc_removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString*>*)identifiers {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server removePendingNotificationRequestsWithIdentifiers:identifiers];
}

- (void)lc_getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings* settings))completionHandler {
    if (!completionHandler) {
        return;
    }

    UNNotificationSettings* settings = class_createInstance(LCAuthorizedNotificationSettings.class, 0);
    completionHandler(settings);
}

@end

@implementation NSFileManager(SideStoreHooks)

// 裸组名兜底：SideStore 自己的组（group.com.SideStore.SideStore
// 及其 team 后缀形态）在 zContainer 的描述文件里不存在，容器请求
// 一律映射到 zContainer 的 App Group 容器；其余组名放行原实现。
- (NSURL*)ss_hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    if ([groupIdentifier isEqualToString:@"group.com.SideStore.SideStore"] ||
        [groupIdentifier hasPrefix:@"group.com.SideStore.SideStore."]) {
        NSURL *url = [self ss_hook_containerURLForSecurityApplicationGroupIdentifier:LCSharedUtils.appGroupID];
        ZCSSLog([NSString stringWithFormat:@"containerURL SideStore group %@ -> %@", groupIdentifier, url.path ?: @"(nil)"]);
        return url;
    }
    return [self ss_hook_containerURLForSecurityApplicationGroupIdentifier:groupIdentifier];
}

@end

@implementation NSBundle(SideStoreHooks)

// SideStore 以 appbundleIdentifier 判断「自己是谁」。内嵌形态下
// 认领 zContainer 本体身份，刷新列表里的「自己」即 zContainer，
// 自刷新/自更新才指向 zContainer 本体。
+ (NSString*)hook_appbundleIdentifier {
    return @"app.reiko.zcontainer";
}

+ (NSString*)hook_storeAppBundleIdentifier {
    return @"app.reiko.zcontainer";
}

// SideStore 的共享目录（CoreData 存储、备份）落在 zContainer 的
// App Group 容器：altstoreAppGroup 直接给 zContainer 的组。
// 组为空时 PersistentContainer 会因无共享目录抛「no persistent
// stores」，所以这里绝不返回 nil 之外的空值——组 ID 取不到时
// 返回 nil 并记日志，由启动前检在日志里留痕。
- (NSString*)hook_altstoreAppGroup {
    NSString *group = LCSharedUtils.appGroupID;
    if (!group.length) {
        ZCSSLog(@"altstoreAppGroup: zContainer app group unavailable");
        return nil;
    }
    return group;
}

+ (NSString*)hook_baseAltStoreAppGroupID {
    return @"group.com.SideStore.SideStore";
}

+ (NSBundle*)hook_activeBundle {
    if (!NSUserDefaults.isLiveProcess) return NSUserDefaults.lcMainBundle;

    static NSBundle* lcAppBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lcAppBundle = [NSBundle bundleWithURL: NSUserDefaults.lcMainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent];
    });
    return lcAppBundle;
}

@end

NSURL* SideStoreSource_hook_altStoreSourceURL(id self, SEL cmd) {
    static NSURL* sourceURL = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sourceURL = [NSURL URLWithString:@"https://github.com/Jonny-Zhou/zContainer/releases/download/zc-ss/apps.json"];
    });
    return sourceURL;
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
void (*SideStoreMyAppsViewController_orig_viewDidload)(UICollectionViewController* self, SEL cmd) = nil;
void SideStoreMyAppsViewController_hook_viewDidload(UICollectionViewController* self, SEL cmd) {
    if(!SideStoreMyAppsViewController_orig_viewDidload) return;
    SideStoreMyAppsViewController_orig_viewDidload(self, cmd);

    UIImage *escapeImage = [UIImage systemImageNamed:@"escape"];
    UIBarButtonItem *escapeItem = [[UIBarButtonItem alloc] initWithImage:escapeImage
                                                                   style:UIBarButtonItemStylePlain
                                                                  target:self
                                                                  action:@selector(escapeButtonTapped:)];
    NSMutableArray* oldToolBarItems = [self.navigationItem.leftBarButtonItems mutableCopy];
    [oldToolBarItems addObject:escapeItem];
    self.navigationItem.leftBarButtonItems = oldToolBarItems;
}

void SideStoreMyAppsViewController_hook_escapeButtonTapped(UICollectionViewController* self, SEL cmd, id target) {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}

static void SSInstallVersionWindow(UIWindowScene *windowScene)
{
    NSString *identifier = windowScene.session.persistentIdentifier;
    if (identifier.length == 0 || SSVersionWindows[identifier] != nil) {
        return;
    }

    NSString* ZCVersion = [NSString stringWithFormat:@"%@-%@",
                         NSUserDefaults.lcMainBundle.infoDictionary[@"CFBundleShortVersionString"],
                         NSUserDefaults.lcMainBundle.infoDictionary[@"LCVersionInfo"]];

    NSString* SSVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];

    NSString *osVersion = [[UIDevice currentDevice] systemVersion];
    size_t size = 32;
    char iosBuild[32];
    sysctlbyname("kern.osversion", iosBuild, &size, NULL, 0);

    struct utsname systemInfo;
    uname(&systemInfo);

    bool isPhone = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
    NSString* allVersionString = [NSString stringWithFormat:isPhone ? @"ZC %@, SS %@\niOS %@ (%s), %s" : @"ZC %@, SS %@, iOS %@ (%s), %s", ZCVersion, SSVersion, osVersion, iosBuild, systemInfo.machine];

    UILabel* versionLabel = [UILabel new];
    versionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    versionLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightRegular];
    versionLabel.textColor = UIColor.labelColor;
    versionLabel.textAlignment = NSTextAlignmentCenter;
    versionLabel.userInteractionEnabled = NO;
    versionLabel.text = allVersionString;
    versionLabel.numberOfLines = 0;
    versionLabel.lineBreakMode = NSLineBreakByWordWrapping;

    UIViewController *rootController = [[UIViewController alloc] init];
    rootController.view.backgroundColor = UIColor.clearColor;
    [rootController.view addSubview:versionLabel];

    if(windowScene.keyWindow.safeAreaInsets.bottom == 0) {
        // old devices with no bottom safe area
        [NSLayoutConstraint activateConstraints:@[
            [versionLabel.centerXAnchor constraintEqualToAnchor:rootController.view.centerXAnchor],
            [versionLabel.topAnchor constraintEqualToAnchor: rootController.view.safeAreaLayoutGuide.topAnchor]
        ]];
    } else {
        // new devices
        [NSLayoutConstraint activateConstraints:@[
            [versionLabel.centerXAnchor constraintEqualToAnchor:rootController.view.centerXAnchor],
            [versionLabel.bottomAnchor constraintEqualToAnchor: rootController.view.safeAreaLayoutGuide.bottomAnchor
                                                      constant: isPhone ? 22 : 0]
        ]];
    }
    PassthroughWindow *window = [[PassthroughWindow alloc] initWithWindowScene:windowScene];

    window.rootViewController = rootController;
    window.backgroundColor = UIColor.clearColor;

    window.windowLevel = UIWindowLevelAlert;

    window.hidden = NO;

    SSVersionWindows[identifier] = window;
}

@implementation NSPersistentContainer(SideStoreHooks)

- (void)ss_hook_loadPersistentStoresWithCompletionHandler:(void (^)(NSPersistentStoreDescription *, NSError * _Nullable))completionHandler {
    for (NSPersistentStoreDescription *desc in self.persistentStoreDescriptions) {
        ZCSSLog([NSString stringWithFormat:@"loadPersistentStores desc url=%@ type=%@ modelEntities=%lu", desc.URL.path, desc.type, (unsigned long)self.managedObjectModel.entities.count]);
    }
    if (self.persistentStoreDescriptions.count == 0) {
        ZCSSLog(@"loadPersistentStores: NO store descriptions");
    }
    void (^wrapped)(NSPersistentStoreDescription *, NSError * _Nullable) = ^(NSPersistentStoreDescription *desc, NSError * _Nullable error) {
        ZCSSLog([NSString stringWithFormat:@"loadPersistentStores done url=%@ error=%@ stores=%lu", desc.URL.path, error ? error.localizedDescription : @"(null)", (unsigned long)self.persistentStoreCoordinator.persistentStores.count]);
        if (completionHandler) completionHandler(desc, error);
    };
    [self ss_hook_loadPersistentStoresWithCompletionHandler:wrapped];
}

@end

@implementation NSManagedObjectContext(SideStoreHooks)

- (BOOL)ss_hook_save:(NSError * _Nullable *)error {
    if (!self.parentContext && self.persistentStoreCoordinator && self.persistentStoreCoordinator.persistentStores.count == 0) {
        ZCSSLog(@"save: called with ZERO persistent stores (would throw no-persistent-stores)");
    }
    return [self ss_hook_save:error];
}

@end

// 启动前检：确认框架 Info.plist 无 ALTAppGroups（构建期已剥离，
// 这里留痕）、App Group 可达、预期存储文件状态；损坏的旧存储
// 挪走，避免 loadPersistentStores 因坏库失败。存储主路径是
// App Group 容器的 Database/AltStore.sqlite，客体 Application
// Support 下的同名文件一并检查（旧路径残留）。
static void SSPreflightStoreCheck(void) {
    NSBundle *mainBundle = NSBundle.mainBundle;
    id altAppGroups = [mainBundle objectForInfoDictionaryKey:@"ALTAppGroups"];
    NSString *groupID = LCSharedUtils.appGroupID;
    NSURL *groupURL = groupID.length ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
    ZCSSLog([NSString stringWithFormat:@"preflight mainBundle=%@ ALTAppGroups=%@ group=%@ groupURL=%@ home=%@",
        mainBundle.bundlePath, altAppGroups ?: @"(absent)", groupID ?: @"(nil)", groupURL.path ?: @"(nil)", NSHomeDirectory()]);

    // 自刷新宿主注册前检：SideStore 的 DatabaseManager.prepareDatabase
    // 以 activeBundle（宿主包）注册「自己」，宿主包缺描述文件会直接
    // 抛 invalidApp。这里把认领结果与描述文件状态写进日志，真机一
    // 眼可判自刷新链路是否就绪。
    NSBundle *activeBundle = [NSBundle respondsToSelector:@selector(activeBundle)]
        ? [NSBundle performSelector:@selector(activeBundle)] : nil;
    NSString *claimedID = [NSBundle respondsToSelector:@selector(appbundleIdentifier)]
        ? [NSBundle performSelector:@selector(appbundleIdentifier)] : nil;
    NSString *profilePath = activeBundle
        ? [activeBundle.bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"] : nil;
    ZCSSLog([NSString stringWithFormat:@"preflight hostRegistration activeBundle=%@ id=%@ claim=%@ profile=%@",
        activeBundle.bundlePath ?: @"(nil)", activeBundle.bundleIdentifier ?: @"(nil)",
        claimedID ?: @"(nil)",
        profilePath && [NSFileManager.defaultManager fileExistsAtPath:profilePath] ? @"present" : @"MISSING"]);

    // UDID 前检：SideStore 经 minimuxer 向 lockdown 取 UDID，前提是
    // 客体 Documents 里有配对文件且 LocalDevVPN 回环可达。配对文件
    // 缺失时 fetchUDID 直接报 unknownUDID，这里把三个配对文件名
    // 的存在状态写进日志，真机一眼可判 UDID 链路卡在哪一步。
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    ZCSSLog([NSString stringWithFormat:@"preflight pairing lockdown=%@ remote=%@ legacy=%@ docs=%@",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"]] ? @"present" : @"MISSING",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"]] ? @"present" : @"MISSING",
        [NSFileManager.defaultManager fileExistsAtPath:[ssDocs stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"]] ? @"present" : @"MISSING",
        ssDocs]);

    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (groupURL) {
        [candidates addObject:[[groupURL.path stringByAppendingPathComponent:@"Database"] stringByAppendingPathComponent:@"AltStore.sqlite"]];
    }
    [candidates addObject:[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"] stringByAppendingPathComponent:@"AltStore.sqlite"]];

    for (NSString *storePath in candidates) {
        if (![fm fileExistsAtPath:storePath]) {
            ZCSSLog([NSString stringWithFormat:@"preflight store absent (fresh): %@", storePath]);
            continue;
        }
        NSDictionary *attrs = [fm attributesOfItemAtPath:storePath error:nil];
        NSError *metaError = nil;
        NSDictionary *metadata = [NSPersistentStoreCoordinator metadataForPersistentStoreOfType:NSSQLiteStoreType URL:[NSURL fileURLWithPath:storePath] options:nil error:&metaError];
        ZCSSLog([NSString stringWithFormat:@"preflight store exists size=%@ metadata=%@ metaError=%@ path=%@", attrs[NSFileSize], metadata ? @"ok" : @"nil", metaError ? metaError.localizedDescription : @"(null)", storePath]);
        if (!metadata) {
            NSString *bakPath = [storePath stringByAppendingFormat:@".bak-%@", [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]]];
            NSError *moveError = nil;
            BOOL moved = [fm moveItemAtPath:storePath toPath:bakPath error:&moveError];
            // WAL 附属文件一并挪走，避免新库读到旧 wal。
            for (NSString *suffix in @[@"-wal", @"-shm"]) {
                NSString *side = [storePath stringByAppendingString:suffix];
                if ([fm fileExistsAtPath:side]) {
                    [fm moveItemAtPath:side toPath:[bakPath stringByAppendingString:suffix] error:nil];
                }
            }
            ZCSSLog([NSString stringWithFormat:@"preflight corrupt store moved=%d to=%@ err=%@", moved, bakPath, moveError ? moveError.localizedDescription : @"(null)"]);
        }
    }
}

void installSideStoreHooks(void) {

    // 每个钩子都先验宿主接口存在，缺失则跳过并记日志。
    if ([NSBundle respondsToSelector:@selector(appbundleIdentifier)]) {
        swizzleClassMethod(NSBundle.class, @selector(appbundleIdentifier), @selector(hook_appbundleIdentifier));
    } else {
        ZCSSLog(@"NSBundle appbundleIdentifier missing, identity claim skipped");
    }
    if ([NSBundle respondsToSelector:@selector(storeAppBundleIdentifier)]) {
        swizzleClassMethod(NSBundle.class, @selector(storeAppBundleIdentifier), @selector(hook_storeAppBundleIdentifier));
    } else {
        ZCSSLog(@"NSBundle storeAppBundleIdentifier missing, store identity claim skipped");
    }
    if ([NSBundle instancesRespondToSelector:@selector(altstoreAppGroup)]) {
        swizzle(NSBundle.class, @selector(altstoreAppGroup), @selector(hook_altstoreAppGroup));
    } else {
        ZCSSLog(@"NSBundle altstoreAppGroup missing, app group redirection skipped");
    }
    if ([NSBundle respondsToSelector:@selector(activeBundle)]) {
        swizzleClassMethod(NSBundle.class, @selector(activeBundle), @selector(hook_activeBundle));
    }
    if ([NSBundle respondsToSelector:@selector(baseAltStoreAppGroupID)]) {
        swizzleClassMethod(NSBundle.class, @selector(baseAltStoreAppGroupID), @selector(hook_baseAltStoreAppGroupID));
    }
    // 裸组名容器兜底（见 NSFileManager(SideStoreHooks) 注释）。
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(ss_hook_containerURLForSecurityApplicationGroupIdentifier:));
    ZCSSLog(@"hooks installed: identity=app.reiko.zcontainer group fallback on");

    // CoreData 诊断：存储加载与 save 时刻的 stores 数写进 ZCSS.log。
    if ([NSPersistentContainer instancesRespondToSelector:@selector(loadPersistentStoresWithCompletionHandler:)]) {
        swizzle(NSPersistentContainer.class, @selector(loadPersistentStoresWithCompletionHandler:), @selector(ss_hook_loadPersistentStoresWithCompletionHandler:));
    }
    if ([NSManagedObjectContext instancesRespondToSelector:@selector(save:)]) {
        swizzle(NSManagedObjectContext.class, @selector(save:), @selector(ss_hook_save:));
    }
    SSPreflightStoreCheck();

    // replace altStoreSourceURL
    Class sourceClass = PrivClass(Source);
    Method altStoreSourceURLMethod = sourceClass ? class_getClassMethod(sourceClass, @selector(altStoreSourceURL)) : NULL;
    if (altStoreSourceURLMethod) {
        method_setImplementation(altStoreSourceURLMethod, (IMP)SideStoreSource_hook_altStoreSourceURL);
        ZCSSLog(@"source claim: altStoreSourceURL -> zc-ss apps.json");
    } else {
        ZCSSLog(@"Source.altStoreSourceURL missing, source claim skipped");
    }

    if (!NSUserDefaults.isLiveProcess) {
        // add escape button
        Class myAppsClass = PrivClass(MyAppsViewController);
        Method viewDidLoadMethod = myAppsClass ? class_getInstanceMethod(myAppsClass, @selector(viewDidLoad)) : NULL;
        if (viewDidLoadMethod) {
            SideStoreMyAppsViewController_orig_viewDidload = (void (*)(UICollectionViewController *, SEL))method_getImplementation(viewDidLoadMethod);
            method_setImplementation(viewDidLoadMethod, (IMP)SideStoreMyAppsViewController_hook_viewDidload);
            class_addMethod(myAppsClass, @selector(escapeButtonTapped:), (IMP)SideStoreMyAppsViewController_hook_escapeButtonTapped, "v@:@");
        } else {
            ZCSSLog(@"MyAppsViewController.viewDidLoad missing, escape button skipped");
        }

        // add version number
        SSVersionWindows = [NSMutableDictionary dictionary];

        SSSceneObserver =
        [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *notification) {
            UIScene *scene = notification.object;

            if ([scene isKindOfClass:UIWindowScene.class]) {
                SSInstallVersionWindow((UIWindowScene *)scene);
            }
        }];
    }
}
#pragma clang diagnostic pop

void installSideStoreNotificationHooks(void) {
    swizzle(UNUserNotificationCenter.class,
            @selector(addNotificationRequest:withCompletionHandler:),
            @selector(lc_addNotificationRequest:withCompletionHandler:));
    swizzle(UNUserNotificationCenter.class,
            @selector(removePendingNotificationRequestsWithIdentifiers:),
            @selector(lc_removePendingNotificationRequestsWithIdentifiers:));
    swizzle(UNUserNotificationCenter.class,
            @selector(getNotificationSettingsWithCompletionHandler:),
            @selector(lc_getNotificationSettingsWithCompletionHandler:));
}
