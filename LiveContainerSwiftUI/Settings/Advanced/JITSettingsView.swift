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
                    Text("StikJIT 是可移除的内置模块（StikJIT 2.0.1）。需要 iOS 17.4+、开发者模式、LocalDevVPN 回环与配对文件；首次使用会下载约 17MB 的 DDI 并缓存。删除模块后此处可恢复。")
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
    }

    private func refreshStatus() {
        moduleAvailable = ZCJITModule.isAvailable
        moduleDisabled = ZCJITModule.isDisabled
        forceScript = ZCJITModule.forceScript
        statusTick += 1
    }
}
