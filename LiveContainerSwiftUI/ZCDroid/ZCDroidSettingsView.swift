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
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @ObservedObject private var manager = ZCDroidCoreManager.shared
    @ObservedObject private var jitStatus = ZCJITStatus.shared
    /// The Android navigation bar over APK windows
    /// (2.0.0.30), on unless turned off.
    @AppStorage(AndroidNavBarSetting.key, store: LCUtils.appGroupUserDefault) private var navBarEnabled = true
    @AppStorage("ZCDroidFontScaleOption", store: LCUtils.appGroupUserDefault) private var fontScaleOption = "system"

    @State private var isConfirmingDownload = false
    @State private var isConfirmingUninstall = false
    /// The re-check's own progress and outcome (2.0.0.27):
    /// tapping 重新自检 used to change nothing on screen,
    /// so it read as a dead button.
    @State private var isRechecking = false
    @State private var recheckOutcome: String?
    @State private var recheckPassed = false
    @State private var recheckCount = 0

    var body: some View {
        List {
            Section {
                Toggle("zc.zcdroid.enable".loc, isOn: enableBinding)
            } footer: {
                Text("zc.zcdroid.enableFooter".loc)
            }

            Section {
                Toggle("zc.zcdroid.navBar".loc, isOn: $navBarEnabled)
                Picker("zc.zcdroid.fontSize".loc, selection: $fontScaleOption) {
                    Text("zc.zcdroid.fontSize.system".loc).tag("system")
                    Text("zc.zcdroid.fontSize.small".loc).tag("small")
                    Text("zc.zcdroid.fontSize.standard".loc).tag("standard")
                    Text("zc.zcdroid.fontSize.large".loc).tag("large")
                    Text("zc.zcdroid.fontSize.xlarge".loc).tag("xlarge")
                }
            } footer: {
                Text("zc.zcdroid.navBarFooter".loc)
            }

            // The core's own Android settings page
            // (2.0.0.47): app management, clear data,
            // font size, about — provided by the core,
            // opened from here.
            Section {
                Button {
                    Task { _ = await coordinator.openCoreSettings() }
                } label: {
                    HStack {
                        Text("zc.zcdroid.androidSettings".loc)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(!manager.enabled || !manager.coreInstalled || manager.isBusy)
            } footer: {
                Text("zc.zcdroid.androidSettingsFooter".loc)
            }

            Section {
                // The core's size rides beside its
                // version (2.0.0.47), and the newest
                // core's beside its own, so an update's
                // weight is known before it downloads.
                LabeledContent("zc.zcdroid.coreVersion".loc, value: versionWithSize(manager.coreVersion, manager.coreSize) ?? "zc.zcdroid.notInstalled".loc)
                if let latest = manager.latestVersion {
                    LabeledContent("zc.zcdroid.latestVersion".loc, value: versionWithSize(latest, manager.latestSize) ?? latest)
                }
                LabeledContent("zc.zcdroid.selfCheck".loc, value: selfCheckValue)
            }

            // Built-in JIT's state (2.0.0.46): an APK
            // opening black used to leave no sign
            // whether JIT was attaching or dead. The
            // state, the last failure's reason, and a
            // reattach for a running core guest live
            // here.
            Section {
                LabeledContent("zc.zcdroid.jitStatus".loc, value: jitStatusText)
                if case .failed(let reason, _) = jitStatus.state {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if let line = jitStatus.lastProgressLine, isJITBusy {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("zc.zcdroid.jitReattach".loc) {
                    reattachJIT()
                }
                .disabled(isJITBusy || manager.runningCorePID() == nil || isJITAttachedToCore)
            } header: {
                Text("zc.zcdroid.jitSection".loc)
            } footer: {
                Text("zc.zcdroid.jitFooter".loc)
            }

            Section {
                Button {
                    Task { await manager.checkUpdate() }
                } label: {
                    HStack {
                        Text(manager.checkingUpdate ? "zc.zcdroid.checkingUpdate".loc : "zc.zcdroid.checkUpdate".loc)
                        if manager.checkingUpdate {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(manager.checkingUpdate || manager.isBusy)

                // The check's outcome, said plainly
                // (2.0.0.45): current, a new version
                // waiting, or failed — never silence.
                if !manager.checkingUpdate, let outcome = manager.lastCheckOutcome {
                    HStack(spacing: 8) {
                        switch outcome {
                        case .upToDate:
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.green)
                        case .updateAvailable:
                            Image(systemName: "arrow.up.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        case .requiresNewerZC:
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                        case .failed:
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.red)
                        }
                        Text(checkOutcomeText(outcome))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if manager.isBusy {
                    progressRows
                    Button("lc.common.cancel".loc, role: .cancel) {
                        manager.cancelDownload()
                    }
                } else {
                    Button(manager.coreInstalled ? "zc.zcdroid.updateCore".loc : "zc.zcdroid.installCore".loc) {
                        manager.downloadAndInstall()
                    }
                    // No installable update: already
                    // current, or the newest core needs
                    // a newer zContainer first
                    // (2.0.0.46) — the outcome line
                    // above says which.
                    .disabled((manager.coreInstalled && !manager.updateAvailable && manager.latestVersion != nil)
                        || isRequiresNewerZC)
                }

                if manager.coreInstalled {
                    Button {
                        recheck()
                    } label: {
                        HStack {
                            Text(isRechecking ? "zc.zcdroid.rechecking".loc : "zc.zcdroid.recheck".loc)
                            if isRechecking {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isRechecking)
                    if let recheckOutcome {
                        HStack(spacing: 8) {
                            Image(systemName: recheckPassed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(recheckPassed ? Color.green : Color.red)
                            Text(recheckOutcome)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if let error = manager.updateCheckError {
                    Text(error)
                } else if case .failed(let message) = manager.phase {
                    Text(message)
                } else if manager.coreInstalled, case .upToDate = manager.lastCheckOutcome {
                    // Only a check that actually found
                    // the core current says so
                    // (2.0.0.46): "no installable
                    // update" also covers a newest
                    // core this host is too old for,
                    // and calling that up to date
                    // would be wrong.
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
        .sensoryFeedback(recheckPassed ? .success : .error, trigger: recheckCount)
        .onChange(of: navBarEnabled) {
            // The bar and the core window's bottom inset
            // follow the switch at once (2.0.0.30).
            AndroidNavBarController.shared.refreshSurface()
        }
        .onAppear {
            manager.refreshState()
            autoUpdateCoreIfNeeded()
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

    /// Entering this page starts a core update on its own
    /// when one is waiting (2.0.0.39): an update already
    /// known begins at once, otherwise the page checks
    /// first and begins when the check finds one. No
    /// update, no core, or ZCDroid off leaves the page as
    /// it was; the manual buttons stay.
    private func autoUpdateCoreIfNeeded() {
        guard manager.enabled, manager.coreInstalled, !manager.isBusy else {
            return
        }
        if manager.updateAvailable {
            LCUtils.zcLog("[ZC] zcdroid auto update on settings appear (known update)")
            manager.downloadAndInstall()
            return
        }
        Task {
            await manager.checkUpdate()
            guard manager.enabled, manager.coreInstalled,
                  manager.updateAvailable, !manager.isBusy else {
                return
            }
            LCUtils.zcLog("[ZC] zcdroid auto update on settings appear (found by check)")
            manager.downloadAndInstall()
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

    /// Runs the self-check with visible progress and a
    /// result line (2.0.0.27). The check itself is quick
    /// and synchronous, so it runs after a beat that lets
    /// the 自检中 state draw, off the main thread's way
    /// only in effect: the outcome lands either way.
    private func checkOutcomeText(_ outcome: ZCDroidCoreManager.UpdateCheckOutcome) -> String {
        switch outcome {
        case .upToDate(let version):
            return String(format: "zc.zcdroid.upToDateVersion".loc, version)
        case .updateAvailable(let version):
            return String(format: "zc.zcdroid.newVersionAvailable".loc, version)
        case .requiresNewerZC(let version, let minimumZC):
            return String(format: "zc.zcdroid.requiresNewerZC".loc, version, minimumZC)
        case .failed:
            return "zc.zcdroid.checkFailed".loc
        }
    }

    // MARK: - Built-in JIT state (2.0.0.46)

    private var isJITBusy: Bool {
        switch jitStatus.state {
        case .downloadingDDI, .attaching:
            return true
        case .idle, .attached, .failed:
            return false
        }
    }

    private var isJITAttachedToCore: Bool {
        guard case .attached(let pid, _) = jitStatus.state else { return false }
        return manager.runningCorePID() == pid
    }

    private var jitStatusText: String {
        switch jitStatus.state {
        case .idle:
            return "zc.zcdroid.jitIdle".loc
        case .downloadingDDI:
            return "zc.zcdroid.jitDownloadingDDI".loc
        case .attaching(let pid):
            return String(format: "zc.zcdroid.jitAttaching".loc, pid)
        case .attached(let pid, let at):
            let time = at.formatted(date: .omitted, time: .shortened)
            return String(format: "zc.zcdroid.jitAttached".loc, pid, time)
        case .failed:
            return "zc.zcdroid.jitFailed".loc
        }
    }

    /// Reattaches built-in JIT to the running core
    /// guest (2.0.0.46): the recovery for a core
    /// window stuck black on a failed attach.
    private func reattachJIT() {
        guard let pid = manager.runningCorePID() else { return }
        Task {
            _ = await ZCJITModule.attach(pid: pid, scriptBase64: nil) { _ in }
        }
    }

    /// Whether the newest core waits on a newer
    /// zContainer (2.0.0.46).
    private var isRequiresNewerZC: Bool {
        if case .requiresNewerZC = manager.lastCheckOutcome {
            return true
        }
        return false
    }

    private func recheck() {
        isRechecking = true
        recheckOutcome = nil
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            manager.runSelfCheck()
            switch manager.selfCheck {
            case .passed:
                recheckPassed = true
                recheckOutcome = "zc.zcdroid.recheckPassed".loc
            case .failed(let detail):
                recheckPassed = false
                recheckOutcome = "zc.zcdroid.recheckFailed %@".localizeWithFormat(detail)
            case .notRun:
                recheckPassed = false
                recheckOutcome = "zc.zcdroid.selfCheckNotRun".loc
            }
            isRechecking = false
            recheckCount += 1
        }
    }

    /// A version with its package size beside it
    /// (2.0.0.47): "1.0.28 · 55.2 MB". No size
    /// known, the version stands alone.
    private func versionWithSize(_ version: String?, _ size: Int64?) -> String? {
        guard let version else { return nil }
        guard let size, size > 0 else { return version }
        return "\(version) · \(String(format: "%.1f MB", Double(size) / 1_000_000))"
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
