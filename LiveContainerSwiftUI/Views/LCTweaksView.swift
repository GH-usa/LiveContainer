//
//  LCTweaksView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct LCTweakItem : Hashable {
    let fileUrl: URL
    let isFolder: Bool
    let isFramework: Bool
    let isTweak: Bool
    let isEnabled: Bool

    var displayName: String {
        let name = fileUrl.lastPathComponent
        return isEnabled ? name : String(name.dropLast(LCTweakItem.disabledSuffix.count))
    }

    /// The name shown in the list when no settings declaration names the
    /// module: the file name without its extension, so
    /// SideStoreTranslator.dylib reads as SideStoreTranslator and fits
    /// on one line.
    var titleName: String {
        var name = displayName
        for suffix in [".dylib", ".framework"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return name
    }

    static let disabledSuffix = ".disabled"
}

/// A module settings page to open from the list's gear button.
struct ModuleSettingsRoute: Hashable {
    let declaration: ModuleDeclaration
    let itemURL: URL
}

extension LCTweakItem {
    /// Renames the module file to turn it on or off, the
    /// one enable path every switch uses. Returns the
    /// item as it now stands, or nil when the rename
    /// failed.
    func settingEnabled(_ enabled: Bool, in baseUrl: URL) -> LCTweakItem? {
        if isEnabled == enabled {
            return self
        }
        let newName = enabled ? displayName : displayName + Self.disabledSuffix
        let newUrl = baseUrl.appendingPathComponent(newName)
        do {
            try FileManager.default.moveItem(at: fileUrl, to: newUrl)
        } catch {
            return nil
        }
        return LCTweakItem(fileUrl: newUrl, isFolder: isFolder, isFramework: isFramework, isTweak: isTweak, isEnabled: enabled)
    }
}

struct LCTweakFolderView : View {
    @State var baseUrl : URL
    @State private var tweakItems : [LCTweakItem] = []
    private var isRoot : Bool
    @EnvironmentObject private var sharedModel: SharedModel
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    
    @StateObject private var newFolderInput = InputHelper()
    
    @StateObject private var renameFileInput = InputHelper()
    
    @State private var choosingTweak = false

    /// Extracting modules (2.0.0.96): the source choice, the IPA
    /// picker, and the extraction sheet it hands over to.
    @State private var extractSourceShow = false
    @State private var choosingIPA = false
    @State private var extractSession: LCTweakExtractSession?

    /// Moving a module to another folder (2.0.0.96): the module
    /// whose destination list is up, and a move waiting on its
    /// same-name conflict choice.
    @State private var moveItem: LCTweakItem?
    @State private var moveConflict: (item: LCTweakItem, destination: URL, label: String)?
    
    @State private var isTweakSigning = false

    @State private var hasLoaded = false

    /// Module settings declarations and pending updates by file
    /// name (2.0.0.7 module settings standard).
    @State private var declarations: [String: ModuleDeclaration] = [:]
    @State private var updateVersions: [String: String] = [:]

    /// The module whose settings page is open (2.0.0.9): the gear
    /// is a plain button driving this, not a NavigationLink. A
    /// NavigationLink inside the row stretched across the row's
    /// middle, squeezing the module name into a truncation and
    /// stranding the gear mid-row; the button keeps the name at
    /// full width with the gear at the trailing edge.
    @State private var settingsRoute: ModuleSettingsRoute?

    /// The module whose 更新 capsule was tapped, awaiting its
    /// confirm dialog (2.0.0.10): the capsule updates in
    /// place — confirm, download, replace — instead of only
    /// marking the row.
    @State private var pendingUpdate: (route: ModuleSettingsRoute, version: String)?
    /// The module file currently updating from its capsule.
    @State private var updatingModule: String?
    /// The outcome of a capsule update, when no restart
    /// prompt follows it.
    @State private var updateOutcome: String?
    /// A capsule update landed while guests are running:
    /// they keep the old module until they restart.
    @State private var restartPrompt: (name: String, version: String)?

    @Environment(\.scenePhase) private var scenePhase

    init(baseUrl: URL, isRoot: Bool = false) {
        _baseUrl = State(initialValue: baseUrl)
        self.isRoot = isRoot
    }

    var body: some View {
        List {
            Section {
                ForEach(tweakItems, id:\.self) { tweakItem in
                    HStack(spacing: 10) {
                        moduleRowContent(tweakItem)
                            .layoutPriority(1)
                        if let declaration = declarations[tweakItem.displayName] {
                            Button {
                                settingsRoute = ModuleSettingsRoute(declaration: declaration, itemURL: tweakItem.fileUrl)
                            } label: {
                                Image(systemName: "gearshape")
                                    .font(.system(.body))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .accessibilityLabel("模块设置")
                        }
                        if tweakItem.displayName != "TweakLoader.dylib" {
                            Toggle("", isOn: Binding(
                                get: { tweakItem.isEnabled },
                                set: { setTweakEnabled(tweakItem: tweakItem, enabled: $0) }
                            ))
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteTweakItem(tweakItem: tweakItem)
                        } label: {
                            Label("lc.common.delete".loc, systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button {
                            Task { await renameTweakItem(tweakItem: tweakItem)}
                        } label: {
                            Label("lc.common.rename".loc, systemImage: "pencil")
                        }

                        // A module moves between the global
                        // folder and the app folders; which
                        // folder it sits in is what decides
                        // who loads it (2.0.0.96). Folders
                        // themselves and TweakLoader stay put.
                        if (tweakItem.isTweak || tweakItem.isFramework),
                           tweakItem.displayName != "TweakLoader.dylib" {
                            Button {
                                moveItem = tweakItem
                            } label: {
                                Label("移动到文件夹", systemImage: "folder")
                            }
                        }

                        Button(role: .destructive) {
                            deleteTweakItem(tweakItem: tweakItem)
                        } label: {
                            Label("lc.common.delete".loc, systemImage: "trash")
                        }
                    }

                }.onDelete { indexSet in
                    deleteTweakItem(indexSet: indexSet)
                }
            } footer: {
                if isRoot {
                    Text("lc.tweakView.globalFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                } else {
                    Text("lc.tweakView.appFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                }
            }
        }
        .navigationDestination(item: $settingsRoute) { route in
            ModuleSettingsView(declaration: route.declaration, itemURL: route.itemURL)
        }
        .navigationTitle(isRoot ? "lc.tabView.tweaks".loc : baseUrl.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning && LCSharedUtils.certificatePassword() != nil {
                    Button {
                        Task { await signAllTweaks() }
                    } label: {
                        Label("sign".loc, systemImage: "signature")
                    }
                }

            }
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning {
                    Menu {
                        Button {
                            if choosingTweak {
                                choosingTweak = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: {
                                    choosingTweak = true
                                })
                            } else {
                                choosingTweak = true
                            }
                        } label: {
                            Label("lc.tweakView.importTweak".loc, systemImage: "square.and.arrow.down")
                        }
                        
                        Button {
                            extractSourceShow = true
                        } label: {
                            Label("提取模块", systemImage: "archivebox")
                        }

                        Button {
                            Task { await createNewFolder() }
                        } label: {
                            Label("lc.tweakView.newFolder".loc, systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Label("add", systemImage: "plus")
                    }
                } else {
                    ProgressView().progressViewStyle(.circular)
                }

            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {
            })
        } message: {
            Text(errorInfo)
        }
        .alert(
            "更新 \(pendingUpdate?.route.declaration.name ?? "")",
            isPresented: Binding(
                get: { pendingUpdate != nil },
                set: { if !$0 { pendingUpdate = nil } }
            )
        ) {
            Button("更新") {
                if let pending = pendingUpdate {
                    pendingUpdate = nil
                    Task { await performCapsuleUpdate(pending.route) }
                }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("当前版本 \(pendingUpdate?.route.declaration.version ?? "")，可更新到 \(pendingUpdate?.version ?? "")。更新由 zContainer 下载并签名，替换后下次进入应用生效。")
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
        .textFieldAlert(
            isPresented: $newFolderInput.show,
            title: "lc.common.enterNewFolderName".loc,
            text: $newFolderInput.initVal,
            placeholder: "",
            action: { newText in
                newFolderInput.close(result: newText)
            },
            actionCancel: {_ in
                newFolderInput.close(result: "")
            }
        )
        .textFieldAlert(
            isPresented: $renameFileInput.show,
            title: "lc.common.enterNewName".loc,
            text: $renameFileInput.initVal,
            placeholder: "",
            action: { newText in
                renameFileInput.close(result: newText)
            },
            actionCancel: {_ in
                renameFileInput.close(result: "")
            }
        )
        .betterFileImporter(isPresented: $choosingTweak, types: [.dylib, .lcFramework], multiple: true, callback: { fileUrls in
            Task { await startInstallTweak(fileUrls) }
        }, onDismiss: {
            choosingTweak = false
        })
        .confirmationDialog("提取模块", isPresented: $extractSourceShow, titleVisibility: .visible) {
            Button("从已安装应用提取") {
                extractSession = LCTweakExtractSession(source: .installedApp, destination: baseUrl)
            }
            Button("从 IPA 文件提取") {
                choosingIPA = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("把应用里的 .dylib / .framework 模块复制到当前模块文件夹。")
        }
        .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            if let fileUrl = fileUrls.first {
                // Wait for the document picker to finish dismissing before
                // presenting the extraction sheet.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    extractSession = LCTweakExtractSession(source: .ipa(fileUrl), destination: baseUrl)
                }
            }
        }, onDismiss: {
            choosingIPA = false
        })
        .sheet(item: $extractSession) { session in
            LCTweakExtractView(session: session) {
                // Extracted modules land enabled, so they are
                // signed right away like imported ones; one
                // that won't sign is disabled again instead
                // of failing at guest launch.
                loadItems()
                loadDeclarations()
                Task { await autoSignScan() }
            }
        }
        .sheet(isPresented: Binding(
            get: { moveItem != nil },
            set: { if !$0 { moveItem = nil } }
        )) {
            moveDestinationList
        }
        .alert(
            "已有同名模块",
            isPresented: Binding(
                get: { moveConflict != nil },
                set: { if !$0 { moveConflict = nil } }
            )
        ) {
            Button("覆盖", role: .destructive) {
                if let conflict = moveConflict {
                    moveConflict = nil
                    performMove(conflict.item, to: conflict.destination, overwrite: true)
                }
            }
            Button("跳过") {
                moveConflict = nil
            }
            Button("取消", role: .cancel) {
                moveConflict = nil
            }
        } message: {
            Text("\(moveConflict?.label ?? "") 里已有 \(moveConflict?.item.displayName ?? "")，覆盖后原模块会被替换。")
        }
        // list once per view identity, before the first frame, so coming back
        // from a subfolder keeps the order of items added in this session.
        // The update check runs on every appearance (2.0.0.9): coming
        // back from a module's settings page, or into the list at
        // all, refreshes the update badges in the background instead
        // of waiting for a manual check inside the settings page.
        .onAppear {
            if !hasLoaded {
                hasLoaded = true
                loadItems()
                loadDeclarations()
                Task {
                    await checkModuleUpdates()
                    await autoSignScan()
                }
            } else {
                loadDeclarations()
                Task {
                    await checkModuleUpdates()
                }
            }
        }
        // Modules copied in with the Files app while zContainer was
        // in the background show up (and get signed) on return.
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, hasLoaded else { return }
            loadItems()
            loadDeclarations()
            Task {
                await checkModuleUpdates()
                await autoSignScan()
            }
        }
    }

    /// A row's leading part: its symbol, its name on one line (the
    /// declaration's name for a module that ships one, else the file
    /// name without its extension), and a version line under a declared
    /// module's name. Folders keep their hidden link so the row
    /// navigates without the toggle triggering it.
    @ViewBuilder
    func moduleRowContent(_ tweakItem: LCTweakItem) -> some View {
        if tweakItem.isFolder && !tweakItem.isFramework {
            ZStack {
                NavigationLink {
                    LCTweakFolderView(baseUrl: tweakItem.fileUrl, isRoot: false)
                } label: {
                    EmptyView()
                }
                .opacity(0)
                moduleRowLabel(tweakItem)
            }
        } else {
            moduleRowLabel(tweakItem)
        }
    }

    private func moduleRowLabel(_ tweakItem: LCTweakItem) -> some View {
        let declaration = declarations[tweakItem.displayName]
        let updateVersion = updateVersions[tweakItem.displayName]

        return HStack(spacing: 10) {
            Image(systemName: rowSymbol(tweakItem))
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(declaration?.name ?? tweakItem.titleName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let declaration {
                    Text(updateVersion.map { "版本 \(declaration.version) · 有新版本 \($0)" } ?? "版本 \(declaration.version)")
                        .font(.system(.caption))
                        .foregroundStyle(updateVersion == nil ? Color.secondary : Color.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let updateVersion, let declaration {
                // The capsule is the update (2.0.0.10): a full
                // 44pt tap target that confirms, downloads and
                // replaces in place, then offers to restart the
                // guests still running the old module.
                Button {
                    pendingUpdate = (
                        route: ModuleSettingsRoute(declaration: declaration, itemURL: tweakItem.fileUrl),
                        version: updateVersion
                    )
                } label: {
                    Group {
                        if updatingModule == tweakItem.displayName {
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
                    .font(.system(.subheadline).weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.orange))
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(updatingModule != nil)
                .accessibilityLabel("更新到 \(updateVersion)")
            }
            if tweakItem.isFolder && !tweakItem.isFramework {
                Image(systemName: "chevron.forward")
                    .font(.system(.footnote).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .opacity(tweakItem.isEnabled ? 1 : 0.4)
    }

    private func rowSymbol(_ tweakItem: LCTweakItem) -> String {
        if tweakItem.isFolder && !tweakItem.isFramework {
            return "folder.fill"
        }
        if tweakItem.isFramework {
            return "shippingbox.fill"
        }
        if tweakItem.isTweak {
            return "building.columns.fill"
        }
        return "document.fill"
    }

    /// Reads each module's settings declaration (2.0.0.7). The
    /// gear and the update marker only appear for modules that
    /// ship one; everything else renders as before.
    func loadDeclarations() {
        var loaded: [String: ModuleDeclaration] = [:]
        for item in tweakItems where item.isTweak || item.isFramework {
            if let declaration = ModuleDeclarationLoader.declaration(for: item.fileUrl) {
                loaded[item.displayName] = declaration
            }
        }
        declarations = loaded
    }

    /// Host-side update check: a module row shows an update
    /// marker when its feed carries a newer version, so updates
    /// are visible in zContainer without entering SideStore.
    /// Runs through ModuleUpdateCenter, so the row markers and
    /// the Settings badges always agree (2.0.0.9).
    func checkModuleUpdates() async {
        await ModuleUpdateCenter.shared.checkAll()
        for (name, declaration) in declarations {
            updateVersions[name] = ModuleUpdateCenter.shared.updateVersion(for: declaration)
        }
    }

    /// A capsule update (2.0.0.10): the same host-side
    /// download-verify-sign-replace the settings page runs,
    /// driven from the row. Guests already running keep the
    /// old module loaded, so a landed update offers to close
    /// them; with none running it just reports.
    func performCapsuleUpdate(_ route: ModuleSettingsRoute) async {
        let store = ModuleSettingsStore(declaration: route.declaration, itemURL: route.itemURL)
        store.load()
        updatingModule = route.itemURL.lastPathComponent.hasSuffix(LCTweakItem.disabledSuffix)
            ? String(route.itemURL.lastPathComponent.dropLast(LCTweakItem.disabledSuffix.count))
            : route.itemURL.lastPathComponent
        await store.performUpdate()
        updatingModule = nil
        loadDeclarations()
        await checkModuleUpdates()
        let status = store.statusMessage ?? ""
        if status.contains("已更新到") {
            let version = store.localVersion
            if MultitaskManager.isMultitasking() {
                restartPrompt = (name: route.declaration.name, version: version)
            } else {
                updateOutcome = "\(route.declaration.name) 已更新到 \(version)，下次进入应用生效。"
            }
        } else {
            updateOutcome = status.isEmpty ? "更新失败" : status
        }
    }

    /// Page scan: sign enabled modules in this folder tree whose
    /// signature is invalid (manual copies included), so they work
    /// without the force-sign button. Failures disable the module
    /// and land in ZCSS.log; the list refreshes only when signing
    /// changed something.
    func autoSignScan() async {
        guard LCUtils.tweakAutoSignEnabled, !isTweakSigning else {
            return
        }
        isTweakSigning = true
        defer {
            isTweakSigning = false
        }
        do {
            let signed = try await LCUtils.signTweaks(tweakFolderUrl: baseUrl, recursive: true, includeDisabled: false, disableOnFailure: true)
            if !signed.isEmpty {
                loadItems()
            }
        } catch {
            LCUtils.zcLog("tweak-autosign: page scan \(baseUrl.lastPathComponent): \(error.localizedDescription)")
            loadItems()
        }
    }

    /// Sign one just-enabled or just-imported module. On failure
    /// the module is disabled again (fail-closed) and the error
    /// surfaces; without a certificate it stays enabled and the
    /// launch preflight signs it once a certificate exists.
    func autoSignItem(_ itemURL: URL) async {
        guard LCUtils.tweakAutoSignEnabled else {
            return
        }
        isTweakSigning = true
        defer {
            isTweakSigning = false
        }
        let result = await LCUtils.signTweakItems([itemURL], disableOnFailure: true)
        if !result.failedItems.isEmpty {
            loadItems()
            errorInfo = "lc.tweakView.autoSignFailed".localizeWithFormat(result.failedItems.map { $0.lastPathComponent }.joined(separator: ", "))
            errorShow = true
        }
    }

    func loadItems() {
        var tmpTweakItems : [LCTweakItem] = []
        let fm = FileManager()
        do {
            let files = try fm.contentsOfDirectory(atPath: baseUrl.path)
            for fileName in files {
                let fileUrl = baseUrl.appendingPathComponent(fileName)
                var isFolder : ObjCBool = false
                fm.fileExists(atPath: fileUrl.path, isDirectory: &isFolder)
                let isEnabled = !fileName.hasSuffix(LCTweakItem.disabledSuffix)
                let baseName = isEnabled ? fileName : String(fileName.dropLast(LCTweakItem.disabledSuffix.count))
                // A module's .module.json sidecar is part of
                // its module row (declaration, settings,
                // updates), not a row of its own (2.0.0.20).
                if baseName.hasSuffix(".module.json") {
                    continue
                }
                let isFramework = isFolder.boolValue && baseName.hasSuffix(".framework")
                let isTweak = !isFolder.boolValue && baseName.hasSuffix(".dylib")
                tmpTweakItems.append(LCTweakItem(fileUrl: fileUrl, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: isEnabled))
            }
            tweakItems = tmpTweakItems
        } catch {
            NSLog("[LC] failed to load tweaks \(error.localizedDescription)")
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func setTweakEnabled(tweakItem: LCTweakItem, enabled: Bool) {
        guard let updated = tweakItem.settingEnabled(enabled, in: baseUrl) else {
            errorShow = true
            errorInfo = "lc.tweakView.toggleFailed".loc
            return
        }
        guard let index = tweakItems.firstIndex(of: tweakItem) else {
            return
        }
        tweakItems[index] = updated
        // Enabling signs just this module right away.
        if enabled {
            Task { await autoSignItem(updated.fileUrl) }
        }
    }

    func deleteTweakItem(indexSet: IndexSet) {
        var indexToRemove : [Int] = []
        let fm = FileManager()
        do {
            for i in indexSet {
                let tweakItem = tweakItems[i]
                try fm.removeItem(at: tweakItem.fileUrl)
                indexToRemove.append(i)
            }
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        if isRoot {
            for iToRemove in indexToRemove {
                sharedModel.tweakFolderNames.removeAll(where: { s in
                    return s == tweakItems[iToRemove].displayName
                })
            }
        }

        tweakItems.remove(atOffsets: IndexSet(indexToRemove))
    }

    func deleteTweakItem(tweakItem: LCTweakItem) {
        var indexToRemove : Int?
        let fm = FileManager()
        do {

            try fm.removeItem(at: tweakItem.fileUrl)
            indexToRemove = tweakItems.firstIndex(where: { s in
                return s == tweakItem
            })
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }

        guard let indexToRemove = indexToRemove else {
            return
        }
        tweakItems.remove(at: indexToRemove)
        if isRoot {
            sharedModel.tweakFolderNames.removeAll(where: { s in
                return s == tweakItem.displayName
            })
        }
    }
    
    func renameTweakItem(tweakItem: LCTweakItem) async {
        guard let newName = await renameFileInput.open(initVal: tweakItem.displayName), newName != "" else {
            return
        }

        let indexToRename = tweakItems.firstIndex(where: { s in
            return s == tweakItem
        })
        guard let indexToRename = indexToRename else {
            return
        }
        let newFileName = tweakItem.isEnabled ? newName : newName + LCTweakItem.disabledSuffix
        let newUrl = self.baseUrl.appendingPathComponent(newFileName)

        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        tweakItems.remove(at: indexToRename)
        let newTweakItem = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: tweakItem.isEnabled)
        tweakItems.insert(newTweakItem, at: indexToRename)

        if isRoot {
            // The apps set to the folder follow it to its new name.
            if tweakItem.isFolder {
                let followers = (sharedModel.apps + sharedModel.hiddenApps).filter { app in
                    let base = app.appInfo.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
                    return app.uiTweakFolder == tweakItem.displayName && base.standardizedFileURL == baseUrl.standardizedFileURL
                }
                for app in followers {
                    app.uiTweakFolder = newName
                }
            }
            let indexToRename2 = sharedModel.tweakFolderNames.firstIndex(of: tweakItem.displayName)
            guard let indexToRename2 = indexToRename2 else {
                return
            }
            sharedModel.tweakFolderNames.remove(at: indexToRename2)
            sharedModel.tweakFolderNames.insert(newName, at: indexToRename2)

        }
    }
    
    func signAllTweaks() async {
        do {
            defer {
                isTweakSigning = false
            }
            
            try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: true) { p in
                isTweakSigning = true
            }

        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func createNewFolder() async {
        guard let newName = await newFolderInput.open(), newName != "" else {
            return
        }
        let fm = FileManager()
        let dest = baseUrl.appendingPathComponent(newName)
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        tweakItems.append(LCTweakItem(fileUrl: dest, isFolder: true, isFramework: false, isTweak: false, isEnabled: true))
        if isRoot {
            sharedModel.tweakFolderNames.append(newName)
        }
    }
    
    /// Where a module can move to (2.0.0.96): the global
    /// folder and every app folder under both tweak roots,
    /// the folder it already sits in left out. Loading
    /// follows the folder, so moving is the whole switch.
    private var moveDestinations: [(label: String, url: URL)] {
        let fm = FileManager.default
        var destinations: [(label: String, url: URL)] = []
        let roots: [(label: String, url: URL, suffix: String)] = [
            ("全局（TweakLoader）", LCPath.tweakPath, ""),
            ("全局（共享）", LCPath.lcGroupTweakPath, "（共享）"),
        ]
        for root in roots {
            // The shared root is the global root itself on
            // setups without an app group; listing it twice
            // would offer every folder twice.
            if !root.suffix.isEmpty,
               root.url.standardizedFileURL == LCPath.tweakPath.standardizedFileURL {
                continue
            }
            destinations.append((root.label, root.url))
            let names = (try? fm.contentsOfDirectory(atPath: root.url.path)) ?? []
            for name in names.sorted() {
                let url = root.url.appendingPathComponent(name)
                var isFolder: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isFolder),
                      isFolder.boolValue,
                      !name.hasPrefix("."),
                      !name.hasSuffix(".framework"),
                      !name.hasSuffix(LCTweakItem.disabledSuffix) else {
                    continue
                }
                destinations.append((name + root.suffix, url))
            }
        }
        return destinations.filter {
            $0.url.standardizedFileURL != baseUrl.standardizedFileURL
        }
    }

    /// The destination list for the module being moved.
    private var moveDestinationList: some View {
        NavigationView {
            List {
                ForEach(moveDestinations, id: \.url) { destination in
                    Button {
                        let item = moveItem
                        moveItem = nil
                        if let item {
                            // Let the sheet finish dismissing
                            // before a conflict alert can show.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                startMove(item, to: destination.url, label: destination.label)
                            }
                        }
                    } label: {
                        Label(destination.label, systemImage: "folder")
                            .foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle("移动到文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { moveItem = nil }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    /// Starts a move, asking first when the destination
    /// already holds a module of the same name, enabled
    /// or disabled.
    private func startMove(_ item: LCTweakItem, to destination: URL, label: String) {
        let fm = FileManager.default
        let clash = [item.displayName, item.displayName + LCTweakItem.disabledSuffix].contains {
            fm.fileExists(atPath: destination.appendingPathComponent($0).path)
        }
        if clash {
            moveConflict = (item, destination, label)
        } else {
            performMove(item, to: destination, overwrite: false)
        }
    }

    /// Moves the module file, and its settings declaration
    /// sidecar with it, so the gear and updates follow.
    /// Overwriting removes the destination's same-name
    /// copies first; the move itself is a same-volume
    /// rename, so the module is never half-copied. A
    /// running guest keeps the module it loaded; the new
    /// folder decides from the next launch.
    private func performMove(_ item: LCTweakItem, to destination: URL, overwrite: Bool) {
        let fm = FileManager.default
        let sidecarName = item.displayName + ".module.json"
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            if overwrite {
                for name in [item.displayName,
                             item.displayName + LCTweakItem.disabledSuffix,
                             sidecarName] {
                    try? fm.removeItem(at: destination.appendingPathComponent(name))
                }
            }
            try fm.moveItem(at: item.fileUrl,
                            to: destination.appendingPathComponent(item.fileUrl.lastPathComponent))
            let sidecar = baseUrl.appendingPathComponent(sidecarName)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.removeItem(at: destination.appendingPathComponent(sidecarName))
                try fm.moveItem(at: sidecar,
                                to: destination.appendingPathComponent(sidecarName))
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        loadItems()
        loadDeclarations()
    }

    func startInstallTweak(_ urls: [URL]) async {
        var importedUrls: [URL] = []
        do {
            let fm = FileManager()

            for fileUrl in urls {
                // handle deb file
                if(!fileUrl.isFileURL) {
                    throw "lc.tweakView.notFileError %@".localizeWithFormat(fileUrl.lastPathComponent)
                }
                let toPath = self.baseUrl.appendingPathComponent(fileUrl.lastPathComponent)
                try fm.moveItem(at: fileUrl, to: toPath)
                LCParseMachO((toPath.path as NSString).utf8String, false) { path, header, _, _, _ in
                    LCPatchAddRPath(path, header);
                }

                let isFramework = toPath.lastPathComponent.hasSuffix(".framework")
                let isTweak = toPath.lastPathComponent.hasSuffix(".dylib")
                self.tweakItems.append(LCTweakItem(fileUrl: toPath, isFolder: false, isFramework: isFramework, isTweak: isTweak, isEnabled: true))
                importedUrls.append(toPath)
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }

        // Sign just the imported modules right away; a module that
        // won't sign is disabled again instead of failing silently
        // at guest launch.
        guard LCUtils.tweakAutoSignEnabled, !importedUrls.isEmpty else {
            return
        }
        isTweakSigning = true
        let result = await LCUtils.signTweakItems(importedUrls, disableOnFailure: true)
        isTweakSigning = false
        if !result.failedItems.isEmpty {
            loadItems()
            errorInfo = "lc.tweakView.autoSignFailed".localizeWithFormat(result.failedItems.map { $0.lastPathComponent }.joined(separator: ", "))
            errorShow = true
        }
    }
}
