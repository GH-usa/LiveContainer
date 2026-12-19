//
//  HomeLayout+FirstLaunch.swift
//  LiveContainerSwiftUI
//

import Foundation

extension HomeLayout {
    /// The layout the Home Screen starts with when none is saved, and
    /// the one Reset Home Screen Layout lays out again. The dock
    /// starts with Settings and the built-in shortcuts that are
    /// still installed, in their fixed order (2.0.0.35): the
    /// combined build docks Settings, SideStore, Muse, WeChat —
    /// AltStore joins the pages; the standalone build docks
    /// Settings, AltStore, Muse, WeChat. Everything else is on
    /// the pages sorted by name.
    @MainActor
    static func firstLaunch(apps: [LCAppModel]) -> HomeLayout {
        let combined = ZCSideStoreSupport.isAvailable
        var dock: [HomeItem] = [.settings]
        if combined {
            dock.append(.sidestore)
        }
        var dockedKeys = Set<String>()
        for definition in ShortcutDefinition.dockOrder {
            if combined, definition.id == "altstore" {
                continue
            }
            guard let app = apps.first(where: { $0.appInfo.shortcutID == definition.id }),
                  let key = app.homeKey else {
                continue
            }
            dock.append(.app(key))
            dockedKeys.insert(key)
        }
        var layout = HomeLayout(dock: dock)

        // The pages hold the rest sorted by name the way iOS
        // sorts: localized, so Chinese names order by their
        // pinyin reading. The key breaks a tie between apps
        // that share a name, so the order is steady.
        var pageItems: [(name: String, tiebreak: String, item: HomeItem)] = []
        var seenKeys = dockedKeys
        for app in apps {
            guard let key = app.homeKey, seenKeys.insert(key).inserted else {
                continue
            }
            pageItems.append((app.displayName, key, .app(key)))
        }
        // SideStore is in the combined build's dock above, so
        // it never joins the pages here.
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
