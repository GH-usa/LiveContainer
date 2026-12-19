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

    /// Whether swiping in from a screen edge goes back, which the
    /// host's edge recognizers read on every swipe. On until it's
    /// turned off here.
    @AppStorage(EdgeBackSetting.key, store: LCUtils.appGroupUserDefault) private var edgeBackEnabled = true

    @State private var isCheckingUpdate = false
    @State private var showZCUpdate = false
    @State private var showModules = false
    @State private var showTranslator = false
    @State private var showZCDroid = false
    @State private var showUpToDate = false
    @State private var tableCenter = TranslatorTableCenter.shared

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

            // The built-in SideStore 汉化 (2.0.0.29): the
            // combined build's translator lives here, not
            // in module management — its toggle and the
            // 汉化词表 channel on one page. The standalone
            // build has no SideStore and no row.
            if ZCSideStoreSupport.isAvailable {
                Section {
                    NavigationLink {
                        TranslatorSettingsView()
                            .settingsPageMargins()
                    } label: {
                        SettingsRow(title: "SideStore 汉化", systemImage: "character.book.closed.fill", color: .indigo) {
                            if tableCenter.available != nil {
                                ModuleUpdateBadge(count: 1)
                            } else if let version = tableCenter.installedVersion {
                                Text(version)
                            }
                        }
                    }
                }
            }

            Section {
                Toggle("zc.settings.general.edgeBack".loc, isOn: $edgeBackEnabled)
            } footer: {
                Text("zc.settings.general.edgeBackFooter".loc)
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
        .sheet(isPresented: $showTranslator) {
            NavigationStack {
                TranslatorSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("lc.common.done".loc) { showTranslator = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showZCDroid) {
            NavigationStack {
                ZCDroidSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("lc.common.done".loc) { showZCDroid = false }
                        }
                    }
            }
        }
        .task {
            if ZCSideStoreSupport.isAvailable {
                await tableCenter.check()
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
    /// wherever the waiting update is taken: module
    /// management for module updates, the 汉化 page for the
    /// table, ZCDroid settings for the core — or says the
    /// build is current.
    private func checkForUpdate() {
        isCheckingUpdate = true
        Task {
            await DesktopUpdateCenter.shared.refresh(force: true)
            isCheckingUpdate = false
            let center = DesktopUpdateCenter.shared
            if center.zcUpdate != nil {
                showZCUpdate = true
            } else if center.moduleUpdateCount > 0 {
                showModules = true
            } else if center.tableUpdateVersion != nil {
                showTranslator = true
            } else if center.coreUpdateVersion != nil {
                showZCDroid = true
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
