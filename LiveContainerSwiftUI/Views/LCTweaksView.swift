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
    // Whether the file is currently validly signed on disk.
    // Read from the real code signature (checkCodeSignature),
    // never from a stored flag, so the mark cannot lie.
    let isSigned: Bool
    // Aggregate signature state of the plugins inside a
    // folder (always .none for non-folders). Computed when
    // the item is built, from the same per-plugin check the
    // plugin rows use. No default here: a let with a default
    // is already initialised, so the explicit init below could
    // not assign it again — the default lives on the init's
    // parameter instead.
    let folderSignState: LCFolderSignState

    /// Aggregate signature state of the plugins inside a
    /// folder, for the folder row's leading mark.
    enum LCFolderSignState {
        /// No signable plugin inside (or not a folder): no mark.
        case none
        /// At least one signable plugin inside, all signed.
        case allSigned
        /// At least one signable plugin inside, at least one unsigned.
        case someUnsigned
    }

    /// Explicit memberwise init. The compiler does not
    /// synthesise a memberwise init taking the defaulted
    /// folderSignState (the build failed with "extra argument"
    /// at every call site that passed it), so the call sites
    /// pass it explicitly here. Defaults to .none so the
    /// plain-file call sites need no change.
    init(fileUrl: URL, isFolder: Bool, isFramework: Bool, isTweak: Bool, isEnabled: Bool, isSigned: Bool, folderSignState: LCFolderSignState = .none) {
        self.fileUrl = fileUrl
        self.isFolder = isFolder
        self.isFramework = isFramework
        self.isTweak = isTweak
        self.isEnabled = isEnabled
        self.isSigned = isSigned
        self.folderSignState = folderSignState
    }

    var displayName: String {
        let name = fileUrl.lastPathComponent
        return isEnabled ? name : String(name.dropLast(LCTweakItem.disabledSuffix.count))
    }

    static let disabledSuffix = ".disabled"

    // True when the plugin's executable carries a valid code
    // signature right now. Only .dylib files and .framework
    // bundles are signable; anything else is never marked.
    static func isExecutableSigned(fileUrl: URL, isFramework: Bool, isTweak: Bool) -> Bool {
        guard isFramework || isTweak else { return false }
        let executableURL: URL
        if isFramework {
            guard let bundle = Bundle(url: fileUrl), let exec = bundle.executableURL else { return false }
            executableURL = exec
        } else {
            executableURL = fileUrl
        }
        return checkCodeSignature((executableURL.path as NSString).utf8String)
    }

    // Aggregate signature state of the plugins inside a
    // folder. All-or-nothing: the folder reads signed only
    // when every signable plugin inside is signed, otherwise
    // unsigned — one unsigned plugin makes the whole folder
    // unsigned. A folder with no signable plugin inside shows
    // no mark at all.
    // Each plugin is judged by the same isExecutableSigned
    // check the plugin rows use, and nested folders are
    // scanned too, so the mark matches what the folder shows
    // when opened.
    static func aggregateSignState(folderUrl: URL) -> LCFolderSignState {
        aggregateSignState(folderUrl: folderUrl, depth: 0)
    }

    private static func aggregateSignState(folderUrl: URL, depth: Int) -> LCFolderSignState {
        // Tweak folders are shallow; cap the recursion so a
        // symlink loop (or a pathological nest) cannot spin.
        guard depth < 4 else { return .none }
        let fm = FileManager()
        guard let files = try? fm.contentsOfDirectory(atPath: folderUrl.path) else { return .none }
        var foundSignable = false
        var allSigned = true
        for fileName in files {
            let fileUrl = folderUrl.appendingPathComponent(fileName)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: fileUrl.path, isDirectory: &isDir)
            let isEnabled = !fileName.hasSuffix(disabledSuffix)
            let baseName = isEnabled ? fileName : String(fileName.dropLast(disabledSuffix.count))
            if isDir.boolValue {
                if baseName.hasSuffix(".framework") {
                    foundSignable = true
                    if !isExecutableSigned(fileUrl: fileUrl, isFramework: true, isTweak: false) {
                        allSigned = false
                    }
                } else {
                    // Nested folder: its plugins count too.
                    let sub = aggregateSignState(folderUrl: fileUrl, depth: depth + 1)
                    if sub != .none {
                        foundSignable = true
                        if sub != .allSigned {
                            allSigned = false
                        }
                    }
                }
            } else if baseName.hasSuffix(".dylib") {
                foundSignable = true
                if !isExecutableSigned(fileUrl: fileUrl, isFramework: false, isTweak: true) {
                    allSigned = false
                }
            }
        }
        guard foundSignable else { return .none }
        return allSigned ? .allSigned : .someUnsigned
    }
}

struct LCTweakFolderView : View {
    @State var baseUrl : URL
    @State var tweakItems : [LCTweakItem]
    private var isRoot : Bool
    @EnvironmentObject private var sharedModel: SharedModel
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    
    @StateObject private var newFolderInput = InputHelper()
    
    @StateObject private var renameFileInput = InputHelper()
    
    @State private var choosingTweak = false
    
    @State private var isTweakSigning = false
    
    init(baseUrl: URL, isRoot: Bool = false) {
        _baseUrl = State(initialValue: baseUrl)
        self.isRoot = isRoot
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
                let isFramework = isFolder.boolValue && baseName.hasSuffix(".framework")
                let isTweak = !isFolder.boolValue && baseName.hasSuffix(".dylib")
                let isSigned = LCTweakItem.isExecutableSigned(fileUrl: fileUrl, isFramework: isFramework, isTweak: isTweak)
                let folderState: LCTweakItem.LCFolderSignState = (isFolder.boolValue && !isFramework)
                    ? LCTweakItem.aggregateSignState(folderUrl: fileUrl)
                    : .none
                tmpTweakItems.append(LCTweakItem(fileUrl: fileUrl, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: isEnabled, isSigned: isSigned, folderSignState: folderState))
            }
            _tweakItems = State(initialValue: tmpTweakItems)
        } catch {
            NSLog("[LC] failed to load tweaks \(error.localizedDescription)")
            _errorShow = State(initialValue: true)
            _errorInfo = State(initialValue: error.localizedDescription)
            _tweakItems = State(initialValue: [])
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(tweakItems, id:\.self) { tweakItem in
                    HStack {
                        signMark(for: tweakItem)
                            .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        // One uniform container for every row
                        // type (Ann 2026-12-09): the folder row
                        // used to be a ZStack while plugin rows
                        // were loose Group children of the outer
                        // HStack, so spacing differed and the
                        // folder icon/name sat left of the rest.
                        HStack {
                            rowLabel(tweakItem.displayName, systemImage: tweakItem.isFolder && !tweakItem.isFramework ? "folder.fill" : tweakItem.isFramework ? "shippingbox.fill" : tweakItem.isTweak ? "building.columns.fill" : "document.fill")
                            Spacer()
                            if tweakItem.isFolder && !tweakItem.isFramework {
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary).lcTextHalo()
                            }
                        }
                        .overlay {
                            if tweakItem.isFolder && !tweakItem.isFramework {
                                // hidden link so the row navigates without the toggle triggering it
                                NavigationLink {
                                    LCTweakFolderView(baseUrl: tweakItem.fileUrl, isRoot: false)
                                } label: {
                                    EmptyView()
                                }
                                .opacity(0)
                            }
                        }
                        .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        if tweakItem.displayName != "TweakLoader.dylib" {
                            Toggle("", isOn: Binding(
                                get: { tweakItem.isEnabled },
                                set: { setTweakEnabled(tweakItem: tweakItem, enabled: $0) }
                            ))
                            .labelsHidden()
                        }
                    }
                    .contextMenu {
                        Button {
                            Task { await renameTweakItem(tweakItem: tweakItem)}
                        } label: {
                            Label("lc.common.rename".loc, systemImage: "pencil")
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
                        .foregroundStyle(.primary)
                        .font(.system(size: 12))
                } else {
                    Text("lc.tweakView.appFolderDesc".loc)
                        .foregroundStyle(.primary)
                        .font(.system(size: 12))
                }
            }
            .listRowBackground(LCGlassRowBackground())
            .listRowSeparator(.hidden)
        }
        .lcTextHalo()
        .lcWallpaperBackground()
        .onAppear {
            refreshSignedStates()
        }
        .navigationTitle(isRoot ? "lc.tabView.tweaks".loc : baseUrl.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if isRoot {
                    LCSideStoreEntryButton()
                }
            }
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
        .betterFileImporter(isPresented: $choosingTweak, types: [.dylib, .lcFramework, /*.deb*/], multiple: true, callback: { fileUrls in
            Task { await startInstallTweak(fileUrls) }
        }, onDismiss: {
            choosingTweak = false
        })
    }
    
    /// Leading signature mark for one row. Signable plugins
    /// (dylib / framework) always show one — signed green,
    /// unsigned orange (the same orange the post-sign toast
    /// uses for "nothing signed"); folder rows show the
    /// aggregate of the plugins inside; anything else shows
    /// nothing. Compact (caption2) so it never stretches the
    /// row.
    /// Row icon + name with a fixed-width icon column
    /// (Ann 2026-12-09): SF Symbols have different
    /// intrinsic widths, so plain Labels start names at
    /// different x positions — the wide folder glyph
    /// crowded the signed mark and its name sat left of
    /// the dylib names. Explicit HStack, same column
    /// for every row type.
    private func rowLabel(_ name: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.blue)
                .frame(width: 28, alignment: .center)
            Text(name)
        }
    }

    @ViewBuilder
    private func signMark(for tweakItem: LCTweakItem) -> some View {
        if tweakItem.isTweak || tweakItem.isFramework {
            signMarkLabel(signed: tweakItem.isSigned)
        } else if tweakItem.isFolder {
            switch tweakItem.folderSignState {
            case .allSigned:
                signMarkLabel(signed: true)
            case .someUnsigned:
                signMarkLabel(signed: false)
            case .none:
                EmptyView()
            }
        }
    }

    /// The mark itself: seal icon + Signed / Unsigned text.
    /// Green checkmark seal when signed, red xmark seal when not.
    private func signMarkLabel(signed: Bool) -> some View {
        HStack(spacing: 2) {
            Image(systemName: signed ? "checkmark.seal.fill" : "xmark.seal.fill")
                .font(.system(size: 17))
            Text(signed ? "lc.tweakView.signed".loc : "lc.tweakView.unsigned".loc)
                .font(.caption2.weight(.semibold))
                .fixedSize()
        }
        .foregroundColor(signed ? .green : .red)
    }

    // Re-check every row's code signature on disk. This is what
    // the signed marks show, so a mark is only ever set when the
    // file is actually validly signed. Folder aggregates are
    // re-computed too.
    func refreshSignedStates() {
        tweakItems = tweakItems.map { item in
            LCTweakItem(fileUrl: item.fileUrl, isFolder: item.isFolder, isFramework: item.isFramework, isTweak: item.isTweak, isEnabled: item.isEnabled, isSigned: LCTweakItem.isExecutableSigned(fileUrl: item.fileUrl, isFramework: item.isFramework, isTweak: item.isTweak), folderSignState: (item.isFolder && !item.isFramework) ? LCTweakItem.aggregateSignState(folderUrl: item.fileUrl) : .none)
        }
    }

    func setTweakEnabled(tweakItem: LCTweakItem, enabled: Bool) {
        if tweakItem.isEnabled == enabled {
            return
        }
        let displayName = tweakItem.displayName
        let newName = enabled ? displayName : displayName + LCTweakItem.disabledSuffix
        let newUrl = baseUrl.appendingPathComponent(newName)
        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        guard let index = tweakItems.firstIndex(of: tweakItem) else {
            return
        }
        tweakItems[index] = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: enabled, isSigned: tweakItem.isSigned, folderSignState: tweakItem.folderSignState)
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
        let newTweakItem = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: tweakItem.isEnabled, isSigned: tweakItem.isSigned, folderSignState: tweakItem.folderSignState)
        tweakItems.insert(newTweakItem, at: indexToRename)

        if isRoot {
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
            refreshSignedStates()

        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func createNewFolder() async {
        guard let newName = await renameFileInput.open(), newName != "" else {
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
        tweakItems.append(LCTweakItem(fileUrl: dest, isFolder: true, isFramework: false, isTweak: false, isEnabled: true, isSigned: false))
        if isRoot {
            sharedModel.tweakFolderNames.append(newName)
        }
    }
    
    func startInstallTweak(_ urls: [URL]) async {
        do {
            let fm = FileManager()
            // Sign right after import: a guest restored on relaunch
            // loads global tweaks without passing the launch signing.
            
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
                let isSigned = LCTweakItem.isExecutableSigned(fileUrl: toPath, isFramework: isFramework, isTweak: isTweak)
                self.tweakItems.append(LCTweakItem(fileUrl: toPath, isFolder: false, isFramework: isFramework, isTweak: isTweak, isEnabled: true, isSigned: isSigned))
            }
            try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: false)
            refreshSignedStates()
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true            
            return
        }
    }
}

struct LCTweaksView: View {
    var body: some View {
        NavigationView {
            LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
        }
        .navigationViewStyle(StackNavigationViewStyle())

    }
}

