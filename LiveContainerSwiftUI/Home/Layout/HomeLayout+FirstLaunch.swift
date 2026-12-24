//
//  HomeLayout+FirstLaunch.swift
//  LiveContainerSwiftUI
//

import Foundation

extension HomeLayout {
    /// The layout the Home Screen starts with when none is saved, and
    /// the one Reset Home Screen Layout lays out again (2.0.0.100):
    /// the standalone build docks Settings and the box, the combined
    /// build docks SideStore, Settings and the box, and every app is
    /// on the pages sorted by name. No AltStore, Muse or WeChat
    /// shortcut is seeded any more; ones an earlier build seeded are
    /// apps like any other here and sort onto the pages.
    @MainActor
    static func firstLaunch(apps: [LCAppModel]) -> HomeLayout {
        let dock: [HomeItem] = ZCSideStoreSupport.isAvailable
            ? [.sidestore, .settings, .sourcebox]
            : [.settings, .sourcebox]
        var layout = HomeLayout(dock: dock)

        // The pages hold the apps sorted by name the way iOS
        // sorts: localized, so Chinese names order by their
        // pinyin reading. The key breaks a tie between apps
        // that share a name, so the order is steady.
        var pageItems: [(name: String, tiebreak: String, item: HomeItem)] = []
        var seenKeys = Set<String>()
        for app in apps {
            // The box guest stands behind its dock
            // alias, never as its own page icon too
            // (2.0.0.114).
            guard !BundledSourceBox.isGuest(app),
                  let key = app.homeKey, seenKeys.insert(key).inserted else {
                continue
            }
            pageItems.append((app.displayName, key, .app(key)))
        }
        pageItems.sort { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return first.tiebreak.localizedStandardCompare(second.tiebreak) == .orderedAscending
        }
        for entry in pageItems {
            layout.append(entry.item)
        }
        return layout
    }
}
