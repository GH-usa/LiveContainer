//
//  ZCJITSpawner.h
//  LiveContainer
//
//  Host side of the built-in JIT module (2.0.0.19 trial): launches
//  LiveProcess with the ZCJIT module payload so a helper process
//  attaches StikJIT to the guest PID. The signing chain is not
//  touched; the module only consumes the pairing file SideStore
//  (or the person) already produced.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZCJITSpawner : NSObject

/// Whether the ZCJIT module is present and enabled in Tweaks.
+ (BOOL)moduleAvailable;
/// Whether the module file exists but is disabled (.disabled).
+ (BOOL)moduleDisabled;

/// Documents/ZCModules/StikJIT/DDI, where the module caches
/// the Developer Disk Image it downloads on first use (the
/// pre-.25 ZCJIT/DDI stays readable until migration).
+ (NSString *)ddiDirectoryPath;
/// ZCModules/StikJIT/settings.json value for forceScript
/// (the module settings file the settings pages write),
/// default YES.
+ (BOOL)forceScriptSetting;

/// Resolves the pairing file the module should use, in order:
/// ZCModules/StikJIT/pairingFile.plist, then SideStore's
/// PairingFile_RemoteRP.plist, ALTPairingFile, Lockdown. RPPairing
/// format (private_key/public_key/identifier) wins over older
/// formats. Returns nil when none exists; sourceOut names the
/// winner for the settings page.
+ (nullable NSString *)pairingFilePathWithSource:(NSString * _Nullable * _Nullable)sourceOut;

/// Attaches built-in JIT to pid and blocks until the helper
/// reports the attach (interactive) or finishes (attach-only).
/// Returns nil on success, or a person-readable failure reason.
/// progress receives sanitized helper log lines as they arrive.
/// Call from any thread; the wait pumps the run loop on the main
/// thread and sleeps on a semaphore elsewhere.
+ (nullable NSString *)attachToPID:(pid_t)pid
                      scriptBase64:(nullable NSString *)scriptBase64
                       forceScript:(BOOL)forceScript
                       interactive:(BOOL)interactive
                          progress:(nullable void (^)(NSString *line))progress;

/// Warms the attach path without a target: the helper runs
/// reachability, DDI download/mount and pairing validation
/// only, so the first real attach starts from a ready
/// device. Fire-and-forget; the outcome is logged. No-op
/// when the module or pairing file is missing.
+ (void)warmUp;

@end

NS_ASSUME_NONNULL_END
