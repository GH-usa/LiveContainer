//
//  AppLaunchCoordinator+GuestURLSchemes.swift
//  LiveContainerSwiftUI
//

import Foundation

/// The URL schemes of the apps on the Home Screen, which the guest hook reads
/// (`LCGuestURLSchemes`) to send links for them back to zContainer.
extension AppLaunchCoordinator {
    /// Writes the schemes down again from the apps on the Home Screen, the way
    /// launch does, after an app is installed, replaced, removed, hidden or
    /// shown. Hidden apps' schemes don't count. A secondary zContainer leaves
    /// the list to the primary one.
    func refreshGuestURLSchemes() {
        guard sharedModel.multiLCStatus != 2 else {
            return
        }
        var schemes = Set<String>()
        for app in sharedModel.apps {
            schemes.formUnion(app.appInfo.urlSchemes() as? [String] ?? [])
        }
        UserDefaults.lcShared().set(Array(schemes), forKey: "LCGuestURLSchemes")
        // The share extension's launcher finds the app
        // to open for a guest scheme through
        // LCBundleID.<scheme> (2.0.0.58): every guest
        // scheme names this host, which then routes
        // the URL to the guest that declares it.
        // Without the record, a guest extension
        // opening its own scheme (FluxGo's
        // fluxgo://) launched nothing.
        if let hostID = Bundle.main.bundleIdentifier {
            for scheme in schemes {
                LCUtils.appGroupUserDefault.set(hostID, forKey: "LCBundleID.\(scheme.lowercased())")
            }
        }
    }
}
