//
//  LCTweakExtractView.swift
//  LiveContainerSwiftUI
//
//  Extract .dylib / .framework modules from an IPA file or from an app
//  already installed in zContainer, and import the selected ones into
//  the current tweak folder (the same flat folder LCTweakFolderView shows).
//  Ported from LinkPass888's LiveContainer fork (2.0.0.96), logic kept
//  as upstream; only the strings are zContainer's own Chinese literals,
//  since the fork's localisation keys don't exist here.
//

import Foundation
import SwiftUI

// MARK: - Candidate model

struct LCTweakCandidate: Identifiable, Hashable, Sendable {
    let sourceURL: URL
    /// File/bundle name, e.g. `Foo.dylib` or `Bar.framework`. This is also
    /// the name it gets in the tweak folder.
    let name: String
    /// Path relative to the .app bundle, e.g. `Frameworks/Bar.framework`.
    let relativePath: String
    let isFramework: Bool
    let size: Int64

    var id: String { sourceURL.path }
}

enum LCTweakConflictPolicy {
    case overwrite
    case skip
}

struct LCTweakImportResult: Sendable {
    var importedNames: [String] = []
    var skippedNames: [String] = []
}

struct LCTweakIPAExtraction: Sendable {
    let workDirectory: URL
    let appName: String
    let candidates: [LCTweakCandidate]
}

// MARK: - Scanning / extracting / importing

enum LCTweakExtractor {

    /// Scan the .app bundle root and its `Frameworks/` folder (only those
    /// two levels) for `.dylib` files and `.framework` bundles.
    /// Symlinks are not followed, and LiveContainer's own TweakLoader is
    /// excluded since importing it would clash with the built-in one.
    static func scan(appBundleURL: URL) -> [LCTweakCandidate] {
        var results: [LCTweakCandidate] = []
        collect(in: appBundleURL, relativePrefix: "", appBundleURL: appBundleURL, into: &results)
        collect(in: appBundleURL.appendingPathComponent("Frameworks", isDirectory: true),
                relativePrefix: "Frameworks/", appBundleURL: appBundleURL, into: &results)
        return results.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
    }

    private static func collect(in directory: URL, relativePrefix: String,
                                appBundleURL: URL, into results: inout [LCTweakCandidate]) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let entries = try? fm.contentsOfDirectory(at: directory,
                                                        includingPropertiesForKeys: Array(keys),
                                                        options: []) else {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            let isFramework = name.hasSuffix(".framework")
            let isDylib = name.hasSuffix(".dylib")
            guard isFramework || isDylib, name != "TweakLoader.dylib" else {
                continue
            }
            guard let values = try? entry.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true else {
                continue
            }
            if isFramework {
                guard values.isDirectory == true else { continue }
            } else {
                guard values.isRegularFile == true else { continue }
            }
            // The candidate must really live inside the app bundle; this
            // also rejects anything reached through a symlinked ancestor.
            guard isPath(entry, inside: appBundleURL) else {
                continue
            }
            let size = isFramework ? directorySize(at: entry) : Int64(values.fileSize ?? 0)
            results.append(LCTweakCandidate(sourceURL: entry,
                                            name: name,
                                            relativePath: relativePrefix + name,
                                            isFramework: isFramework,
                                            size: size))
        }
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                             options: []) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else {
                continue
            }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    static func isPath(_ url: URL, inside directory: URL) -> Bool {
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    /// Unpack an IPA into a fresh temporary directory with the existing
    /// libarchive-based `extract()` (which rejects entries that would land
    /// outside the destination), then scan the .app inside `Payload/`.
    /// The caller owns `workDirectory` and must remove it when done.
    static func extractIPA(at ipaURL: URL) async throws -> LCTweakIPAExtraction {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let workDirectory = fm.temporaryDirectory
                .appendingPathComponent("LCTweakExtract-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            do {
                let progress = Progress(totalUnitCount: 1)
                guard extract(ipaURL.path, workDirectory.path, progress) == 0 else {
                    throw "IPA 解包失败"
                }
                let payloadURL = workDirectory.appendingPathComponent("Payload", isDirectory: true)
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
                guard isPath(payloadURL, inside: workDirectory),
                      let entries = try? fm.contentsOfDirectory(at: payloadURL,
                                                                includingPropertiesForKeys: Array(keys),
                                                                options: []),
                      let appURL = entries.first(where: { entry in
                          guard entry.lastPathComponent.hasSuffix(".app"),
                                let values = try? entry.resourceValues(forKeys: keys) else {
                              return false
                          }
                          return values.isDirectory == true && values.isSymbolicLink != true
                      }),
                      isPath(appURL, inside: workDirectory) else {
                    throw "IPA 里没找到应用"
                }
                return LCTweakIPAExtraction(workDirectory: workDirectory,
                                            appName: appURL.lastPathComponent,
                                            candidates: scan(appBundleURL: appURL))
            } catch {
                try? fm.removeItem(at: workDirectory)
                throw error
            }
        }.value
    }

    /// Names among `candidates` that already exist in the destination
    /// folder, counting a disabled (`<name>.disabled`) copy as existing.
    static func conflictingNames(for candidates: [LCTweakCandidate], in destination: URL) -> [String] {
        let fm = FileManager.default
        let existing = (try? fm.contentsOfDirectory(atPath: destination.path)) ?? []
        var normalized = Set<String>()
        for name in existing {
            if name.hasSuffix(LCTweakItem.disabledSuffix) {
                normalized.insert(String(name.dropLast(LCTweakItem.disabledSuffix.count)))
            } else {
                normalized.insert(name)
            }
        }
        return candidates.map(\.name).filter { normalized.contains($0) }
    }

    /// Copy the selected candidates into the tweak folder. Copying (not
    /// moving) keeps installed apps intact. Each item is staged under a
    /// temporary name inside the destination first, so a failed copy never
    /// leaves a half-written module behind, and overwriting keeps the old
    /// copy until the new one is in place. Duplicate names within the
    /// selection keep the first and skip the rest.
    static func importCandidates(_ candidates: [LCTweakCandidate],
                                 to destination: URL,
                                 policy: LCTweakConflictPolicy) async throws -> LCTweakImportResult {
        try await Task.detached(priority: .userInitiated) {
            try importCandidatesSync(candidates, to: destination, policy: policy)
        }.value
    }

    private static func importCandidatesSync(_ candidates: [LCTweakCandidate],
                                             to destination: URL,
                                             policy: LCTweakConflictPolicy) throws -> LCTweakImportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var result = LCTweakImportResult()
        var seenNames = Set<String>()
        for candidate in candidates {
            // The destination name must be a single path component taken
            // from the source itself, never from archive metadata.
            guard candidate.name == candidate.sourceURL.lastPathComponent,
                  !candidate.name.isEmpty, candidate.name != ".", candidate.name != "..",
                  !candidate.name.contains("/") else {
                result.skippedNames.append(candidate.name)
                continue
            }
            guard seenNames.insert(candidate.name).inserted else {
                result.skippedNames.append(candidate.name)
                continue
            }
            let destURL = destination.appendingPathComponent(candidate.name)
            let disabledURL = destination.appendingPathComponent(candidate.name + LCTweakItem.disabledSuffix)
            let hasExisting = fm.fileExists(atPath: destURL.path) || fm.fileExists(atPath: disabledURL.path)
            if hasExisting && policy == .skip {
                result.skippedNames.append(candidate.name)
                continue
            }

            let stagingURL = destination.appendingPathComponent(".lc-import-\(UUID().uuidString)-\(candidate.name)")
            do {
                try fm.copyItem(at: candidate.sourceURL, to: stagingURL)
            } catch {
                try? fm.removeItem(at: stagingURL)
                throw error
            }

            // Swap the staged copy in, keeping any existing enabled and/or
            // disabled copy aside so it can be restored if the swap fails.
            var backups: [(backup: URL, original: URL)] = []
            do {
                for original in [destURL, disabledURL] where fm.fileExists(atPath: original.path) {
                    let backup = destination.appendingPathComponent(".lc-backup-\(UUID().uuidString)-\(original.lastPathComponent)")
                    try fm.moveItem(at: original, to: backup)
                    backups.append((backup, original))
                }
                try fm.moveItem(at: stagingURL, to: destURL)
            } catch {
                try? fm.removeItem(at: stagingURL)
                for (backup, original) in backups where !fm.fileExists(atPath: original.path) {
                    try? fm.moveItem(at: backup, to: original)
                }
                throw error
            }
            for (backup, _) in backups {
                try? fm.removeItem(at: backup)
            }

            // Same rpath patch the regular tweak import applies; signing
            // still happens later, before the guest app launches.
            LCParseMachO((destURL.path as NSString).utf8String, false) { path, header, _, _, _ in
                LCPatchAddRPath(path, header)
            }
            result.importedNames.append(candidate.name)
        }
        return result
    }
}

// MARK: - Session / entry view

struct LCTweakExtractSession: Identifiable {
    enum Source {
        case ipa(URL)
        case installedApp
    }

    let id = UUID()
    let source: Source
    /// Tweak folder the selected modules are imported into (the folder the
    /// user was browsing, global or app-specific).
    let destination: URL
}

struct LCTweakExtractView: View {
    let session: LCTweakExtractSession
    let onImported: () -> Void

    var body: some View {
        switch session.source {
        case .ipa(let ipaURL):
            LCTweakIPAExtractView(ipaURL: ipaURL, destination: session.destination, onImported: onImported)
        case .installedApp:
            LCTweakInstalledAppExtractView(destination: session.destination, onImported: onImported)
        }
    }
}

// MARK: - IPA loader

private struct LCTweakIPAExtractView: View {
    let ipaURL: URL
    let destination: URL
    let onImported: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var extraction: LCTweakIPAExtraction?
    @State private var errorShow = false
    @State private var errorInfo = ""

    var body: some View {
        NavigationView {
            Group {
                if let extraction {
                    LCTweakCandidateSelectionView(title: extraction.appName,
                                                  destination: destination,
                                                  candidates: extraction.candidates,
                                                  showsCancel: true,
                                                  onImported: onImported)
                } else {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("加载中")
                            .foregroundColor(.secondary)
                    }
                    .navigationTitle("从 IPA 文件提取")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { dismiss() }
                        }
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .task {
            do {
                let result = try await LCTweakExtractor.extractIPA(at: ipaURL)
                // The picker handed us a copy of the IPA; it is no longer needed.
                try? FileManager.default.removeItem(at: ipaURL)
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: result.workDirectory)
                    return
                }
                extraction = result
            } catch {
                try? FileManager.default.removeItem(at: ipaURL)
                if !Task.isCancelled {
                    errorInfo = error.localizedDescription
                    errorShow = true
                }
            }
        }
        .onDisappear {
            if let extraction {
                try? FileManager.default.removeItem(at: extraction.workDirectory)
            }
        }
        .alert("出错", isPresented: $errorShow) {
            Button("好") { dismiss() }
        } message: {
            Text(errorInfo)
        }
    }
}

// MARK: - Installed app picker

private struct LCTweakInstalledAppExtractView: View {
    let destination: URL
    let onImported: () -> Void

    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss

    private var apps: [LCAppModel] {
        var all = sharedModel.apps + sharedModel.arm32EmuApps
        // Hidden apps stay hidden unless the user has already unlocked them.
        if sharedModel.isHiddenAppUnlocked {
            all += sharedModel.hiddenApps
        }
        var seenPaths = Set<String>()
        return all.filter { app in
            guard let path = app.appInfo.bundlePath() else { return false }
            return seenPaths.insert(path).inserted
        }
    }

    private func bundleURL(for app: LCAppModel) -> URL? {
        guard let path = app.appInfo.bundlePath() else { return nil }
        return URL(fileURLWithPath: path)
    }

    var body: some View {
        NavigationView {
            Group {
                if apps.isEmpty {
                    Text("没有已安装的应用")
                        .foregroundColor(.secondary)
                } else {
                    List(apps, id: \.self) { app in
                        NavigationLink {
                            LCTweakCandidateSelectionView(title: app.displayName,
                                                          destination: destination,
                                                          appBundleURL: bundleURL(for: app),
                                                          showsCancel: false,
                                                          onImported: onImported)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.displayName)
                                Text(app.bundleIdentifier)
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("从已安装应用提取")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Candidate selection

private struct LCTweakCandidateSelectionView: View {
    let title: String
    let destination: URL
    /// Set when scanning an installed app lazily; nil when `candidates`
    /// were already produced by IPA extraction.
    var appBundleURL: URL? = nil
    var showsCancel: Bool
    let onImported: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [LCTweakCandidate]?
    @State private var selectedIDs: Set<String> = []
    @State private var isImporting = false
    @State private var conflictNames: [String] = []
    @State private var conflictShow = false
    @State private var skippedInfo = ""
    @State private var skippedShow = false
    @State private var errorShow = false
    @State private var errorInfo = ""

    init(title: String, destination: URL, candidates: [LCTweakCandidate],
         showsCancel: Bool, onImported: @escaping () -> Void) {
        self.title = title
        self.destination = destination
        self.showsCancel = showsCancel
        self.onImported = onImported
        _candidates = State(initialValue: candidates)
    }

    init(title: String, destination: URL, appBundleURL: URL?,
         showsCancel: Bool, onImported: @escaping () -> Void) {
        self.title = title
        self.destination = destination
        self.appBundleURL = appBundleURL
        self.showsCancel = showsCancel
        self.onImported = onImported
        _candidates = State(initialValue: nil)
    }

    private var selectedCandidates: [LCTweakCandidate] {
        (candidates ?? []).filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        Group {
            if let candidates {
                if candidates.isEmpty {
                    Text("这个应用里没有可提取的模块")
                        .foregroundColor(.secondary)
                        .padding()
                } else {
                    List {
                        Section {
                            ForEach(candidates) { candidate in
                                Button {
                                    toggle(candidate)
                                } label: {
                                    HStack {
                                        Image(systemName: selectedIDs.contains(candidate.id)
                                              ? "checkmark.circle.fill" : "circle")
                                            .foregroundColor(selectedIDs.contains(candidate.id) ? .accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Label(candidate.name,
                                                  systemImage: candidate.isFramework
                                                  ? "shippingbox.fill" : "building.columns.fill")
                                                .foregroundColor(.primary)
                                            Text("\(candidate.relativePath) · \(ByteCountFormatter.string(fromByteCount: candidate.size, countStyle: .file))")
                                                .font(.footnote)
                                                .foregroundColor(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            HStack {
                                Text("已选 \(selectedIDs.count) 个")
                                Spacer()
                                Button(selectedIDs.count == candidates.count
                                       ? "取消全选"
                                       : "全选") {
                                    if selectedIDs.count == candidates.count {
                                        selectedIDs.removeAll()
                                    } else {
                                        selectedIDs = Set(candidates.map(\.id))
                                    }
                                }
                                .font(.footnote)
                                .textCase(nil)
                            }
                        } footer: {
                            Text("选中的模块会复制到当前模块文件夹，下次进入应用生效。")
                        }
                    }
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("加载中")
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            if showsCancel {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .disabled(isImporting)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if isImporting {
                    ProgressView()
                } else {
                    Button("导入 (\(selectedIDs.count))") {
                        startImport()
                    }
                    .disabled(selectedIDs.isEmpty)
                }
            }
        }
        .task {
            guard candidates == nil, let appBundleURL else { return }
            let scanned = await Task.detached(priority: .userInitiated) {
                LCTweakExtractor.scan(appBundleURL: appBundleURL)
            }.value
            if !Task.isCancelled {
                candidates = scanned
            }
        }
        .alert("已有同名模块", isPresented: $conflictShow) {
            Button("覆盖", role: .destructive) {
                Task { await performImport(policy: .overwrite) }
            }
            Button("跳过同名的") {
                Task { await performImport(policy: .skip) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前文件夹里已有：\n\(conflictNames.joined(separator: "\n"))")
        }
        .alert("已跳过", isPresented: $skippedShow) {
            Button("好") { dismiss() }
        } message: {
            Text("这些模块没有导入：\n\(skippedInfo)")
        }
        .alert("出错", isPresented: $errorShow) {
            Button("好") {}
        } message: {
            Text(errorInfo)
        }
    }

    private func toggle(_ candidate: LCTweakCandidate) {
        if selectedIDs.contains(candidate.id) {
            selectedIDs.remove(candidate.id)
        } else {
            selectedIDs.insert(candidate.id)
        }
    }

    private func startImport() {
        let conflicts = LCTweakExtractor.conflictingNames(for: selectedCandidates, in: destination)
        if conflicts.isEmpty {
            Task { await performImport(policy: .skip) }
        } else {
            conflictNames = conflicts
            conflictShow = true
        }
    }

    @MainActor
    private func performImport(policy: LCTweakConflictPolicy) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let result = try await LCTweakExtractor.importCandidates(selectedCandidates,
                                                                     to: destination,
                                                                     policy: policy)
            onImported()
            if result.skippedNames.isEmpty {
                dismiss()
            } else {
                skippedInfo = result.skippedNames.joined(separator: "\n")
                skippedShow = true
            }
        } catch {
            // Some items may already have been imported before the failure.
            onImported()
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
}
