//
//  ShortcutAppInfo.swift
//  LiveContainerSwiftUI
//
//  A built-in shortcut on the Home Screen is an LCAppInfo like
//  any other app: its folder holds a synthesized Info.plist
//  naming the target app, the target's official icon, and the
//  marks that say which app outside zContainer it opens, kept
//  in LCAppInfo.plist with the rest of the app's settings.
//  Tapping it opens that app; it never runs as a guest.
//

import Foundation

/// One built-in shortcut: the app it opens, and how.
struct ShortcutDefinition {
    /// The shortcut's own id, kept in its settings.
    let id: String
    /// The name on its icon.
    let displayName: String
    /// The bundle ID of the app it opens.
    let targetBundleID: String
    /// The URL scheme of the app it opens, the way back when
    /// opening it by bundle ID fails.
    let scheme: String
    /// Its icon in the app bundle, the target's official
    /// artwork at 180 pixels.
    let iconResource: String
    /// Its dark icon in the app bundle, when IconServices'
    /// own dark drawing of the official artwork doesn't
    /// darken it (2.0.0.23): Muse's white artwork stays
    /// white under that drawing, so its dark version is
    /// carried. AltStore's and WeChat's darken correctly
    /// and carry none.
    var darkIconResource: String? = nil

    /// The shortcut's own bundle ID, which names its folder.
    var bundleID: String {
        "app.reiko.zcontainer.shortcut.\(id)"
    }

    /// The shortcuts earlier builds seeded: AltStore, Muse
    /// and WeChat. None is made any more (2.0.0.100); the
    /// definitions stay so ones still installed keep
    /// opening their app and showing their icon.
    static let all: [ShortcutDefinition] = [
        ShortcutDefinition(
            id: "altstore",
            displayName: "AltStore",
            targetBundleID: "com.rileytestut.AltStore",
            scheme: "altstore-classic",
            iconResource: "shortcut-altstore"
        ),
        ShortcutDefinition(
            id: "muse",
            displayName: "Muse",
            targetBundleID: "com.facebook.hatch",
            scheme: "hatch",
            iconResource: "shortcut-muse",
            darkIconResource: "shortcut-muse-dark"
        ),
        ShortcutDefinition(
            id: "wechat",
            displayName: "微信",
            targetBundleID: "com.tencent.xin",
            scheme: "weixin",
            iconResource: "shortcut-wechat"
        ),
    ]

    /// The shortcut with this id, or nil.
    static func named(_ id: String?) -> ShortcutDefinition? {
        all.first { $0.id == id }
    }
}

extension LCAppInfo {
    /// Whether this app is a built-in shortcut, opened as the
    /// app outside zContainer it names rather than run as a
    /// guest.
    var isShortcutApp: Bool {
        get { (info()["isShortcutApp"] as? NSNumber)?.boolValue ?? false }
        set {
            info()["isShortcutApp"] = newValue
            save()
        }
    }

    /// Which built-in shortcut this app is.
    var shortcutID: String? {
        get { info()["shortcutID"] as? String }
        set {
            info()["shortcutID"] = newValue
            save()
        }
    }

    /// The shortcut this app is, when it is one.
    var shortcutDefinition: ShortcutDefinition? {
        isShortcutApp ? ShortcutDefinition.named(shortcutID) : nil
    }
}

extension LCAppModel {
    /// Whether this app is a built-in shortcut.
    var uiIsShortcutApp: Bool {
        appInfo.isShortcutApp
    }
}
