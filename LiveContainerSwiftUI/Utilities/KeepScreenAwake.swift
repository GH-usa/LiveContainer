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
    }

    /// Window code in Objective-C asks for a refresh
    /// by name (a window hiding into the dock).
    private static let observer: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: Notification.Name("ZCKeepScreenAwakeRefresh"), object: nil, queue: .main
    ) { _ in
        UIApplication.shared.isIdleTimerDisabled = frontAppKeepsAwake()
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
            if let info = front.appInfo, isCoreGuest(info) {
                return apkKeepsAwake()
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
        if isCoreGuest(app.appInfo) {
            return apkKeepsAwake()
        }
        return app.appInfo.zcKeepScreenAwake
    }

    private static func isCoreGuest(_ info: LCAppInfo) -> Bool {
        // ZCDroidCoreManager.bundleID; the guest's
        // relative bundle path carries the .app suffix.
        info.bundleIdentifier() == "com.jonny.zcdroid"
            || (info.relativeBundlePath as NSString).deletingPathExtension == "com.jonny.zcdroid"
    }

    /// The Android app in front decides for the core
    /// guest; its settings page follows no app, so the
    /// screen sleeps there.
    private static func apkKeepsAwake() -> Bool {
        guard let bundleID = LCUtils.appGroupUserDefault.string(forKey: "zc.zcdroid.lastAPKBundleID") else {
            return false
        }
        let model = DataManager.shared.model
        let app = (model.apps + model.hiddenApps).first {
            $0.appInfo.bundleIdentifier() == bundleID
        }
        return app?.appInfo.zcKeepScreenAwake ?? false
    }
}
