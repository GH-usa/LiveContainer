//
//  SettingsAddAppRow.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UniformTypeIdentifiers

/// Settings' Add App row, under Apps. It installs an app from an IPA in Files
/// or from a link, as the Home Screen's add button does, through the same
/// install. Files and the link question open over Settings, so the Home
/// Screen never flashes in between; Settings closes once an app is on its
/// way in, so the new app shows there as it installs. Backing out of Files
/// or the link question leaves Settings open.
struct SettingsAddAppRow: View {
    @Environment(HomeScreenModel.self) private var model
    @Environment(AppLaunchCoordinator.self) private var coordinator

    /// Whether Files is open to pick an IPA to install.
    @State private var isChoosingIPA = false
    /// Whether the question asking for an install link shows.
    @State private var isEnteringInstallURL = false

    var body: some View {
        @Bindable var model = model

        Menu {
            Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus", action: addFromFiles)
            Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus", action: addFromLink)
        } label: {
            SettingsRow(title: "zc.home.addApp".loc, systemImage: "plus", color: .green)
        }
        // A menu's label takes the accent color; a Settings row's name doesn't.
        .tint(Color.primary)
        .disabled(coordinator.isInstalling)
        .betterFileImporter(
            isPresented: $isChoosingIPA,
            types: [.ipa, .tipa, .apk],
            multiple: false,
            callback: installPickedFiles,
            onDismiss: { isChoosingIPA = false }
        )
        .alert("lc.appList.installFromUrl".loc, isPresented: $isEnteringInstallURL) {
            TextField(text: $model.installURL, prompt: Text(verbatim: "https://")) {
                Text("lc.appList.installFromUrl".loc)
            }
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Button("lc.common.install".loc, action: installFromLink)
            Button("lc.common.cancel".loc, role: .cancel) { }
        }
    }

    private func addFromFiles() {
        isChoosingIPA = true
    }

    private func addFromLink() {
        model.installURL = ""
        isEnteringInstallURL = true
    }

    /// Installs the IPA picked in Files and closes Settings, so the new app
    /// shows on the Home Screen as it installs.
    private func installPickedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else {
            return
        }
        model.installPickedFiles(urls)
        model.presentedScreen = nil
    }

    /// Installs from the link typed in and closes Settings, so the new app
    /// shows on the Home Screen as it installs.
    private func installFromLink() {
        model.installFromEnteredURL()
        model.presentedScreen = nil
    }
}
