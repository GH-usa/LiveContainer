//
//  AdvancedSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > Advanced: LiveContainer's power-user settings, with the pages
/// it already had. Tweaks and Multitask; the JIT enabler and the 32-bit
/// emulator; Don't Sign New Apps; whether guest apps switch apps and open
/// links without asking; the frame on icons made by Add to Home Screen; and
/// the JIT-less diagnosis. zContainer's version sits at the bottom, and five
/// taps on it add the Developer page.
struct AdvancedSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(HomeScreenModel.self) private var home
    @ObservedObject private var zcdroid = ZCDroidCoreManager.shared

    /// Pushes the ZCDroid page when Settings was opened on
    /// it from an APK app's settings (2.0.0.24).
    @State private var opensZCDroid = false

    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) private var jitEnabler: JITEnablerType = .Zeus
    @AppStorage("LCSelected32BitEmulator", store: LCUtils.appGroupUserDefault) private var selected32BitEmulator = ""
    @AppStorage("LCDontSignApp", store: LCUtils.appGroupUserDefault) private var dontSignApp = false
    // In the app group, where apps in multitasking windows read them too.
    @AppStorage("LCSwitchAppWithoutAsking", store: LCUtils.appGroupUserDefault) private var silentSwitchApp = true
    @AppStorage("LCOpenWebPageWithoutAsking", store: LCUtils.appGroupUserDefault) private var silentOpenWebPage = false
    @AppStorage("LCFrameShortcutIcons") private var frameShortcutIcons = false
    @AppStorage("ZCTweakAutoSign", store: LCUtils.appGroupUserDefault) private var tweakAutoSign = true
    @AppStorage("ZCSSWindowMode", store: LCUtils.appGroupUserDefault) private var ssWindowMode = true

    var body: some View {
        List {
            // A second zContainer uses the first one's tweaks.
            if sharedModel.multiLCStatus != 2 {
                Section {
                    NavigationLink {
                        LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
                            .settingsPageMargins()
                    } label: {
                        HStack {
                            Text("lc.tabView.tweaks".loc)
                            Spacer()
                            ModuleUpdateBadge(count: ModuleUpdateCenter.shared.updateCount)
                        }
                    }
                    Toggle("zc.settings.advanced.tweakAutoSign".loc, isOn: $tweakAutoSign)
                } footer: {
                    Text("zc.settings.advanced.tweakAutoSignDesc".loc)
                }
            }

            Section {
                NavigationLink {
                    LCMultitaskSettingView()
                        .settingsPageMargins()
                } label: {
                    Text("lc.appBanner.multitask".loc)
                }
            } footer: {
                Text("lc.settings.multitaskDesc".loc)
            }

            if ZCSideStoreSupport.isAvailable {
                Section {
                    Toggle("zc.settings.advanced.ssWindowMode".loc, isOn: $ssWindowMode)
                } footer: {
                    Text("zc.settings.advanced.ssWindowModeDesc".loc)
                }
            }

            Section {
                NavigationLink {
                    ZCDroidSettingsView()
                        .settingsPageMargins()
                } label: {
                    // Explicit texts, not LabeledContent: in a
                    // list row LabeledContent pins its value to
                    // the row's trailing edge and the badge
                    // after it lands on the version text.
                    HStack(spacing: 8) {
                        Text("zc.zcdroid.settingsTitle".loc)
                        Spacer()
                        Text(zcdroid.coreVersion ?? "zc.zcdroid.notInstalled".loc)
                            .foregroundStyle(.secondary)
                        if zcdroid.coreInstalled && zcdroid.updateAvailable {
                            ModuleUpdateBadge(count: 1)
                        }
                    }
                }
            } footer: {
                Text("zc.zcdroid.advancedFooter".loc)
            }

            Section {
                NavigationLink {
                    JITSettingsView()
                        .settingsPageMargins()
                } label: {
                    // Explicit texts, not LabeledContent, for
                    // the same reason as the ZCDroid row
                    // above: the badge must not land on the
                    // value text.
                    HStack(spacing: 8) {
                        Text("zc.settings.advanced.jit".loc)
                        Spacer()
                        Text(jitEnabler.displayName)
                            .foregroundStyle(.secondary)
                        if let declaration = ZCJITModule.declaration,
                           ModuleUpdateCenter.shared.updateVersion(for: declaration) != nil {
                            ModuleUpdateBadge(count: 1)
                        }
                    }
                }

                Picker("zc.settings.advanced.emulator".loc, selection: $selected32BitEmulator) {
                    Text("lc.common.none".loc)
                        .tag("")
                    ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                        Text(app.displayName)
                            .tag(app.appInfo.relativeBundlePath ?? "")
                    }
                }
                .pickerStyle(.navigationLink)
            } footer: {
                Text("zc.settings.advanced.emulatorFooter".loc)
            }

            Section {
                Toggle("lc.settings.dontSign".loc, isOn: $dontSignApp)
            } footer: {
                Text("lc.settings.dontSignDesc".loc)
            }

            Section {
                Toggle("lc.settings.silentSwitchApp".loc, isOn: $silentSwitchApp)
            } footer: {
                Text("lc.settings.silentSwitchAppDesc".loc)
            }

            Section {
                Toggle("lc.settings.silentOpenWebPage".loc, isOn: $silentOpenWebPage)
            } footer: {
                Text("lc.settings.silentOpenWebPageDesc".loc)
            }

            Section {
                Toggle("lc.settings.FrameIcon".loc, isOn: $frameShortcutIcons)
            } footer: {
                Text("zc.settings.advanced.frameIconsFooter".deviceLoc)
            }

            Section {
                NavigationLink {
                    LCJITLessDiagnoseView()
                        .settingsPageMargins()
                } label: {
                    Text("lc.settings.jitlessDiagnose".loc)
                }

                if sharedModel.developerMode {
                    NavigationLink {
                        DeveloperSettingsView()
                            .settingsPageMargins()
                    } label: {
                        Text("zc.settings.developer".loc)
                    }
                }
            } footer: {
                SettingsVersionFooter()
            }
        }
        .navigationTitle("zc.settings.advanced".loc)
        .navigationBarTitleDisplayMode(.inline)
        .background {
            NavigationLink(destination: ZCDroidSettingsView().settingsPageMargins(), isActive: $opensZCDroid) {
                EmptyView()
            }
            .hidden()
        }
        .onAppear {
            zcdroid.refreshState()
            if home.zcdroidSettingsPending {
                home.zcdroidSettingsPending = false
                opensZCDroid = true
            }
        }
    }
}
