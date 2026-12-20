//
//  HiddenAppsSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > Apps > Hidden Apps, opened after Face ID: the hidden apps, each
/// opening its settings, where turning off Hide brings it back to the Home
/// Screen, and Strict Hiding, which keeps links and other apps from opening
/// hidden apps. It replaces LiveContainer's triple tap on the app counter.
struct HiddenAppsSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) private var strictHiding = false

    /// The app a swipe asked to delete, awaiting its
    /// confirmation (2.0.0.50).
    @State private var pendingRemoval: LCAppModel?

    var body: some View {
        List {
            Section {
                if hiddenApps.isEmpty {
                    Text("zc.home.noHiddenApps".loc)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(hiddenApps, id: \.self) { app in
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
            } footer: {
                Text("zc.settings.apps.hiddenFooter".loc)
            }

            Section {
                Toggle("lc.settings.strictHiding".loc, isOn: $strictHiding)
            } footer: {
                Text("zc.settings.apps.strictHidingFooter".loc)
            }
        }
        .navigationTitle("lc.appList.hiddenApps".loc)
        .navigationBarTitleDisplayMode(.inline)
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

    /// The hidden apps by name. The ZCDroid core guest
    /// is not listed here (2.0.0.27): Settings > Apps
    /// carries its row, opening the ZCDroid settings.
    private var hiddenApps: [LCAppModel] {
        sharedModel.hiddenApps
            .filter { $0.bundleIdentifier != ZCDroidCoreManager.bundleID }
            .sorted { first, second in
                first.displayName.localizedStandardCompare(second.displayName) == .orderedAscending
            }
    }
}
