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
                    dismiss()
                    home.launch(model, from: model.homeKey.map(HomeItem.app))
                }
            } footer: {
                Text("zc.zcdroid.apkStatusFooter".loc)
            }

            // The data section, as a guest's page has it
            // (2.0.0.27): the container row opens the
            // app's data folder in Files. An APK's data
            // lives in the ZCDroid core's container, under
            // ZCModules/ZCDroid/Apps/<package>/data.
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

    /// The app's data folder inside the ZCDroid core's
    /// container, where the running app keeps its data.
    /// Nil while no core guest is installed to hold it.
    private var apkDataFolder: URL? {
        guard let package = model.appInfo.apkPackage,
              let core = ZCDroidCoreManager.guestApp(in: home.sharedModel),
              let container = APKRuntimeSupport.container(of: core) else {
            return nil
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        let current = documents
            .appending(path: "ZCModules", directoryHint: .isDirectory)
            .appending(path: "ZCDroid", directoryHint: .isDirectory)
            .appending(path: "Apps", directoryHint: .isDirectory)
            .appending(path: package, directoryHint: .isDirectory)
            .appending(path: "data", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: current.path) {
            return current
        }
        // Pre-.25 staging kept data under ZCDroidApps
        // until the first stage moved it.
        let legacy = documents
            .appending(path: "ZCDroidApps", directoryHint: .isDirectory)
            .appending(path: package, directoryHint: .isDirectory)
            .appending(path: "data", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : current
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
    /// app's data in the ZCDroid core (2.0.0.24), where the
    /// running app keeps it.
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
        if let package = model.appInfo.apkPackage,
           let core = ZCDroidCoreManager.guestApp(in: home.sharedModel),
           let container = APKRuntimeSupport.container(of: core) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            let dataDirs = [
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
                try? fm.removeItem(at: data)
            }
            LCUtils.zcLog("[ZC] zcdroid cleared data for \(package)")
        }
        Task {
            dataSize = await Self.formattedDataSize(of: model)
        }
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
