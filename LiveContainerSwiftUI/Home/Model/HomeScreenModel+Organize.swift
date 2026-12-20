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
            case .settings, .sidestore, .folder, .widget:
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

    // MARK: Desktop interface (2.0.0.51, protocol v2)
    //
    // The generic interface DeskTidy organizes through:
    // the host reports the apps and the layout, and
    // applies a whole layout the organizer worked out.
    // Folder creation and member moves are layout
    // changes, so they ride the same apply. All the
    // organizing rules live in DeskTidy; the host only
    // validates — every shown app exactly once,
    // Settings and SideStore preserved, no folder in
    // a folder — and refuses a layout that fails,
    // leaving the desktop as it was.

    /// The apps and layout as the interface reports
    /// them: each app's key, name, bundle ID, whether
    /// it is an Android app, when it was installed and
    /// last launched, its launch count and its App
    /// Store category where its bundle declares one,
    /// beside the layout in saved item ids.
    func desktopInterfaceSnapshot() -> [String: Any] {
        let counts = AppLaunchCounts.all
        let appList: [[String: Any]] = apps
            .map { key, app in
                var entry: [String: Any] = [
                    "key": key,
                    "name": app.displayName,
                    "bundleId": app.bundleIdentifier,
                    "isAndroid": app.uiIsAPKApp,
                    "launchCount": counts[key] ?? 0,
                ]
                entry["installedAt"] = app.appInfo.installationDate?.timeIntervalSince1970 ?? NSNull()
                entry["lastLaunchedAt"] = app.appInfo.lastLaunched?.timeIntervalSince1970 ?? NSNull()
                entry["category"] = categoryType(of: app) ?? NSNull()
                return entry
            }
            .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        var folders: [String: Any] = [:]
        for (id, folder) in layout.folders {
            folders[id] = ["name": folder.name, "items": folder.items.map(\.id)]
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return [
            "hostVersion": version,
            "apps": appList,
            "layout": [
                "pages": layout.pages.map { $0.map(\.id) },
                "dock": layout.dock.map(\.id),
                "folders": folders,
            ],
        ]
    }

    /// The App Store category an app's bundle declares
    /// (`LSApplicationCategoryType`), or nil. Android
    /// apps declare none here; the organizer reads
    /// their names and packages instead.
    private func categoryType(of app: LCAppModel) -> String? {
        guard !app.uiIsAPKApp, let bundlePath = app.appInfo.bundlePath() else {
            return nil
        }
        let plist = URL(fileURLWithPath: bundlePath).appending(path: "Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return info["LSApplicationCategoryType"] as? String
    }

    /// Applies a whole layout from the organizer:
    /// pages and folders as saved item ids, the dock
    /// kept as it is. Returns whether it applied and
    /// the message to answer with. A layout that
    /// drops, repeats or invents an app, loses
    /// Settings or SideStore, nests a folder or
    /// leaves one empty or unreferenced is refused
    /// whole. Pages that overflow spill forward, as
    /// they do for any other layout change.
    func applyDesktopLayout(pages pageIDs: [[String]], folders folderData: [String: (name: String, items: [String])]) -> (ok: Bool, message: String) {
        guard drag == nil else {
            return (false, "桌面正在拖动图标，稍后再试")
        }
        func refuse(_ reason: String) -> (Bool, String) {
            LCUtils.zcLog("[ZC] desktop layout refused: \(reason)")
            return (false, "整理失败：\(reason)")
        }

        var pages: [[HomeItem]] = []
        for ids in pageIDs {
            var page: [HomeItem] = []
            for id in ids {
                guard let item = HomeItem(id: id) else {
                    return refuse("布局里有不认识的图标")
                }
                page.append(item)
            }
            pages.append(page)
        }
        var folders: [String: HomeFolder] = [:]
        for (id, data) in folderData {
            guard !data.items.isEmpty else {
                return refuse("文件夹不能为空")
            }
            var items: [HomeItem] = []
            for itemID in data.items {
                guard let item = HomeItem(id: itemID), case .app = item else {
                    return refuse("文件夹里只能放应用")
                }
                items.append(item)
            }
            folders[id] = HomeFolder(name: data.name, items: items)
        }

        // Every shown app exactly once across pages,
        // folders and the dock the layout keeps.
        var placedApps: [String: Int] = [:]
        var settingsCount = 0
        var sidestoreCount = 0
        var placedWidgets: [String: Int] = [:]
        var referencedFolders: Set<String> = []
        func account(_ item: HomeItem) {
            switch item {
            case .app(let key):
                placedApps[key, default: 0] += 1
            case .settings:
                settingsCount += 1
            case .sidestore:
                sidestoreCount += 1
            case .folder(let id):
                referencedFolders.insert(id)
            case .widget(let id):
                placedWidgets[id, default: 0] += 1
            }
        }
        for page in pages {
            page.forEach(account)
        }
        for folder in folders.values {
            folder.items.forEach(account)
        }
        layout.dock.forEach(account)

        let shownApps = Set(apps.keys)
        guard Set(placedApps.keys) == shownApps, placedApps.values.allSatisfy({ $0 == 1 }) else {
            return refuse("应用对不上（少了或重复了）")
        }
        guard settingsCount == 1 else {
            return refuse("设置图标对不上")
        }
        let hadSideStore = layout.slot(of: .sidestore) != nil
        guard sidestoreCount == (hadSideStore ? 1 : 0) else {
            return refuse("SideStore 图标对不上")
        }
        guard referencedFolders == Set(folders.keys) else {
            return refuse("文件夹对不上")
        }
        // Widgets are the person's to add and remove on
        // the desktop itself; an applied layout keeps
        // exactly the ones already there (2.0.0.51).
        var currentWidgets: [String: Int] = [:]
        for item in layout.pages.flatMap({ $0 }) + layout.dock {
            if case .widget(let id) = item {
                currentWidgets[id, default: 0] += 1
            }
        }
        guard placedWidgets == currentWidgets else {
            return refuse("小组件对不上")
        }

        var organized = layout
        organized.pages = pages.isEmpty ? [[]] : pages
        organized.folders = folders
        // Pages that overflow spill their last icons
        // forward, as reconcile does for a layout
        // saved by a screen of another size.
        var page = 0
        while page < organized.pages.count {
            while !organized.fits(organized.pages[page]), organized.pages[page].count > 1 {
                let overflow = organized.pages[page].removeLast()
                if page + 1 == organized.pages.count {
                    organized.pages.append([])
                }
                organized.pages[page + 1].insert(overflow, at: 0)
            }
            page += 1
        }
        organized.removeEmptyPages()

        let before = layout.pages.flatMap { $0 }
        let after = organized.pages.flatMap { $0 }
        var moved = zip(before, after).count { $0 != $1 } + abs(before.count - after.count)
        for key in shownApps where layout.slot(of: .app(key))?.folder != organized.slot(of: .app(key))?.folder {
            moved += 1
        }

        layout = organized
        self.page = min(max(self.page ?? 0, 0), organized.pages.count - 1)
        HomeLayoutStorage.save(organized)
        DesktopSnapshot.capture(page: self.page, wallpaperID: nil, force: true)
        LCUtils.zcLog("[ZC] desktop layout applied: \(after.count) page icons, \(folders.count) folders, \(moved) moved")
        return (true, moved > 0 ? "整理完成，\(moved) 个图标已归位" : "已经是整理好的顺序")
    }
}
