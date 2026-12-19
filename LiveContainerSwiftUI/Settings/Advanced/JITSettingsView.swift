//
//  JITSettingsView.swift
//  LiveContainerSwiftUI
//
//  Settings > Advanced > JIT: which tool enables JIT for the apps that need
//  it, as a list to tick like the Settings app's choices, and the address and
//  UDID the tools that run as a server need. The built-in JIT module keeps
//  its status and controls here too.
//

import SwiftUI
import UniformTypeIdentifiers

struct JITSettingsView: View {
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
                                        .font(.body.weight(.semibold))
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
                    Text("StikJIT 是可移除的内置模块（StikJIT 2.0.1）。需要 iOS 17.4+、开发者模式、LocalDevVPN 回环与配对文件；首次使用会下载约 17MB 的 DDI 并缓存。禁用或删除模块后此处可恢复。")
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

    private func refreshStatus() {
        moduleAvailable = ZCJITModule.isAvailable
        moduleDisabled = ZCJITModule.isDisabled
        forceScript = ZCJITModule.forceScript
        declaration = ZCJITModule.declaration
        statusTick += 1
        Task {
            await ModuleUpdateCenter.shared.checkAll()
            if let declaration = ZCJITModule.declaration {
                updateVersion = ModuleUpdateCenter.shared.updateVersion(for: declaration)
            }
        }
    }

    /// The feed update, run the way the module list's
    /// capsule ran it: host-side download, verify, sign,
    /// replace in the payload's ZCModules home.
    private func performUpdate() async {
        guard let declaration = ZCJITModule.declaration else {
            return
        }
        let store = ModuleSettingsStore(declaration: declaration, itemURL: ZCJITModule.moduleURL)
        store.load()
        updating = true
        await store.performUpdate()
        updating = false
        refreshStatus()
        let status = store.statusMessage ?? ""
        if status.contains("已更新到") {
            if MultitaskManager.isMultitasking() {
                restartPrompt = store.localVersion
            } else {
                updateOutcome = "StikJIT 已更新到 \(store.localVersion)，下次进入应用生效。"
            }
        } else {
            updateOutcome = status.isEmpty ? "更新失败" : status
        }
    }
}
