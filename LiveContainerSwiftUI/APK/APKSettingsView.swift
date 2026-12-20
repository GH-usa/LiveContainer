//
//  APKSettingsView.swift
//  LiveContainerSwiftUI
//
//  An APK app's settings page, in place of a guest's: what
//  the app is, the ZCDroid core that runs it, its data,
//  and removing it. The signing and tweak rows a guest's
//  page has don't apply to an APK.
//

import SwiftUI

struct APKSettingsView: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var zcdroid = ZCDroidCoreManager.shared

    @Environment(HomeScreenModel.self) private var home
    @Environment(\.dismiss) private var dismiss

    @State private var dataSize: String = "—"
    @State private var cacheSize: String = "—"
    @State private var isConfirmingClearData = false

    var body: some View {
        Form {
            SettingsPageHeader(app: model)

            Section {
                row("zc.apk.package".loc, value: model.appInfo.apkPackage ?? model.bundleIdentifier)
                row("zc.apk.version".loc, value: model.appInfo.version() ?? "—")
                row("zc.apk.size".loc, value: apkSize)
                row("zc.apk.dataSize".loc, value: dataSize)
            }

            Section {
                row("zc.zcdroid.coreVersion".loc, value: zcdroid.coreVersion ?? "zc.zcdroid.notInstalled".loc)
                Button("zc.zcdroid.openSettings".loc, systemImage: "gearshape") {
                    home.openZCDroidSettings()
                }
                Button("zc.apk.open".loc, systemImage: "play.fill") {
                    // Close the screen over the desktop
                    // first (2.0.0.29): dismiss() only
                    // popped this page, leaving Settings
                    // covering the desktop while the core
                    // window opened behind it.
                    home.presentedScreen = nil
                    home.launch(model, from: model.homeKey.map(HomeItem.app))
                }
            } footer: {
                Text("zc.zcdroid.apkStatusFooter".loc)
            }

            // The data section, as a guest's page has it
            // (2.0.0.27): the container row opens the
            // app's data folder in Files. An APK's data
            // lives at Android/data/<package> (2.0.0.57),
            // beside the iOS containers.
            Section {
                if let dataFolder = apkDataFolder {
                    Button {
                        openDataFolder(dataFolder)
                    } label: {
                        HStack {
                            Label("lc.appBanner.openDataFolder".loc, systemImage: "folder")
                            Spacer()
                            Text(dataSize)
                                .foregroundStyle(.gray)
                        }
                    }
                } else {
                    Text("zc.apk.dataFolderUnavailable".loc)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("lc.common.data".loc)
            } footer: {
                Text("zc.apk.dataFolderFooter".loc)
            }

            Section {
                Button {
                    clearCache()
                } label: {
                    HStack {
                        Label("zc.apk.clearCache".loc, systemImage: "eraser")
                        Spacer()
                        Text(cacheSize)
                            .foregroundStyle(.gray)
                    }
                }
                Button("zc.apk.clearData".loc, systemImage: "trash", role: .destructive) {
                    isConfirmingClearData = true
                }
                Button("zc.home.removeApp".loc, systemImage: "minus.circle", role: .destructive) {
                    dismiss()
                    home.requestRemoval(of: model)
                }
            }
        }
        .onAppear {
            zcdroid.refreshState()
        }
        .task {
            dataSize = await Self.formattedDataSize(of: model)
            cacheSize = await Self.formattedCacheSize(of: model, sharedModel: home.sharedModel)
        }
        .confirmationDialog(
            "zc.apk.clearDataTitle".loc,
            isPresented: $isConfirmingClearData,
            titleVisibility: .visible
        ) {
            Button("zc.apk.clearData".loc, role: .destructive) {
                clearData()
            }
            Button("lc.common.cancel".loc, role: .cancel) { }
        } message: {
            Text("zc.apk.clearDataMessage".loc)
        }
    }

    private func row(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.gray)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private var apkSize: String {
        guard let apkFile = model.appInfo.apkFileURL,
              let size = (try? FileManager.default.attributesOfItem(atPath: apkFile.path))?[.size] as? Int64 else {
            return "—"
        }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    /// Every folder this app's Android data may sit in
    /// (2.0.0.57), newest layout first: Android/data/
    /// <package>/data, the pre-.57 in-container folder, and
    /// the pre-.25 legacy one. Clear-data and the cache
    /// sweep cover all three, so no layout leaves data
    /// behind; the folder row opens the first that
    /// exists, or the new one for an app that hasn't
    /// run yet. Empty while no core guest is installed
    /// to anchor the paths.
    private var apkDataFolders: [URL] {
        guard let package = model.appInfo.apkPackage,
              let core = ZCDroidCoreManager.guestApp(in: home.sharedModel),
              let container = APKRuntimeSupport.container(of: core) else {
            return []
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        return [
            APKRuntimeSupport.androidDataDir(package: package, isShared: container.isShared),
            documents
                .appending(path: "ZCModules", directoryHint: .isDirectory)
                .appending(path: "ZCDroid", directoryHint: .isDirectory)
                .appending(path: "Apps", directoryHint: .isDirectory)
                .appending(path: package, directoryHint: .isDirectory)
                .appending(path: "data", directoryHint: .isDirectory),
            documents
                .appending(path: "ZCDroidApps", directoryHint: .isDirectory)
                .appending(path: package, directoryHint: .isDirectory)
                .appending(path: "data", directoryHint: .isDirectory),
        ]
    }

    /// The app's data folder, where the running app
    /// keeps its data (2.0.0.57: Android/data/<package>
    /// once migrated or freshly started; the old folder
    /// until its first open migrates it). Nil while no
    /// core guest is installed.
    private var apkDataFolder: URL? {
        let folders = apkDataFolders
        guard let first = folders.first else {
            return nil
        }
        return folders.first { FileManager.default.fileExists(atPath: $0.path) } ?? first
    }

    /// Opens the data folder in Files, the way a guest's
    /// container page does. The folder is made first when
    /// the app hasn't run yet, so Files has somewhere to
    /// land.
    private func openDataFolder(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let path = folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "shareddocuments://" + path) else {
            return
        }
        UIApplication.shared.open(url)
    }

    /// Empties the app's data container, keeping the
    /// container itself and its info plist, and clears the
    /// app's Android data (2.0.0.24; at Android/data/
    /// <package> since 2.0.0.57), where the running app
    /// keeps it.
    private func clearData() {
        let fm = FileManager.default
        for container in model.uiContainers {
            let url = container.containerURL
            let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            for name in names where name != "LCContainerInfo.plist" {
                try? fm.removeItem(at: url.appending(path: name, directoryHint: .isDirectory))
            }
            try? fm.createDirectory(
                at: url.appending(path: "Documents", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
        }
        if let package = model.appInfo.apkPackage {
            // All layouts (2.0.0.57): Android/data plus
            // the old in-container folders, so clearing
            // never leaves a copy behind to resurrect.
            for data in apkDataFolders {
                try? fm.removeItem(at: data)
            }
            LCUtils.zcLog("[ZC] zcdroid cleared data for \(package)")
        }
        Task {
            dataSize = await Self.formattedDataSize(of: model)
        }
    }

    /// The cache folders an APK keeps (2.0.0.29): its
    /// Android cache and code_cache under its data
    /// (Android/data/<package> since 2.0.0.57), its
    /// external cache under Shared Storage, and its iOS
    /// container's caches.
    /// Clearing empties them without touching the
    /// app's data.
    private static func cacheFolders(of model: LCAppModel, sharedModel: SharedModel) -> [URL] {
        var folders: [URL] = []
        for container in model.uiContainers {
            folders.append(container.containerURL.appending(path: "Library/Caches", directoryHint: .isDirectory))
            folders.append(container.containerURL.appending(path: "tmp", directoryHint: .isDirectory))
        }
        if let package = model.appInfo.apkPackage,
           let core = ZCDroidCoreManager.guestApp(in: sharedModel),
           let container = APKRuntimeSupport.container(of: core) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            // All layouts (2.0.0.57), as clear-data covers.
            let dataDirs = [
                APKRuntimeSupport.androidDataDir(package: package, isShared: container.isShared),
                documents
                    .appending(path: "ZCModules", directoryHint: .isDirectory)
                    .appending(path: "ZCDroid", directoryHint: .isDirectory)
                    .appending(path: "Apps", directoryHint: .isDirectory)
                    .appending(path: package, directoryHint: .isDirectory)
                    .appending(path: "data", directoryHint: .isDirectory),
                documents
                    .appending(path: "ZCDroidApps", directoryHint: .isDirectory)
                    .appending(path: package, directoryHint: .isDirectory)
                    .appending(path: "data", directoryHint: .isDirectory),
            ]
            for data in dataDirs {
                folders.append(data.appending(path: "cache", directoryHint: .isDirectory))
                folders.append(data.appending(path: "code_cache", directoryHint: .isDirectory))
            }
            folders.append(documents
                .appending(path: "Shared Storage", directoryHint: .isDirectory)
                .appending(path: "Android/data", directoryHint: .isDirectory)
                .appending(path: package, directoryHint: .isDirectory)
                .appending(path: "cache", directoryHint: .isDirectory))
        }
        return folders
    }

    /// Empties the app's cache folders, keeping the
    /// folders themselves and all of its data
    /// (2.0.0.29).
    private func clearCache() {
        let fm = FileManager.default
        for folder in Self.cacheFolders(of: model, sharedModel: home.sharedModel) {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names {
                try? fm.removeItem(at: folder.appending(path: name, directoryHint: .isDirectory))
            }
        }
        if let package = model.appInfo.apkPackage {
            LCUtils.zcLog("[ZC] zcdroid cleared cache for \(package)")
        }
        Task {
            dataSize = await Self.formattedDataSize(of: model)
            cacheSize = await Self.formattedCacheSize(of: model, sharedModel: home.sharedModel)
        }
    }

    private static func formattedCacheSize(of model: LCAppModel, sharedModel: SharedModel) async -> String {
        let urls = cacheFolders(of: model, sharedModel: sharedModel)
        let bytes = await Task.detached(priority: .utility) {
            urls.reduce(Int64(0)) { total, url in
                total + directorySize(url)
            }
        }.value
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func formattedDataSize(of model: LCAppModel) async -> String {
        let urls = model.uiContainers.map { $0.containerURL }
        let bytes = await Task.detached(priority: .utility) {
            urls.reduce(Int64(0)) { total, url in
                total + directorySize(url)
            }
        }.value
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private nonisolated static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager()
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }
}
