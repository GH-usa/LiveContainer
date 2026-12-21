//
//  JITSettingsView.swift
//  LiveContainerSwiftUI
//
//  Settings > Advanced > JIT: which tool enables JIT for the apps that need
//  it, as a list to tick like the Settings app's choices, and the address and
//  UDID the tools that run as a server need. The built-in JIT module keeps
//  its status and controls here too.
//

import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct JITSettingsView: View {
    @ObservedObject private var jitStatus = ZCJITStatus.shared
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) private var enabler: JITEnablerType = .Zeus
    @AppStorage("LCSideJITServerAddress", store: LCUtils.appGroupUserDefault) private var serverAddress = ""
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) private var deviceUDID = ""

    @State private var moduleAvailable = ZCJITModule.isAvailable
    @State private var moduleDisabled = ZCJITModule.isDisabled
    @State private var forceScript = ZCJITModule.forceScript
    @State private var statusTick = 0
    @State private var importingPairing = false
    @State private var pairingMessage: String?
    /// The built-in module's declaration and feed state
    /// (2.0.0.29): the payload's home is ZCModules, so its
    /// version, update capsule and declaration settings
    /// live here instead of on a module-list row.
    @State private var declaration: ModuleDeclaration?
    @State private var updateVersion: String?
    @State private var pendingUpdate: String?
    @State private var updating = false
    @State private var updateOutcome: String?
    @State private var restartPrompt: String?

    private var builtInUsable: Bool {
        moduleAvailable
    }

    var body: some View {
        List {
            Section {
                Picker("lc.settings.jitEnabler".loc, selection: $enabler) {
                    ForEach(JITEnablerType.allCases) { type in
                        Text(type.displayName)
                            .tag(type)
                            .disabled(type == .BuiltIn && !builtInUsable)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("lc.settings.jitEnabler".loc)
                .settingsSectionHeader()
            } footer: {
                if builtInUsable {
                    Text("lc.settings.JitDesc".loc)
                } else {
                    Text("StikJIT 模块\(moduleDisabled ? "已禁用" : "不存在")，恢复后可选。\( "lc.settings.JitDesc".loc)")
                }
            }

            if enabler == .BuiltIn || !builtInUsable {
                Section {
                    LabeledContent("模块", value: moduleAvailable ? "已安装（StikJIT）" : (moduleDisabled ? "已禁用" : "未安装"))
                    if moduleAvailable || moduleDisabled {
                        Toggle("启用 StikJIT", isOn: Binding(
                            get: { moduleAvailable },
                            set: { enabled in
                                if ZCJITModule.setEnabled(enabled) {
                                    refreshStatus()
                                }
                            }
                        ))
                    }
                    if let declaration {
                        LabeledContent("版本", value: updateVersion.map { "\(declaration.version) · 有新版本 \($0)" } ?? declaration.version)
                            .foregroundStyle(updateVersion == nil ? Color.primary : Color.orange)
                        if let updateVersion {
                            Button {
                                pendingUpdate = updateVersion
                            } label: {
                                HStack(spacing: 8) {
                                    if updating {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text(updating ? "更新中" : "更新到 \(updateVersion)")
                                        .font(ZCFont.style(.body).weight(.semibold))
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(updating)
                        }
                        NavigationLink {
                            ModuleSettingsView(declaration: declaration, itemURL: ZCJITModule.isDisabled ? ZCJITModule.disabledURL : ZCJITModule.moduleURL)
                        } label: {
                            Label("StikJIT 设置", systemImage: "gearshape")
                        }
                    }
                    LabeledContent("DDI 缓存", value: ZCJITModule.ddiCacheSummary)
                    LabeledContent("配对文件", value: ZCJITModule.pairingSummary)
                    Toggle("强制脚本", isOn: $forceScript)
                        .onChange(of: forceScript) { _, newValue in
                            ZCJITModule.forceScript = newValue
                        }
                    Button("恢复 StikJIT 模块") {
                        if ZCJITModule.restore() {
                            refreshStatus()
                        }
                    }
                    Button("导入配对文件") {
                        importingPairing = true
                    }
                    Button("清除 DDI 缓存", role: .destructive) {
                        ZCJITModule.clearDDICache()
                        refreshStatus()
                    }
                } header: {
                    Text("StikJIT")
                    .settingsSectionHeader()
                } footer: {
                    Text("StikJIT 是可移除的内置模块（StikJIT 2.0.1）。需要 iOS 17.4+、开发者模式、LocalDevVPN 回环与配对文件；首次使用会下载约 17MB 的 DDI 并缓存。禁用或删除模块后此处可恢复。载荷在打开 zContainer 时自动检查并更新，更新后下次附着生效。")
                }

                // Built-in JIT's attach state (2.0.0.46,
                // moved here in 2.0.0.48): a guest opening
                // black used to leave no sign whether JIT
                // was attaching or dead. The state, the
                // last failure's reason, and a reattach
                // for the guest JIT last aimed at live
                // with StikJIT itself.
                Section {
                    LabeledContent("zc.jit.Status".loc, value: jitStatusText)
                    if case .failed(let reason, _) = jitStatus.state {
                        Text(reason)
                            .font(ZCFont.style(.footnote))
                            .foregroundStyle(.secondary)
                    } else if let line = jitStatus.lastProgressLine, isJITBusy {
                        Text(line)
                            .font(ZCFont.style(.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button("zc.jit.Reattach".loc) {
                        reattachJIT()
                    }
                    .disabled(isJITBusy || reattachTargetPID == nil || isJITAttachedToTarget)
                } header: {
                    Text("zc.jit.Section".loc)
                    .settingsSectionHeader()
                } footer: {
                    Text("zc.jit.Footer".loc)
                }
            }

            if enabler.needsServerAddress {
                Section {
                    LabeledContent("lc.settings.JitAddress".loc) {
                        TextField("lc.settings.JitAddress".loc, text: $serverAddress, prompt: Text(verbatim: enabler.addressPlaceholder))
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    if enabler == .SideJITServer {
                        LabeledContent("lc.settings.JitUDID".loc) {
                            TextField("lc.settings.JitUDID".loc, text: $deviceUDID)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }
                }
            }
        }
        .navigationTitle("zc.settings.advanced.jit".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshStatus()
            // Opening JIT settings is a point of use
            // (2.0.0.50): warm the tunnel here rather
            // than at cold start.
            ZCJITModule.warmUpForUse()
        }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.data, .propertyList]) { result in
            switch result {
            case .success(let url):
                pairingMessage = ZCJITModule.importPairingFile(from: url) ?? "配对文件已导入。"
                refreshStatus()
            case .failure(let error):
                pairingMessage = "导入失败：\(error.localizedDescription)"
            }
        }
        .alert("配对文件", isPresented: Binding(get: { pairingMessage != nil }, set: { if !$0 { pairingMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(pairingMessage ?? "")
        }
        .alert(
            "更新 StikJIT",
            isPresented: Binding(
                get: { pendingUpdate != nil },
                set: { if !$0 { pendingUpdate = nil } }
            )
        ) {
            Button("更新") {
                pendingUpdate = nil
                Task { await performUpdate() }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("当前版本 \(declaration?.version ?? "")，可更新到 \(pendingUpdate ?? "")。更新由 zContainer 下载并签名，替换后下次进入应用生效。")
        }
        .alert(
            "模块已更新",
            isPresented: Binding(
                get: { restartPrompt != nil },
                set: { if !$0 { restartPrompt = nil } }
            )
        ) {
            Button("关闭运行中的应用", role: .destructive) {
                if #available(iOS 16.0, *) {
                    MultitaskDockManager.shared.closeAllWindows()
                }
            }
            Button("稍后", role: .cancel) { }
        } message: {
            Text("StikJIT 已更新到 \(restartPrompt ?? "")。正在运行的应用仍在使用旧模块，关闭后重新进入即可生效。")
        }
        .alert(
            "模块更新",
            isPresented: Binding(
                get: { updateOutcome != nil },
                set: { if !$0 { updateOutcome = nil } }
            )
        ) {
            Button("好", role: .cancel) { }
        } message: {
            Text(updateOutcome ?? "")
        }
    }

    // MARK: - Built-in JIT attach state (2.0.0.46, moved 2.0.0.48)

    private var isJITBusy: Bool {
        switch jitStatus.state {
        case .downloadingDDI, .attaching:
            return true
        case .idle, .attached, .failed:
            return false
        }
    }

    /// The guest a reattach would aim at: the one JIT
    /// last aimed at, while it still runs (2.0.0.71).
    private var reattachTargetPID: Int? {
        guard let pid = jitStatus.lastTargetPID, pid > 0, kill(pid_t(pid), 0) == 0 else {
            return nil
        }
        return pid
    }

    private var isJITAttachedToTarget: Bool {
        guard case .attached(let pid, _) = jitStatus.state else { return false }
        return reattachTargetPID == pid
    }

    private var jitStatusText: String {
        switch jitStatus.state {
        case .idle:
            return "zc.jit.Idle".loc
        case .downloadingDDI:
            return "zc.jit.DownloadingDDI".loc
        case .attaching(let pid):
            return String(format: "zc.jit.Attaching".loc, pid)
        case .attached(let pid, let at):
            let time = at.formatted(date: .omitted, time: .shortened)
            return String(format: "zc.jit.Attached".loc, pid, time)
        case .failed:
            return "zc.jit.Failed".loc
        }
    }

    /// Reattaches built-in JIT to the guest it last
    /// aimed at (2.0.0.46): the recovery for a window
    /// stuck black on a failed attach.
    private func reattachJIT() {
        guard let pid = reattachTargetPID else { return }
        Task {
            _ = await ZCJITModule.attach(pid: pid, scriptBase64: nil) { _ in }
        }
    }

    private func refreshStatus() {
        moduleAvailable = ZCJITModule.isAvailable
        moduleDisabled = ZCJITModule.isDisabled
        forceScript = ZCJITModule.forceScript
        declaration = ZCJITModule.declaration
        statusTick += 1
        Task {
            // The payload's own channel (2.0.0.50):
            // opening this page checks it, and the
            // cold-start round usually updated already.
            await ZCJITUpdateCenter.shared.check()
            updateVersion = ZCJITUpdateCenter.shared.available?.version
        }
    }

    /// The payload update (2.0.0.50): the channel's
    /// zip, verified and swapped into the payload's
    /// ZCModules home by ZCJITUpdateCenter — the
    /// same install the cold-start round runs.
    private func performUpdate() async {
        updating = true
        let updated = await ZCJITUpdateCenter.shared.update()
        updating = false
        refreshStatus()
        if updated {
            let version = ZCJITUpdateCenter.shared.installedVersion ?? ""
            if MultitaskManager.isMultitasking() {
                restartPrompt = version
            } else {
                updateOutcome = "StikJIT 已更新到 \(version)，下次附着生效。"
            }
        } else {
            updateOutcome = ZCJITUpdateCenter.shared.statusText ?? "更新失败"
        }
    }
}
