//
//  HomeScreenModel+Organize.swift
//  LiveContainerSwiftUI
//

import Foundation

extension HomeScreenModel {
    /// Tidies the desktop (2.0.0.50, DeskTidy host
    /// protocol v1): iOS apps first, sorted by name
    /// from the first page's first cell on, Android
    /// apps after them by name. The dock is untouched,
    /// folder icons keep their places and their
    /// contents are untouched, and Settings and
    /// SideStore keep the places they hold on the
    /// pages. Returns how many icons changed place.
    @discardableResult
    func organizeDesktop() -> Int {
        let flat = layout.pages.flatMap { $0 }
        guard !flat.isEmpty else {
            return 0
        }

        var iosApps: [(name: String, tiebreak: String, item: HomeItem)] = []
        var androidApps: [(name: String, tiebreak: String, item: HomeItem)] = []
        var pinnedPlaces: [(index: Int, item: HomeItem)] = []
        for (index, item) in flat.enumerated() {
            switch item {
            case .settings, .sidestore, .folder:
                pinnedPlaces.append((index, item))
            case .app(let key):
                guard let app = apps[key] else {
                    iosApps.append((key, key, item))
                    continue
                }
                if app.uiIsAPKApp {
                    androidApps.append((app.displayName, key, item))
                } else {
                    iosApps.append((app.displayName, key, item))
                }
            }
        }

        let byName: ((name: String, tiebreak: String, item: HomeItem), (name: String, tiebreak: String, item: HomeItem)) -> Bool = { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return first.tiebreak.localizedStandardCompare(second.tiebreak) == .orderedAscending
        }
        var ordered = (iosApps.sorted(by: byName) + androidApps.sorted(by: byName)).map(\.item)
        // Folders, Settings and SideStore stay where
        // they sit: their places go back in at the
        // same spots in the flattened order.
        for place in pinnedPlaces {
            ordered.insert(place.item, at: min(place.index, ordered.count))
        }

        var organized = layout
        organized.pages = [[]]
        for item in ordered {
            organized.append(item)
        }
        organized.removeEmptyPages()

        let moved = zip(flat, organized.pages.flatMap { $0 }).count { $0 != $1 }
        layout = organized
        page = min(max(page ?? 0, 0), organized.pages.count - 1)
        HomeLayoutStorage.save(organized)
        DesktopSnapshot.capture(page: page, wallpaperID: nil, force: true)
        LCUtils.zcLog("[ZC] desktop organized: \(ordered.count) icons, \(moved) moved")
        return moved
    }
}
