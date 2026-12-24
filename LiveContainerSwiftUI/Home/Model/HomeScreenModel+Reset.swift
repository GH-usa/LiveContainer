//
//  HomeScreenModel+Reset.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > General > Reset > Reset Home Screen Layout.
extension HomeScreenModel {
    /// Lays the Home Screen out again the way a first launch
    /// does (2.0.0.100): the standalone build docks Settings
    /// and the box, the combined build SideStore, Settings
    /// and the box, and every app is on the pages sorted by
    /// name. The first page shows when it's done.
    func resetLayout() {
        if isEditing {
            endEditing()
        }
        let fresh = HomeLayout.firstLaunch(apps: sharedModel.apps)
        // The folders go, so an open one's state goes too, as Settings or
        // the box may have been opened from one.
        openFolderID = nil
        isFolderShown = false
        isFolderSettled = false
        isFolderLetOut = false
        isEditingFolderName = false
        folderPage = 0
        layout = fresh
        page = 0
        HomeLayoutStorage.save(fresh)
        // The pages are sorted by name (2.0.0.91,
        // Jonny: 还原桌面时桌面图标按名称排序); the
        // dock is the first-launch one (2.0.0.100).
        // Log the laid-out order so a reset can be
        // checked against the log.
        let names = fresh.pages.flatMap { $0 }.map { item -> String in
            if case .app(let key) = item {
                return apps[key]?.displayName ?? key
            }
            return "\(item)"
        }
        LCUtils.zcLog("[ZC] desktop reset, pages sorted by name: \(names.joined(separator: ", "))")
    }

    /// Restore Home Screen (2.0.0.26): the layout is laid
    /// out again as a first launch does. The AltStore,
    /// Muse and WeChat shortcuts are not seeded again
    /// (2.0.0.100) — ones still installed sort onto the
    /// pages like any app, and removed ones stay removed.
    /// The wallpaper goes back to the halo in the view,
    /// which owns the WallpaperStore.
    func restoreDesktop() {
        resetLayout()
    }

    /// Restore zContainer (2.0.0.26): every guest app and
    /// its data goes, third-party modules go, and the
    /// desktop is restored. zContainer's built-in pieces
    /// (the translator payload in the bundle, the StikJIT
    /// payload under ZCModules),
    /// the built-in SideStore container and ZCModules data
    /// stay, so renewal keeps working. Returns what was
    /// removed, for the log.
    func restoreZContainer() async -> (apps: Int, modules: Int) {
        let removed = await coordinator.restoreZContainerData()
        restoreDesktop()
        return removed
    }
}
