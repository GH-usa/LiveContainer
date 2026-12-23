//
//  HomeScreenModel+Reset.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > General > Reset > Reset Home Screen Layout.
extension HomeScreenModel {
    /// Lays the Home Screen out again the way a first launch
    /// does: Settings in the dock with the built-in shortcuts
    /// that remain, and everything else on the pages sorted
    /// by name. The first page shows when it's done.
    func resetLayout() {
        if isEditing {
            endEditing()
        }
        let fresh = HomeLayout.firstLaunch(apps: sharedModel.apps)
        // The folders go, so an open one's state goes too, as Settings may
        // have been opened from one.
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
        // dock keeps its fixed Settings/SideStore/
        // Muse/WeChat order. Log the laid-out order
        // so a reset can be checked against the log.
        let names = fresh.pages.flatMap { $0 }.map { item -> String in
            if case .app(let key) = item {
                return apps[key]?.displayName ?? key
            }
            return "\(item)"
        }
        LCUtils.zcLog("[ZC] desktop reset, pages sorted by name: \(names.joined(separator: ", "))")
    }

    /// Restore Home Screen (2.0.0.26): the built-in
    /// shortcuts that were removed come back, then the
    /// layout is laid out again as a first launch does.
    /// The wallpaper goes back to the halo in the view,
    /// which owns the WallpaperStore.
    func restoreDesktop() {
        let made = ShortcutSeeder.reseedMissing()
        for definition in made {
            let folder = LCPath.bundlePath.appending(path: "\(definition.bundleID).app", directoryHint: .isDirectory)
            guard let info = LCAppInfo(bundlePath: folder.path) else {
                continue
            }
            info.relativeBundlePath = folder.lastPathComponent
            let model = LCAppModel(appInfo: info, delegate: coordinator)
            if !sharedModel.apps.contains(model) {
                sharedModel.apps.append(model)
            }
        }
        if !made.isEmpty {
            coordinator.refreshGuestURLSchemes()
        }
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
