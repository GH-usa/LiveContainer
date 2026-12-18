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
static void SSSeedPairingDefaults(NSString *ssDocs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *lockdownPath = [ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"];
    NSString *remotePath = [ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"];
    BOOL hasLockdown = [fm fileExistsAtPath:lockdownPath] && [[fm attributesOfItemAtPath:lockdownPath error:nil] fileSize] > 0;
    BOOL hasRemote = [fm fileExistsAtPath:remotePath] && [[fm attributesOfItemAtPath:remotePath error:nil] fileSize] > 0;
    if (!hasLockdown && !hasRemote) {
        ZCSSLog(@"pairing defaults seed skipped: no pairing files");
        return;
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
    ZCSSLog([NSString stringWithFormat:@"pairing defaults seeded reset=%d protocol=%@ preferred=%@ active=%@",
        seededReset ? 0 : ([defaults boolForKey:@"isPairingReset"] ? 1 : 0),
        [defaults stringForKey:@"activePairingProtocol"] ?: @"(none)",
        preferred ?: @"(none)", active ?: @"(none)"]);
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
// 若被挂起，配对监听冻结、握手超时。SS 客体在场时，宿主在进
// 后台时持有 background task + 自有静音音频保活（宿主有 audio
// 后台模式），回前台即释放。不依赖 SS 客体内的音频会话。
static UIBackgroundTaskIdentifier SSPairingKeepaliveTask; // set to UIBackgroundTaskInvalid at install
static AVAudioPlayer *SSPairingKeepalivePlayer = nil;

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

static void SSStartPairingKeepalive(void) {
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        return;
    }
    UIApplication *app = UIApplication.sharedApplication;
    SSPairingKeepaliveTask = [app beginBackgroundTaskWithName:@"ZC SideStore pairing keepalive" expirationHandler:^{
        ZCSSLog(@"pairing keepalive: background task expiring");
        if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:SSPairingKeepaliveTask];
            SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
        }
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
}

static void SSStopPairingKeepalive(void) {
    [SSPairingKeepalivePlayer stop];
    SSPairingKeepalivePlayer = nil;
    if (SSPairingKeepaliveTask != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:SSPairingKeepaliveTask];
        SSPairingKeepaliveTask = UIBackgroundTaskInvalid;
        ZCSSLog(@"pairing keepalive stopped");
    }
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

    UILabel *caption = [[UILabel alloc] init];
    caption.text = @"Status";
    caption.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];
    caption.textColor = UIColor.secondaryLabelColor;
    caption.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:caption];

    self.stateLabel = [[UILabel alloc] init];
    self.stateLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.stateLabel.textColor = UIColor.labelColor;
    self.stateLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.stateLabel];

    self.detailLabel = [[UILabel alloc] init];
    self.detailLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.detailLabel.textColor = UIColor.secondaryLabelColor;
    self.detailLabel.numberOfLines = 2;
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
        [self.dot.widthAnchor constraintEqualToConstant:10],
        [self.dot.heightAnchor constraintEqualToConstant:10],
        [self.dot.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.dot.centerYAnchor constraintEqualToAnchor:caption.centerYAnchor],
        [caption.leadingAnchor constraintEqualToAnchor:self.dot.trailingAnchor constant:8],
        [caption.topAnchor constraintEqualToAnchor:margins.topAnchor],
        [self.stateLabel.leadingAnchor constraintEqualToAnchor:caption.leadingAnchor],
        [self.stateLabel.topAnchor constraintEqualToAnchor:caption.bottomAnchor constant:1],
        [self.detailLabel.leadingAnchor constraintEqualToAnchor:caption.leadingAnchor],
        [self.detailLabel.topAnchor constraintEqualToAnchor:self.stateLabel.bottomAnchor constant:1],
        [self.detailLabel.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor],
        [self.detailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.retryButton.leadingAnchor constant:-8],
        [self.retryButton.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.retryButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.spinner.centerXAnchor constraintEqualToAnchor:self.retryButton.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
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
                detail:@"Anisette data is generated on this device; no server is contacted." checking:NO];
        return;
    }
    NSString *server = [defaults stringForKey:@"menuAnisetteURL"] ?: @"";
    if (server.length == 0) {
        self.probedURL = nil;
        [self setState:@"No Server Selected" color:UIColor.systemGrayColor
                detail:@"Pick a server below so SideStore can fetch anisette data." checking:NO];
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
                        detail:[NSString stringWithFormat:@"SideStore can't reach %@ (%@). Signing in may fail until it answers.", host, error.localizedDescription] checking:NO];
                ZCSSLog([NSString stringWithFormat:@"anisette probe %@ failed: %@", host, error.localizedDescription]);
                return;
            }
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            BOOL json = data.length > 0 && [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] != nil;
            if (status >= 200 && status < 300 && json) {
                [self setState:@"Connected" color:UIColor.systemGreenColor
                        detail:[NSString stringWithFormat:@"SideStore can reach %@ for anisette data.", host] checking:NO];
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

static BOOL SSIsAnisetteServersPage(UIViewController *vc) {
    // Fail closed: only a SwiftUI hosting controller whose title names
    // the Anisette page gets the header. Anything else is left alone.
    NSString *className = NSStringFromClass(vc.class);
    if (![className containsString:@"HostingController"]) return NO;
    NSString *title = vc.navigationItem.title ?: vc.title;
    return title && [title containsString:@"Anisette"];
}

static void SSUIViewController_hook_viewWillAppear(UIViewController *self, SEL cmd, BOOL animated) {
    if (SSUIViewController_orig_viewWillAppear) SSUIViewController_orig_viewWillAppear(self, cmd, animated);
    if (!SSIsAnisetteServersPage(self)) return;
    SSAnisetteStatusHeader *header = (SSAnisetteStatusHeader *)[self.view viewWithTag:SSAnisetteHeaderTag];
    // The band above the list: from the top of the view to 58pt past
    // the original safe area. The header spans it (its background runs
    // under the navigation bar) and the extra safe area inset pushes
    // the list below it. Recomputed on every appearance so rotation
    // and bar changes land right.
    CGFloat safeTop = self.view.safeAreaInsets.top - self.additionalSafeAreaInsets.top;
    if (!header) {
        header = [[SSAnisetteStatusHeader alloc] init];
        header.tag = SSAnisetteHeaderTag;
        header.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:header];
        [NSLayoutConstraint activateConstraints:@[
            [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [header.topAnchor constraintEqualToAnchor:self.view.topAnchor],
            [header.heightAnchor constraintEqualToConstant:safeTop + 58],
        ]];
        ZCSSLog(@"anisette status header installed");
    }
    for (NSLayoutConstraint *constraint in header.constraints) {
        if (constraint.firstAttribute == NSLayoutAttributeHeight) constraint.constant = safeTop + 58;
    }
    header.layoutMargins = UIEdgeInsetsMake(safeTop + 6, 20, 6, 20);
    self.additionalSafeAreaInsets = UIEdgeInsetsMake(58, 0, 0, 0);
    [header probe];
}

static void SSInstallAnisetteStatusHeader(void) {
    Method method = class_getInstanceMethod(UIViewController.class, @selector(viewWillAppear:));
    if (!method) {
        ZCSSLog(@"UIViewController.viewWillAppear missing, anisette status header skipped");
        return;
    }
    SSUIViewController_orig_viewWillAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(method);
    method_setImplementation(method, (IMP)SSUIViewController_hook_viewWillAppear);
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

    SSStartLogCapture();

    if (!NSUserDefaults.isLiveProcess) {
        SSInstallPairingKeepalive();
        SSInstallAnisetteStatusHeader();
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
