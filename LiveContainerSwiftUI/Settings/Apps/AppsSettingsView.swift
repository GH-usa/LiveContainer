//
//  AppsSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > Apps, like the Apps page of the Settings app: every app inside
/// zContainer by name, under its first letter, each opening its settings,
/// with a search field and, on iOS 26 and later, the index of letters along
/// the edge. Hidden Apps comes last and opens after Face ID, Touch ID or the
/// passcode, as on iOS.
struct AppsSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(AppLaunchCoordinator.self) private var coordinator

    @State private var searchText = ""
    @State private var isShowingHiddenApps = false
    @State private var errorMessage: String?

    /// The app a swipe asked to delete, awaiting its
    /// confirmation (2.0.0.50: settings list swipe actions
    /// restored).
    @State private var pendingRemoval: LCAppModel?

    /// How installs treat an app that is installed
    /// already (2.0.0.51): ask, or replace silently.
    @State private var installMode = AppInstallMode.current

    var body: some View {
        let sections = AppsLetterSection.sections(of: sharedModel.apps, matching: searchText)

        List {
            // App installation stands first (2.0.0.51):
            // the default mode asks where a new copy
            // goes; the silent mode replaces the
            // installed copy directly, batch installs
            // included.
            Section {
                // A menu row drawn out in full (2.0.0.53):
                // the menu-style Picker's label row did
                // not read as a setting on device, so the
                // row names itself, shows the current
                // mode and the chevrons, and the menu
                // checks the mode in force.
                Menu {
                    Button {
                        installMode = .default
                    } label: {
                        if installMode == .default {
                            Label("zc.settings.appInstall.default".loc, systemImage: "checkmark")
                        } else {
                            Text("zc.settings.appInstall.default".loc)
                        }
                    }
                    Button {
                        installMode = .silent
                    } label: {
                        if installMode == .silent {
                            Label("zc.settings.appInstall.silent".loc, systemImage: "checkmark")
                        } else {
                            Text("zc.settings.appInstall.silent".loc)
                        }
                    }
                } label: {
                    HStack {
                        Label("zc.settings.appInstall.title".loc, systemImage: "arrow.down.app")
                        Spacer()
                        Text(installMode == .silent
                            ? "zc.settings.appInstall.silent".loc
                            : "zc.settings.appInstall.default".loc)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(ZCFont.style(.footnote))
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: installMode) {
                    AppInstallMode.current = installMode
                }
            } footer: {
                Text("zc.settings.appInstall.footer".loc)
            }

            if sharedModel.apps.isEmpty {
                Section {
                    ContentUnavailableView(
                        "zc.settings.apps.empty".loc,
                        systemImage: "square.grid.2x2",
                        description: Text("zc.settings.apps.emptyDetail".loc)
                    )
                }
                .listRowBackground(Color.clear)
            }

            // The ZCDroid core guest stands here as its
            // own row (2.0.0.27): it stays hidden from
            // the desktop, but Settings > Apps names it,
            // with a red Android 核心 capsule. It opens
            // the standard app detail page (2.0.0.29),
            // like every other app here; the ZCDroid
            // settings live in the settings panel, not
            // duplicated on this row.
            if let core = zcdroidGuest, matchesCoreSearch {
                Section {
                    NavigationLink {
                        LCAppSettingsView(model: core)
                            .settingsPageMargins()
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        HStack {
                            Label {
                                Text("ZC Droid")
                            } icon: {
                                SettingsAppIcon(app: core)
                            }
                            Spacer()
                            Text("Android 核心")
                                .font(ZCFont.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.red, in: Capsule())
                        }
                    }
                }
            }

            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.apps, id: \.self) { app in
                        NavigationLink {
                            SettingsAppPage(app: app)
                        } label: {
                            SettingsAppRow(app: app)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !app.uiIsShared {
                                Button(role: .destructive) {
                                    pendingRemoval = app
                                } label: {
                                    Label("lc.common.delete".loc, systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .modifier(AppsSectionIndexLabel(label: section.title))
            }

            if searchText.isEmpty {
                Section {
                    Button(action: showHiddenApps) {
                        SettingsDisclosureLabel(title: "lc.appList.hiddenApps".loc)
                    }
                }
            }
        }
        .modifier(AppsSectionIndexVisibility())
        .overlay {
            if !searchText.isEmpty && sections.isEmpty {
                ContentUnavailableView.search
            }
        }
        .navigationTitle("lc.tabView.apps".loc)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "zc.settings.apps.search".loc)
        .settingsBottomSearch()
        .navigationDestination(isPresented: $isShowingHiddenApps) {
            HiddenAppsSettingsView()
        }
        .alert(
            "lc.common.error".loc,
            isPresented: Binding<Bool>.isPresented(for: $errorMessage),
            presenting: errorMessage
        ) { _ in
            Button("lc.common.ok".loc) { }
        } message: { message in
            Text(message)
        }
        .confirmationDialog(
            "zc.home.deleteTitle %@".localizeWithFormat(pendingRemoval?.displayName ?? ""),
            isPresented: Binding<Bool>.isPresented(for: $pendingRemoval),
            presenting: pendingRemoval
        ) { app in
            if app.uiContainers.isEmpty {
                Button("zc.home.deleteApp".loc, role: .destructive) {
                    remove(app, deletingData: true)
                }
            } else {
                Button("zc.home.deleteAppAndData".loc, role: .destructive) {
                    remove(app, deletingData: true)
                }
                Button("zc.home.deleteAppKeepData".loc, role: .destructive) {
                    remove(app, deletingData: false)
                }
            }
            Button("lc.common.cancel".loc, role: .cancel) { }
        }
    }

    /// Deletes an app from its swipe action, the same way
    /// the Home Screen's removal does.
    private func remove(_ app: LCAppModel, deletingData: Bool) {
        Task {
            await coordinator.uninstall(app, deletingData: deletingData)
        }
    }

    /// The ZCDroid core guest, placeholder or core, when
    /// one is installed.
    private var zcdroidGuest: LCAppModel? {
        ZCDroidCoreManager.guestApp(in: sharedModel)
    }

    /// Whether the search leaves the ZCDroid row showing.
    private var matchesCoreSearch: Bool {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return query.isEmpty || "zc droid".contains(query) || "android".contains(query) || "核心".contains(query)
    }

    /// Opens Hidden Apps once Face ID, Touch ID or the passcode passes, which
    /// shows the hidden apps until zContainer quits.
    private func showHiddenApps() {
        Task {
            do {
                isShowingHiddenApps = try await LCUtils.authenticateUser()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
