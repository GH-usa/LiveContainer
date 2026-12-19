//
//  ZCTweaksSettingsView.swift
//  LiveContainerSwiftUI
//
//  The ZCTweaks panel (2.0.0.26): zContainer's own core
//  modules — SideStoreTranslator, StikJIT and ZCDroid —
//  behind one entry in module management. Each section
//  keeps the module's own switch and settings page: the
//  translator's 汉化词表 panel, StikJIT's declaration
//  settings, and the ZCDroid settings Settings >
//  Advanced also opens. Updates surface here and on the
//  entry's capsule, and run through each module's
//  original update flow. The modules' files and paths
//  are untouched; this panel only gathers them.
//

import SwiftUI

/// One core module's section in the ZCTweaks panel.
enum ZCTweaksSection: String, Hashable {
    case translator
    case stikjit
    case zcdroid
}

struct ZCTweaksSettingsView: View {
    /// The section to open at, when the entry's update
    /// capsule was tapped.
    var focus: ZCTweaksSection?

    @State private var translatorItem: LCTweakItem?
    @State private var stikjitItem: LCTweakItem?
    @State private var stikjitDeclaration: ModuleDeclaration?
    @State private var stikjitUpdateVersion: String?
    @State private var tableCenter = TranslatorTableCenter.shared
    @ObservedObject private var coreManager = ZCDroidCoreManager.shared

    @State private var showTablePrompt = false
    @State private var pendingStikJITUpdate: String?
    @State private var updatingStikJIT = false
    @State private var updateOutcome: String?
    @State private var restartPrompt: (name: String, version: String)?
    @State private var errorShow = false
    @State private var errorInfo = ""

    var body: some View {
        ScrollViewReader { proxy in
            List {
                translatorSection
                    .id(ZCTweaksSection.translator)
                stikjitSection
                    .id(ZCTweaksSection.stikjit)
                zcdroidSection
                    .id(ZCTweaksSection.zcdroid)
            }
            .onAppear {
                loadItems()
                Task {
                    await checkUpdates()
                    if let focus {
                        withAnimation {
                            proxy.scrollTo(focus, anchor: .top)
                        }
                    }
                }
            }
        }
        .navigationTitle("ZCTweaks")
        .navigationBarTitleDisplayMode(.inline)
        .alert("汉化词表更新", isPresented: $showTablePrompt) {
            Button("更新") {
                Task { await tableCenter.update() }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            if let available = tableCenter.available {
                Text("新词表 \(available.version)（\(available.count) 条，\(available.date)）。更新后下次打开 SideStore 生效，旧词表会备份保留。")
            }
        }
        .alert(
            "更新 StikJIT",
            isPresented: Binding(
                get: { pendingStikJITUpdate != nil },
                set: { if !$0 { pendingStikJITUpdate = nil } }
            )
        ) {
            Button("更新") {
                pendingStikJITUpdate = nil
                Task { await performStikJITUpdate() }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("当前版本 \(stikjitDeclaration?.version ?? "")，可更新到 \(pendingStikJITUpdate ?? "")。更新由 zContainer 下载并签名，替换后下次进入应用生效。")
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
            Text("\(restartPrompt?.name ?? "") 已更新到 \(restartPrompt?.version ?? "")。正在运行的应用仍在使用旧模块，关闭后重新进入即可生效。")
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
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: { })
        } message: {
            Text(errorInfo)
        }
    }

    // MARK: SideStoreTranslator

    @ViewBuilder
    private var translatorSection: some View {
        Section {
            if let translatorItem {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SideStoreTranslator")
                            .lineLimit(1)
                        Text(tableDetail)
                            .font(.caption)
                            .foregroundStyle(tableCenter.available == nil ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if tableCenter.available != nil {
                        updateCapsule(updating: tableCenter.isUpdating) {
                            showTablePrompt = true
                        }
                    }
                    Toggle("", isOn: Binding(
                        get: { translatorItem.isEnabled },
                        set: { setEnabled(translatorItem, $0) }
                    ))
                    .labelsHidden()
                    .fixedSize()
                }
                NavigationLink {
                    TranslatorTableSettingsView()
                } label: {
                    Label("汉化词表设置", systemImage: "character.book.closed")
                }
            } else {
                Text("未找到 SideStoreTranslator 模块")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("SideStoreTranslator")
        } footer: {
            Text("SideStore 汉化：模块本体不动，词表以 JSON 更新，写入 SideStore 后下次打开生效。")
        }
    }

    private var tableDetail: String {
        if let available = tableCenter.available {
            return "词表 \(tableCenter.installedVersion ?? "未安装") · 有新版本 \(available.version)"
        }
        if let installedVersion = tableCenter.installedVersion {
            return "词表 \(installedVersion)"
        }
        return tableCenter.hasTable ? "词表已有，点设置检查更新" : "词表未安装"
    }

    // MARK: StikJIT

    @ViewBuilder
    private var stikjitSection: some View {
        Section {
            if let stikjitItem, let stikjitDeclaration {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stikjitDeclaration.name)
                            .lineLimit(1)
                        Text(stikjitUpdateVersion.map { "版本 \(stikjitDeclaration.version) · 有新版本 \($0)" } ?? "版本 \(stikjitDeclaration.version)")
                            .font(.caption)
                            .foregroundStyle(stikjitUpdateVersion == nil ? Color.secondary : Color.orange)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let stikjitUpdateVersion {
                        updateCapsule(updating: updatingStikJIT) {
                            pendingStikJITUpdate = stikjitUpdateVersion
                        }
                    }
                    Toggle("", isOn: Binding(
                        get: { stikjitItem.isEnabled },
                        set: { setEnabled(stikjitItem, $0) }
                    ))
                    .labelsHidden()
                    .fixedSize()
                }
                NavigationLink {
                    ModuleSettingsView(declaration: stikjitDeclaration, itemURL: stikjitItem.fileUrl)
                } label: {
                    Label("StikJIT 设置", systemImage: "gearshape")
                }
            } else {
                Text("未找到 StikJIT 模块")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("StikJIT")
        } footer: {
            Text("内置 JIT：为客体应用提供 JIT，安卓与需要 JIT 的应用靠它运行。")
        }
    }

    // MARK: ZCDroid

    @ViewBuilder
    private var zcdroidSection: some View {
        Section {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ZCDroid")
                        .lineLimit(1)
                    Text(coreDetail)
                        .font(.caption)
                        .foregroundStyle(coreManager.coreInstalled && coreManager.updateAvailable ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if coreManager.coreInstalled && coreManager.updateAvailable {
                    updateCapsule(updating: coreManager.isBusy) {
                        coreManager.downloadAndInstall()
                    }
                }
                Toggle("", isOn: Binding(
                    get: { coreManager.enabled },
                    set: { coreManager.setEnabled($0) }
                ))
                .labelsHidden()
                .fixedSize()
            }
            NavigationLink {
                ZCDroidSettingsView()
            } label: {
                Label("ZCDroid 设置", systemImage: "gearshape")
            }
        } header: {
            Text("ZCDroid")
        } footer: {
            Text("安卓转译核心：APK 应用由核心运行，核心按需下载、独立更新。")
        }
    }

    private var coreDetail: String {
        if let version = coreManager.coreVersion {
            if coreManager.updateAvailable, let latest = coreManager.latestVersion {
                return "核心 \(version) · 有新版本 \(latest)"
            }
            return "核心 \(version)"
        }
        return "核心未安装"
    }

    // MARK: Shared pieces

    /// The orange update capsule, in the module list's
    /// shape: a full 44pt tap target.
    private func updateCapsule(updating: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if updating {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("更新中")
                    }
                } else {
                    Text("更新")
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.orange))
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(updating)
    }

    /// Finds the core modules' files at the Tweaks root.
    private func loadItems() {
        let baseUrl = LCPath.tweakPath
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: baseUrl.path)) ?? []
        for name in names {
            let isEnabled = !name.hasSuffix(LCTweakItem.disabledSuffix)
            let baseName = isEnabled ? name : String(name.dropLast(LCTweakItem.disabledSuffix.count))
            let fileUrl = baseUrl.appendingPathComponent(name)
            var isFolder: ObjCBool = false
            fm.fileExists(atPath: fileUrl.path, isDirectory: &isFolder)
            let item = LCTweakItem(
                fileUrl: fileUrl,
                isFolder: isFolder.boolValue,
                isFramework: isFolder.boolValue && baseName.hasSuffix(".framework"),
                isTweak: !isFolder.boolValue && baseName.hasSuffix(".dylib"),
                isEnabled: isEnabled
            )
            if baseName == "SideStoreTranslator.dylib" {
                translatorItem = item
            } else if baseName == "ZCJIT.framework" {
                stikjitItem = item
                stikjitDeclaration = ModuleDeclarationLoader.declaration(for: fileUrl)
            }
        }
    }

    /// The three channels' checks, the same ones the
    /// entry's capsule gathers.
    private func checkUpdates() async {
        if ZCSideStoreSupport.isAvailable {
            await tableCenter.check()
        }
        await ModuleUpdateCenter.shared.checkAll()
        if let stikjitDeclaration {
            stikjitUpdateVersion = ModuleUpdateCenter.shared.updateVersion(for: stikjitDeclaration)
        }
        coreManager.refreshState()
        if coreManager.coreInstalled {
            await coreManager.checkUpdate()
        }
    }

    /// Turns a core module on or off by the one rename
    /// path, signing it on enable as the list does.
    private func setEnabled(_ item: LCTweakItem, _ enabled: Bool) {
        guard let updated = item.settingEnabled(enabled, in: LCPath.tweakPath) else {
            errorInfo = "lc.tweakView.toggleFailed".loc
            errorShow = true
            return
        }
        if updated.displayName == "SideStoreTranslator.dylib" {
            translatorItem = updated
        } else if updated.displayName == "ZCJIT.framework" {
            stikjitItem = updated
        }
        if enabled {
            Task { await autoSign(updated.fileUrl) }
        }
    }

    /// Signs a just-enabled module; one that won't sign
    /// is disabled again (fail-closed), as in the list.
    private func autoSign(_ itemURL: URL) async {
        guard LCUtils.tweakAutoSignEnabled else {
            return
        }
        let result = await LCUtils.signTweakItems([itemURL], disableOnFailure: true)
        if !result.failedItems.isEmpty {
            loadItems()
            errorInfo = "lc.tweakView.autoSignFailed".localizeWithFormat(result.failedItems.map { $0.lastPathComponent }.joined(separator: ", "))
            errorShow = true
        }
    }

    /// StikJIT's capsule update: the same host-side
    /// download-verify-sign-replace its settings page
    /// runs, as the module list's capsule did.
    private func performStikJITUpdate() async {
        guard let stikjitItem, let stikjitDeclaration else {
            return
        }
        let store = ModuleSettingsStore(declaration: stikjitDeclaration, itemURL: stikjitItem.fileUrl)
        store.load()
        updatingStikJIT = true
        await store.performUpdate()
        updatingStikJIT = false
        loadItems()
        await checkUpdates()
        let status = store.statusMessage ?? ""
        if status.contains("已更新到") {
            if MultitaskManager.isMultitasking() {
                restartPrompt = (name: stikjitDeclaration.name, version: store.localVersion)
            } else {
                updateOutcome = "\(stikjitDeclaration.name) 已更新到 \(store.localVersion)，下次进入应用生效。"
            }
        } else {
            updateOutcome = status.isEmpty ? "更新失败" : status
        }
    }
}
