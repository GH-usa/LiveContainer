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
@import AVFoundation;
#include <unistd.h>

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
static void SSIconPrefetchSources(void);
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
    SSIconPrefetchSources();
}

void SideStoreMyAppsViewController_hook_escapeButtonTapped(UICollectionViewController* self, SEL cmd, id target) {
    // Leave the way the Home button does: cover the screen with the
    // launch wallpaper, tell SS it is going to the background so it
    // can save, give it a moment, then open zContainer. The process
    // switch then lands on the same wallpaper launch screen instead
    // of a black flash.
    static BOOL leaving = NO;
    if (leaving) {
        return;
    }
    leaving = YES;
    UIWindowScene *scene = self.view.window.windowScene;
    PassthroughWindow *coverWindow = scene ? [[PassthroughWindow alloc] initWithWindowScene:scene] : nil;
    if (coverWindow) {
        UIViewController *coverController = [[UIViewController alloc] init];
        UIImageView *wallpaper = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"DefaultWallpaperPhone"]];
        wallpaper.contentMode = UIViewContentModeScaleAspectFill;
        wallpaper.frame = coverController.view.bounds;
        wallpaper.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        coverController.view.backgroundColor = UIColor.systemBackgroundColor;
        [coverController.view addSubview:wallpaper];
        coverWindow.rootViewController = coverController;
        coverWindow.windowLevel = UIWindowLevelAlert + 1;
        coverWindow.alpha = 0;
        coverWindow.hidden = NO;
        [UIView animateWithDuration:0.2 animations:^{
            coverWindow.alpha = 1;
        }];
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication];
    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:UIApplication.sharedApplication];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [LCSharedUtils launchToGuestAppWithClassicMode:0];
    });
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



// LocalDevVPN 隧道探针：SS 的 minimuxer 经隧道向设备 lockdownd
// （10.7.0.1:62078）建会话。先枚举 utun 接口，再直连 62078；
// 两者都不过才拉起 LocalDevVPN。探针在 SS 场景激活后跑，不占
// 变身启动前置的同步时间。
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
static BOOL ZCHasUTunInterface(void) {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0) {
        return NO;
    }
    BOOL found = NO;
    for (struct ifaddrs *iface = interfaces; iface; iface = iface->ifa_next) {
        if (iface->ifa_name && strncmp(iface->ifa_name, "utun", 4) == 0 && iface->ifa_addr) {
            found = YES;
            break;
        }
    }
    freeifaddrs(interfaces);
    return found;
}

static void ZCProbeLocalDevVPNLoopback(void) {
    BOOL hasUTun = ZCHasUTunInterface();
    BOOL reachable = NO;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        ZCSSLog([NSString stringWithFormat:@"vpn probe socket failed errno=%d utun=%d", errno, hasUTun]);
    } else {
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(62078);
        inet_pton(AF_INET, "10.7.0.1", &addr.sin_addr);
        int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
        if (rc == 0) {
            reachable = YES;
        } else if (errno == EINPROGRESS) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(fd, &wfds);
            struct timeval tv = {.tv_sec = 0, .tv_usec = 300 * 1000};
            if (select(fd + 1, NULL, &wfds, NULL, &tv) > 0) {
                int err = 0;
                socklen_t len = sizeof(err);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
                reachable = (err == 0);
                if (!reachable) {
                    ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 unreachable err=%d utun=%d", err, hasUTun]);
                }
            } else {
                ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 timeout utun=%d (LocalDevVPN likely not connected)", hasUTun]);
            }
        } else {
            ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 connect failed errno=%d utun=%d", errno, hasUTun]);
        }
        close(fd);
    }
    if (reachable) {
        ZCSSLog([NSString stringWithFormat:@"vpn probe 10.7.0.1:62078 reachable utun=%d", hasUTun]);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSURL *vpnURL = [NSURL URLWithString:@"localdevvpn://enable?scheme=zcontainer"];
        ZCSSLog(@"vpn probe unreachable, opening LocalDevVPN connect URL");
        [UIApplication.sharedApplication openURL:vpnURL options:@{} completionHandler:^(BOOL success) {
            ZCSSLog([NSString stringWithFormat:@"vpn connect URL open success=%d", success]);
        }];
    });
}

// 配对开关播种：SS 启动 minimuxer 的门控读两个 UserDefaults 键——
// isPairingReset（注册默认 true）与 activePairingProtocol（默认
// 空）。宿主文件拷贝式播种只拷配对文件、不置键时，fetchPairingFile
// 返回 nil，minimuxer 永不启动，UDID 必失败。客体 Documents 里
// 有配对文件时按 SS 迁移同规则置键：iOS 17.4+ 且 remote 文件在
// 用 rppairing，否则 lockdown。用户已选的协议（preferred 或
// active 且文件在）不覆盖；只补缺失/失效的键，并打日志。
static BOOL SSSeedPairingDefaults(NSString *ssDocs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *lockdownPath = [ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"];
    NSString *remotePath = [ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"];
    BOOL hasLockdown = [fm fileExistsAtPath:lockdownPath] && [[fm attributesOfItemAtPath:lockdownPath error:nil] fileSize] > 0;
    BOOL hasRemote = [fm fileExistsAtPath:remotePath] && [[fm attributesOfItemAtPath:remotePath error:nil] fileSize] > 0;
    if (!hasLockdown && !hasRemote) {
        ZCSSLog(@"pairing defaults seed skipped: no pairing files");
        return NO;
    }
    NSString *chosen = nil;
    if (@available(iOS 17.4, *)) {
        chosen = hasRemote ? @"rppairing" : @"lockdown";
    } else {
        chosen = hasLockdown ? @"lockdown" : @"rppairing";
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *preferred = [defaults stringForKey:@"preferredPairingProtocol"];
    BOOL preferredUsable = ([preferred isEqualToString:@"lockdown"] && hasLockdown) ||
                           ([preferred isEqualToString:@"rppairing"] && hasRemote);
    NSString *active = [defaults stringForKey:@"activePairingProtocol"];
    BOOL activeUsable = ([active isEqualToString:@"lockdown"] && hasLockdown) ||
                        ([active isEqualToString:@"rppairing"] && hasRemote);
    BOOL seededReset = NO;
    BOOL seededProtocol = NO;
    if ([defaults boolForKey:@"isPairingReset"]) {
        [defaults setBool:NO forKey:@"isPairingReset"];
        seededReset = YES;
    }
    if (!preferredUsable && !activeUsable) {
        [defaults setObject:chosen forKey:@"activePairingProtocol"];
        seededProtocol = YES;
    }
    if (seededReset || seededProtocol) {
        [defaults synchronize];
    }
    ZCSSLog([NSString stringWithFormat:@"pairing defaults seeded reset=%d protocol=%@ preferred=%@ active=%@ changed=%d",
        seededReset ? 0 : ([defaults boolForKey:@"isPairingReset"] ? 1 : 0),
        [defaults stringForKey:@"activePairingProtocol"] ?: @"(none)",
        preferred ?: @"(none)", active ?: @"(none)",
        (seededReset || seededProtocol) ? 1 : 0]);
    return seededReset || seededProtocol;
}

// 配对文件签名：两个配对文件的存在/大小/修改时间拼成一串，驻留
// 监听靠它判断「文件变了」而不是被目录里其它文件的写入惊动。
static NSString *SSPairingFilesSignature(NSString *ssDocs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableString *signature = [NSMutableString string];
    for (NSString *name in @[@"PairingFile_Lockdown.plist", @"PairingFile_RemoteRP.plist"]) {
        NSString *path = [ssDocs stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if (attrs) {
            [signature appendFormat:@"%@:%llu:%.3f;", name,
                [attrs fileSize], [[attrs fileModificationDate] timeIntervalSince1970]];
        } else {
            [signature appendFormat:@"%@:absent;", name];
        }
    }
    return signature;
}

static NSString *SSLastPairingSignature = nil;
static NSTimeInterval SSLastBootTriggerTime = 0;
static dispatch_source_t SSPairingWatchSource = nil;
static BOOL SSPairingRecheckScheduled = NO;

// Swift 方法调用跳板：AppBootManager.performBootSequence 是纯
// Swift 方法（ObjC 运行时无此 selector，真机二进制已核实），
// 调用约定为 self 在 x20。跳板保存全部被调用方保存寄存器后
// 置 x20 再跳 IMP，IMP 与实例的真伪由 Swift 垫片在调用前
// 逐项核验（类型解析 + 指令字 + isa），核验不过绝不调用。
void SSCallSwiftSelfMethod(void *imp, void *selfPtr) {
    __asm__ volatile(
        "stp x19, x20, [sp, #-0xa0]!\n"
        "stp x21, x22, [sp, #0x10]\n"
        "stp x23, x24, [sp, #0x20]\n"
        "stp x25, x26, [sp, #0x30]\n"
        "stp x27, x28, [sp, #0x40]\n"
        "stp x29, x30, [sp, #0x50]\n"
        "stp d8, d9, [sp, #0x60]\n"
        "stp d10, d11, [sp, #0x70]\n"
        "stp d12, d13, [sp, #0x80]\n"
        "stp d14, d15, [sp, #0x90]\n"
        "mov x20, %1\n"
        "blr %0\n"
        "ldp d14, d15, [sp, #0x90]\n"
        "ldp d12, d13, [sp, #0x80]\n"
        "ldp d10, d11, [sp, #0x70]\n"
        "ldp d8, d9, [sp, #0x60]\n"
        "ldp x29, x30, [sp, #0x50]\n"
        "ldp x27, x28, [sp, #0x40]\n"
        "ldp x25, x26, [sp, #0x30]\n"
        "ldp x23, x24, [sp, #0x20]\n"
        "ldp x21, x22, [sp, #0x10]\n"
        "ldp x19, x20, [sp], #0xa0\n"
        :
        : "r"(imp), "r"(selfPtr)
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
          "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15",
          "x16", "x17", "x18", "x30",
          "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7",
          "v16", "v17", "v18", "v19", "v20", "v21", "v22", "v23",
          "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31",
          "memory", "cc");
}

// 触发 SS 启动序列：优先 ObjC 可见路径（未来 SS 若把方法
// 暴露给 ObjC 运行时，这里直接命中），否则走 Swift 垫片
// （SSBootShim，SideStoreClient.swift）。两路都缺失则记日志，
// 靠下次 SS 启动的播种兜底，绝不硬闯。2 秒内只触发一次，
// 防目录事件风暴反复拉起启动序列。
static void SSRequestSideStoreBoot(NSString *reason) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - SSLastBootTriggerTime < 2.0) {
        ZCSSLog([NSString stringWithFormat:@"boot trigger debounced reason=%@", reason]);
        return;
    }
    SSLastBootTriggerTime = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        Class bootClass = NSClassFromString(@"SideStore.AppBootManager") ?: PrivClass(AppBootManager);
        id shared = nil;
        if (bootClass && [bootClass respondsToSelector:@selector(shared)]) {
            shared = [bootClass performSelector:@selector(shared)];
        }
        if (shared && [shared respondsToSelector:@selector(performBootSequence)]) {
            [shared performSelector:@selector(performBootSequence)];
            ZCSSLog([NSString stringWithFormat:@"boot trigger via ObjC performBootSequence reason=%@", reason]);
            return;
        }
        Class shimClass = PrivClass(SSBootShim);
        if (shimClass && [shimClass respondsToSelector:@selector(triggerBoot)]) {
            NSString *result = [shimClass performSelector:@selector(triggerBoot)];
            ZCSSLog([NSString stringWithFormat:@"boot trigger via Swift shim reason=%@ result=%@", reason, result ?: @"(nil)"]);
            return;
        }
        ZCSSLog([NSString stringWithFormat:@"boot trigger unavailable (no ObjC selector, no Swift shim) reason=%@, relying on next SS start", reason]);
    });
}

static void SSScheduleKeepaliveStopAfterPairing(void);

// 配对文件变化后的复检：签名变了才重播种；播种改了键、或签名
// 显示新配对文件出现时触发启动序列（minimuxer 在启动序列里
// 拉起）。签名没变直接返回，目录里其它文件写入不惊动启动。
static void SSRecheckPairingFiles(NSString *reason) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *signature = SSPairingFilesSignature(ssDocs);
    if (SSLastPairingSignature && [signature isEqualToString:SSLastPairingSignature]) {
        return;
    }
    BOOL hadPairingBefore = SSLastPairingSignature && ![SSLastPairingSignature containsString:@":absent;PairingFile_RemoteRP.plist:absent;"];
    SSLastPairingSignature = [signature copy];
    ZCSSLog([NSString stringWithFormat:@"pairing files changed reason=%@ signature=%@", reason, signature]);
    BOOL changed = SSSeedPairingDefaults(ssDocs);
    BOOL hasPairingNow = ![signature containsString:@":absent;PairingFile_RemoteRP.plist:absent;"];
    if (hasPairingNow) {
        SSScheduleKeepaliveStopAfterPairing();
    }
    if (changed || (hasPairingNow && !hadPairingBefore)) {
        SSRequestSideStoreBoot(reason);
    } else {
        ZCSSLog([NSString stringWithFormat:@"pairing recheck: no boot needed changed=%d hasPairing=%d", changed, hasPairingNow]);
    }
}

static void SSSchedulePairingRecheck(NSString *reason) {
    if (SSPairingRecheckScheduled) {
        return;
    }
    SSPairingRecheckScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SSPairingRecheckScheduled = NO;
        SSRecheckPairingFiles(reason);
    });
}

// 驻留配对监听：无线配对在系统设置里完成，PairingFile_RemoteRP
// 在 SS 运行中途落盘，只在启动时播种一次的话 minimuxer 永不
// 启动（真机已证）。SS 前台期间监听 Documents 目录变化并在
// 回到前台时复检，变化即重播种 + 触发启动序列。
static void SSInstallPairingWatcher(void) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    SSLastPairingSignature = [SSPairingFilesSignature(ssDocs) copy];
    int fd = open(ssDocs.fileSystemRepresentation, O_EVTONLY);
    if (fd < 0) {
        ZCSSLog(@"pairing watcher: open Documents failed, relying on foreground rechecks");
    } else {
        SSPairingWatchSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
            DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_ATTRIB,
            dispatch_get_main_queue());
        dispatch_source_set_event_handler(SSPairingWatchSource, ^{
            SSSchedulePairingRecheck(@"documents-vnode");
        });
        dispatch_source_set_cancel_handler(SSPairingWatchSource, ^{
            close(fd);
        });
        dispatch_resume(SSPairingWatchSource);
        ZCSSLog([NSString stringWithFormat:@"pairing watcher installed signature=%@", SSLastPairingSignature]);
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SSSchedulePairingRecheck(@"did-become-active");
    }];
    [center addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        SSSchedulePairingRecheck(@"scene-activated");
    }];
}

// SS 日志汇入：SS 的 debugLog 走 Swift print（stdout），客体里无
// 人接收，真机排查只能靠 ZCSS.log。把 stdout/stderr 接到管道，
// 逐行转写进 ZCSS.log（[SS] 前缀），配对/minimuxer 事件一眼可判。
static void SSStartLogCapture(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int pipefd[2];
        if (pipe(pipefd) != 0) {
            ZCSSLog(@"log capture: pipe failed, SS logs not merged");
            return;
        }
        int readFD = pipefd[0];
        int writeFD = pipefd[1];
        if (dup2(writeFD, STDOUT_FILENO) < 0 || dup2(writeFD, STDERR_FILENO) < 0) {
            ZCSSLog(@"log capture: dup2 failed, SS logs not merged");
            close(readFD);
            close(writeFD);
            return;
        }
        close(writeFD);
        setvbuf(stdout, NULL, _IOLBF, 0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            FILE *stream = fdopen(readFD, "r");
            if (!stream) {
                return;
            }
            char buffer[4096];
            NSMutableString *pending = [NSMutableString string];
            while (fgets(buffer, sizeof(buffer), stream)) {
                [pending appendString:@(buffer)];
                NSRange newline;
                while ((newline = [pending rangeOfString:@"\n"]).location != NSNotFound) {
                    NSString *line = [pending substringToIndex:newline.location];
                    [pending deleteCharactersInRange:NSMakeRange(0, NSMaxRange(newline))];
                    if (line.length > 0 && ![line containsString:@"[ZCSS]"]) {
                        ZCSSLog([NSString stringWithFormat:@"[SS] %@", line]);
                    }
                }
                if (pending.length > 8192) {
                    ZCSSLog([NSString stringWithFormat:@"[SS] %@", pending]);
                    [pending setString:@""];
                }
            }
            fclose(stream);
        });
        ZCSSLog(@"log capture: SS stdout/stderr merged into ZCSS.log");
    });
}

// 配对保活：无线配对要切到系统设置输密码，SS 客体进程进后台后
// 若被挂起，配对监听冻结、握手超时。保活只服务配对握手本身，
// 门控启动：配对文件缺失或 isPairingReset 时才启动，配对文件
// 落盘后 60 秒自动停，硬上限 10 分钟，回前台即释放；停止时停
// 播放器并停用音频会话。配对已完成的用户进后台完全不保活，
// 进程正常挂起（省电审计 P0，Jonny 2026-12-18 同意）。
static UIBackgroundTaskIdentifier SSPairingKeepaliveTask; // set to UIBackgroundTaskInvalid at install
static AVAudioPlayer *SSPairingKeepalivePlayer = nil;
static NSUInteger SSPairingKeepaliveGeneration = 0;
static BOOL SSPairingKeepaliveStopScheduled = NO;

static BOOL SSPairingNeedsKeepalive(void) {
    NSString *ssDocs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL hasPairingFile = NO;
    for (NSString *name in @[@"PairingFile_Lockdown.plist", @"PairingFile_RemoteRP.plist"]) {
        NSString *path = [ssDocs stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:path] && [[fm attributesOfItemAtPath:path error:nil] fileSize] > 0) {
            hasPairingFile = YES;
            break;
        }
    }
    BOOL pairingReset = [NSUserDefaults.standardUserDefaults boolForKey:@"isPairingReset"];
    return !hasPairingFile || pairingReset;
}

static NSData *SSSilentWAVData(void) {
    // 0.5 秒 8kHz 单声道 16 位静音，循环播放持有进程。
    uint32_t sampleRate = 8000;
    uint32_t samples = sampleRate / 2;
    uint32_t dataSize = samples * 2;
    NSMutableData *data = [NSMutableData dataWithCapacity:44 + dataSize];
    [data appendBytes:"RIFF" length:4];
    uint32_t riffSize = 36 + dataSize;
    [data appendBytes:&riffSize length:4];
    [data appendBytes:"WAVE" length:4];
    [data appendBytes:"fmt " length:4];
    uint32_t fmtSize = 16;
    [data appendBytes:&fmtSize length:4];
    uint16_t audioFormat = 1;
    [data appendBytes:&audioFormat length:2];
    uint16_t channels = 1;
    [data appendBytes:&channels length:2];
    [data appendBytes:&sampleRate length:4];
    uint32_t byteRate = sampleRate * 2;
    [data appendBytes:&byteRate length:4];
    uint16_t blockAlign = 2;
    [data appendBytes:&blockAlign length:2];
    uint16_t bitsPerSample = 16;
    [data appendBytes:&bitsPerSample length:2];
    [data appendBytes:"data" length:4];
    [data appendBytes:&dataSize length:4];
    [data increaseLengthBy:dataSize];
    return data;
}

static void SSStopPairingKeepaliveWithReason(NSString *reason) {
    SSPairingKeepaliveGeneration++;
    SSPairingKeepaliveStopScheduled = NO;
    BOOL wasActive = SSPairingKeepalivePlayer != nil || SSPairingKeepaliveTask != UIBackgroundTaskInvalid;
    [SSPairingKeepalivePlayer stop];
    SSPairingKeepalivePlayer = nil;
    if (wasActive) {
        NSError *deactivateError = nil;
        [AVAudioSession.sharedInstance setActive:NO error:&deactivateError];
    }
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:SSPairingKeepaliveTask];
        SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
    }
    if (wasActive) {
        ZCSSLog([NSString stringWithFormat:@"pairing keepalive stopped reason=%@", reason]);
    }
}

static void SSStartPairingKeepalive(void) {
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        return;
    }
    if (!SSPairingNeedsKeepalive()) {
        ZCSSLog(@"pairing keepalive skipped: pairing complete");
        return;
    }
    UIApplication *app = UIApplication.sharedApplication;
    SSPairingKeepaliveTask = [app beginBackgroundTaskWithName:@"ZC SideStore pairing keepalive" expirationHandler:^{
        ZCSSLog(@"pairing keepalive: background task expiring");
        SSStopPairingKeepaliveWithReason(@"task-expiring");
    }];
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *sessionError = nil;
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&sessionError];
    BOOL activated = [session setActive:YES error:&sessionError];
    NSError *playerError = nil;
    SSPairingKeepalivePlayer = [[AVAudioPlayer alloc] initWithData:SSSilentWAVData() error:&playerError];
    SSPairingKeepalivePlayer.numberOfLoops = -1;
    SSPairingKeepalivePlayer.volume = 0.01;
    BOOL playing = [SSPairingKeepalivePlayer play];
    ZCSSLog([NSString stringWithFormat:@"pairing keepalive started task=%lu session=%d playing=%d err=%@",
        (unsigned long)SSPairingKeepaliveTask, activated, playing,
        playerError.localizedDescription ?: sessionError.localizedDescription ?: @"(null)"]);
    NSUInteger generation = ++SSPairingKeepaliveGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation == SSPairingKeepaliveGeneration) {
            SSStopPairingKeepaliveWithReason(@"hard-cap-600s");
        }
    });
}

static void SSStopPairingKeepalive(void) {
    SSStopPairingKeepaliveWithReason(@"foreground");
}

// 配对文件落盘后延迟 60 秒停保活：给握手收尾留余量，之后进
// 后台不再续跑。触发时复检门控，配对又被重置则继续保活。
static void SSScheduleKeepaliveStopAfterPairing(void) {
    if (SSPairingKeepaliveTask == UIBackgroundTaskInvalid || SSPairingKeepaliveStopScheduled) {
        return;
    }
    SSPairingKeepaliveStopScheduled = YES;
    NSUInteger generation = SSPairingKeepaliveGeneration;
    ZCSSLog(@"pairing keepalive: pairing file present, stop scheduled in 60s");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SSPairingKeepaliveStopScheduled = NO;
        if (generation != SSPairingKeepaliveGeneration) {
            return;
        }
        if (SSPairingNeedsKeepalive()) {
            ZCSSLog(@"pairing keepalive: stop cancelled, pairing needed again");
            return;
        }
        SSStopPairingKeepaliveWithReason(@"pairing-complete-60s");
    });
}

static void SSInstallPairingKeepalive(void) {
    SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        ZCSSLog(@"app entered background (SS guest)");
        SSStartPairingKeepalive();
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        ZCSSLog(@"app will enter foreground (SS guest)");
        SSStopPairingKeepalive();
    }];
}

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
    SSSeedPairingDefaults(ssDocs);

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


#pragma mark - Anisette status header

/// A connection status header for SideStore's Anisette Servers page,
/// in the spirit of AltStore's Remote AltServer page: a colored dot,
/// the state, and a line saying what it means. SideStore itself is
/// untouched; the header lives in the hosting controller's safe area
/// band and probes the selected server's /v3/client_info, the same
/// lightweight endpoint SideStore's own Client Config page uses.

static const NSInteger SSAnisetteHeaderTag = 0x5A434E41; // "ZCNA"

@interface SSAnisetteStatusHeader : UIView
@property (nonatomic) UIView *dot;
@property (nonatomic) UILabel *stateLabel;
@property (nonatomic) UILabel *detailLabel;
@property (nonatomic) UIButton *retryButton;
@property (nonatomic) UIActivityIndicatorView *spinner;
@property (nonatomic, copy) NSString *probedURL;
@end

@implementation SSAnisetteStatusHeader

- (instancetype)init {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = UIColor.systemGroupedBackgroundColor;

    self.dot = [[UIView alloc] init];
    self.dot.layer.cornerRadius = 5;
    self.dot.backgroundColor = UIColor.systemGrayColor;
    self.dot.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.dot];

    // AltStore Remote AltServer 式样：小写大写感的 STATUS 标题行，
    // 下面一行圆点 + 醒目的状态词，再下面一行说明。
    UILabel *caption = [[UILabel alloc] init];
    caption.text = @"STATUS";
    caption.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    caption.textColor = UIColor.secondaryLabelColor;
    caption.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:caption];

    self.stateLabel = [[UILabel alloc] init];
    self.stateLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.stateLabel.textColor = UIColor.labelColor;
    self.stateLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.stateLabel];

    self.detailLabel = [[UILabel alloc] init];
    self.detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.detailLabel.textColor = UIColor.secondaryLabelColor;
    self.detailLabel.numberOfLines = 1;
    self.detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.detailLabel];

    self.retryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.retryButton setTitle:@"Retry" forState:UIControlStateNormal];
    self.retryButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.retryButton addTarget:self action:@selector(retryTapped) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.retryButton];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    self.spinner.hidesWhenStopped = YES;
    [self addSubview:self.spinner];

    UILayoutGuide *margins = self.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [caption.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [caption.topAnchor constraintEqualToAnchor:margins.topAnchor],
        [self.dot.widthAnchor constraintEqualToConstant:10],
        [self.dot.heightAnchor constraintEqualToConstant:10],
        [self.dot.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.dot.centerYAnchor constraintEqualToAnchor:self.stateLabel.centerYAnchor],
        [self.stateLabel.leadingAnchor constraintEqualToAnchor:self.dot.trailingAnchor constant:8],
        [self.stateLabel.topAnchor constraintEqualToAnchor:caption.bottomAnchor constant:1],
        [self.detailLabel.leadingAnchor constraintEqualToAnchor:self.stateLabel.leadingAnchor],
        [self.detailLabel.topAnchor constraintEqualToAnchor:self.stateLabel.bottomAnchor constant:1],
        [self.detailLabel.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor],
        [self.detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.retryButton.leadingAnchor constant:-8],
        [self.stateLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.retryButton.leadingAnchor constant:-8],
        [self.retryButton.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.retryButton.centerYAnchor constraintEqualToAnchor:self.stateLabel.centerYAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.retryButton.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.stateLabel.centerYAnchor],
    ]];
    return self;
}

- (void)setState:(NSString *)state color:(UIColor *)color detail:(NSString *)detail checking:(BOOL)checking {
    self.stateLabel.text = state;
    self.dot.backgroundColor = color;
    self.detailLabel.text = detail;
    self.retryButton.hidden = checking;
    if (checking) [self.spinner startAnimating]; else [self.spinner stopAnimating];
}

- (void)retryTapped {
    [self probe];
}

- (void)probe {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:@"useOnDeviceAnisette"]) {
        self.probedURL = nil;
        [self setState:@"On-Device" color:UIColor.systemBlueColor
                detail:@"Generated on this device; no server contacted." checking:NO];
        return;
    }
    NSString *server = [defaults stringForKey:@"menuAnisetteURL"] ?: @"";
    if (server.length == 0) {
        self.probedURL = nil;
        [self setState:@"No Server Selected" color:UIColor.systemGrayColor
                detail:@"Pick a server below to fetch anisette data." checking:NO];
        return;
    }
    self.probedURL = server;
    NSString *host = [NSURL URLWithString:server].host ?: server;
    [self setState:@"Checking…" color:UIColor.systemGrayColor
            detail:[NSString stringWithFormat:@"Contacting %@…", host] checking:YES];

    NSString *probeString = [server stringByAppendingString:@"/v3/client_info"];
    NSURL *probeURL = [NSURL URLWithString:probeString];
    if (!probeURL) {
        [self setState:@"Unreachable" color:UIColor.systemOrangeColor
                detail:[NSString stringWithFormat:@"%@ is not a valid server address.", server] checking:NO];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:probeURL];
    request.timeoutInterval = 5;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (!self || ![self.probedURL isEqualToString:server]) return;
            if (error) {
                [self setState:@"Unreachable" color:UIColor.systemOrangeColor
                        detail:[NSString stringWithFormat:@"Can't reach %@ — sign-in may fail.", host] checking:NO];
                ZCSSLog([NSString stringWithFormat:@"anisette probe %@ failed: %@", host, error.localizedDescription]);
                return;
            }
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            BOOL json = data.length > 0 && [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] != nil;
            if (status >= 200 && status < 300 && json) {
                [self setState:@"Connected" color:UIColor.systemGreenColor
                        detail:[NSString stringWithFormat:@"%@ answers anisette requests.", host] checking:NO];
                ZCSSLog([NSString stringWithFormat:@"anisette probe %@ connected", host]);
            } else {
                [self setState:@"Unreachable" color:UIColor.systemOrangeColor
                        detail:[NSString stringWithFormat:@"%@ answered with HTTP %ld instead of anisette data.", host, (long)status] checking:NO];
                ZCSSLog([NSString stringWithFormat:@"anisette probe %@ HTTP %ld", host, (long)status]);
            }
        });
    }] resume];
}

@end

static void (*SSUIViewController_orig_viewWillAppear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;
static void (*SSUIViewController_orig_viewDidAppear)(UIViewController *self, SEL cmd, BOOL animated) = NULL;
static NSHashTable<SSAnisetteStatusHeader *> *SSAnisetteHeaders = nil;
static NSMutableSet<NSString *> *SSAnisetteDiagLogged = nil;

// 递归收集视图层级里的 UILabel 文本（深度与数量封顶），供
// Anisette 页识别与失败诊断用。SwiftUI 的 navigationTitle 只
// 出现在导航栏大标题 label 里、vc.title 恒 nil，单查 title
// 在真机上漏检过，所以识别必须落到 label 文本上。
static void SSCollectLabelTexts(UIView *view, NSInteger depth, NSMutableArray<NSString *> *out) {
    if (!view || depth > 12 || out.count >= 40) {
        return;
    }
    if ([view isKindOfClass:UILabel.class]) {
        NSString *text = ((UILabel *)view).text;
        if (text.length > 0) {
            [out addObject:text];
        }
    }
    for (UIView *subview in view.subviews) {
        SSCollectLabelTexts(subview, depth + 1, out);
    }
}

static BOOL SSIsAnisetteServersPage(UIViewController *vc, BOOL logDiagnostics) {
    // Fail closed: no signal, no header. Signals, any of:
    // title names Anisette; a label in the page or the navigation
    // bar reads "Anisette Servers" / "Available Servers" (the
    // SwiftUI large title and section header); the navigation bar
    // shows an Anisette title. Label signals require a hosting
    // controller so unrelated pages mentioning servers in passing
    // stay untouched.
    NSString *className = NSStringFromClass(vc.class);
    BOOL isHosting = [className containsString:@"HostingController"];
    NSString *title = vc.navigationItem.title ?: vc.title;
    BOOL titleHit = title && [title containsString:@"Anisette"];
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    if (vc.isViewLoaded) {
        SSCollectLabelTexts(vc.view, 0, labels);
    }
    NSMutableArray<NSString *> *navLabels = [NSMutableArray array];
    if (vc.navigationController.navigationBar) {
        SSCollectLabelTexts(vc.navigationController.navigationBar, 0, navLabels);
    }
    BOOL labelHit = NO;
    BOOL navHit = NO;
    for (NSString *text in labels) {
        if ([text containsString:@"Anisette Servers"] || [text containsString:@"Available Servers"]) {
            labelHit = YES;
            break;
        }
    }
    for (NSString *text in navLabels) {
        if ([text containsString:@"Anisette"]) {
            navHit = YES;
            break;
        }
    }
    BOOL matched = titleHit || navHit || (isHosting && labelHit);
    if (!matched && logDiagnostics && isHosting) {
        if (!SSAnisetteDiagLogged) {
            SSAnisetteDiagLogged = [NSMutableSet set];
        }
        NSString *key = [NSString stringWithFormat:@"%@|%@|%@", className, title ?: @"(nil)", labels.firstObject ?: @"(none)"];
        if (![SSAnisetteDiagLogged containsObject:key] && SSAnisetteDiagLogged.count < 64) {
            [SSAnisetteDiagLogged addObject:key];
            NSArray<NSString *> *sample = [labels subarrayWithRange:NSMakeRange(0, MIN(labels.count, (NSUInteger)6))];
            ZCSSLog([NSString stringWithFormat:@"anisette detect miss class=%@ title=%@ navTitle=%@ labels=%@ navLabels=%@",
                className, title ?: @"(nil)", vc.navigationItem.title ?: @"(nil)",
                [sample componentsJoinedByString:@" | "],
                [navLabels componentsJoinedByString:@" | "]]);
        }
    }
    return matched;
}

static void SSAnisetteInstallOrUpdate(UIViewController *vc, BOOL probe) {
    if (!SSIsAnisetteServersPage(vc, probe)) {
        return;
    }
    SSAnisetteStatusHeader *header = (SSAnisetteStatusHeader *)[vc.view viewWithTag:SSAnisetteHeaderTag];
    // The band above the list: from the top of the view to 58pt past
    // the original safe area. The header spans it (its background runs
    // under the navigation bar) and the extra safe area inset pushes
    // the list below it. Recomputed on every appearance so rotation
    // and bar changes land right.
    CGFloat safeTop = vc.view.safeAreaInsets.top - vc.additionalSafeAreaInsets.top;
    if (safeTop < 0) {
        safeTop = 0;
    }
    if (!header) {
        header = [[SSAnisetteStatusHeader alloc] init];
        header.tag = SSAnisetteHeaderTag;
        header.translatesAutoresizingMaskIntoConstraints = NO;
        [vc.view addSubview:header];
        [NSLayoutConstraint activateConstraints:@[
            [header.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
            [header.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
            [header.topAnchor constraintEqualToAnchor:vc.view.topAnchor],
            [header.heightAnchor constraintEqualToConstant:safeTop + 58],
        ]];
        if (!SSAnisetteHeaders) {
            SSAnisetteHeaders = [NSHashTable weakObjectsHashTable];
        }
        [SSAnisetteHeaders addObject:header];
        ZCSSLog([NSString stringWithFormat:@"anisette status header installed class=%@ safeTop=%.1f", NSStringFromClass(vc.class), safeTop]);
    }
    for (NSLayoutConstraint *constraint in header.constraints) {
        if (constraint.firstAttribute == NSLayoutAttributeHeight) constraint.constant = safeTop + 58;
    }
    header.layoutMargins = UIEdgeInsetsMake(safeTop + 5, 20, 3, 20);
    header.layer.zPosition = 1000;
    [vc.view bringSubviewToFront:header];
    vc.additionalSafeAreaInsets = UIEdgeInsetsMake(58, 0, 0, 0);
    if (probe) {
        [header probe];
    }
}

static void SSUIViewController_hook_viewWillAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSUIViewController_orig_viewWillAppear) SSUIViewController_orig_viewWillAppear(self, cmd, animated);
    SSAnisetteInstallOrUpdate(self, NO);
    // SwiftUI may set its title only after viewWillAppear; re-check
    // once the runloop settles, and again in viewDidAppear.
    __weak UIViewController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = weakSelf;
        if (vc && vc.view.window) {
            SSAnisetteInstallOrUpdate(vc, NO);
        }
    });
}

static void SSUIViewController_hook_viewDidAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSUIViewController_orig_viewDidAppear) SSUIViewController_orig_viewDidAppear(self, cmd, animated);
    SSAnisetteInstallOrUpdate(self, YES);
}

static void SSInstallAnisetteStatusHeader(void) {
    Method willMethod = class_getInstanceMethod(UIViewController.class, @selector(viewWillAppear:));
    Method didMethod = class_getInstanceMethod(UIViewController.class, @selector(viewDidAppear:));
    if (!willMethod || !didMethod) {
        ZCSSLog(@"UIViewController appear methods missing, anisette status header skipped");
        return;
    }
    SSUIViewController_orig_viewWillAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(willMethod);
    method_setImplementation(willMethod, (IMP)SSUIViewController_hook_viewWillAppear);
    SSUIViewController_orig_viewDidAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(didMethod);
    method_setImplementation(didMethod, (IMP)SSUIViewController_hook_viewDidAppear);
    // 选中的服务器在页面可见期间被改动时立即重探，不等下次进页。
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (!SSAnisetteHeaders) {
            return;
        }
        NSString *server = [NSUserDefaults.standardUserDefaults stringForKey:@"menuAnisetteURL"] ?: @"";
        BOOL onDevice = [NSUserDefaults.standardUserDefaults boolForKey:@"useOnDeviceAnisette"];
        for (SSAnisetteStatusHeader *header in SSAnisetteHeaders.allObjects) {
            if (!header.window) {
                continue;
            }
            BOOL stale = onDevice ? (header.probedURL != nil) : ![header.probedURL isEqualToString:server];
            if (stale) {
                ZCSSLog(@"anisette defaults changed while visible, re-probing");
                [header probe];
            }
        }
    }];
    ZCSSLog([NSString stringWithFormat:@"anisette status header hooks installed liveProcess=%d", NSUserDefaults.isLiveProcess]);
}

#pragma mark - News tab removal

/// SideStore's News tab is dead weight in zContainer (Jonny,
/// 2026-12-18): remove it host-side. SS's tab bar is a UIKit
/// TabBarController (verified in the embedded binary), so filtering
/// the viewControllers array is enough. Identification is by tab
/// title and by class (NewsViewController), including when the tab
/// wraps the page in a navigation controller. No match leaves the
/// tabs untouched and logs what was seen.

static void (*SSUITabBarController_orig_setViewControllers)(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers, BOOL animated) = NULL;
static const void *SSNewsLandingFixedKey = &SSNewsLandingFixedKey;
static const void *SSNewsTabsLoggedKey = &SSNewsTabsLoggedKey;

static BOOL SSViewControllerIsNews(UIViewController *vc) {
    NSString *title = vc.tabBarItem.title;
    if (title && [title caseInsensitiveCompare:@"News"] == NSOrderedSame) {
        return YES;
    }
    if ([NSStringFromClass(vc.class) containsString:@"News"]) {
        return YES;
    }
    UIViewController *inner = vc;
    if ([vc isKindOfClass:UINavigationController.class]) {
        inner = ((UINavigationController *)vc).topViewController ?: vc;
    }
    if ([NSStringFromClass(inner.class) containsString:@"News"]) {
        return YES;
    }
    NSString *innerTitle = inner.navigationItem.title ?: inner.title;
    return innerTitle && [innerTitle caseInsensitiveCompare:@"News"] == NSOrderedSame;
}

static BOOL SSViewControllerIsMyApps(UIViewController *vc) {
    NSString *title = vc.tabBarItem.title;
    if (title && [title caseInsensitiveCompare:@"My Apps"] == NSOrderedSame) {
        return YES;
    }
    if ([NSStringFromClass(vc.class) containsString:@"MyApps"]) {
        return YES;
    }
    if ([vc isKindOfClass:UINavigationController.class]) {
        UIViewController *inner = ((UINavigationController *)vc).topViewController;
        return inner && [NSStringFromClass(inner.class) containsString:@"MyApps"];
    }
    return NO;
}

static NSString *SSTabSummary(NSArray<UIViewController *> *viewControllers) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (UIViewController *vc in viewControllers) {
        [parts addObject:[NSString stringWithFormat:@"%@(%@)", vc.tabBarItem.title ?: @"(untitled)", NSStringFromClass(vc.class)]];
    }
    return [parts componentsJoinedByString:@", "];
}

static void SSRemoveNewsTabIfNeeded(UITabBarController *tabController) {
    NSArray<UIViewController *> *tabs = tabController.viewControllers;
    if (tabs.count == 0) {
        return;
    }
    NSMutableArray<UIViewController *> *kept = [NSMutableArray array];
    BOOL removed = NO;
    for (UIViewController *vc in tabs) {
        if (SSViewControllerIsNews(vc)) {
            removed = YES;
        } else {
            [kept addObject:vc];
        }
    }
    if (!removed) {
        if (!objc_getAssociatedObject(tabController, SSNewsTabsLoggedKey)) {
            objc_setAssociatedObject(tabController, SSNewsTabsLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ZCSSLog([NSString stringWithFormat:@"news tab: no News tab matched, tabs left untouched: %@", SSTabSummary(tabs)]);
        }
        return;
    }
    if (kept.count == 0) {
        ZCSSLog(@"news tab: removal would leave zero tabs, leaving untouched");
        return;
    }
    UIViewController *selectedBefore = tabController.selectedViewController;
    BOOL selectionRemoved = selectedBefore && SSViewControllerIsNews(selectedBefore);
    if (SSUITabBarController_orig_setViewControllers) {
        SSUITabBarController_orig_setViewControllers(tabController, @selector(setViewControllers:animated:), kept, NO);
    } else {
        tabController.viewControllers = kept;
    }
    ZCSSLog([NSString stringWithFormat:@"news tab removed, remaining: %@", SSTabSummary(kept)]);
    // Land on My Apps once, when SS had selected News (or the
    // default first tab). Later user choices are left alone.
    if (!objc_getAssociatedObject(tabController, SSNewsLandingFixedKey)) {
        objc_setAssociatedObject(tabController, SSNewsLandingFixedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (selectionRemoved || tabController.selectedIndex == 0) {
            for (NSUInteger i = 0; i < kept.count; i++) {
                if (SSViewControllerIsMyApps(kept[i])) {
                    tabController.selectedIndex = i;
                    ZCSSLog([NSString stringWithFormat:@"news tab: landed on My Apps index=%lu", (unsigned long)i]);
                    break;
                }
            }
        }
    }
}

static void SSUITabBarController_hook_setViewControllers(UITabBarController *self, SEL cmd, NSArray<UIViewController *> *viewControllers, BOOL animated) {
    if (SSUITabBarController_orig_setViewControllers) {
        SSUITabBarController_orig_setViewControllers(self, cmd, viewControllers, animated);
    }
    SSRemoveNewsTabIfNeeded(self);
}

static void SSInstallNewsTabRemoval(void) {
    Method method = class_getInstanceMethod(UITabBarController.class, @selector(setViewControllers:animated:));
    if (!method) {
        ZCSSLog(@"UITabBarController.setViewControllers missing, news tab removal skipped");
        return;
    }
    SSUITabBarController_orig_setViewControllers = (void (*)(UITabBarController *, SEL, NSArray<UIViewController *> *, BOOL))method_getImplementation(method);
    method_setImplementation(method, (IMP)SSUITabBarController_hook_setViewControllers);
    // Tabs set before this hook landed (or via a path that skips
    // the setter) are caught on first appearance.
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        UIScene *scene = note.object;
        if (![scene isKindOfClass:UIWindowScene.class]) {
            return;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            UIViewController *root = window.rootViewController;
            if ([root isKindOfClass:UITabBarController.class]) {
                SSRemoveNewsTabIfNeeded((UITabBarController *)root);
            }
        }
    }];
    ZCSSLog(@"news tab removal hooks installed");
}

#pragma mark - Installed-app icon fallback

/// My Apps icons for externally installed apps spin forever in the
/// zContainer guest: SS fetches them through the CoreDevice icon
/// service (idevice icon_service, verified in the embedded binary),
/// which never answers inside the guest. The host app icon works
/// because it resolves locally. Host-side fallback: when an
/// AppIconImageView inside an InstalledAppCollectionViewCell still
/// has no image (or its spinner is still running) a couple of
/// seconds after appearing, fill it from the app's source iconURL.
/// The bundleID/name -> iconURL map comes from the two sources the
/// host already claims (zc-ss + Jonny's Apps merged source);
/// downloads are cached under Library/Caches/ZCAppIcons. If SS's
/// own fetch lands later it simply overwrites ours. SS keeps no
/// disk cache for device icons (no such path in the binary), so a
/// runtime fill is the mechanism, not cache seeding.

static NSMutableDictionary<NSString *, NSString *> *SSIconURLByBundleID = nil;
static NSMutableDictionary<NSString *, NSString *> *SSIconURLByName = nil;
static BOOL SSIconSourcesFetched = NO;
static BOOL SSIconSourcesFetching = NO;
static NSMutableSet<NSString *> *SSIconUnmatchedLogged = nil;
static void (*SSAppIconImageView_orig_setImage)(UIImageView *self, SEL cmd, UIImage *image) = NULL;
static void (*SSAppIconImageView_orig_didMoveToWindow)(UIView *self, SEL cmd) = NULL;

static NSString *SSIconCacheDirectory(void) {
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dir = [caches stringByAppendingPathComponent:@"ZCAppIcons"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *SSIconCacheKey(NSString *bundleID, NSString *name) {
    NSString *key = bundleID.length ? bundleID : name;
    if (!key.length) {
        return nil;
    }
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:"];
    return [[key componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
}

static void SSIconMergeSourceJSON(NSData *data, NSString *sourceName) {
    if (!data.length) {
        return;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *apps = [json isKindOfClass:NSDictionary.class] ? json[@"apps"] : nil;
    if (![apps isKindOfClass:NSArray.class]) {
        ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ has no apps array", sourceName]);
        return;
    }
    if (!SSIconURLByBundleID) {
        SSIconURLByBundleID = [NSMutableDictionary dictionary];
        SSIconURLByName = [NSMutableDictionary dictionary];
    }
    NSUInteger added = 0;
    for (NSDictionary *app in apps) {
        if (![app isKindOfClass:NSDictionary.class]) {
            continue;
        }
        NSString *iconURL = app[@"iconURL"];
        if (![iconURL isKindOfClass:NSString.class] || iconURL.length == 0) {
            continue;
        }
        NSString *bundleID = app[@"bundleIdentifier"];
        NSString *name = app[@"name"];
        if ([bundleID isKindOfClass:NSString.class] && bundleID.length) {
            SSIconURLByBundleID[bundleID] = iconURL;
            added++;
        }
        if ([name isKindOfClass:NSString.class] && name.length) {
            SSIconURLByName[name] = iconURL;
        }
    }
    ZCSSLog([NSString stringWithFormat:@"icon fallback: merged %@ icons=%lu total=%lu", sourceName, (unsigned long)added, (unsigned long)SSIconURLByBundleID.count]);
}

static void SSIconPrefetchSources(void) {
    if (SSIconSourcesFetched || SSIconSourcesFetching) {
        return;
    }
    SSIconSourcesFetching = YES;
    ZCSSLog([NSString stringWithFormat:@"icon fallback: cache dir=%@", SSIconCacheDirectory()]);
    NSDictionary<NSString *, NSString *> *sources = @{
        @"zc-ss": @"https://github.com/Jonny-Zhou/zContainer/releases/download/zc-ss/apps.json",
        @"jonny-apps": @"https://raw.githubusercontent.com/Jonny-Zhou/Source/release/apps.json",
    };
    dispatch_group_t group = dispatch_group_create();
    for (NSString *name in sources) {
        NSURL *url = [NSURL URLWithString:sources[name]];
        if (!url) {
            continue;
        }
        dispatch_group_enter(group);
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 15;
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error) {
                    ZCSSLog([NSString stringWithFormat:@"icon fallback: source %@ fetch failed: %@", name, error.localizedDescription]);
                } else {
                    SSIconMergeSourceJSON(data, name);
                }
                dispatch_group_leave(group);
            });
        }] resume];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        SSIconSourcesFetching = NO;
        SSIconSourcesFetched = YES;
    });
}

static UIView *SSFindAncestorView(UIView *view, NSString *classNamePart) {
    UIView *current = view;
    while (current) {
        if ([NSStringFromClass(current.class) containsString:classNamePart]) {
            return current;
        }
        current = current.superview;
    }
    return nil;
}

static BOOL SSViewHasAnimatingSpinner(UIView *view, NSInteger depth) {
    if (!view || depth > 8) {
        return NO;
    }
    if ([view isKindOfClass:UIActivityIndicatorView.class] && ((UIActivityIndicatorView *)view).isAnimating) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (SSViewHasAnimatingSpinner(subview, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static void SSApplyIconFallback(UIImageView *iconView) {
    if (!iconView.window) {
        return;
    }
    UIView *cell = SSFindAncestorView(iconView, @"InstalledAppCollectionViewCell");
    if (!cell) {
        return;
    }
    BOOL needsFallback = iconView.image == nil || SSViewHasAnimatingSpinner(iconView, 0);
    if (!needsFallback) {
        return;
    }
    NSString *bundleID = nil;
    @try {
        id value = [cell valueForKey:@"bundleIdentifier"];
        if ([value isKindOfClass:NSString.class]) {
            bundleID = value;
        }
    } @catch (NSException *exception) {
        bundleID = nil;
    }
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    SSCollectLabelTexts(cell, 0, labels);
    NSString *iconURL = nil;
    NSString *matchedName = nil;
    if (bundleID.length) {
        iconURL = SSIconURLByBundleID[bundleID];
    }
    if (!iconURL) {
        for (NSString *text in labels) {
            NSString *candidate = SSIconURLByName[text];
            if (candidate) {
                iconURL = candidate;
                matchedName = text;
                break;
            }
        }
    }
    if (!iconURL) {
        if (!SSIconUnmatchedLogged) {
            SSIconUnmatchedLogged = [NSMutableSet set];
        }
        NSString *key = bundleID ?: labels.firstObject ?: @"(none)";
        if (![SSIconUnmatchedLogged containsObject:key] && SSIconUnmatchedLogged.count < 64) {
            [SSIconUnmatchedLogged addObject:key];
            ZCSSLog([NSString stringWithFormat:@"icon fallback: no source icon for bundleID=%@ labels=%@ fetched=%d",
                bundleID ?: @"(nil)", [labels componentsJoinedByString:@" | "], SSIconSourcesFetched]);
        }
        if (!SSIconSourcesFetched) {
            SSIconPrefetchSources();
            __weak UIImageView *weakView = iconView;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (weakView) {
                    SSApplyIconFallback(weakView);
                }
            });
        }
        return;
    }
    NSString *cacheKey = SSIconCacheKey(bundleID, matchedName);
    NSString *cachePath = cacheKey ? [SSIconCacheDirectory() stringByAppendingPathComponent:[cacheKey stringByAppendingPathExtension:@"png"]] : nil;
    NSData *cached = cachePath ? [NSData dataWithContentsOfFile:cachePath] : nil;
    if (cached.length) {
        UIImage *image = [UIImage imageWithData:cached];
        if (image) {
            if (SSAppIconImageView_orig_setImage) {
                SSAppIconImageView_orig_setImage(iconView, @selector(setImage:), image);
            } else {
                iconView.image = image;
            }
            ZCSSLog([NSString stringWithFormat:@"icon fallback: applied cached icon bundleID=%@ name=%@", bundleID ?: @"(nil)", matchedName ?: @"(nil)"]);
            return;
        }
    }
    NSURL *url = [NSURL URLWithString:iconURL];
    if (!url) {
        ZCSSLog([NSString stringWithFormat:@"icon fallback: invalid iconURL %@ for bundleID=%@", iconURL, bundleID ?: @"(nil)"]);
        return;
    }
    __weak UIImageView *weakView = iconView;
    NSString *expectedBundleID = bundleID;
    NSString *expectedName = matchedName;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 10;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIImageView *view = weakView;
            if (!view || !view.window) {
                return;
            }
            if (error || !data.length || ![UIImage imageWithData:data]) {
                ZCSSLog([NSString stringWithFormat:@"icon fallback: download failed bundleID=%@ url=%@ err=%@",
                    expectedBundleID ?: @"(nil)", iconURL, error ? error.localizedDescription : @"(bad image)"]);
                return;
            }
            if (cachePath) {
                [data writeToFile:cachePath atomically:YES];
            }
            // The cell may have been reused for another app while
            // downloading; only apply if identity still matches.
            UIView *currentCell = SSFindAncestorView(view, @"InstalledAppCollectionViewCell");
            if (!currentCell) {
                return;
            }
            NSString *currentBundleID = nil;
            @try {
                id value = [currentCell valueForKey:@"bundleIdentifier"];
                if ([value isKindOfClass:NSString.class]) {
                    currentBundleID = value;
                }
            } @catch (NSException *exception) {
                currentBundleID = nil;
            }
            BOOL identityMatches = (expectedBundleID.length && [currentBundleID isEqualToString:expectedBundleID]) ||
                (!expectedBundleID.length && expectedName.length);
            if (!identityMatches) {
                return;
            }
            if (view.image != nil && !SSViewHasAnimatingSpinner(view, 0)) {
                return;
            }
            UIImage *image = [UIImage imageWithData:data];
            if (SSAppIconImageView_orig_setImage) {
                SSAppIconImageView_orig_setImage(view, @selector(setImage:), image);
            } else {
                view.image = image;
            }
            ZCSSLog([NSString stringWithFormat:@"icon fallback: applied downloaded icon bundleID=%@ name=%@", expectedBundleID ?: @"(nil)", expectedName ?: @"(nil)"]);
        });
    }] resume];
}

static void SSScheduleIconFallbackCheck(UIImageView *iconView, NSTimeInterval delay) {
    __weak UIImageView *weakView = iconView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakView) {
            SSApplyIconFallback(weakView);
        }
    });
}

static void SSAppIconImageView_hook_setImage(UIImageView *self, SEL cmd, UIImage *image) {
    if (SSAppIconImageView_orig_setImage) {
        SSAppIconImageView_orig_setImage(self, cmd, image);
    }
    if (!image) {
        SSScheduleIconFallbackCheck(self, 2.0);
    }
}

static void SSAppIconImageView_hook_didMoveToWindow(UIView *self, SEL cmd) {
    if (SSAppIconImageView_orig_didMoveToWindow) {
        SSAppIconImageView_orig_didMoveToWindow(self, cmd);
    }
    if (self.window) {
        SSScheduleIconFallbackCheck((UIImageView *)self, 2.0);
    }
}

static void SSInstallIconFallback(void) {
    Class iconClass = PrivClass(AppIconImageView);
    if (!iconClass) {
        ZCSSLog(@"AppIconImageView missing, icon fallback skipped");
        return;
    }
    Method setImageMethod = class_getInstanceMethod(iconClass, @selector(setImage:));
    if (setImageMethod) {
        SSAppIconImageView_orig_setImage = (void (*)(UIImageView *, SEL, UIImage *))method_getImplementation(setImageMethod);
        method_setImplementation(setImageMethod, (IMP)SSAppIconImageView_hook_setImage);
    }
    Method moveMethod = class_getInstanceMethod(UIView.class, @selector(didMoveToWindow));
    if (moveMethod) {
        SSAppIconImageView_orig_didMoveToWindow = (void (*)(UIView *, SEL))method_getImplementation(moveMethod);
        class_addMethod(iconClass, @selector(didMoveToWindow), (IMP)SSAppIconImageView_hook_didMoveToWindow, "v@:");
    }
    ZCSSLog(@"icon fallback hooks installed");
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
    SSInstallPairingWatcher();

    // replace altStoreSourceURL
    Class sourceClass = PrivClass(Source);
    Method altStoreSourceURLMethod = sourceClass ? class_getClassMethod(sourceClass, @selector(altStoreSourceURL)) : NULL;
    if (altStoreSourceURLMethod) {
        method_setImplementation(altStoreSourceURLMethod, (IMP)SideStoreSource_hook_altStoreSourceURL);
        ZCSSLog(@"source claim: altStoreSourceURL -> zc-ss apps.json");
    } else {
        ZCSSLog(@"Source.altStoreSourceURL missing, source claim skipped");
    }

    SSStartLogCapture();

    // Anisette 状态头、News 页签移除、图标兜底与进程形态无关：
    // 内置 SS 以变身形态在宿主进程运行（isLiveProcess=false），
    // 但 SS 也会在 LiveProcess 里跑刷新，那边装上这些钩子同样
    // 无害。旧版把状态头锁在 !isLiveProcess 分支里，真机上
    // 一旦进程形态判断漂移状态头就整体消失，所以移出分支并
    // 把分支结果写进日志。保活仍只在宿主进程装。
    ZCSSLog([NSString stringWithFormat:@"install branch liveProcess=%d sideStore=%d", NSUserDefaults.isLiveProcess, NSUserDefaults.isSideStore]);
    SSInstallAnisetteStatusHeader();
    SSInstallNewsTabRemoval();
    SSInstallIconFallback();

    if (!NSUserDefaults.isLiveProcess) {
        SSInstallPairingKeepalive();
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
                static dispatch_once_t probeOnce;
                dispatch_once(&probeOnce, ^{
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        ZCProbeLocalDevVPNLoopback();
                    });
                });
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
