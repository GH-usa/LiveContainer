//
//  AppLaunchCounts.swift
//  LiveContainerSwiftUI
//
//  How many times each app has been launched, by
//  its Home Screen key, for the desktop interface
//  DeskTidy reads (2.0.0.51). Counting starts with
//  this build; apps never launched since read as
//  zero, and the organizer falls back to the last
//  launch time, which older builds already kept.
//

import Foundation

enum AppLaunchCounts {
    private static let storageKey = "ZCAppLaunchCounts"

    /// Every count, by Home Screen key.
    static var all: [String: Int] {
        LCUtils.appGroupUserDefault.dictionary(forKey: storageKey) as? [String: Int] ?? [:]
    }

    /// One app's launch count.
    static func count(for homeKey: String) -> Int {
        all[homeKey] ?? 0
    }

    /// Notes one more launch of an app.
    static func recordLaunch(homeKey: String?) {
        guard let homeKey, !homeKey.isEmpty else {
            return
        }
        var counts = all
        counts[homeKey, default: 0] += 1
        LCUtils.appGroupUserDefault.set(counts, forKey: storageKey)
    }
}
