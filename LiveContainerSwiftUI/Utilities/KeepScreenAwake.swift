//
//  KeepScreenAwake.swift
//  LiveContainerSwiftUI
//
//  屏幕常亮 (2.0.0.58): a master switch in Settings >
//  General, and under it one switch per app. While a
//  picked app is in front the screen stays awake; the
//  desktop and unpicked apps let it sleep as usual.
//  Classic guests apply the same rule in their own
//  process (LCBootstrap).
//

import UIKit

enum KeepScreenAwake {
    static let masterKey = "ZCKeepScreenAwake"
    static let sideStoreKey = "ZCKeepAwake.sideStore"

    static var masterEnabled: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: masterKey) }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: masterKey)
            refresh()
        }
    }

    static var sideStoreEnabled: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: sideStoreKey) }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: sideStoreKey)
            refresh()
        }
    }

    /// The native window in front, by container folder;
    /// set as its scene activates, cleared as it leaves.
    static var nativeFrontDataUUID: String?

    static func refresh() {
        _ = observer
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = frontAppKeepsAwake()
        }
        // 屏幕锁定 follows the same window in front
        // (2.0.0.114), so every caller that re-decides
        // the idle timer re-decides the orientation too.
        ScreenOrientationLock.refresh()
    }

    /// Window code in Objective-C asks for a refresh
    /// by name (a window hiding into the dock).
    private static let observer: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: Notification.Name("ZCKeepScreenAwakeRefresh"), object: nil, queue: .main
    ) { _ in
        UIApplication.shared.isIdleTimerDisabled = frontAppKeepsAwake()
        ScreenOrientationLock.refresh()
    }

    private static func frontAppKeepsAwake() -> Bool {
        guard masterEnabled else { return false }
        if let dataUUID = nativeFrontDataUUID {
            return keepsAwake(container: dataUUID)
        }
        if let front = MultitaskDockManager.shared.frontVisibleDockApp() {
            if front.appUUID == "builtinSideStore" {
                return sideStoreEnabled
            }
            return front.appInfo?.zcKeepScreenAwake ?? false
        }
        // The desktop lets the screen sleep.
        return false
    }

    private static func keepsAwake(container dataUUID: String) -> Bool {
        if dataUUID == "builtinSideStore" {
            return sideStoreEnabled
        }
        let model = DataManager.shared.model
        let app = (model.apps + model.hiddenApps).first {
            $0.uiContainers.contains { $0.folderName == dataUUID }
        }
        guard let app else { return false }
        return app.appInfo.zcKeepScreenAwake
    }

}

/// 屏幕锁定 (2.0.0.114): a master switch in Settings >
/// General, above 屏幕常亮, and under it one switch per
/// app, mirroring KeepScreenAwake. With the master on
/// the desktop is locked to upright portrait whatever
/// the system rotation setting says; opening an app
/// hands rotation back to the system, unless that app
/// is picked below, and coming back to the desktop
/// (Home, close, minimize) locks portrait again. The
/// built-in Settings window is not picked and
/// follows the system; SideStore and the box guest
/// are picked like apps, as in 屏幕常亮. With the master off
/// everything follows the system. Picks persist by
/// bundle identifier in the app group, so a classic
/// guest reads the same set in its own process
/// (UIKit+GuestHooks) and the pick survives reinstall;
/// there it outranks the older per-app orientationLock,
/// which still applies when this lock does not.
enum ScreenOrientationLock {
    static let masterKey = "ZCScreenOrientationLock"
    static let sideStoreKey = "ZCScreenOrientationLock.sideStore"
    static let appsKey = "ZCScreenOrientationLock.apps"

    static var masterEnabled: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: masterKey) }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: masterKey)
            refresh()
        }
    }

    static var sideStoreEnabled: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: sideStoreKey) }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: sideStoreKey)
            refresh()
        }
    }

    /// The picked apps, by bundle identifier.
    static var lockedBundleIDs: Set<String> {
        get {
            Set(LCUtils.appGroupUserDefault.stringArray(forKey: appsKey) ?? [])
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue.sorted(), forKey: appsKey)
            refresh()
        }
    }

    static func isLocked(bundleID: String) -> Bool {
        lockedBundleIDs.contains(bundleID)
    }

    static func setLocked(_ locked: Bool, bundleID: String) {
        var ids = lockedBundleIDs
        if locked {
            ids.insert(bundleID)
        } else {
            ids.remove(bundleID)
        }
        lockedBundleIDs = ids
    }

    /// What the host window may rotate to right now,
    /// by the window in front — the same judgement
    /// 屏幕常亮 makes. `.all` is "follow the system":
    /// UIKit intersects it with the Info.plist list.
    /// `.portrait` is upright only, on iPad too, never
    /// upside down.
    static var supportedOrientations: UIInterfaceOrientationMask {
        guard masterEnabled else { return .all }
        if let dataUUID = KeepScreenAwake.nativeFrontDataUUID {
            return locksPortrait(container: dataUUID) ? .portrait : .all
        }
        if let front = MultitaskDockManager.shared.frontVisibleDockApp() {
            // Settings is part of the desktop side
            // (2.0.0.117, Jonny: lock on, still
            // rotated): it used to follow the
            // system while in front, so turning
            // the switch on inside Settings — the
            // very place it is turned on — never
            // locked anything the user could see.
            // Only an unpicked guest in front
            // hands rotation back to the system.
            if front.isHostWindow {
                return .portrait
            }
            if front.appUUID == "builtinSideStore" {
                return sideStoreEnabled ? .portrait : .all
            }
            if let bundleID = front.appInfo?.bundleIdentifier() {
                return isLocked(bundleID: bundleID) ? .portrait : .all
            }
            return locksPortrait(container: front.appUUID) ? .portrait : .all
        }
        // Nothing in front: the desktop itself, locked.
        return .portrait
    }

    private static func locksPortrait(container dataUUID: String) -> Bool {
        if dataUUID == "builtinSideStore" {
            return sideStoreEnabled
        }
        let model = DataManager.shared.model
        let app = (model.apps + model.hiddenApps).first {
            $0.uiContainers.contains { $0.folderName == dataUUID }
        }
        guard let bundleID = app?.appInfo.bundleIdentifier() else {
            return false
        }
        return isLocked(bundleID: bundleID)
    }

    /// Re-decides the mask and, when the answer is
    /// portrait but the scene is still turned, asks
    /// the system to turn it back — coming home from
    /// a landscape app must land upright, not wait for
    /// the next physical rotation. Unlocking asks for
    /// nothing: with the mask open again the system
    /// rotation setting drives the scene as usual.
    static func refresh() {
        DispatchQueue.main.async {
            let mask = supportedOrientations
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.activationState != .background else {
                    continue
                }
                // Every controller in the window, not
                // just the root (2.0.0.115, Jonny:
                // lock on, desktop still rotated):
                // SwiftUI's hosting controller and
                // anything it presents each answer
                // the mask, and UIKit intersects
                // them — one stale answer kept the
                // desktop turning.
                for window in windowScene.windows {
                    var stack = [window.rootViewController].compactMap { $0 }
                    while let vc = stack.popLast() {
                        vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                        stack.append(contentsOf: vc.children)
                        if let presented = vc.presentedViewController {
                            stack.append(presented)
                        }
                    }
                }
                LCUtils.zcLog("[ZC] screen lock mask=\(mask.rawValue) master=\(masterEnabled)")
                if mask == .portrait,
                   windowScene.interfaceOrientation != .portrait {
                    windowScene.requestGeometryUpdate(
                        .iOS(interfaceOrientations: .portrait)
                    )
                }
            }
        }
    }
}
