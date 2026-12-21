//
//  ModuleSettings.swift
//  LiveContainerSwiftUI
//
//  Module settings standard (2.0.0.7): a module ships a settings
//  declaration (embedded in its dylib as a __TEXT,__zc_module
//  JSON section, or as a <name>.module.json sidecar beside it);
//  zContainer renders the settings page uniformly from the
//  declaration and stores values in the module's own settings
//  file, which the module reads. Modules without a declaration
//  are unaffected, and a declared module on an older host simply
//  runs with its defaults. The declaration also carries the
//  module's update feed, so the host can check for updates, mark
//  the module row, and download + sign the update host-side
//  while SideStore is not running.
//

import Foundation
import SwiftUI
import CryptoKit

struct ModuleSettingItem: Codable, Hashable {
    var key: String
    var title: String
    /// toggle | readonly | button | choice
    var type: String
    var defaultValue: ModuleSettingValue?
    var options: [String]?
    var action: String?
}

enum ModuleSettingValue: Codable, Hashable {
    case bool(Bool)
    case string(String)
    case number(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        }
    }

    var boolValue: Bool {
        if case .bool(let value) = self { return value }
        return false
    }

    var displayText: String {
        switch self {
        case .bool(let value): return value ? "开" : "关"
        case .string(let value): return value
        case .number(let value): return value.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(value)) : String(value)
        }
    }
}

struct ModuleDeclaration: Codable, Hashable {
    var id: String
    var name: String
    var version: String
    var updateURL: String?
    /// Settings file path relative to Documents, e.g.
    /// "MyModule/settings.json".
    var settingsPath: String?
    var settings: [ModuleSettingItem]
    var info: [String: ModuleSettingValue]?

}

enum ModuleDeclarationLoader {
    /// Declaration for a module file: sidecar JSON first, then the
    /// embedded __zc_module Mach-O section. Modules without a
    /// declaration are plain modules: no settings page, no
    /// update feed.
    static func declaration(for itemURL: URL) -> ModuleDeclaration? {
        let fm = FileManager.default
        let baseName = itemURL.lastPathComponent.hasSuffix(LCTweakItem.disabledSuffix)
            ? String(itemURL.lastPathComponent.dropLast(LCTweakItem.disabledSuffix.count))
            : itemURL.lastPathComponent
        let sidecar = itemURL.deletingLastPathComponent()
            .appendingPathComponent(baseName + ".module.json")
        if let data = try? Data(contentsOf: sidecar),
           let declaration = try? JSONDecoder().decode(ModuleDeclaration.self, from: data) {
            return declaration
        }
        if let declaration = embeddedDeclaration(in: itemURL) {
            return declaration
        }
        return nil
    }

    /// The version a module reports: an embedded version marker
    /// when the module carries one, else its declaration version.
    static func localVersion(for itemURL: URL, declaration: ModuleDeclaration) -> String {
        if let marker = embeddedVersionMarker(in: itemURL) {
            return marker
        }
        return declaration.version
    }

    static func embeddedVersionMarker(in itemURL: URL) -> String? {
        guard let data = try? Data(contentsOf: itemURL, options: .mappedIfSafe) else {
            return nil
        }
        let needle = Data("STVersionMarker:".utf8)
        guard let range = data.range(of: needle) else {
            return nil
        }
        let tail = data[range.upperBound...].prefix(32)
        let allowed = CharacterSet(charactersIn: "0123456789.")
        var version = ""
        for byte in tail {
            let scalar = UnicodeScalar(byte)
            if allowed.contains(scalar) {
                version.append(Character(scalar))
            } else {
                break
            }
        }
        return version.isEmpty ? nil : version
    }

    /// Reads the JSON in the __TEXT,__zc_module section of an
    /// arm64 Mach-O dylib (fat binaries: first arm64 slice).
    static func embeddedDeclaration(in itemURL: URL) -> ModuleDeclaration? {
        guard let data = try? Data(contentsOf: itemURL, options: .mappedIfSafe), data.count > 32 else {
            return nil
        }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        func u64(_ offset: Int) -> UInt64 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }
        }
        var sliceOffset = 0
        let magic = u32(0)
        if magic == 0xcafebabe || magic == 0xbebafeca {
            // Fat: walk arch entries (big-endian fields) for arm64.
            func be32(_ offset: Int) -> UInt32 { u32(offset).byteSwapped }
            let count = Int(be32(4))
            var found = false
            for i in 0..<count {
                let entry = 8 + i * 20
                guard entry + 20 <= data.count else { break }
                if be32(entry) == 0x0100000c { // CPU_TYPE_ARM64
                    sliceOffset = Int(be32(entry + 8))
                    found = true
                    break
                }
            }
            guard found else { return nil }
        }
        guard sliceOffset + 32 <= data.count, u32(sliceOffset) == 0xfeedfacf else {
            return nil
        }
        let commandCount = Int(u32(sliceOffset + 16))
        var offset = sliceOffset + 32
        for _ in 0..<commandCount {
            guard offset + 8 <= data.count else { break }
            let command = u32(offset)
            let commandSize = Int(u32(offset + 4))
            guard commandSize >= 8 else { break }
            if command == 0x19 { // LC_SEGMENT_64
                let sectionCount = Int(u32(offset + 64))
                var section = offset + 72
                for _ in 0..<sectionCount {
                    guard section + 80 <= data.count else { break }
                    let nameBytes = data[section..<(section + 16)]
                    let name = String(bytes: nameBytes.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                    if name == "__zc_module" {
                        let size = Int(u64(section + 40))
                        let fileOffset = Int(u32(section + 48))
                        let start = sliceOffset + fileOffset
                        guard size > 0, start + size <= data.count else { return nil }
                        let json = data[start..<(start + size)]
                        let trimmed = json.prefix(while: { $0 != 0 })
                        return try? JSONDecoder().decode(ModuleDeclaration.self, from: Data(trimmed))
                    }
                    section += 80
                }
            }
            offset += commandSize
        }
        return nil
    }
}

final class ModuleSettingsStore: ObservableObject {
    let declaration: ModuleDeclaration
    let itemURL: URL
    @Published var values: [String: ModuleSettingValue] = [:]
    @Published var updateVersion: String?
    /// Set when a user-initiated check finds an update: the view
    /// presents the update prompt immediately instead of leaving
    /// the result as panel text that needs a second tap.
    @Published var updatePromptVersion: String?
    @Published var isUpdating = false
    @Published var isCheckingForUpdate = false
    @Published var statusMessage: String?

    init(declaration: ModuleDeclaration, itemURL: URL) {
        self.declaration = declaration
        self.itemURL = itemURL
        load()
    }

    var settingsURL: URL {
        if let path = declaration.settingsPath {
            return LCPath.docPath.appendingPathComponent(path)
        }
        return LCPath.moduleSettingsPath.appendingPathComponent("\(declaration.id).json")
    }

    var localVersion: String {
        ModuleDeclarationLoader.localVersion(for: itemURL, declaration: declaration)
    }

    func load() {
        var loaded: [String: ModuleSettingValue] = [:]
        for item in declaration.settings {
            if let fallback = item.defaultValue {
                loaded[item.key] = fallback
            }
        }
        if let info = declaration.info {
            for (key, value) in info {
                loaded[key] = value
            }
        }
        loaded["version"] = .string(localVersion)
        if let data = try? Data(contentsOf: settingsURL),
           let stored = try? JSONDecoder().decode([String: ModuleSettingValue].self, from: data) {
            for (key, value) in stored {
                loaded[key] = value
            }
        }
        values = loaded
        // Show the last known update at once; the check that
        // follows confirms or clears it. A known update whose
        // content already matches the installed file (the
        // marker-less original translator) never surfaces.
        if let known = UserDefaults.standard.string(forKey: knownUpdateKey),
           ModuleVersion.compare(known, localVersion) == .orderedDescending,
           UserDefaults.standard.string(forKey: knownUpdateShaKey) == nil
            || UserDefaults.standard.string(forKey: knownUpdateShaKey) != UserDefaults.standard.string(forKey: installedShaKey) {
            updateVersion = known
        }
    }

    func setValue(_ value: ModuleSettingValue, for key: String) {
        values[key] = value
        save()
    }

    func save() {
        var stored: [String: ModuleSettingValue] = [:]
        for item in declaration.settings where item.type == "toggle" || item.type == "choice" {
            if let value = values[item.key] {
                stored[item.key] = value
            }
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: settingsURL, options: .atomic)
        }
    }

    /// The last update version a successful check found, kept
    /// across launches so the list badge and the settings header
    /// show it immediately instead of waiting out the throttle
    /// with nothing to show (2.0.0.9).
    private var knownUpdateKey: String { "ZCModuleUpdateKnown.\(declaration.id)" }
    private var knownUpdateShaKey: String { "ZCModuleUpdateKnownSha.\(declaration.id)" }
    /// The channel sha256 of the module build last installed
    /// (by update or by matching the installed file), so a
    /// module without a version marker — the original
    /// translator reports a fallback version forever — is
    /// recognized as current by content, not by version text.
    private var installedShaKey: String { "ZCModuleInstalledSha.\(declaration.id)" }

    /// Signature-insensitive Mach-O hash of the installed
    /// module file: the signature region and the fields
    /// signing rewrites are excluded, so the installed
    /// (host-signed) copy hashes like the published file.
    private func installedNormalizedHash() -> String? {
        guard let data = try? Data(contentsOf: itemURL) else { return nil }
        return Self.normalizedMachOHash(data)
    }

    static func normalizedMachOHash(_ data: Data) -> String? {
        func thinHash(_ slice: Data) -> String? {
            let bytes = [UInt8](slice)
            guard bytes.count >= 28 else { return nil }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
            }
            let magic = u32(0)
            let is64 = magic == 0xfeedfacf
            guard is64 || magic == 0xfeedface else { return nil }
            let headerSize = is64 ? 32 : 28
            let ncmds = u32(16)
            guard ncmds <= 1024 else { return nil }
            var offset = headerSize
            var sigOffset = bytes.count
            var sigCommandOffset = 0
            var sigCommandSize = 0
            var linkeditOffset: Int?
            for _ in 0..<ncmds {
                guard offset + 8 <= bytes.count else { return nil }
                let cmd = u32(offset)
                let cmdsize = Int(u32(offset + 4))
                guard cmdsize >= 8, offset + cmdsize <= bytes.count else { return nil }
                if cmd == 0x1d { // LC_CODE_SIGNATURE
                    guard cmdsize >= 16 else { return nil }
                    sigOffset = Int(u32(offset + 8))
                    sigCommandOffset = offset
                    sigCommandSize = cmdsize
                } else if cmd == 0x19 || cmd == 0x1 { // LC_SEGMENT_64 / LC_SEGMENT
                    let name = String(bytes: bytes[(offset + 8)..<min(offset + 24, bytes.count)], encoding: .ascii) ?? ""
                    if name.hasPrefix("__LINKEDIT") {
                        linkeditOffset = offset
                    }
                }
                offset += cmdsize
            }
            guard sigOffset >= offset else { return nil }
            var normalized = Array(bytes[..<sigOffset])
            for i in 16..<24 { normalized[i] = 0 }
            if sigCommandSize > 0 {
                for i in sigCommandOffset..<(sigCommandOffset + sigCommandSize) { normalized[i] = 0 }
            }
            if let linkeditOffset {
                // segment_command_64: vmsize at +32, filesize
                // at +48 (fileoff between them stays). The
                // 32-bit segment_command: vmsize +28, filesize +36.
                if is64 {
                    for i in (linkeditOffset + 32)..<(linkeditOffset + 40) { normalized[i] = 0 }
                    for i in (linkeditOffset + 48)..<(linkeditOffset + 56) { normalized[i] = 0 }
                } else {
                    for i in (linkeditOffset + 28)..<(linkeditOffset + 32) { normalized[i] = 0 }
                    for i in (linkeditOffset + 36)..<(linkeditOffset + 40) { normalized[i] = 0 }
                }
            }
            while normalized.last == 0 { normalized.removeLast() }
            return SHA256.hash(data: Data(normalized)).map { String(format: "%02x", $0) }.joined()
        }
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        let magicBE = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        if magicBE == 0xcafebabe || magicBE == 0xcafebabf {
            let is64 = magicBE == 0xcafebabf
            func be32(_ offset: Int) -> UInt32 {
                UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
            }
            func be64(_ offset: Int) -> UInt64 {
                UInt64(be32(offset)) << 32 | UInt64(be32(offset + 4))
            }
            let count = be32(4)
            guard count > 0, count <= 16 else { return nil }
            let entrySize = is64 ? 32 : 20
            var parts: [String] = []
            for i in 0..<Int(count) {
                let entry = 8 + i * entrySize
                guard entry + entrySize <= bytes.count else { return nil }
                let cputype = be32(entry)
                let subtype = be32(entry + 4)
                let sliceOffset = is64 ? be64(entry + 8) : UInt64(be32(entry + 8))
                let sliceSize = is64 ? be64(entry + 16) : UInt64(be32(entry + 12))
                guard sliceOffset + sliceSize <= UInt64(bytes.count), sliceSize > 0 else { return nil }
                let slice = Data(bytes[Int(sliceOffset)..<Int(sliceOffset + sliceSize)])
                guard let hash = thinHash(slice) else { return nil }
                parts.append(String(format: "%08x:%08x:%@", cputype, subtype, hash))
            }
            return SHA256.hash(data: Data(parts.sorted().joined(separator: ";").utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return thinHash(data)
    }

    func checkForUpdate(force: Bool = false, promptOnUpdate: Bool? = nil, announceUpToDate: Bool? = nil) async {
        guard let updateURL = declaration.updateURL, let url = URL(string: updateURL) else {
            return
        }
        let prompt = promptOnUpdate ?? force
        let announce = announceUpToDate ?? force
        let cacheKey = "ZCModuleUpdateCheck.\(declaration.id)"
        let defaults = UserDefaults.standard
        // A throttled check still surfaces the last known update:
        // the badge and the prompt never wait for the network.
        if let known = defaults.string(forKey: knownUpdateKey),
           ModuleVersion.compare(known, localVersion) == .orderedDescending,
           defaults.string(forKey: knownUpdateShaKey) == nil
            || defaults.string(forKey: knownUpdateShaKey) != defaults.string(forKey: installedShaKey) {
            await MainActor.run {
                updateVersion = known
                if prompt {
                    updatePromptVersion = known
                }
            }
        }
        if !force, let last = defaults.object(forKey: cacheKey) as? Date,
           Date().timeIntervalSince(last) < 1800 {
            return
        }
        await MainActor.run { isCheckingForUpdate = true }
        defer {
            Task { @MainActor in isCheckingForUpdate = false }
        }
        guard let data = try? await ZCDownloadEngine.shared.data(from: url, bypassCache: true),
              let meta = try? JSONDecoder().decode(ModuleUpdateMeta.self, from: data) else {
            return
        }
        // The throttle starts on a successful check, so a failed
        // fetch retries on the next appearance instead of sitting
        // out half an hour.
        defaults.set(Date(), forKey: cacheKey)
        // Content identity beats version text: a module whose
        // installed file already matches the channel build
        // (signature-insensitive) is current even when its
        // reported version is a fallback (the original
        // translator carries no version marker, so version
        // comparison alone would prompt forever).
        var contentMatches = false
        if let sha = meta.sha256 {
            if defaults.string(forKey: installedShaKey) == sha.lowercased() {
                contentMatches = true
            } else if ModuleVersion.compare(meta.version, localVersion) == .orderedDescending,
                      let installedHash = installedNormalizedHash() {
                let dylibURL = meta.downloadURL.flatMap(URL.init(string:))
                    ?? url.deletingLastPathComponent().appendingPathComponent(meta.dylib ?? itemURL.lastPathComponent)
                if let dylibData = try? await ZCDownloadEngine.shared.data(from: dylibURL),
                   Self.normalizedMachOHash(dylibData) == installedHash {
                    contentMatches = true
                    defaults.set(sha.lowercased(), forKey: installedShaKey)
                }
            }
        }
        await MainActor.run {
            if !contentMatches, ModuleVersion.compare(meta.version, localVersion) == .orderedDescending {
                updateVersion = meta.version
                defaults.set(meta.version, forKey: knownUpdateKey)
                if let sha = meta.sha256 {
                    defaults.set(sha.lowercased(), forKey: knownUpdateShaKey)
                }
                // A check that finds an update goes straight to the
                // update prompt when asked to (manual check, and
                // entering the settings page since 2.0.0.9); the
                // list's background check only marks the row. No
                // "发现新版本" panel state either way.
                if prompt {
                    updatePromptVersion = meta.version
                }
            } else {
                updateVersion = nil
                defaults.removeObject(forKey: knownUpdateKey)
                defaults.removeObject(forKey: knownUpdateShaKey)
                if announce {
                    statusMessage = "已是最新版本"
                }
            }
        }
    }

    /// Downloads, verifies, installs and signs the update
    /// host-side. SideStore is not running while this happens, so
    /// the next SideStore entry loads the new module normally.
    func performUpdate() async {
        guard let updateURL = declaration.updateURL, let url = URL(string: updateURL) else {
            return
        }
        await MainActor.run {
            isUpdating = true
            statusMessage = "正在更新…"
        }
        defer {
            Task { @MainActor in isUpdating = false }
        }
        do {
            let metaData = try await ZCDownloadEngine.shared.data(from: url, bypassCache: true)
            let meta = try JSONDecoder().decode(ModuleUpdateMeta.self, from: metaData)
            if let sha = meta.sha256,
               UserDefaults.standard.string(forKey: installedShaKey) == sha.lowercased() {
                await MainActor.run { statusMessage = "已是最新版本" }
                return
            }
            guard ModuleVersion.compare(meta.version, localVersion) == .orderedDescending else {
                await MainActor.run { statusMessage = "已是最新版本" }
                return
            }
            let dylibURL = meta.downloadURL.flatMap(URL.init(string:))
                ?? url.deletingLastPathComponent().appendingPathComponent(meta.dylib ?? itemURL.lastPathComponent)
            let data = try await ZCDownloadEngine.shared.data(from: dylibURL)
            if let size = meta.size, data.count != size {
                throw ModuleUpdateError.verificationFailed
            }
            if let sha = meta.sha256 {
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard digest == sha.lowercased() else {
                    throw ModuleUpdateError.verificationFailed
                }
            }
            let fm = FileManager.default
            let staging = itemURL.deletingLastPathComponent()
                .appendingPathComponent("\(itemURL.deletingPathExtension().lastPathComponent).zc-update-\(ProcessInfo.processInfo.processIdentifier).dylib")
            try data.write(to: staging, options: .atomic)
            let result = await LCUtils.signTweakItems([staging], force: true, disableOnFailure: false)
            guard result.failedItems.isEmpty else {
                try? fm.removeItem(at: staging)
                throw ModuleUpdateError.signingFailed
            }
            // Atomic replace over the live module file.
            let targetName = itemURL.lastPathComponent.hasSuffix(LCTweakItem.disabledSuffix)
                ? String(itemURL.lastPathComponent.dropLast(LCTweakItem.disabledSuffix.count))
                : itemURL.lastPathComponent
            let target = itemURL.deletingLastPathComponent().appendingPathComponent(targetName)
            _ = try fm.replaceItemAt(target, withItemAt: staging)
            UserDefaults.standard.removeObject(forKey: knownUpdateKey)
            UserDefaults.standard.removeObject(forKey: knownUpdateShaKey)
            if let sha = meta.sha256 {
                UserDefaults.standard.set(sha.lowercased(), forKey: installedShaKey)
            }
            await MainActor.run {
                updateVersion = nil
                statusMessage = "已更新到 \(meta.version)，下次进入 SideStore 生效"
                load()
                // The badges outside module management clear with it.
                ModuleUpdateCenter.shared.refreshKnown()
            }
            LCUtils.zcLog("module update: \(declaration.id) -> \(meta.version) installed host-side")
        } catch {
            await MainActor.run {
                statusMessage = "更新失败：\(error.localizedDescription)"
            }
            LCUtils.zcLog("module update: \(declaration.id) failed: \(error.localizedDescription)")
        }
    }
}

struct ModuleUpdateMeta: Codable {
    var version: String
    var dylib: String?
    var downloadURL: String?
    var sha256: String?
    var size: Int?
    var notes: String?
}

enum ModuleUpdateError: LocalizedError {
    case verificationFailed
    case signingFailed

    var errorDescription: String? {
        switch self {
        case .verificationFailed: return "下载校验失败"
        case .signingFailed: return "签名失败"
        }
    }
}

enum ModuleVersion {
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(pa.count, pb.count) {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb {
                return va < vb ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }
}

struct ModuleSettingsView: View {
    @StateObject private var store: ModuleSettingsStore

    init(declaration: ModuleDeclaration, itemURL: URL) {
        _store = StateObject(wrappedValue: ModuleSettingsStore(declaration: declaration, itemURL: itemURL))
    }

    var body: some View {
        List {
            Section {
                header
                if let updateVersion = store.updateVersion {
                    updateButton(updateVersion)
                }
            }
            Section("信息") {
                ForEach(infoItems, id: \.key) { item in
                    row(for: item)
                }
                infoRow(title: "模块 ID", value: store.declaration.id, symbol: "number", color: .gray)
            }
            if !controlItems.isEmpty {
                Section("设置") {
                    ForEach(controlItems, id: \.key) { item in
                        row(for: item)
                    }
                }
            }
            if !actionItems.isEmpty {
                Section("操作") {
                    ForEach(actionItems, id: \.key) { item in
                        row(for: item)
                    }
                }
            }
            if let status = store.statusMessage, store.updateVersion == nil {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: statusSymbol)
                            .foregroundStyle(statusColor)
                        Text(status)
                            .font(ZCFont.style(.footnote))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(store.declaration.name)
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "发现新版本 \(store.updatePromptVersion ?? "")",
            isPresented: Binding(
                get: { store.updatePromptVersion != nil },
                set: { if !$0 { store.updatePromptVersion = nil } }
            )
        ) {
            Button("更新") {
                Task { await store.performUpdate() }
            }
            Button("稍后", role: .cancel) { }
        } message: {
            Text("当前版本 \(store.localVersion)，可更新到 \(store.updatePromptVersion ?? "")。更新由 zContainer 下载并签名，下次进入 SideStore 生效。")
        }
        .refreshable {
            await store.checkForUpdate(force: true)
        }
        // Entering the settings page checks for an update right
        // away and pops the update prompt when one exists
        // (2.0.0.9) — nobody should have to tap 检查更新 to learn
        // an update is waiting. "已是最新版本" stays unsaid here;
        // only the manual check announces it.
        .task {
            await store.checkForUpdate(force: true, announceUpToDate: false)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: "puzzlepiece.extension.fill", color: .indigo, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(store.declaration.name)
                    .font(ZCFont.style(.headline))
                    .lineLimit(2)
                Text(statusLine)
                    .font(ZCFont.style(.subheadline))
                    .foregroundStyle(store.updateVersion == nil ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            Spacer()
            if store.isCheckingForUpdate {
                ProgressView()
            }
        }
        .padding(.vertical, 4)
    }

    /// The header's second line: the version, and the pending
    /// update when one is known. The check itself stays quiet —
    /// the button's spinner is the only in-flight signal.
    private var statusLine: String {
        if let updateVersion = store.updateVersion {
            return "版本 \(store.localVersion) · 有新版本 \(updateVersion)"
        }
        return "版本 \(store.localVersion)"
    }

    private func updateButton(_ updateVersion: String) -> some View {
        Button {
            Task { await store.performUpdate() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                Text("更新到 \(updateVersion)")
                    .foregroundStyle(.tint)
                Spacer()
                if store.isUpdating {
                    ProgressView()
                }
            }
        }
        .disabled(store.isUpdating)
    }

    private var statusSymbol: String {
        guard let status = store.statusMessage else {
            return "info.circle.fill"
        }
        if status.contains("失败") {
            return "exclamationmark.triangle.fill"
        }
        return "checkmark.circle.fill"
    }

    private var statusColor: Color {
        statusSymbol == "exclamationmark.triangle.fill" ? .orange : .green
    }

    // MARK: - Grouping

    private var infoItems: [ModuleSettingItem] {
        store.declaration.settings.filter { $0.type != "toggle" && $0.type != "choice" && $0.type != "button" }
    }

    private var controlItems: [ModuleSettingItem] {
        store.declaration.settings.filter { $0.type == "toggle" || $0.type == "choice" }
    }

    private var actionItems: [ModuleSettingItem] {
        store.declaration.settings.filter { $0.type == "button" }
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(for item: ModuleSettingItem) -> some View {
        switch item.type {
        case "toggle":
            Toggle(isOn: Binding(
                get: { store.values[item.key]?.boolValue ?? item.defaultValue?.boolValue ?? false },
                set: { store.setValue(.bool($0), for: item.key) }
            )) {
                rowLabel(for: item)
            }
        case "choice":
            Picker(selection: Binding(
                get: { store.values[item.key]?.displayText ?? item.options?.first ?? "" },
                set: { store.setValue(.string($0), for: item.key) }
            )) {
                ForEach(item.options ?? [], id: \.self) { option in
                    Text(option).tag(option)
                }
            } label: {
                rowLabel(for: item)
            }
        case "button":
            Button {
                if item.action == "checkUpdate" {
                    Task { await store.checkForUpdate(force: true) }
                }
            } label: {
                HStack(spacing: 12) {
                    rowLabel(for: item)
                    Spacer()
                    if item.action == "checkUpdate" && store.isCheckingForUpdate {
                        ProgressView()
                    }
                }
            }
            .disabled(item.action == "checkUpdate" && store.isCheckingForUpdate)
        default:
            infoRow(
                title: item.title,
                value: store.values[item.key]?.displayText ?? item.defaultValue?.displayText ?? "",
                symbol: symbol(for: item),
                color: color(for: item)
            )
        }
    }

    private func rowLabel(for item: ModuleSettingItem) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: symbol(for: item), color: color(for: item))
            Text(item.title)
                .lineLimit(1)
        }
    }

    private func infoRow(title: String, value: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: symbol, color: color)
            Text(title)
                .lineLimit(1)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    /// The row's icon: by the setting's key where zContainer knows it,
    /// else by its type, so an unknown module still gets a sensible
    /// tile instead of a blank one.
    private func symbol(for item: ModuleSettingItem) -> String {
        switch item.key {
        case "version": return "info.circle.fill"
        case "onlineUpdate": return "arrow.triangle.2.circlepath"
        case "checkUpdate": return "arrow.clockwise.circle.fill"
        case "customTable": return "text.book.closed.fill"
        case "diagnosticLog": return "doc.text.fill"
        case "translationCount": return "character.book.closed.fill"
        default:
            switch item.type {
            case "toggle": return "switch.2"
            case "choice": return "list.bullet"
            case "button": return "bolt.fill"
            default: return "info.circle.fill"
            }
        }
    }

    private func color(for item: ModuleSettingItem) -> Color {
        switch item.key {
        case "version": return .blue
        case "onlineUpdate": return .green
        case "checkUpdate": return .blue
        case "customTable": return .purple
        case "diagnosticLog": return .orange
        case "translationCount": return .teal
        default:
            let palette: [Color] = [.blue, .green, .orange, .purple, .teal, .pink]
            let index = store.declaration.settings.firstIndex(of: item) ?? 0
            return palette[index % palette.count]
        }
    }
}
