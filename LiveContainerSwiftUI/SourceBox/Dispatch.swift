import CryptoKit
import Foundation
import Network
import Security
import UIKit

enum ContainerKind: String, CaseIterable, Sendable {
    case zContainer
    case liveContainer

    var displayName: String {
        switch self {
        case .zContainer: return "zContainer"
        case .liveContainer: return "LiveContainer"
        }
    }

    var scheme: String {
        switch self {
        case .zContainer: return "zcontainer"
        case .liveContainer: return "livecontainer"
        }
    }
}

enum DispatchOutcome: Sendable {
    /// `realBundleID` is the IPA's own CFBundleIdentifier —
    /// the install identity. Source-declared bundle IDs can be
    /// placeholders (91Sign's sb.store.*), so every outcome
    /// carries the real ID for the store's alias map.
    case sentToZeus(requestID: UUID, realBundleID: String?)
    case openedDeepLink(container: ContainerKind, realBundleID: String?)
    /// LiveContainer hand-off: the IPA sits in the host's
    /// Documents/SourceBoxStaging and the host install entry
    /// was opened. Completion is confirmed by polling the
    /// installed version, never assumed. In classic mode the
    /// host UI must run the install (a guest opening the
    /// install link only gets LC's "restart to install"
    /// alert), so the message names the picker step.
    case handedToHost(container: ContainerKind, classicHostUI: Bool, stagedFileName: String?, realBundleID: String?)
    case shared
    /// The hand-off could not reach the host right now —
    /// opening the host link failed, which is guaranteed
    /// when a background download completes while the box
    /// is not in the foreground (Jonny 20:54 CST: update
    /// in background → 「无法打开 zContainer」安装失败）.
    /// Not a failure: the download is kept and the
    /// coordinator retries the hand-off when the box
    /// returns to the foreground. A Zeus request already
    /// written carries its ID so the retry re-opens the
    /// same request instead of duplicating it.
    case deferred(message: String, zeusRequestID: UUID?, realBundleID: String?)
    case failed(String)

    var realBundleID: String? {
        switch self {
        case .sentToZeus(_, let real): return real
        case .openedDeepLink(_, let real): return real
        case .handedToHost(_, _, _, let real): return real
        case .deferred(_, _, let real): return real
        case .shared, .failed: return nil
        }
    }

    var message: String {
        switch self {
        case .sentToZeus: return "已发送到 zContainer，等待安装确认"
        case .openedDeepLink(let c, _): return "已发送到 \(c.displayName) 安装"
        case .handedToHost(let c, let classicHostUI, let stagedFileName, _):
            if classicHostUI {
                return "已交给 \(c.displayName)：请在 \(c.displayName) 界面点左上角 + → 从文件安装，选择 SourceBoxStaging 里的 \(stagedFileName ?? "安装包")"
            }
            return "已发送到 \(c.displayName) 安装，等待确认"
        case .shared: return "已通过分享发送"
        case .deferred(let m, _, _): return m
        case .failed(let m): return m
        }
    }
}

/// Which container hosts this box process. Detected from the host
/// bundle (argv[0] walks to the host .app), the Zeus manifest, and
/// guest markers — never from canOpenURL alone, which cannot tell
/// the running host from another installed container.
enum HostKind: Sendable {
    case zContainer
    case liveContainer
    case standalone
}

struct HostInfo: Sendable {
    var kind: HostKind
    /// The host's URL scheme (livecontainer/livecontainer2/… or zcontainer).
    var scheme: String
    /// Host home directory when running as a guest (LC_HOME_PATH).
    var hostHome: URL?
    /// Guest runs in a LiveProcess appex (host UI is a separate
    /// process, so the install link reaches it directly). Classic
    /// guests share the host process and must switch to the UI.
    var isLiveProcess: Bool
    var hostBundleID: String?

    var displayName: String {
        switch kind {
        case .zContainer: return "zContainer"
        case .liveContainer: return "LiveContainer"
        case .standalone: return "容器"
        }
    }
}

/// Detects LC/ZC, reads installed apps, and dispatches downloaded IPAs to a
/// container install entry. Never touches signing.
@MainActor
final class ContainerBridge {
    static let shared = ContainerBridge()

    private var localServer: LocalFileServer?

    var availableContainers: [ContainerKind] {
        // Embedded in zContainer: the host is this process.
        [.zContainer]
    }

    private var cachedHostInfo: HostInfo?

    /// The container hosting this process (cached; the host cannot
    /// change within a process lifetime).
    var hostInfo: HostInfo {
        if let cachedHostInfo { return cachedHostInfo }
        let info = detectHost()
        cachedHostInfo = info
        return info
    }

    /// Name of the actual host for user-facing copy. On LC this is
    /// always LiveContainer — dispatch copy must never name
    /// zContainer there (Jonny, 2026-12-19).
    var hostDisplayName: String {
        switch hostInfo.kind {
        case .zContainer: return "zContainer"
        case .liveContainer: return "LiveContainer"
        case .standalone: return preferredContainer?.displayName ?? "容器"
        }
    }

    var preferredContainer: ContainerKind? {
        switch hostInfo.kind {
        case .zContainer: return .zContainer
        case .liveContainer: return .liveContainer
        case .standalone:
            let available = availableContainers
            if available.contains(.zContainer) { return .zContainer }
            return available.first
        }
    }

    private func detectHost() -> HostInfo {
        // Embedded in the zContainer host process
        // (2.0.0.100): no detection. The host is this
        // process, its home is our home, and there is
        // no LiveProcess guest scene.
        HostInfo(
            kind: .zContainer,
            scheme: "zcontainer",
            hostHome: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
            isLiveProcess: false,
            hostBundleID: Bundle.main.bundleIdentifier
        )
    }

    // MARK: Installed apps

    /// Outcome of one installed-apps scan.
    struct InstalledScan {
        var apps: [String: InstalledApp]
        /// True when a live source (guest bundle scan or decoded
        /// host manifest) answered: absence then means uninstalled.
        var hasAuthoritativeSource: Bool
        /// Dispatch records the authoritative answer contradicts
        /// (app gone, record past its grace window). The caller
        /// deletes them so they can never resurrect the app on a
        /// later scan whose sources transiently fail.
        var contradictedRecordBIDs: [String]
    }

    /// Current installed set.
    ///
    /// Presence authority, strongest first:
    /// 1. The guest Applications scan — physical .app bundles on
    ///    disk. A bundle that is gone is uninstalled, whatever
    ///    any cached list says. (1.0.11 unioned the scan with
    ///    the host manifest, so a stale manifest resurrected
    ///    uninstalled apps forever; and with no live source at
    ///    all, dispatch records resurrected them without expiry.)
    /// 2. The host manifest (Apps.json), when no bundle scan is
    ///    reachable. Manifest entries enrich scanned apps and
    ///    cover bundles whose Info.plist didn't parse, verified
    ///    by the bundle folder still existing on disk.
    /// 3. Dispatch records, only as a short-lived bridge: 120s
    ///    after a confirmed install (host list may lag), or 24h
    ///    when no live source answers at all. Older records
    ///    never resurrect an app.
    nonisolated func scanInstalledApps(records: [String: DispatchRecord]) -> InstalledScan {
        let guest = guestScan()
        let zeus = zeusInstalledApps()
        var result: [String: InstalledApp] = [:]
        var droppedManifestOnly: [String] = []

        if let guest {
            for app in guest.apps {
                result[app.bundleIdentifier] = app
            }
            // Manifest metadata (folder) enriches scanned apps;
            // manifest-only apps count only when their bundle
            // folder is physically still there. Version/build
            // come from the scanned bundle first: its Info.plist
            // was just read, while the manifest can lag an
            // install — letting it win resurrected the previous
            // version and offered the just-installed update
            // again (Jonny, 2026-12-19).
            for app in zeus?.apps ?? [] {
                if let scanned = result[app.bundleIdentifier] {
                    result[app.bundleIdentifier] = InstalledApp(
                        bundleIdentifier: app.bundleIdentifier,
                        name: scanned.name,
                        version: scanned.version ?? app.version,
                        build: scanned.build ?? app.build,
                        folder: app.folder ?? scanned.folder,
                        origin: .zContainer,
                        installedAt: [scanned.installedAt, app.installedAt].compactMap { $0 }.max()
                    )
                } else if let folder = app.folder, guest.folderNames.contains(folder) {
                    result[app.bundleIdentifier] = app
                } else {
                    droppedManifestOnly.append(app.bundleIdentifier)
                }
            }
        } else if let zeus {
            for app in zeus.apps {
                result[app.bundleIdentifier] = app
            }
            for bid in zeus.withheldBundleIdentifiers where result[bid] == nil {
                result[bid] = InstalledApp(bundleIdentifier: bid, name: bid, version: nil, build: nil, folder: nil, origin: .zContainer)
            }
        }

        let hasAuthoritativeSource = guest != nil || zeus != nil
        let now = Date()
        // Version-lag bridge: the host manifest can still name
        // the previous version for a while after a confirmed
        // install. When the version came from the manifest
        // (not from a physically scanned bundle) and a fresh
        // succeeded dispatch record is newer, the record's
        // version stands for the same 120s bridge window —
        // otherwise the stale manifest version overwrites the
        // optimistic flip and the finished update reappears
        // on the badge until the manifest catches up.
        let guestScannedBIDs = Set(guest?.apps.map(\.bundleIdentifier) ?? [])
        for record in records.values where record.succeeded {
            let bid = record.bundleIdentifier
            guard !guestScannedBIDs.contains(bid),
                  let existing = result[bid],
                  let existingVersion = existing.version,
                  now.timeIntervalSince(record.finishedAt) <= 120,
                  VersionCompare.isNewer(
                      version: record.version, build: record.build,
                      than: existingVersion, installedBuild: existing.build
                  ) else { continue }
            result[bid] = InstalledApp(
                bundleIdentifier: bid,
                name: existing.name,
                version: record.version,
                build: record.build,
                folder: existing.folder,
                origin: existing.origin,
                installedAt: max(existing.installedAt ?? .distantPast, record.finishedAt)
            )
        }
        var contradicted: [String] = []
        var resurrected: [String] = []
        for record in records.values where record.succeeded && result[record.bundleIdentifier] == nil {
            let age = now.timeIntervalSince(record.finishedAt)
            if hasAuthoritativeSource {
                if age <= 120 {
                    result[record.bundleIdentifier] = recordInstalledApp(record)
                    resurrected.append(record.bundleIdentifier)
                } else {
                    contradicted.append(record.bundleIdentifier)
                }
            } else if age <= 24 * 3600 {
                result[record.bundleIdentifier] = recordInstalledApp(record)
                resurrected.append(record.bundleIdentifier)
            }
        }

        logScan(guest: guest, zeus: zeus, dropped: droppedManifestOnly, resurrected: resurrected, contradicted: contradicted, total: result.count)
        return InstalledScan(apps: result, hasAuthoritativeSource: hasAuthoritativeSource, contradictedRecordBIDs: contradicted)
    }

    nonisolated private func recordInstalledApp(_ record: DispatchRecord) -> InstalledApp {
        InstalledApp(
            bundleIdentifier: record.bundleIdentifier,
            name: record.bundleIdentifier,
            version: record.version,
            build: record.build,
            folder: nil,
            origin: .record,
            installedAt: record.finishedAt
        )
    }

    /// One line per scan in ApplicationSupport/Downloads/scan.log
    /// (next to engine.log), so a stale-state report can name
    /// which source answered. Bounded: rotates past 256KB.
    nonisolated private func logScan(guest: GuestScan?, zeus: ZeusApps?, dropped: [String], resurrected: [String], contradicted: [String], total: Int) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let guestText = guest.map { "guest=\($0.apps.count)/\($0.folderNames.count)bundles" } ?? "guest=nil"
        let zeusText = zeus.map { "zeus=\($0.apps.count)+\($0.withheldBundleIdentifiers.count)withheld" } ?? "zeus=nil"
        var line = "\(stamp) \(guestText) \(zeusText) total=\(total)"
        if !dropped.isEmpty { line += " droppedManifestOnly=\(dropped.joined(separator: ","))" }
        if !resurrected.isEmpty { line += " recordBridge=\(resurrected.joined(separator: ","))" }
        if !contradicted.isEmpty { line += " prunedRecords=\(contradicted.joined(separator: ","))" }
        line += "\n"
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = base.appending(path: "Downloads", directoryHint: .isDirectory)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "scan.log", directoryHint: .notDirectory)
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size > 256 * 1024,
           let data = try? Data(contentsOf: url) {
            try? data.suffix(64 * 1024).write(to: url, options: [.atomic])
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url, options: [.atomic])
        }
    }

    private struct ZeusApps {
        var apps: [InstalledApp]
        var withheldBundleIdentifiers: [String]
    }

    /// zContainer's Apps.json in the shared Zeus app group.
    /// Nil when the manifest is unreadable/undecodable (no
    /// authoritative answer); a decoded manifest is authoritative
    /// even when its app list is empty.
    nonisolated private func zeusInstalledApps() -> ZeusApps? {
        guard let root = zeusGroupRoot() else { return nil }
        let manifestURL = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "Apps.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: manifestURL),
              data.count <= 1024 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(ZeusManifest.self, from: data) else { return nil }
        let apps = manifest.apps.map {
            InstalledApp(
                bundleIdentifier: $0.bundleIdentifier,
                name: $0.name,
                version: $0.version,
                build: $0.build,
                folder: $0.folder,
                origin: .zContainer,
                installedAt: $0.installedAt
            )
        }
        return ZeusApps(apps: apps, withheldBundleIdentifiers: manifest.withheldBundleIdentifiers)
    }

    private struct GuestScan {
        var apps: [InstalledApp]
        /// Every .app folder name in the Applications directory,
        /// parseable or not — the physical presence ground truth.
        var folderNames: Set<String>
    }

    /// When SourceBox runs as a guest, the host's Applications folder may be
    /// reachable from the shared sandbox. Walk up from Documents looking for
    /// an Applications directory of .app bundles. Bounded and fail-closed.
    /// Nil when no readable Applications folder with bundles was found
    /// (no authoritative answer).
    /// The host Applications folder reachable from the guest
    /// sandbox, with its .app bundles. Bounded walk up from
    /// Documents; nil when no readable folder with bundles
    /// exists (not running as a guest, or no apps installed).
    nonisolated private func guestApplicationsFolder() -> (folder: URL, bundles: [URL])? {
        let fm = FileManager.default
        guard let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        var candidates: [URL] = []
        var cursor: URL? = documents
        for _ in 0..<6 {
            guard let dir = cursor else { break }
            candidates.append(dir.appending(path: "Applications", directoryHint: .isDirectory))
            cursor = dir.deletingLastPathComponent()
        }
        for folder in candidates {
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { continue }
            let bundles = entries.filter { $0.pathExtension == "app" }
            guard !bundles.isEmpty else { continue }
            return (folder, bundles)
        }
        return nil
    }

    nonisolated private func guestScan() -> GuestScan? {
        guard let (folder, bundles) = guestApplicationsFolder() else { return nil }
        _ = folder
        var apps: [InstalledApp] = []
        for bundle in bundles.prefix(500) {
            let plistURL = bundle.appending(path: "Info.plist", directoryHint: .notDirectory)
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            // LC patches Info.plist bundle IDs on install; the
            // original ID in LCAppInfo.plist is the identity the
            // catalog uses (LCUpdateChecker reads it first too).
            var bid = plist["CFBundleIdentifier"] as? String
            var installedAt: Date?
            if let infoData = try? Data(contentsOf: bundle.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)),
               let appInfo = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any] {
                if let original = appInfo["LCOrignalBundleIdentifier"] as? String, !original.isEmpty {
                    bid = original
                }
                // Host writes installationDate on install and on
                // update (the value, not the file stamp: settings
                // saves rewrite LCAppInfo.plist without touching it).
                installedAt = appInfo["installationDate"] as? Date
            }
            guard let bid else { continue }
            if installedAt == nil {
                // Older hosts never recorded it: the bundle's
                // Info.plist is patched at install time, so its
                // stamp is the closest install/update time left.
                installedAt = (try? FileManager.default.attributesOfItem(atPath: plistURL.path))?[.modificationDate] as? Date
            }
            let name = (plist["CFBundleDisplayName"] as? String)
                ?? (plist["CFBundleName"] as? String)
                ?? bundle.deletingPathExtension().lastPathComponent
            apps.append(InstalledApp(
                bundleIdentifier: bid,
                name: name,
                version: plist["CFBundleShortVersionString"] as? String,
                build: plist["CFBundleVersion"] as? String,
                folder: bundle.lastPathComponent,
                origin: .zContainer,
                installedAt: installedAt
            ))
        }
        // The folder listing itself is the answer even when
        // some bundles didn't parse: presence is physical.
        return GuestScan(apps: apps, folderNames: Set(bundles.map(\.lastPathComponent)))
    }

    nonisolated func guestScannedApps() -> [InstalledApp]? {
        guestScan()?.apps
    }

    var isRunningAsGuest: Bool {
        guestScannedApps() != nil || zeusGroupRoot() != nil
    }

    // MARK: Zeus group

    // Accessed only under zeusRootLock from the nonisolated scan path.
    nonisolated(unsafe) private var cachedZeusGroupRoot: URL??
    private let zeusRootLock = NSLock()

    nonisolated func zeusGroupRoot() -> URL? {
        // Resolved once per process: container lookups + manifest
        // existence checks ran on every installed scan (tab switch,
        // foreground, refresh), all on the caller's thread.
        zeusRootLock.lock()
        if let cached = cachedZeusGroupRoot {
            zeusRootLock.unlock()
            return cached
        }
        zeusRootLock.unlock()
        let resolved = resolveZeusGroupRoot()
        zeusRootLock.lock()
        cachedZeusGroupRoot = resolved
        zeusRootLock.unlock()
        return resolved
    }

    nonisolated private func resolveZeusGroupRoot() -> URL? {
        let fm = FileManager.default
        var firstContainer: URL?
        for candidate in zeusGroupCandidates() {
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: candidate) else { continue }
            if firstContainer == nil { firstContainer = url }
            // Prefer the container the host actually writes its
            // manifest into: a wrong candidate can resolve to an
            // empty private container while the shared one holds
            // Apps.json.
            let manifest = url
                .appending(path: "zContainer", directoryHint: .isDirectory)
                .appending(path: "Apps.json", directoryHint: .notDirectory)
            if fm.fileExists(atPath: manifest.path) {
                return url
            }
        }
        return firstContainer
    }

    nonisolated private func zeusGroupCandidates() -> [String] {
        let base = "group.app.reiko.zeus"
        var candidates: [String] = []
        if let team = teamIdentifier() {
            candidates.append(base + "." + team)
        }
        candidates.append(base)
        return candidates
    }

    /// The signing team, read from the keychain access-group seed (the same
    /// fallback LiveContainer uses). Installers append the team to the
    /// requested app-group name, so the shared group is base + "." + team.
    nonisolated private func teamIdentifier() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "sourcebox-bundle-seed",
            kSecAttrService as String: "",
            kSecReturnAttributes as String: true,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            status = SecItemAdd(query as CFDictionary, &result)
        }
        guard status == errSecSuccess, let dict = result as? [String: Any] else { return nil }
        SecItemDelete(query as CFDictionary)
        guard let accessGroup = dict[kSecAttrAccessGroup as String] as? String else { return nil }
        return accessGroup.components(separatedBy: ".").first
    }

    // MARK: Dispatch

    /// `willHandOff` runs synchronously right before a classic-mode
    /// LC hand-off switches to the host UI (which may terminate
    /// this guest): the caller persists its waiting state there so
    /// the hand-off survives the switch.
    func dispatch(fileURL: URL, app: CatalogApp, version: AltVersion, installed: InstalledApp?, willHandOff: (@MainActor (String?) -> Void)? = nil) async -> DispatchOutcome {
        guard let container = preferredContainer else {
            return .failed("未检测到 zContainer 或 LiveContainer，请先安装容器，或用分享发送")
        }
        return await dispatch(fileURL: fileURL, app: app, version: version, installed: installed, to: container, willHandOff: willHandOff)
    }

    func dispatch(fileURL: URL, app: CatalogApp, version: AltVersion, installed: InstalledApp?, to container: ContainerKind, willHandOff: (@MainActor (String?) -> Void)? = nil) async -> DispatchOutcome {
        // Install identity is the IPA's own bundle ID. The
        // source-declared ID is only a catalog key: some
        // sources (91Sign) declare placeholder IDs
        // (sb.store.*) that never match the package, and
        // handing the placeholder to the host made it reject
        // the install ("Zeus 发送的是 com.tfourj.Palladium，
        // 而不是 sb.store.…", Jonny 2026-12-20).
        let realBID = IPAInspector.inspect(fileURL)?.bundleIdentifier
        if app.app.bundleIdentifier == SelfUpdate.bundleID || realBID == SelfUpdate.bundleID {
            return await dispatchSelfUpdate(fileURL: fileURL, version: version.version, build: version.buildVersion, downloadURL: version.downloadURL, installed: installed, willHandOff: willHandOff)
        }
        let installBID = realBID ?? app.app.bundleIdentifier
        // Embedded: installs always go to this host via
        // the Zeus file request (the proven silent-install
        // path, result file included), whatever container
        // the caller named. The LiveContainer hand-off is
        // unreachable.
        _ = container
        _ = willHandOff
        if let outcome = await dispatchViaZeus(fileURL: fileURL, bundleID: installBID, name: app.app.name, installed: installed, realBundleID: realBID) {
            return outcome
        }
        return await dispatchViaLocalServer(fileURL: fileURL, container: .zContainer, realBundleID: realBID)
    }

    /// Dispatch for link downloads (no catalog entry): identity comes from
    /// the IPA's own Info.plist. Without a bundle ID the Zeus path is
    /// skipped and the loopback deep link carries the install.
    func dispatchLink(fileURL: URL, bundleID: String?, name: String, installed: InstalledApp?, version: String? = nil, build: String? = nil, downloadURL: String? = nil, willHandOff: (@MainActor (String?) -> Void)? = nil) async -> DispatchOutcome {
        if bundleID == SelfUpdate.bundleID {
            return await dispatchSelfUpdate(fileURL: fileURL, version: version, build: build, downloadURL: downloadURL, installed: installed, willHandOff: willHandOff)
        }
        guard let container = preferredContainer else {
            return .failed("未检测到 zContainer 或 LiveContainer，请先安装容器，或用分享发送")
        }
        // APK payloads never reach a container (1.0.70):
        // DispatchCoordinator settles them as kept
        // downloads first. This guard fails closed if one
        // ever slips through, instead of handing an
        // Android package to an iOS install entry.
        if fileURL.pathExtension.lowercased() == "apk" {
            return .failed("APK 已改为仅下载，不再安装到容器")
        }
        // Embedded: always this host via Zeus (see dispatch).
        _ = container
        _ = willHandOff
        if let bundleID,
           let outcome = await dispatchViaZeus(fileURL: fileURL, bundleID: bundleID, name: name, installed: installed, realBundleID: bundleID) {
            return outcome
        }
        return await dispatchViaLocalServer(fileURL: fileURL, container: .zContainer, realBundleID: bundleID)
    }

    /// Self-update dispatch, embedded edition: disabled.
    /// The box is built into zContainer and updates with
    /// it; dispatching a box IPA would install a guest
    /// copy back (and the old Zeus self-update protocol
    /// would ask the host to terminate the requester —
    /// now the host itself). Fail closed with the
    /// explanation, whatever route asked.
    func dispatchSelfUpdate(fileURL: URL, version: String?, build: String?, downloadURL: String? = nil, installed: InstalledApp?, willHandOff: (@MainActor (String?) -> Void)? = nil) async -> DispatchOutcome {
        _ = fileURL; _ = version; _ = build; _ = downloadURL; _ = installed; _ = willHandOff
        return .failed(ZCSourceBoxIdentity.builtInMessage)
    }

    /// Pre-dispatch package check (LCUpdateChecker's
    /// finishWithFile discipline): ZIP header and sane size.
    /// Bundle-ID mismatch no longer fails the install: the
    /// IPA's own CFBundleIdentifier is the install identity
    /// and source-declared IDs may be placeholders
    /// (sb.store.*) that never match the package. The one
    /// strict case left is self-update, where the package
    /// must really be the box. Returns a failure message, or
    /// nil when the package checks out.
    private func verifyIPAForDispatch(fileURL: URL, expectedBundleID: String) -> String? {
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 10_240 else { return "安装包不完整，请重新下载" }
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return "安装包读取失败，请重新下载" }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 4)) ?? nil
        guard let header, header.count == 4,
              header[0] == 0x50, header[1] == 0x4B, header[2] == 0x03, header[3] == 0x04 else {
            return "安装包损坏（不是有效的 IPA），请重新下载"
        }
        if expectedBundleID == SelfUpdate.bundleID,
           let info = IPAInspector.inspect(fileURL),
           let actual = info.bundleIdentifier, actual != expectedBundleID {
            return "安装包与目标软件不一致，已取消安装"
        }
        return nil
    }

    private func dispatchViaZeus(fileURL: URL, bundleID: String, name: String, installed: InstalledApp?, selfUpdate: Bool = false, expectedVersion: String? = nil, expectedBuild: String? = nil, realBundleID: String? = nil) async -> DispatchOutcome? {
        guard let root = zeusGroupRoot() else { return nil }
        let fm = FileManager.default
        let requestID = UUID()
        let requestsRoot = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "Requests", directoryHint: .isDirectory)
        let staging = requestsRoot.appending(path: ".staging-" + requestID.uuidString, directoryHint: .isDirectory)
        let final = requestsRoot.appending(path: requestID.uuidString, directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let payload = staging.appending(path: "app.ipa", directoryHint: .notDirectory)
            try fm.copyItem(at: fileURL, to: payload)
            let attrs = try fm.attributesOfItem(atPath: payload.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let hash = try sha256(of: payload)
            let request = ZeusRequestPayload(
                format: 1,
                id: requestID.uuidString,
                kind: "app",
                createdAt: Date(),
                payload: "app.ipa",
                bundleIdentifier: bundleID,
                name: String(name.prefix(512)),
                replacesFolder: installed?.folder,
                size: size,
                sha256: hash,
                silent: true,
                terminateRunning: true,
                selfUpdate: selfUpdate ? true : nil,
                requesterBundleIdentifier: selfUpdate ? SelfUpdate.bundleID : nil,
                relaunchAfterInstall: selfUpdate ? true : nil,
                expectedVersion: selfUpdate ? expectedVersion : nil,
                expectedBuild: selfUpdate ? expectedBuild : nil
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(request)
            try data.write(to: staging.appending(path: "request.json", directoryHint: .notDirectory), options: [.atomic])
            try fm.moveItem(at: staging, to: final)
        } catch {
            try? fm.removeItem(at: staging)
            return nil
        }
        // The request is durably written. Opening the host
        // link from the background cannot succeed, so a
        // background completion defers: the coordinator
        // re-opens this same request on foreground.
        guard appIsActive, let url = URL(string: "zcontainer://zeus-request?id=\(requestID.uuidString)") else {
            return .deferred(message: Self.deferredMessage, zeusRequestID: requestID, realBundleID: realBundleID ?? bundleID)
        }
        let opened = await UIApplication.shared.open(url)
        return opened
            ? .sentToZeus(requestID: requestID, realBundleID: realBundleID ?? bundleID)
            : .deferred(message: Self.deferredMessage, zeusRequestID: requestID, realBundleID: realBundleID ?? bundleID)
    }

    // MARK: Host device info (UDID auto-fetch)
    //
    // Protocol with the zContainer host (ZC .9):
    // - Host maintains `zContainer/DeviceInfo.json` in the Zeus group:
    //   {"udid": "<device UDID>", "updatedAt": "<ISO8601>"} — written when
    //   pairing info is known and refreshed on change.
    // - SourceBox can also send a Zeus request with kind "device-info"
    //   (no payload file); the host rewrites DeviceInfo.json and drops a
    //   Result. SourceBox polls the file briefly after sending.

    private struct DeviceInfoPayload: Decodable {
        var udid: String?
        var UDID: String?
        var deviceUDID: String?
    }

    /// UDID the host has published into the shared group, if any.
    func hostDeviceUDID() -> String? {
        guard let root = zeusGroupRoot() else { return nil }
        let url = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "DeviceInfo.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let payload = try? JSONDecoder().decode(DeviceInfoPayload.self, from: data) else { return nil }
        let value = payload.udid ?? payload.UDID ?? payload.deviceUDID
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Outcome of a host UDID request, typed so the UI can say the right
    /// thing: hosts before 2.0.0.9 don't know the device-info request
    /// kind and answer "无法读取 Zeus 发送的内容" — that is an upgrade
    /// prompt, not a pairing problem.
    enum HostUDIDResult {
        case found(String)
        case hostTooOld(hostVersion: String?)
        case unavailable
    }

    /// The host version from zContainer/Apps.json (nil when unreadable).
    func hostVersion() -> String? {
        guard let root = zeusGroupRoot() else { return nil }
        let url = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "Apps.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: url), data.count <= 1024 * 1024,
              let manifest = try? JSONDecoder().decode(ZeusManifest.self, from: data) else { return nil }
        return manifest.hostVersion
    }

    /// Whether the host predates the device-info channel (2.0.0.9).
    /// Unknown versions are treated as current — the request result
    /// decides then.
    func hostPredatesDeviceInfo() -> Bool {
        guard let version = hostVersion() else { return false }
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        let required = [2, 0, 0, 9]
        for i in 0..<max(parts.count, required.count) {
            let have = i < parts.count ? parts[i] : 0
            let need = i < required.count ? required[i] : 0
            if have != need { return have < need }
        }
        return false
    }

    /// Asks the host for the device UDID: returns the published value when
    /// present, otherwise sends a device-info Zeus request and polls.
    func requestHostDeviceUDID() async -> HostUDIDResult {
        if let existing = hostDeviceUDID() { return .found(existing) }
        if hostPredatesDeviceInfo() {
            return .hostTooOld(hostVersion: hostVersion())
        }
        guard let root = zeusGroupRoot() else { return .unavailable }
        let fm = FileManager.default
        let requestID = UUID()
        let requestsRoot = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "Requests", directoryHint: .isDirectory)
        let staging = requestsRoot.appending(path: ".staging-" + requestID.uuidString, directoryHint: .isDirectory)
        let final = requestsRoot.appending(path: requestID.uuidString, directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let request = ZeusRequestPayload(
                format: 1,
                id: requestID.uuidString,
                kind: "device-info",
                createdAt: Date(),
                payload: "",
                bundleIdentifier: nil,
                name: nil,
                replacesFolder: nil,
                size: nil,
                sha256: nil,
                silent: true,
                terminateRunning: false
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(request).write(
                to: staging.appending(path: "request.json", directoryHint: .notDirectory),
                options: [.atomic]
            )
            try fm.moveItem(at: staging, to: final)
        } catch {
            try? fm.removeItem(at: staging)
            return .unavailable
        }
        if let url = URL(string: "zcontainer://zeus-request?id=\(requestID.uuidString)") {
            _ = await UIApplication.shared.open(url)
        }
        for _ in 0..<12 {
            try? await Task.sleep(for: .seconds(1))
            if let udid = hostDeviceUDID() { return .found(udid) }
            // A failed result with no DeviceInfo.json means the host
            // couldn't answer: an unreadable failure is the pre-.9
            // unknown-kind rejection; anything else is pairing state.
            if let result = zeusResult(requestID: requestID),
               !result.succeeded, result.outcome != "completed" {
                if hostPredatesDeviceInfo() {
                    return .hostTooOld(hostVersion: hostVersion())
                }
                return .unavailable
            }
        }
        return hostPredatesDeviceInfo() ? .hostTooOld(hostVersion: hostVersion()) : .unavailable
    }

    /// Whether this process may open host links right now.
    /// `UIApplication.open` from the background always
    /// fails, so hand-offs attempted there defer instead
    /// of failing (background downloads complete while
    /// the box is minimized inside the container).
    var appIsActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    /// Message shown while a hand-off waits for the box to
    /// return to the foreground.
    static let deferredMessage = "已下载，回到 SourceBox 后继续安装"

    /// Whether a Zeus request directory is still waiting
    /// for the host (written but the open never landed).
    func zeusRequestPending(requestID: UUID) -> Bool {
        guard let root = zeusGroupRoot() else { return false }
        let dir = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "Requests", directoryHint: .isDirectory)
            .appending(path: requestID.uuidString, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Re-opens the host link for an already-written Zeus
    /// request (foreground retry of a deferred hand-off).
    func reopenZeusRequest(requestID: UUID) async -> Bool {
        guard appIsActive, let url = URL(string: "zcontainer://zeus-request?id=\(requestID.uuidString)") else { return false }
        return await UIApplication.shared.open(url)
    }

    func zeusResult(requestID: UUID) -> ZeusResultPayload? {
        guard let root = zeusGroupRoot() else { return nil }
        let url = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "Results", directoryHint: .isDirectory)
            .appending(path: requestID.uuidString, directoryHint: .notDirectory)
            .appendingPathExtension("json")
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ZeusResultPayload.self, from: data)
    }

    // MARK: Open / uninstall installed apps

    enum UninstallOutcome: Equatable {
        case removed
        /// The host took the request but no result landed inside
        /// the poll window; the installed rescan settles it.
        case sentToHost
        case failed(String)
    }

    /// Opens an installed guest through the host's launch link
    /// (`<scheme>://livecontainer-launch?bundle-name=<folder>`),
    /// the same link Home Screen shortcuts use. The folder is
    /// the host's relative bundle path (manifest/scan value,
    /// ".app" suffix included).
    /// 1.0.77: open result carries the real reason instead of a
    /// bare Bool — the old 「无法打开该应用」 hid whether the
    /// folder was unknown, the host link was unopenable, or the
    /// host refused. A successful hand-off is `.sent`: if the
    /// host then needs Face ID for a strictly-hidden guest, that
    /// verification happens host-side and is not a box failure.
    enum OpenOutcome: Equatable {
        case sent
        case failed(String)
    }

    func openInstalledApp(_ app: InstalledApp) async -> OpenOutcome {
        // The box itself: focus the embedded box. The
        // desktop brings its window forward on the
        // notification; a guest copy is never opened.
        if app.bundleIdentifier == ZCSourceBoxIdentity.bundleID {
            NotificationCenter.default.post(name: .zcSourceBoxFocus, object: nil)
            logOpen(app, result: "built-in focus")
            return .sent
        }
        // Embedded: open through the host coordinator
        // directly when the entry captured it. open()
        // carries the locked/hidden Face ID gate, the
        // multitask bring-forward and shortcut handling
        // exactly as a desktop tap does. Its failures
        // surface through the host's own error alert, so
        // the box reports .sent once handed over (the
        // same contract the launch link had) instead of
        // stacking a toast on top of the alert.
        if let coordinator = ZCSourceBoxHost.coordinator {
            let model = DataManager.shared.model
            let folder = app.folder.flatMap { $0.isEmpty ? nil : $0 }
            let target = (model.apps + model.hiddenApps).first {
                (folder != nil && $0.appInfo.relativeBundlePath == folder)
                    || $0.bundleIdentifier == app.bundleIdentifier
            }
            if let target {
                // Through the desktop model when it is
                // captured (2.0.0.101): the box's cover
                // comes down first, or the guest window
                // spawns under it and only its shortcut
                // bar entry shows. Face ID and relock
                // stay the coordinator's, unchanged.
                let opened: Bool
                if let home = ZCSourceBoxHost.home {
                    opened = await home.openGuestFromSourceBox(target)
                } else {
                    opened = await coordinator.open(target)
                }
                logOpen(app, result: "direct coordinator opened=\(opened)")
                return .sent
            }
            logOpen(app, result: "direct coordinator: app not in model, falling back to launch link")
        }
        // Fallback: the zcontainer:// launch link, routed
        // back into this same process. canOpenURL needs
        // "zcontainer" in LSApplicationQueriesSchemes,
        // which the host Info.plist already carries.
        // 1.0.80: no folder is not a failure. Hidden/locked
        // guests are withheld from the host manifest by bundle
        // ID only (no folder), and a standalone box has no
        // guest scan to fill it in — the old guard failed here
        // and the request never reached the host (Jonny,
        // 2026-12-24, 秀人岛). Send bundle-id + source and let
        // the host resolve it (Face ID host-side).
        let folder = app.folder.flatMap { $0.isEmpty ? nil : $0 }
        // Embedded: the only host is this zContainer.
        let scheme = ContainerKind.zContainer.scheme
        let hostName = "zContainer"
        var components = URLComponents()
        components.scheme = scheme
        components.host = "livecontainer-launch"
        // bundle-name stays the launch key (shortcut-compatible);
        // bundle-id + source let the host identify the guest
        // (e.g. strictly-hidden → Face ID) even if the folder
        // was renamed. Extra query items are ignored by hosts
        // that don't know them.
        components.queryItems = (folder.map {
            [URLQueryItem(name: "bundle-name", value: $0)]
        } ?? []) + [
            URLQueryItem(name: "bundle-id", value: app.bundleIdentifier),
            URLQueryItem(name: "source", value: "sourcebox"),
        ]
        guard let url = components.url else {
            logOpen(app, result: "bad-url scheme=\(scheme)")
            return .failed("打开链接生成失败，请重试")
        }
        guard UIApplication.shared.canOpenURL(url) else {
            logOpen(app, result: "cannot-open scheme=\(scheme)")
            return .failed("无法打开 \(hostName)，请确认 \(hostName) 可正常打开后重试")
        }
        // The launch link opens the guest in this same
        // process: the box window minimizes first, or
        // the guest window lands under it (2.0.0.105).
        ZCSourceBoxHost.home?.dismissSourceBoxForGuestOpen()
        let opened = await UIApplication.shared.open(url)
        let fallback = folder == nil ? " no-folder-fallback" : ""
        logOpen(app, result: (opened ? "sent scheme=\(scheme)" : "open-refused scheme=\(scheme)") + fallback)
        return opened
            ? .sent
            : .failed("\(hostName) 未接受打开请求，请确认 \(hostName) 可正常打开后重试")
    }

    private func logOpen(_ app: InstalledApp, result: String) {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false) else { return }
        let dir = support.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "engine.log", directoryHint: .notDirectory)
        let line = "\(ISO8601DateFormatter().string(from: Date())) [open] \(app.bundleIdentifier) folder=\(app.folder ?? "-") \(result)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file, options: [.atomic])
        }
    }

    /// Uninstalls an installed guest, bundle and data.
    /// - zContainer: a Zeus "uninstall" request. The host
    ///   terminates any running window, deletes bundle +
    ///   containers + keychain, and answers with a Result.
    ///   Hosts without the kind answer failed, surfaced as an
    ///   update prompt.
    /// - LiveContainer (no Zeus channel): the box is the
    ///   foreground guest, so the target cannot be running;
    ///   delete the bundle folder and its data containers
    ///   (LCAppInfo.plist LCContainers), mirroring the host's
    ///   own uninstall minus keychain cleanup, which needs
    ///   the host process.
    func uninstallInstalledApp(_ app: InstalledApp) async -> UninstallOutcome {
        // The built-in box cannot be uninstalled from
        // its own catalog.
        guard app.bundleIdentifier != ZCSourceBoxIdentity.bundleID else {
            return .failed(ZCSourceBoxIdentity.builtInMessage)
        }
        // Embedded: always the Zeus uninstall request to
        // this host (it terminates running windows and
        // cleans containers/keychain, then answers with
        // a Result). Deleting guest files directly from
        // the host process would leave the desktop model
        // stale and race a running guest.
        return await uninstallViaZeus(app)
    }

    private func uninstallViaZeus(_ app: InstalledApp) async -> UninstallOutcome {
        guard let root = zeusGroupRoot() else {
            return .failed("未找到 zContainer，请确认 zContainer 可打开后重试")
        }
        let fm = FileManager.default
        let requestID = UUID()
        let requestsRoot = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "Requests", directoryHint: .isDirectory)
        let staging = requestsRoot.appending(path: ".staging-" + requestID.uuidString, directoryHint: .isDirectory)
        let final = requestsRoot.appending(path: requestID.uuidString, directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let request = ZeusRequestPayload(
                format: 1,
                id: requestID.uuidString,
                kind: "uninstall",
                createdAt: Date(),
                payload: "",
                bundleIdentifier: app.bundleIdentifier,
                name: String(app.name.prefix(512)),
                replacesFolder: app.folder,
                size: nil,
                sha256: nil,
                silent: true,
                terminateRunning: true,
                deletingData: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(request).write(
                to: staging.appending(path: "request.json", directoryHint: .notDirectory),
                options: [.atomic]
            )
            try fm.moveItem(at: staging, to: final)
        } catch {
            try? fm.removeItem(at: staging)
            return .failed("卸载请求发送失败，请重试")
        }
        if let url = URL(string: "zcontainer://zeus-request?id=\(requestID.uuidString)") {
            _ = await UIApplication.shared.open(url)
        }
        for _ in 0..<20 {
            try? await Task.sleep(for: .seconds(1))
            guard let result = zeusResult(requestID: requestID) else { continue }
            if result.outcome == "completed" || result.outcome == "removed" {
                return .removed
            }
            if result.outcome == "failed" {
                // Hosts without the uninstall kind reject it as
                // unreadable; that is an upgrade prompt.
                if let message = result.message, !message.isEmpty,
                   !message.contains("无法读取") {
                    return .failed(message)
                }
                return .failed("当前 zContainer 版本不支持 SourceBox 卸载，请更新 zContainer 后重试")
            }
        }
        return .sentToHost
    }

    private func dispatchViaLocalServer(fileURL: URL, container: ContainerKind, realBundleID: String?) async -> DispatchOutcome {
        // The deep link cannot open from the background;
        // defer without starting the server (the foreground
        // retry starts it then).
        guard appIsActive else {
            return .deferred(message: Self.deferredMessage, zeusRequestID: nil, realBundleID: realBundleID)
        }
        let server = LocalFileServer(fileURL: fileURL)
        localServer = server
        do {
            let port = try await server.start()
            // Serve under the payload's real file name so
            // the host fetches exactly the file this
            // server was started for.
            let localURL = "http://127.0.0.1:\(port)/\(fileURL.lastPathComponent)"
            let encoded = localURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? localURL
            guard let url = URL(string: "\(container.scheme)://install?url=\(encoded)&silent=1") else {
                server.stop()
                return .failed("安装链接生成失败")
            }
            let opened = await UIApplication.shared.open(url)
            if !opened {
                server.stop()
                return .deferred(message: Self.deferredMessage, zeusRequestID: nil, realBundleID: realBundleID)
            }
            // Keep serving until the container fetched the file or timeout.
            Task { @MainActor in
                await server.waitUntilServedOrTimeout(seconds: 180)
                server.stop()
                if self.localServer === server { self.localServer = nil }
            }
            return .openedDeepLink(container: container, realBundleID: realBundleID)
        } catch {
            return .failed("本地派发服务启动失败：\(error.localizedDescription)")
        }
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Zeus payloads

private struct ZeusRequestPayload: Encodable {
    var format: Int
    var id: String
    var kind: String
    var createdAt: Date
    var payload: String
    var bundleIdentifier: String?
    var name: String?
    var replacesFolder: String?
    var size: Int64?
    var sha256: String?
    /// Ask the host to install without a confirmation dialog (the user
    /// already tapped 安装/更新 in SourceBox). Additive: hosts that don't
    /// know the field ignore it.
    var silent: Bool
    /// Ask the host to quit the running guest before replacing it.
    var terminateRunning: Bool
    /// Self-update protocol (SourceBox updating itself, ZC 2.0.0.9):
    /// the requester is the target. The host must copy the payload out of
    /// the group first, terminate the requesting guest (including a
    /// classic-mode running copy, not only multitasking windows), swap
    /// the bundle, write the Result, then relaunch the target so the new
    /// build can reconcile. On failure after termination the host
    /// relaunches the old build. Absent/false for ordinary installs;
    /// older hosts ignore these fields and still get silent +
    /// terminateRunning behavior.
    var selfUpdate: Bool? = nil
    var requesterBundleIdentifier: String? = nil
    var relaunchAfterInstall: Bool? = nil
    var expectedVersion: String? = nil
    var expectedBuild: String? = nil
    /// Uninstall requests (kind "uninstall"): delete the app's
    /// data containers with the bundle. Additive; hosts that
    /// don't know the kind reject the request as unreadable.
    var deletingData: Bool? = nil
}

struct ZeusResultPayload: Decodable, Sendable {
    var format: Int?
    var id: UUID
    var outcome: String
    var message: String?
    var bundleIdentifier: String?
    var version: String?
    var build: String?
    var finishedAt: Date?

    var succeeded: Bool { outcome == "added" || outcome == "replaced" }
}

private struct ZeusManifest: Decodable {
    var apps: [SBZeusManifestApp]
    var withheldBundleIdentifiers: [String]
    var hostVersion: String? = nil

    private enum CodingKeys: String, CodingKey { case apps, withheldBundleIdentifiers, host }
    private enum HostKeys: String, CodingKey { case version }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apps = try c.decodeIfPresent([SBZeusManifestApp].self, forKey: .apps) ?? []
        withheldBundleIdentifiers = try c.decodeIfPresent([String].self, forKey: .withheldBundleIdentifiers) ?? []
        if let host = try? c.nestedContainer(keyedBy: HostKeys.self, forKey: .host) {
            hostVersion = try? host.decodeIfPresent(String.self, forKey: .version)
        }
    }
}

private struct SBZeusManifestApp: Decodable {
    var bundleIdentifier: String
    var folder: String?
    var name: String
    var version: String?
    var build: String?
    /// Host installationDate (set on install and on update),
    /// ISO8601 like the rest of the manifest.
    var installedAt: Date?
}

// MARK: - One-shot loopback file server

final class LocalFileServer: @unchecked Sendable {
    private let fileURL: URL
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.jonny.sourcebox.localserver")
    private var servedContinuation: CheckedContinuation<Void, Never>?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed {
                        resumed = true
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Waits until the host has drained the file:
    /// at least one response completed and no
    /// connection has been active for a few seconds
    /// (2.0.0.60). The host's engine probes, then
    /// opens more connections for the remaining
    /// chunks; stopping after the first response
    /// left it with a truncated package.
    func waitUntilServedOrTimeout(seconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            servedContinuation = continuation
            queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                self?.finishWaiting()
            }
            scheduleDrainCheck()
        }
    }

    private var activeConnections = 0
    private var lastActivity = Date.distantPast
    private var completedResponses = 0

    private func scheduleDrainCheck() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.servedContinuation != nil else { return }
            if self.completedResponses > 0, self.activeConnections == 0,
               Date().timeIntervalSince(self.lastActivity) >= 3 {
                self.finishWaiting()
                return
            }
            self.scheduleDrainCheck()
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        finishWaiting()
    }

    private func finishWaiting() {
        if let continuation = servedContinuation {
            servedContinuation = nil
            continuation.resume()
        }
    }

    /// True when the request line's path names the served
    /// file (query stripped, percent-decoded). The legacy
    /// "/app.ipa" spelling stays accepted for the LC
    /// channel-A caller, which hardcodes it.
    nonisolated static func requestTargets(_ request: String, fileName: String) -> Bool {
        guard let line = request.split(separator: "\r\n", maxSplits: 1).first
                ?? request.split(separator: "\n", maxSplits: 1).first else { return false }
        let fields = line.split(separator: " ")
        guard fields.count >= 2 else { return false }
        let rawPath = String(fields[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
        let decoded = path.removingPercentEncoding ?? path
        let last = decoded.split(separator: "/").last.map(String.init) ?? ""
        return last == fileName || last == "app.ipa"
    }

    private func handle(_ connection: NWConnection) {
        activeConnections += 1
        lastActivity = Date()
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func endConnection(_ connection: NWConnection) {
        activeConnections = max(0, activeConnections - 1)
        lastActivity = Date()
        connection.cancel()
    }

    /// Reads one request head (up to the blank line),
    /// answers it, then reads the next on the same
    /// connection unless the client asked to close
    /// (2.0.0.60): the host engine reuses connections
    /// and probes with Range/HEAD before the bulk
    /// transfer.
    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            self.lastActivity = Date()
            var buffer = buffer
            if let data {
                buffer.append(data)
            }
            if error != nil || (isComplete && buffer.isEmpty) {
                self.endConnection(connection)
                return
            }
            guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8))?.upperBound else {
                if buffer.count > 65536 {
                    self.endConnection(connection)
                    return
                }
                self.receiveRequest(on: connection, buffer: buffer)
                return
            }
            let head = String(data: buffer[..<headEnd], encoding: .utf8) ?? ""
            let rest = Data(buffer[headEnd...])
            self.respond(to: head, on: connection) { keepAlive in
                if keepAlive {
                    self.receiveRequest(on: connection, buffer: rest)
                } else {
                    self.endConnection(connection)
                }
            }
        }
    }

    private func respond(to request: String, on connection: NWConnection, done: @escaping (Bool) -> Void) {
        let lines = request.split(separator: "\r\n").map(String.init)
        let fields = (lines.first ?? "").split(separator: " ").map(String.init)
        let method = fields.first ?? "GET"
        let wantsClose = lines.contains { $0.lowercased().hasPrefix("connection:") && $0.lowercased().contains("close") }
            || (fields.count >= 3 && fields[2] == "HTTP/1.0" && !lines.contains { $0.lowercased().contains("keep-alive") })
        // Serve the one file this server was started for,
        // matched by its real file name. Matching by name
        // (instead of a fixed "/app.ipa") keeps the guard
        // correct whatever the payload file is called.
        guard Self.requestTargets(request, fileName: fileURL.lastPathComponent) else {
            let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: \(wantsClose ? "close" : "keep-alive")\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in done(!wantsClose) })
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: fileURL),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            done(false)
            return
        }
        // Range (2.0.0.60): the host engine probes with
        // a ranged GET and resumes by ranges; ignoring
        // the header handed it a whole body it then
        // mis-accounted. One range per request.
        var start: Int64 = 0
        var end: Int64 = size - 1
        var ranged = false
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }) {
            let spec = rangeLine.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            if let parsed = Self.parseRange(spec, size: size) {
                start = parsed.0
                end = parsed.1
                ranged = true
            } else {
                let response = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: \(wantsClose ? "close" : "keep-alive")\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in done(!wantsClose) })
                try? handle.close()
                return
            }
        }
        let length = max(0, end - start + 1)
        var header = ranged
            ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(end)/\(size)\r\n"
            : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: \(wantsClose ? "close" : "keep-alive")\r\n\r\n"
        if method == "HEAD" {
            try? handle.close()
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] _ in
                self?.completedResponses += 1
                self?.lastActivity = Date()
                done(!wantsClose)
            })
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                try? handle.close()
                done(false)
                return
            }
            self.sendChunks(handle: handle, remaining: length, on: connection) {
                done(!wantsClose)
            }
        })
    }

    /// Parses one `bytes=` range against the file
    /// size: `start-end`, `start-`, or `-suffix`.
    nonisolated static func parseRange(_ spec: String, size: Int64) -> (Int64, Int64)? {
        guard spec.hasPrefix("bytes=") else { return nil }
        let body = spec.dropFirst("bytes=".count)
        guard !body.contains(",") else { return nil }
        let parts = body.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let first = parts[0].trimmingCharacters(in: .whitespaces)
        let second = parts[1].trimmingCharacters(in: .whitespaces)
        if first.isEmpty {
            guard let suffix = Int64(second), suffix > 0 else { return nil }
            return (max(0, size - suffix), size - 1)
        }
        guard let start = Int64(first), start >= 0, start < size else { return nil }
        if second.isEmpty {
            return (start, size - 1)
        }
        guard let end = Int64(second), end >= start else { return nil }
        return (start, min(end, size - 1))
    }

    private func sendChunks(handle: FileHandle, remaining: Int64, on connection: NWConnection, done: @escaping () -> Void) {
        guard remaining > 0 else {
            try? handle.close()
            completedResponses += 1
            lastActivity = Date()
            done()
            return
        }
        guard let chunk = try? handle.read(upToCount: Int(min(remaining, 256 * 1024))), !chunk.isEmpty else {
            try? handle.close()
            done()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard error == nil, let self else {
                try? handle.close()
                done()
                return
            }
            self.lastActivity = Date()
            self.sendChunks(handle: handle, remaining: remaining - Int64(chunk.count), on: connection, done: done)
        })
    }
}
