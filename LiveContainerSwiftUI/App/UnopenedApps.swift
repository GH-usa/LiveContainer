//
//  UnopenedApps.swift
//  LiveContainerSwiftUI
//
//  The apps installed or updated since they were
//  last opened (2.0.0.52): their Home Screen names
//  wear iOS's small dot — blue for an iOS app,
//  Android green for an APK — until the app opens
//  once. Installing or updating marks an app;
//  opening it clears the mark. Apps already
//  installed when this arrived carry no mark.
//

import Foundation
import Observation

@Observable
@MainActor
final class UnopenedApps {
    static let shared = UnopenedApps()

    /// The Home Screen keys of the marked apps.
    private(set) var keys: Set<String> {
        didSet {
            LCUtils.appGroupUserDefault.set(Array(keys), forKey: "ZCUnopenedApps")
        }
    }

    private init() {
        keys = Set(LCUtils.appGroupUserDefault.stringArray(forKey: "ZCUnopenedApps") ?? [])
    }

    /// Whether this app wears the dot.
    func isUnopened(_ app: LCAppModel) -> Bool {
        guard let key = app.homeKey else {
            return false
        }
        return keys.contains(key)
    }

    /// Marks an app just installed or updated.
    func mark(_ app: LCAppModel) {
        guard let key = app.homeKey else {
            return
        }
        keys.insert(key)
    }

    /// Clears an app's mark as it opens.
    func clear(_ app: LCAppModel) {
        guard let key = app.homeKey else {
            return
        }
        keys.remove(key)
    }
}
