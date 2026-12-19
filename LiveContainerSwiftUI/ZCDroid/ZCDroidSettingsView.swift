//
//  ZCDroidSettingsView.swift
//  LiveContainerSwiftUI
//
//  Settings > Advanced > ZCDroid (2.0.0.24): turning
//  ZCDroid on, the core's version, checking for and
//  installing core updates with their progress, the
//  self-check's state, and uninstalling the core back to
//  the placeholder.
//

import SwiftUI

struct ZCDroidSettingsView: View {
    @ObservedObject private var manager = ZCDroidCoreManager.shared

    @State private var isConfirmingDownload = false
    @State private var isConfirmingUninstall = false

    var body: some View {
        List {
            Section {
                Toggle("zc.zcdroid.enable".loc, isOn: enableBinding)
            } footer: {
                Text("zc.zcdroid.enableFooter".loc)
            }

            Section {
                LabeledContent("zc.zcdroid.coreVersion".loc, value: manager.coreVersion ?? "zc.zcdroid.notInstalled".loc)
                if let latest = manager.latestVersion {
                    LabeledContent("zc.zcdroid.latestVersion".loc, value: latest)
                }
                LabeledContent("zc.zcdroid.selfCheck".loc, value: selfCheckValue)
            }

            Section {
                Button {
                    Task { await manager.checkUpdate() }
                } label: {
                    HStack {
                        Text("zc.zcdroid.checkUpdate".loc)
                        if manager.checkingUpdate {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(manager.checkingUpdate || manager.isBusy)

                if manager.isBusy {
                    progressRows
                    Button("lc.common.cancel".loc, role: .cancel) {
                        manager.cancelDownload()
                    }
                } else {
                    Button(manager.coreInstalled ? "zc.zcdroid.updateCore".loc : "zc.zcdroid.installCore".loc) {
                        manager.downloadAndInstall()
                    }
                    .disabled(manager.coreInstalled && !manager.updateAvailable && manager.latestVersion != nil)
                }

                if manager.coreInstalled {
                    Button("zc.zcdroid.recheck".loc) {
                        manager.runSelfCheck()
                    }
                }
            } footer: {
                if let error = manager.updateCheckError {
                    Text(error)
                } else if case .failed(let message) = manager.phase {
                    Text(message)
                } else if manager.latestVersion != nil && !manager.updateAvailable && manager.coreInstalled {
                    Text("zc.zcdroid.upToDate".loc)
                }
            }

            if manager.coreInstalled {
                Section {
                    Button("zc.zcdroid.uninstallCore".loc, role: .destructive) {
                        isConfirmingUninstall = true
                    }
                    .disabled(manager.isBusy)
                } footer: {
                    Text("zc.zcdroid.uninstallNote".loc)
                }
            }
        }
        .navigationTitle("zc.zcdroid.settingsTitle".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            manager.refreshState()
        }
        .alert("zc.zcdroid.downloadPromptTitle".loc, isPresented: $isConfirmingDownload) {
            Button("zc.zcdroid.downloadCore".loc) {
                manager.downloadAndInstall()
            }
            Button("lc.common.cancel".loc, role: .cancel) { }
        } message: {
            Text("zc.zcdroid.downloadPromptMessage".loc)
        }
        .confirmationDialog(
            "zc.zcdroid.uninstallTitle".loc,
            isPresented: $isConfirmingUninstall,
            titleVisibility: .visible
        ) {
            Button("zc.zcdroid.uninstallCore".loc, role: .destructive) {
                Task { await manager.uninstallCore() }
            }
            Button("lc.common.cancel".loc, role: .cancel) { }
        } message: {
            Text("zc.zcdroid.uninstallMessage".loc)
        }
    }

    /// Turning ZCDroid on without a core asks to download
    /// one; with a core it just turns on.
    private var enableBinding: Binding<Bool> {
        Binding(
            get: { manager.enabled },
            set: { on in
                manager.setEnabled(on)
                if on && !manager.coreInstalled {
                    isConfirmingDownload = true
                }
            }
        )
    }

    private var selfCheckValue: String {
        switch manager.selfCheck {
        case .notRun:
            return "zc.zcdroid.selfCheckNotRun".loc
        case .passed:
            return "zc.zcdroid.selfCheckPassed".loc
        case .failed(let detail):
            return "zc.zcdroid.selfCheckFailed %@".localizeWithFormat(detail)
        }
    }

    @ViewBuilder
    private var progressRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(phaseTitle)
                Spacer()
                if manager.phase == .downloading {
                    Text(speedText)
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: manager.phase == .downloading ? manager.downloadProgress : nil)
        }
    }

    private var phaseTitle: String {
        switch manager.phase {
        case .downloading:
            return "zc.zcdroid.downloading".loc
        case .installing:
            return "zc.zcdroid.installing".loc
        case .selfChecking:
            return "zc.zcdroid.selfChecking".loc
        case .idle, .failed:
            return ""
        }
    }

    private var speedText: String {
        ByteCountFormatter.string(fromByteCount: Int64(manager.downloadSpeed), countStyle: .file) + "/s"
    }
}

/// The sheet shown while a core download an APK open asked
/// for runs: its progress, its speed, and a way out. On
/// success it closes itself and the app opens; on failure
/// it stays with the reason.
struct ZCDroidInstallProgressView: View {
    let appName: String
    let onCancel: () -> Void

    @ObservedObject private var manager = ZCDroidCoreManager.shared

    var body: some View {
        VStack(spacing: 16) {
            Text("zc.zcdroid.progressTitle".loc)
                .font(.headline)
            Text(appName)
                .foregroundStyle(.secondary)

            switch manager.phase {
            case .failed(let message):
                Text(message)
                    .multilineTextAlignment(.center)
                Button("lc.common.ok".loc, action: onCancel)
                    .buttonStyle(.borderedProminent)
            case .downloading, .installing, .selfChecking:
                ProgressView(value: manager.phase == .downloading ? manager.downloadProgress : nil)
                HStack {
                    Text(phaseTitle)
                    Spacer()
                    if manager.phase == .downloading {
                        Text(speedText)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                Button("lc.common.cancel".loc, role: .cancel, action: onCancel)
            case .idle:
                ProgressView()
            }
        }
        .padding(24)
        .presentationDetents([.height(240)])
    }

    private var phaseTitle: String {
        switch manager.phase {
        case .downloading:
            return "zc.zcdroid.downloading".loc
        case .installing:
            return "zc.zcdroid.installing".loc
        case .selfChecking:
            return "zc.zcdroid.selfChecking".loc
        case .idle, .failed:
            return ""
        }
    }

    private var speedText: String {
        ByteCountFormatter.string(fromByteCount: Int64(manager.downloadSpeed), countStyle: .file) + "/s"
    }
}
