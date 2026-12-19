//
//  GeneralSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > General, laid out like the General page of the Settings app:
/// the card that says what the page is for, then rows with the Settings
/// app's icons for About zContainer (the credits and licenses), the space the
/// apps take and the tools that tidy their data, and Reset.
struct GeneralSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel

    @State private var isCheckingUpdate = false
    @State private var showZCUpdate = false
    @State private var showModules = false
    @State private var showUpToDate = false

    var body: some View {
        List {
            SettingsPageHeader(page: .general, detail: "zc.settings.general.detail".loc)

            Section {
                NavigationLink {
                    LCAboutView()
                        .settingsPageMargins()
                } label: {
                    // The Settings app's About, which is about the device.
                    SettingsRow(title: "zc.settings.about".loc, systemImage: SharedModel.isPhone ? "iphone" : "ipad", color: .gray, graphicIcon: "com.apple.graphic-icon.about-current-device") {
                        Text(Self.version)
                    }
                }

                // Software Update, under About as in the
                // Settings app (2.0.0.16): the pending count
                // badges it, a tap checks and opens the update
                // sheet, or says the build is current.
                Button {
                    checkForUpdate()
                } label: {
                    SettingsRow(title: "zc.settings.softwareUpdate".loc, systemImage: "gearshape.fill", color: .gray) {
                        // No version here (2.0.0.26): About
                        // above already shows it; this row
                        // only says whether an update waits.
                        if isCheckingUpdate {
                            ProgressView()
                        } else if DesktopUpdateCenter.shared.pendingUpdateCount > 0 {
                            ModuleUpdateBadge(count: DesktopUpdateCenter.shared.pendingUpdateCount)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isCheckingUpdate)
            } footer: {
                Text("lc.settings.warning".loc)
            }

            Section {
                // A second zContainer keeps no apps of its own to measure.
                if sharedModel.multiLCStatus != 2 {
                    NavigationLink {
                        LCStorageManagementView()
                            .settingsPageMargins()
                    } label: {
                        // iPhone Storage's.
                        SettingsRow(title: "zc.settings.storage".loc, systemImage: "internaldrive.fill", color: .gray, graphicIcon: "com.apple.graphic-icon.internal-drive")
                    }
                }

                NavigationLink {
                    LCDataManagementView()
                        .settingsPageMargins()
                } label: {
                    // A folder, for the apps' data folders it tidies.
                    SettingsRow(title: "lc.settings.dataManagement".loc, systemImage: "folder.fill", color: .cyan, graphicIcon: "com.apple.graphic-icon.file-sharing")
                }
            }

            Section {
                NavigationLink {
                    ResetSettingsView()
                        .settingsPageMargins()
                } label: {
                    // Transfer or Reset iPhone's, or iPad's.
                    SettingsRow(title: "zc.settings.restore".loc, systemImage: "arrow.counterclockwise", color: .gray, graphicIcon: SharedModel.isPhone ? "com.apple.graphic-icon.transfer-or-reset-iphone" : "com.apple.graphic-icon.transfer-or-reset-ipad")
                }
            }
        }
        .navigationTitle("zc.settings.general".loc)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showZCUpdate) {
            if let zcUpdate = DesktopUpdateCenter.shared.zcUpdate {
                ZCUpdateSheet(update: zcUpdate)
            }
        }
        .sheet(isPresented: $showModules) {
            NavigationStack {
                LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("lc.common.done".loc) { showModules = false }
                        }
                    }
            }
        }
        .alert("zc.settings.softwareUpdate.upToDate".loc, isPresented: $showUpToDate) {
            Button("lc.common.ok".loc) { }
        } message: {
            Text("zc.settings.softwareUpdate.upToDateMessage %@".localizeWithFormat(Self.version))
        }
    }

    /// Checks every update channel now, then opens the flow
    /// for what is waiting — the zContainer sheet first, then
    /// module management for module and 汉化词表 updates — or
    /// says the build is current.
    private func checkForUpdate() {
        isCheckingUpdate = true
        Task {
            await DesktopUpdateCenter.shared.refresh(force: true)
            isCheckingUpdate = false
            let center = DesktopUpdateCenter.shared
            if center.zcUpdate != nil {
                showZCUpdate = true
            } else if center.moduleUpdateCount > 0 || center.tableUpdateVersion != nil || center.coreUpdateVersion != nil {
                showModules = true
            } else {
                showUpToDate = true
            }
        }
    }

    /// zContainer's version, as About shows it in full.
    private static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
}
