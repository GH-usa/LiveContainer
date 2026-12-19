//
//  HomePresentations.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UniformTypeIdentifiers

/// What opens over the Home Screen: Settings and an app's settings, the
/// question before an app is deleted, the install link question, Files, and
/// Add to Home Screen's sheet, from an app's long-press menu.
/// The Home Screen view applies it once, through `homePresentations(zoomNamespace:)`.
struct HomePresentations: ViewModifier {
    /// The namespace Settings and app settings zoom out of icons in.
    let zoomNamespace: Namespace.ID

    @Environment(HomeScreenModel.self) private var model
    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        @Bindable var model = model

        content
            .modifier(HomeScreenPresentation(model: model, zoomNamespace: zoomNamespace))
            .alert(
                model.removalTitle,
                isPresented: Binding<Bool>.isPresented(for: $model.pendingRemoval),
                presenting: model.pendingRemoval
            ) { app in
                HomeRemovalActions(app: app)
            } message: { app in
                if !app.uiContainers.isEmpty {
                    Text("zc.home.deleteKeepDataMessage".loc)
                }
                if app.uiIsAPKApp, APKRuntimeSupport.huskEntryHasUserData(for: app, in: model.sharedModel) {
                    Text("zc.apk.deleteKeepsHuskData".loc)
                }
            }
            .alert(
                "zc.zcdroid.promptTitle".loc,
                isPresented: Binding<Bool>.isPresented(for: $model.apkAppMissingRuntime),
                presenting: model.apkAppMissingRuntime
            ) { app in
                Button(ZCDroidCoreManager.shared.coreInstalled ? "zc.zcdroid.enableAndOpen".loc : "zc.zcdroid.downloadCore".loc) {
                    model.openWithZCDroid(app)
                }
                Button("lc.common.cancel".loc, role: .cancel) { }
            } message: { _ in
                Text("zc.zcdroid.promptMessage".loc)
            }
            .sheet(
                isPresented: Binding<Bool>.isPresented(for: $model.zcdroidInstallApp)
            ) {
                if let app = model.zcdroidInstallApp {
                    ZCDroidInstallProgressView(appName: app.displayName) {
                        model.cancelZCDroidInstall()
                    }
                }
            }
            .sheet(isPresented: $model.isCustomizing) {
                HomeCustomizeSheet()
            }
            .sheet(isPresented: $model.isAddingMultitaskApp) {
                HomeAddAppSheet()
            }
            .alert("lc.appList.installFromUrl".loc, isPresented: $model.isEnteringInstallURL) {
                TextField(text: $model.installURL, prompt: Text(verbatim: "https://")) {
                    Text("lc.appList.installFromUrl".loc)
                }
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button("lc.common.install".loc, action: model.installFromEnteredURL)
                Button("lc.common.cancel".loc, role: .cancel) { }
            }
            .betterFileImporter(
                isPresented: $model.isChoosingIPA,
                types: [.ipa, .tipa, .apk],
                multiple: false,
                callback: model.installPickedFiles,
                onDismiss: model.filePickerDidClose
            )
            .wallpaperPicker(isPresented: $model.isChoosingWallpaper)
            .fileImporter(
                isPresented: $model.isImportingTendies,
                allowedContentTypes: [UTType(filenameExtension: "tendies") ?? .zip, .zip]
            ) { result in
                switch result {
                case .success(let url):
                    importTendiesPackage(at: url)
                case .failure(let error):
                    model.tendiesFailure = error.localizedDescription
                }
            }
            .alert(
                "zc.wallpaper.failedTitle".loc,
                isPresented: Binding<Bool>.isPresented(for: $model.tendiesFailure),
                presenting: model.tendiesFailure
            ) { _ in
                Button("lc.common.ok".loc) { }
            } message: { failure in
                Text(failure)
            }
            .alert("zc.home.ssMenu.installLink".loc, isPresented: $model.isEnteringSideStoreURL) {
                TextField(text: $model.sideStoreInstallURL, prompt: Text(verbatim: "https://")) {
                    Text("zc.home.ssMenu.installLink".loc)
                }
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button("lc.common.install".loc, action: model.installSideStoreFromEnteredURL)
                Button("lc.common.cancel".loc, role: .cancel) { }
            }
            .betterFileImporter(
                isPresented: $model.isChoosingSideStoreIPA,
                types: [.ipa, .tipa, .apk],
                multiple: false,
                callback: model.installPickedFileInSideStore,
                onDismiss: { model.isChoosingSideStoreIPA = false }
            )
            .appShortcutPresenter($model.shortcutRequest)
    }

    /// Imports the tendies package picked in Files and makes it the
    /// wallpaper, as Settings > Wallpaper's import does.
    private func importTendiesPackage(at url: URL) {
        Task {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let package = try await Task.detached(priority: .userInitiated) {
                    try TendiesStore.import(from: url)
                }.value
                try await wallpaper.setTendies(package)
            } catch {
                model.tendiesFailure = error.localizedDescription
            }
        }
    }
}

extension View {
    /// Lets the Home Screen open its screens and questions over this view.
    /// Apply it once, to the Home Screen view.
    func homePresentations(zoomNamespace: Namespace.ID) -> some View {
        modifier(HomePresentations(zoomNamespace: zoomNamespace))
    }
}
