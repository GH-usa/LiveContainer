//
//  ZCJITModule.swift
//  LiveContainerSwiftUI
//
//  Host side of the built-in JIT module (2.0.0.19 trial): the
//  bundled ZCJIT.framework's home under ZCModules/StikJIT
//  (2.0.0.29 — no module-list shell in Tweaks), its status
//  for the JIT settings page, and the attach call the launch
//  paths use. The payload stays removable from JIT settings:
//  disabling or deleting it sticks (a tombstone keeps the
//  seeder from resurrecting it), and the settings page can
//  restore it on request. Updates ride the module feed into
//  the same home; the spawner loads the bundled Frameworks
//  copy first and this copy only as fallback.
//

import Foundation

/// The built-in JIT's live state (2.0.0.46), for the
/// JIT settings page: a guest opening to a black
/// window gave no sign whether JIT was attaching,
/// attached, or dead. Attach and warm-up report here
/// as they go.
@MainActor
final class ZCJITStatus: ObservableObject {
    static let shared = ZCJITStatus()

    enum State: Equatable {
        case idle
        case downloadingDDI(String)
        case attaching(pid: Int)
        case attached(pid: Int, at: Date)
        case failed(reason: String, at: Date)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var lastProgressLine: String?
    /// The guest the last attach aimed at (2.0.0.71):
    /// the settings page's reattach aims here while
    /// that guest still runs.
    @Published private(set) var lastTargetPID: Int?

    private init() {}

    /// Callable from any queue: the attach reports
    /// from download and spawner callbacks, and the
    /// hop keeps the published state on the main
    /// actor in report order.
    nonisolated func note(_ state: State) {
        Task { @MainActor in
            self.state = state
            switch state {
            case .attaching(let pid), .attached(let pid, _):
                self.lastTargetPID = pid
            case .idle, .downloadingDDI, .failed:
                break
            }
        }
    }

    nonisolated func noteProgress(_ line: String) {
        Task { @MainActor in self.lastProgressLine = line }
    }
}

enum ZCJITModule {
    static let seededKey = "ZCJITModuleSeeded"

    static var moduleURL: URL {
        LCPath.stikJITPath.appendingPathComponent("ZCJIT.framework")
    }

    static var disabledURL: URL {
        LCPath.stikJITPath.appendingPathComponent("ZCJIT.framework\(LCTweakItem.disabledSuffix)")
    }

    static var sidecarURL: URL {
        LCPath.stikJITPath.appendingPathComponent("ZCJIT.framework.module.json")
    }

    /// The declaration the settings page and the update
    /// center read for the built-in module.
    static var declaration: ModuleDeclaration? {
        ModuleDeclarationLoader.declaration(for: isDisabled ? disabledURL : moduleURL)
    }

    /// The module's data home under ZCModules/ (2.0.0.25):
    /// DDI cache, pairing file and settings together.
    static var zcjitDir: URL {
        LCPath.stikJITPath
    }

    static var ddiDir: URL {
        zcjitDir.appendingPathComponent("DDI")
    }

    static var settingsURL: URL {
        zcjitDir.appendingPathComponent("settings.json")
    }

    static var pairingImportURL: URL {
        zcjitDir.appendingPathComponent("pairingFile.plist")
    }

    /// The module is present and enabled: the spawner can use it.
    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: moduleURL.appendingPathComponent("ZCJIT").path)
    }

    static var isDisabled: Bool {
        FileManager.default.fileExists(atPath: disabledURL.path)
    }

    /// Launch-time preparation that cannot prompt
    /// (2.0.0.50): the DDI set downloads over HTTPS
    /// and nothing here touches the local network.
    /// The tunnel warm-up used to run here too, and
    /// the payload's first local connection raised
    /// the system's Local Network prompt on cold
    /// starts that never opened a JIT guest —
    /// a permission asked before its use. The
    /// tunnel now warms at the point of use
    /// (warmUpForUse).
    static func prefetchDDI() {
        guard JITEnablerType.current == .BuiltIn, isAvailable else {
            return
        }
        Task {
            await ensureDDIDownloaded()
        }
    }

    /// Warms the built-in JIT path at the point of
    /// use (2.0.0.50): DDI downloaded and mounted,
    /// pairing validated, so the first attach
    /// doesn't pay for it. StikDebug starts its
    /// tunnel on appear the same way. Throttled to
    /// once per ten minutes (2.0.0.21 power audit):
    /// the DDI stays mounted across relaunches, so
    /// re-validating on every launch only repeats
    /// network discovery work.
    static func warmUpForUse() {
        guard JITEnablerType.current == .BuiltIn, isAvailable else {
            return
        }
        let key = "ZCJITLastWarmUpAt"
        let last = UserDefaults.standard.double(forKey: key)
        guard Date().timeIntervalSince1970 - last > 600 else {
            LCUtils.zcLog("[ZC] JITBuiltin warmup skipped (warmed \(Int(Date().timeIntervalSince1970 - last))s ago)")
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key)
        Task {
            await ensureDDIDownloaded()
            ZCJITSpawner.warmUp()
        }
    }

    /// Downloads the DDI file set through the global
    /// download engine (2.0.0.30) into the cache the
    /// payload reads, so the payload's own downloader
    /// (inside the helper process) finds the set
    /// complete and stays off the network. Files land
    /// in a staging folder first and move into place
    /// only when the whole set is down: a half set
    /// could read as cached and fail at mount time.
    /// A failed pre-download is not fatal — the
    /// payload still downloads on its own as before.
    static func ensureDDIDownloaded(progress: ((String) -> Void)? = nil) async {
        let fm = FileManager.default
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let cryptex = version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4)
        let required = cryptex
            ? ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
            : ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"]
        let missing = required.filter { !fm.fileExists(atPath: ddiDir.appendingPathComponent($0).path) }
        guard !missing.isEmpty else {
            return
        }
        let remoteDir = cryptex ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized"
        let base = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/\(remoteDir)/"
        let staging = zcjitDir.appendingPathComponent("DDI.staging-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for name in missing {
                guard let url = URL(string: base + name) else {
                    throw ZCDownloadError.badResponse
                }
                progress?("正在下载 DDI：\(name)")
                try await ZCDownloadEngine.shared.download(from: url, to: staging.appendingPathComponent(name)) { downloadProgress in
                    if name == "Image.dmg" {
                        progress?("正在下载 DDI：\(Int(downloadProgress.fraction * 100))%")
                    }
                }
            }
            try fm.createDirectory(at: ddiDir, withIntermediateDirectories: true)
            for name in missing {
                let destination = ddiDir.appendingPathComponent(name)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: staging.appendingPathComponent(name))
                } else {
                    try fm.moveItem(at: staging.appendingPathComponent(name), to: destination)
                }
            }
            try? fm.removeItem(at: staging)
            LCUtils.zcLog("[ZC] JITBuiltin DDI pre-downloaded via engine files=\(missing.count)")
        } catch {
            try? fm.removeItem(at: staging)
            LCUtils.zcLog("[ZC] JITBuiltin DDI pre-download failed (payload will download): \(error.localizedDescription)")
        }
    }

    /// First-launch seeding: copy the bundled module into
    /// its ZCModules home once. The tombstone makes a later
    /// delete stick; an existing copy (updated, replaced or
    /// disabled) is never overwritten.
    static func seedIfAbsent() {
        migrateShellIfNeeded()
        refreshSidecarIfBundledNewer()
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: seededKey) else {
            return
        }
        if isAvailable || isDisabled {
            defaults.set(true, forKey: seededKey)
            return
        }
        if copyBundledModule() {
            defaults.set(true, forKey: seededKey)
            LCUtils.zcLog("[ZC] JITBuiltin module seeded into ZCModules/StikJIT")
            // The seeded copy is signed by the build team, not
            // this install's: sign it at the point of use so
            // the LiveProcess payload load accepts it; with
            // no certificate the spawner falls back to the
            // bundled Frameworks copy (2.0.0.21).
            Task { await LCUtils.ensureLiveProcessModulesSigned() }
        }
    }

    /// One-time shell migration (2.0.0.29): the payload
    /// copy earlier builds seeded into Tweaks moves into
    /// ZCModules/StikJIT with its declaration sidecar, so
    /// module management no longer lists it. A disabled
    /// copy moves disabled; the spawner and the update
    /// center read the new home from here on.
    private static func migrateShellIfNeeded() {
        let fm = FileManager.default
        let legacy = LCPath.tweakPath.appendingPathComponent("ZCJIT.framework")
        let legacyDisabled = LCPath.tweakPath.appendingPathComponent("ZCJIT.framework\(LCTweakItem.disabledSuffix)")
        let legacySidecar = LCPath.tweakPath.appendingPathComponent("ZCJIT.framework.module.json")
        guard fm.fileExists(atPath: legacy.path) || fm.fileExists(atPath: legacyDisabled.path) else {
            return
        }
        do {
            try fm.createDirectory(at: LCPath.stikJITPath, withIntermediateDirectories: true)
            if fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: moduleURL.path) {
                try fm.moveItem(at: legacy, to: moduleURL)
            } else {
                try? fm.removeItem(at: legacy)
            }
            if fm.fileExists(atPath: legacyDisabled.path), !fm.fileExists(atPath: disabledURL.path) {
                try fm.moveItem(at: legacyDisabled, to: disabledURL)
            } else {
                try? fm.removeItem(at: legacyDisabled)
            }
            if fm.fileExists(atPath: legacySidecar.path) {
                if !fm.fileExists(atPath: sidecarURL.path) {
                    try fm.moveItem(at: legacySidecar, to: sidecarURL)
                } else {
                    try? fm.removeItem(at: legacySidecar)
                }
            }
            LCUtils.zcLog("[ZC] JITBuiltin shell migrated: payload home is ZCModules/StikJIT")
        } catch {
            LCUtils.zcLog("[ZC] JITBuiltin shell migration failed: \(error.localizedDescription)")
        }
    }

    /// The JIT settings toggle: enable or disable the
    /// payload by the same rename the module list used,
    /// in its ZCModules home. Enabling signs it at the
    /// point of use, as seeding does.
    static func setEnabled(_ enabled: Bool) -> Bool {
        let fm = FileManager.default
        do {
            if enabled {
                guard isDisabled else { return isAvailable }
                try fm.moveItem(at: disabledURL, to: moduleURL)
                Task { await LCUtils.ensureLiveProcessModulesSigned() }
            } else {
                guard isAvailable else { return true }
                try fm.moveItem(at: moduleURL, to: disabledURL)
            }
            LCUtils.zcLog("[ZC] JITBuiltin module \(enabled ? "enabled" : "disabled") from settings")
            return true
        } catch {
            LCUtils.zcLog("[ZC] JITBuiltin toggle failed: \(error.localizedDescription)")
            return false
        }
    }

    /// The settings page's restore button: bring the module back
    /// enabled, from the disabled copy when one exists, else from
    /// the bundle.
    static func restore() -> Bool {
        let fm = FileManager.default
        if isAvailable {
            return true
        }
        if isDisabled {
            do {
                try fm.moveItem(at: disabledURL, to: moduleURL)
                LCUtils.zcLog("[ZC] JITBuiltin module restored (re-enabled)")
                Task { await LCUtils.ensureLiveProcessModulesSigned() }
                return true
            } catch {
                LCUtils.zcLog("[ZC] JITBuiltin restore failed: \(error.localizedDescription)")
                return false
            }
        }
        guard copyBundledModule() else {
            return false
        }
        UserDefaults.standard.set(true, forKey: seededKey)
        LCUtils.zcLog("[ZC] JITBuiltin module restored (re-seeded)")
        Task { await LCUtils.ensureLiveProcessModulesSigned() }
        return true
    }

    /// The declaration sidecar carries the module's display
    /// name and settings shape, and it is the one part of an
    /// installed copy a zContainer update may refresh: when
    /// the bundled declaration is newer than the installed
    /// one (2.0.0.25 renames the module to StikJIT), it
    /// replaces the installed declaration so the module list
    /// and settings follow. The framework binary itself is
    /// never touched here.
    private static func refreshSidecarIfBundledNewer() {
        guard isAvailable || isDisabled else {
            return
        }
        let fm = FileManager.default
        let bundledSidecar = Bundle.main.bundleURL.appendingPathComponent("ZCJIT.framework.module.json")
        guard let bundledVersion = sidecarVersion(at: bundledSidecar) else {
            return
        }
        if let installedVersion = sidecarVersion(at: sidecarURL),
           ModuleVersion.compare(bundledVersion, installedVersion) != .orderedDescending {
            return
        }
        do {
            try? fm.removeItem(at: sidecarURL)
            try fm.copyItem(at: bundledSidecar, to: sidecarURL)
            LCUtils.zcLog("[ZC] JITBuiltin declaration refreshed to \(bundledVersion)")
        } catch {
            LCUtils.zcLog("[ZC] JITBuiltin declaration refresh failed: \(error.localizedDescription)")
        }
    }

    private static func sidecarVersion(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object["version"] as? String
    }

    private static func copyBundledModule() -> Bool {
        let fm = FileManager.default
        // Frameworks/, not the bundle root (2.0.0.21): install
        // signing gives the bundled copy the host team there,
        // which is what the spawner's fallback loads.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Frameworks/ZCJIT.framework")
        guard fm.fileExists(atPath: bundled.path) else {
            LCUtils.zcLog("[ZC] JITBuiltin seed: bundled module missing, skipped")
            return false
        }
        do {
            try fm.createDirectory(at: LCPath.stikJITPath, withIntermediateDirectories: true)
            try fm.copyItem(at: bundled, to: moduleURL)
            let bundledSidecar = Bundle.main.bundleURL.appendingPathComponent("ZCJIT.framework.module.json")
            if fm.fileExists(atPath: bundledSidecar.path) {
                try? fm.removeItem(at: sidecarURL)
                try fm.copyItem(at: bundledSidecar, to: sidecarURL)
            }
            return true
        } catch {
            LCUtils.zcLog("[ZC] JITBuiltin seed failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Deleting the payload from JIT settings: the DDI
    /// cache and the declaration sidecar go with it.
    static func cleanupAfterDelete() {
        let fm = FileManager.default
        try? fm.removeItem(at: ddiDir)
        try? fm.removeItem(at: sidecarURL)
        LCUtils.zcLog("[ZC] JITBuiltin module deleted, DDI cache cleared")
    }

    /// How many of the DDI files the current system needs are
    /// cached (3 personalized, 5 cryptex on iOS 26.4+).
    static var ddiCacheSummary: String {
        let fm = FileManager.default
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let cryptex = version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4)
        let required = cryptex
            ? ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
            : ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"]
        let present = required.filter { fm.fileExists(atPath: ddiDir.appendingPathComponent($0).path) }.count
        return present == required.count ? "已缓存（\(present)/\(required.count)）" : "未缓存（\(present)/\(required.count)，首次使用时下载）"
    }

    static func clearDDICache() {
        try? FileManager.default.removeItem(at: ddiDir)
        LCUtils.zcLog("[ZC] JITBuiltin DDI cache cleared from settings")
    }

    /// The pairing file the spawner will use, for the status row.
    static var pairingSummary: String {
        var source: NSString?
        if ZCJITSpawner.pairingFilePath(withSource: &source) != nil {
            return "已找到（\((source as String?) ?? "未知来源")）"
        }
        return "未找到（请在 SideStore 配对或导入）"
    }

    /// Imports a pairing file the person picked into
    /// ZCModules/StikJIT/pairingFile.plist. Returns a warning
    /// when the file is not RPPairing format (StikJIT 2.0.1
    /// needs it on iOS 26.4+), nil on a clean import.
    static func importPairingFile(from url: URL) -> String? {
        let fm = FileManager.default
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            try fm.createDirectory(at: pairingImportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: pairingImportURL)
            try fm.copyItem(at: url, to: pairingImportURL)
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
        guard let data = try? Data(contentsOf: pairingImportURL),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              dict["private_key"] != nil, dict["public_key"] != nil, dict["identifier"] != nil else {
            return "已导入，但这不是 RPPairing 格式的配对文件，iOS 26.4+ 上可能无法使用。请用 iloader 等工具重新生成 RPPairing 配对文件。"
        }
        LCUtils.zcLog("[ZC] JITBuiltin pairing file imported")
        return nil
    }

    /// The forceScript toggle, stored in the module settings
    /// file the module declaration also writes.
    static var forceScript: Bool {
        get {
            guard let data = try? Data(contentsOf: settingsURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = obj["forceScript"] as? Bool else {
                return true
            }
            return value
        }
        set {
            var obj: [String: Any] = [:]
            if let data = try? Data(contentsOf: settingsURL),
               let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                obj = existing
            }
            obj["forceScript"] = newValue
            try? FileManager.default.createDirectory(at: zcjitDir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
                try? data.write(to: settingsURL, options: .atomic)
            }
        }
    }

    /// Attaches built-in JIT to a running guest PID. Progress
    /// lines go to the caller's log; returns nil on success or
    /// the failure reason to show. The outcome lands in
    /// ZCJITStatus and, on failure, in the marker the
    /// waiting guest polls (2.0.0.46), so a black window
    /// ends with the reason instead of the guest's outer
    /// timeout.
    static func attach(pid: Int, scriptBase64: String?, progress: @escaping (String) -> Void) async -> String? {
        // The point of use (2.0.0.50): the tunnel
        // warms here, not at cold start.
        warmUpForUse()
        let status = ZCJITStatus.shared
        LCUtils.appGroupUserDefault.removeObject(forKey: Self.attachFailedKey)
        status.note(.attaching(pid: pid))
        // Point-of-use signing before the payload loads
        // (2.0.0.21); the spawner's bundled fallback covers
        // the no-certificate case.
        await LCUtils.ensureLiveProcessModulesSigned()
        await ensureDDIDownloaded { line in
            status.note(.downloadingDDI(line))
            progress(line)
        }
        status.note(.attaching(pid: pid))
        let script = (scriptBase64?.isEmpty == false) ? scriptBase64 : nil
        let force = forceScript
        let interactive = script != nil || force
        let error = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let error = ZCJITSpawner.attach(toPID: pid_t(pid), scriptBase64: script, forceScript: force, interactive: interactive) { line in
                    status.noteProgress(line)
                    progress(line)
                }
                continuation.resume(returning: error)
            }
        }
        if let error {
            status.note(.failed(reason: error, at: Date()))
            LCUtils.appGroupUserDefault.set(
                ["pid": pid, "reason": error, "time": Date().timeIntervalSince1970],
                forKey: Self.attachFailedKey
            )
            LCUtils.zcLog("[ZC] JITBuiltin attach failed pid=\(pid): \(error)")
        } else {
            status.note(.attached(pid: pid, at: Date()))
            LCUtils.zcLog("[ZC] JITBuiltin attach ok pid=\(pid)")
        }
        return error
    }

    /// The failure marker the waiting window guest polls
    /// (2.0.0.46): pid + reason, written by attach the
    /// moment it fails.
    static let attachFailedKey = "ZCBuiltInJITAttachFailed"
}
