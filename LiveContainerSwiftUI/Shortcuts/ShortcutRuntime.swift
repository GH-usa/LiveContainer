//
//  ShortcutRuntime.swift
//  LiveContainerSwiftUI
//
//  Opening a built-in shortcut: the app it names opens
//  outside zContainer, by bundle ID first and by its URL
//  scheme when that fails. An app that isn't installed
//  says so instead of failing silently.
//

import Foundation
import UIKit

extension AppLaunchCoordinator {
    /// Opens the app a shortcut names. The caller has already
    /// asked Face ID when the shortcut is locked. Returns
    /// whether the app opened.
    func openShortcutApp(_ app: LCAppModel) async -> Bool {
        guard let definition = app.appInfo.shortcutDefinition else {
            return false
        }
        LCUtils.zcLog("[ZC] shortcut open \(definition.id)")
        let openedByBundleID = await withCheckedContinuation { continuation in
            ZCShortcutOpen.openApplication(withBundleIdentifier: definition.targetBundleID) { success in
                continuation.resume(returning: success)
            }
        }
        if openedByBundleID {
            return true
        }
        if let url = URL(string: "\(definition.scheme)://"),
           await UIApplication.shared.open(url) {
            return true
        }
        LCUtils.zcLog("[ZC] shortcut target missing \(definition.id)")
        errorMessage = "zc.shortcut.notInstalled %@".localizeWithFormat(definition.displayName)
        return false
    }
}

/// Whether the app a shortcut names is installed, for its
/// settings page: by bundle ID, or by its URL scheme when
/// the bundle check can't see it.
func shortcutTargetIsInstalled(_ definition: ShortcutDefinition) -> Bool {
    if ZCShortcutOpen.isApplicationInstalled(withBundleIdentifier: definition.targetBundleID) {
        return true
    }
    guard let url = URL(string: "\(definition.scheme)://") else {
        return false
    }
    return UIApplication.shared.canOpenURL(url)
}
