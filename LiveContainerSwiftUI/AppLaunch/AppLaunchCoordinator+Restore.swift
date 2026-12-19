//
//  AppLaunchCoordinator+Restore.swift
//  LiveContainerSwiftUI
//
//  Restore zContainer (2.0.0.26), Settings > General >
//  Restore: every guest app and its data is deleted and
//  third-party modules are removed, the way a fresh
//  install starts. What stays is whitelisted by name:
//  TweakLoader in Tweaks, the ZCModules data zContainer's
//  built-in pieces keep (the StikJIT payload and its
//  data, the 汉化词表， module settings), the built-in
//  SideStore container (Documents/SideStore, so renewal
//  keeps working), and the logs. Deletion only ever
//  walks Applications, Data and Tweaks — the SideStore
//  container and ZCModules are never in the deletion
//  set.
//

import Foundation

extension AppLaunchCoordinator {
    /// The module files Restore keeps in Tweaks: the
    /// loader third-party modules run through. The
    /// built-in translator payload ships in the bundle
    /// and the StikJIT payload lives under ZCModules
    /// (2.0.0.29), so neither stands in Tweaks to keep.
    private static let restoreKeptModules: Set<String> = [
        "TweakLoader.dylib",
    ]

    /// Deletes every guest app with its data and every
    /// third-party module, then sweeps the orphans they
    /// leave. Windows close first, so nothing runs from
    /// the files being deleted. Returns the counts
    /// removed, for the log and the settings page.
    func restoreZContainerData() async -> (apps: Int, modules: Int) {
        if #available(iOS 16.0, *) {
            MultitaskDockManager.shared.closeAllWindows()
        }
        // The core guest is deleted with the other guests;
        // ZCDroid goes back to its fresh-install state:
        // off, no core, no placeholder until enabled.
        ZCDroidCoreManager.shared.cancelDownload()
        ZCDroidCoreManager.shared.setEnabled(false)

        let guests = sharedModel.apps + sharedModel.hiddenApps
        var removedApps = 0
        for app in guests {
            await uninstall(app, deletingData: true)
            removedApps += 1
        }

        let fm = FileManager.default
        let isPrimary = sharedModel.multiLCStatus != 2

        // Orphan bundles and containers the model no longer
        // knew about. The app group's copies go only from
        // the primary zContainer, as with shared installs.
        var bundleRoots = [LCPath.bundlePath]
        var dataRoots = [LCPath.dataPath, LCPath.appGroupPath]
        if isPrimary, LCPath.lcGroupDocPath != LCPath.docPath {
            bundleRoots.append(LCPath.lcGroupBundlePath)
            dataRoots.append(LCPath.lcGroupDataPath)
            dataRoots.append(LCPath.lcGroupAppGroupPath)
        }
        for root in bundleRoots {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                try? fm.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
            }
        }
        for root in dataRoots {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                // An orphan container's keychain items go
                // with it, as an uninstall's do.
                LCUtils.removeAppKeychain(dataUUID: name)
                try? fm.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
            }
        }
        sharedModel.appDataFolderNames = []

        // Modules: TweakLoader stays, everything else in
        // Tweaks goes — third-party modules and the
        // per-app folders alike.
        var tweakRoots = [LCPath.tweakPath]
        if isPrimary, LCPath.lcGroupTweakPath.standardizedFileURL != LCPath.tweakPath.standardizedFileURL {
            tweakRoots.append(LCPath.lcGroupTweakPath)
        }
        var removedModules = 0
        for root in tweakRoots {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                if Self.restoreKeptModules.contains(name) {
                    continue
                }
                try? fm.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
                removedModules += 1
            }
        }
        // The folder-name list the settings read follows
        // what is actually there now.
        sharedModel.tweakFolderNames = ((try? fm.contentsOfDirectory(atPath: LCPath.tweakPath.path)) ?? [])
            .filter { name in
                var isDirectory: ObjCBool = false
                fm.fileExists(atPath: LCPath.tweakPath.appending(path: name, directoryHint: .isDirectory).path, isDirectory: &isDirectory)
                return isDirectory.boolValue
            }
            .map { $0.hasSuffix(".disabled") ? String($0.dropLast(".disabled".count)) : $0 }

        // ZCModules keeps zContainer's own module data;
        // anything else that found its way in goes.
        let keptZCModules: Set<String> = ["StikJIT", "SideStoreTranslator", "Settings"]
        for name in (try? fm.contentsOfDirectory(atPath: LCPath.zcModulesPath.path)) ?? [] {
            if keptZCModules.contains(name) {
                continue
            }
            try? fm.removeItem(at: LCPath.zcModulesPath.appending(path: name, directoryHint: .isDirectory))
        }

        ZCDroidCoreManager.shared.refreshState()
        refreshGuestURLSchemes()
        onAppsChanged()
        LCUtils.zcLog("[ZC] restore zContainer removed apps=\(removedApps) modules=\(removedModules)")
        return (removedApps, removedModules)
    }
}
