//
//  ZCDroidCoreManager.swift
//  LiveContainerSwiftUI
//
//  Host side of ZCDroid (2.0.0.24; self-check Mach-O
//  handling fixed in 2.0.0.26): the Android translation
//  core that runs APK apps as a hidden guest. The core is
//  not bundled; this manager seeds the placeholder guest
//  (ZCDroidStub.app, the core's bundle ID) when ZCDroid is
//  first enabled, downloads the core from its version
//  manifest with a multi-connection ranged download,
//  verifies its SHA-256, installs it over the placeholder
//  through the silent update pipeline, and self-checks the
//  installed bundle against the core-manifest.json it
//  carries. Uninstalling swaps the placeholder back in
//  place and deletes the core's APK data.
//
//  Launch contract with the core guest: zContainer stages
//  the APK into the core container's
//  Documents/ZCModules/ZCDroid/Apps/<package>/base.apk,
//  writes Documents/ZCModules/ZCDroid/launch.json naming
//  it and the app's data folder, and opens the guest with
//  zcdroid://run?package=<package> (layout since 2.0.0.25;
//  pre-.25 staging migrates in on first stage). The data
//  folder itself sits outside the core container at
//  Android/data/<package> since 2.0.0.57, named in
//  launch.json by absolute path.
//

import CryptoKit
import Foundation
import UIKit

/// One core release in the version manifest.
struct ZCDroidCoreRelease: Decodable {
    let version: String
    let build: String?
    let downloadURL: String
    let size: Int64?
    let sha256: String
    let date: String?
    let minimumZCVersion: String?
    /// The zContainer the core recommends (2.0.0.66):
    /// past this host the check prompts "update zC
    /// first" instead of failing; only
    /// `minimumZCVersion` hard-blocks the install.
    let recommendedZCVersion: String?
    /// The release's update notes (2.0.0.50), shown
    /// in the auto-update notice. Optional: a
    /// manifest without notes still installs.
    let notes: String?

    enum CodingKeys: String, CodingKey {
        case version, build, downloadURL, size, sha256, date, minimumZCVersion, recommendedZCVersion, notes
    }

    init(
        version: String,
        build: String?,
        downloadURL: String,
        size: Int64?,
        sha256: String,
        date: String?,
        minimumZCVersion: String?,
        recommendedZCVersion: String?,
        notes: String?
    ) {
        self.version = version
        self.build = build
        self.downloadURL = downloadURL
        self.size = size
        self.sha256 = sha256
        self.date = date
        self.minimumZCVersion = minimumZCVersion
        self.recommendedZCVersion = recommendedZCVersion
        self.notes = notes
    }

    /// `build` decodes from a string or a number
    /// (2.0.0.26): the manifest wrote it as a number
    /// once, and the strict decode failed the whole
    /// manifest, so no core could be downloaded. One
    /// optional field's shape must never do that again.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        if let text = try? container.decode(String.self, forKey: .build) {
            build = text
        } else if let number = try? container.decode(Int.self, forKey: .build) {
            build = String(number)
        } else {
            build = nil
        }
        downloadURL = try container.decode(String.self, forKey: .downloadURL)
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        sha256 = try container.decode(String.self, forKey: .sha256)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        minimumZCVersion = try container.decodeIfPresent(String.self, forKey: .minimumZCVersion)
        recommendedZCVersion = try container.decodeIfPresent(String.self, forKey: .recommendedZCVersion)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
    }
}

/// The core's version manifest at ZCDroidCoreManager.manifestURL.
struct ZCDroidCoreManifest: Decodable {
    let latest: String
    let releases: [ZCDroidCoreRelease]
}

/// The flat core version file the Source repo actually
/// publishes (2.0.0.66): one release, no `releases`
/// array. The host decoded only the array shape, so
/// every check failed with a generic "could not fetch"
/// while the file sat online and healthy — the check
/// now reads both shapes.
struct ZCDroidCoreFlatManifest: Decodable {
    let latest: String
    let build: Int?
    let minHostVersion: String?
    let recommendedHostVersion: String?
    let ipa: String?
    let downloadURL: String?
    let size: Int64?
    let sha256: String
    let notes: String?

    var release: ZCDroidCoreRelease {
        ZCDroidCoreRelease(
            version: latest,
            build: build.map(String.init),
            downloadURL: downloadURL
                ?? "https://github.com/Jonny-Zhou/Source/releases/download/zcdroid-\(latest)/\(ipa ?? "ZCDroid-\(latest).ipa")",
            size: size,
            sha256: sha256,
            date: nil,
            minimumZCVersion: minHostVersion,
            recommendedZCVersion: recommendedHostVersion,
            notes: notes
        )
    }
}

/// Why a core update check failed (2.0.0.66), split
/// the way the person can act on it: the network
/// (offline, timeout, a proxy's fake-IP/TLS break),
/// the server's answer, or the file's shape. The
/// settings page shows the specific reason and the
/// log carries the same classification.
enum ZCDroidCoreCheckError: Error {
    case network(String)
    case http(Int)
    case decode(String)
    case empty

    var userText: String {
        switch self {
        case .network(let detail):
            return "zc.zcdroid.checkFailedNetwork %@".localizeWithFormat(detail)
        case .http(let status):
            return "zc.zcdroid.checkFailedHTTP %@".localizeWithFormat(String(status))
        case .decode(let detail):
            return "zc.zcdroid.checkFailedDecode %@".localizeWithFormat(detail)
        case .empty:
            return "zc.zcdroid.manifestFailed".loc
        }
    }

    var logText: String {
        switch self {
        case .network(let detail): return "network: \(detail)"
        case .http(let status): return "http \(status)"
        case .decode(let detail): return "decode: \(detail)"
        case .empty: return "empty manifest"
        }
    }

    /// Classifies a fetch error: URLError codes the
    /// person can recognise (offline -1009, timeout
    /// -1001, host -1003/-1004, TLS -1200 — the usual
    /// shapes of a proxy fake-IP break), anything else
    /// by its description.
    static func classify(_ error: Error) -> ZCDroidCoreCheckError {
        if let check = error as? ZCDroidCoreCheckError {
            return check
        }
        if let urlError = error as? URLError {
            return .network("\(urlError.code.rawValue) \(urlError.localizedDescription)")
        }
        return .network(error.localizedDescription)
    }
}

/// The manifest inside an installed core bundle, listing the
/// files the self-check verifies. Data files (the .dex/.dat/
/// .apk payloads) are verified by size and SHA-256; Mach-O
/// entries (the core executable, Frameworks/*.dylib) are
/// verified by presence and non-zero size only, because
/// zContainer re-signs every guest at install and a re-signed
/// Mach-O never matches the hash recorded before signing.
struct ZCDroidCoreBundleManifest: Decodable {
    struct File: Decodable {
        let path: String
        let sha256: String
        let size: Int64?
    }

    let version: String
    let files: [File]
}

@MainActor
final class ZCDroidCoreManager: ObservableObject {
    static let shared = ZCDroidCoreManager()

    /// The core guest's bundle ID, shared by the placeholder.
    static let bundleID = "com.jonny.zcdroid"

    /// Whether a guest window's bundle ID names the core.
    /// A window's guest identity is the app's relative
    /// bundle path (`com.jonny.zcdroid.app`), not the
    /// bundle ID itself (2.0.0.33): comparing the two
    /// directly never matched, so the Android nav bar
    /// found "no core window" forever and the guest's
    /// bottom inset never applied. The path is the
    /// bundle ID with its `.app` extension, so strip
    /// one extension before comparing.
    static func isCoreGuestBundleID(_ guestBundleID: String) -> Bool {
        guestBundleID == bundleID
            || (guestBundleID as NSString).deletingPathExtension == bundleID
    }
    /// Where the core's version manifest lives.
    static let manifestURL = URL(string: "https://raw.githubusercontent.com/Jonny-Zhou/Source/main/ZCDroid/core/version.json")!

    private static let enabledKey = "zc.zcdroid.enabled"

    /// What the manager is doing, for the settings page and
    /// the install sheet.
    enum Phase: Equatable {
        case idle
        case downloading
        case installing
        case selfChecking
        case failed(String)
    }

    /// The last self-check's outcome.
    enum SelfCheck: Equatable {
        case notRun
        case passed
        case failed(String)
    }

    /// Whether ZCDroid runs APK apps. Off until the person
    /// enables it in Settings > Advanced > ZCDroid.
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        }
    }
    @Published private(set) var phase: Phase = .idle
    /// Download progress 0...1 while downloading.
    @Published private(set) var downloadProgress: Double = 0
    /// Download speed in bytes per second while downloading.
    @Published private(set) var downloadSpeed: Double = 0
    /// The installed core's version, nil while only the
    /// placeholder stands in its place.
    @Published private(set) var coreVersion: String?
    /// Whether a real core (not the placeholder) is installed.
    @Published private(set) var coreInstalled = false
    /// The installed core's payload size in bytes
    /// (2.0.0.47): the files its own bundle manifest
    /// lists, summed — settings shows it beside the
    /// version so the core's weight is never a guess.
    @Published private(set) var coreSize: Int64?
    /// The newest core version the manifest names, once checked.
    @Published private(set) var latestVersion: String?
    /// The newest core's package size in bytes
    /// (2.0.0.47), as its release entry declares —
    /// an update's size is visible before it starts.
    @Published private(set) var latestSize: Int64?
    @Published private(set) var updateAvailable = false
    @Published private(set) var checkingUpdate = false
    @Published private(set) var updateCheckError: String?
    /// How the last update check ended (2.0.0.45), so
    /// settings can say plainly whether the core is
    /// current, a new one waits, or the check failed —
    /// a spinner that stops with no word after it
    /// reads as a check that never ran. A newest core
    /// this host is too old for is its own outcome
    /// (2.0.0.46): it used to read as an ordinary
    /// update, and the download then failed on the
    /// minimum-version guard — the check now says
    /// the update needs a newer zContainer first,
    /// and `updateAvailable` only ever means an
    /// update this host can actually install.
    enum UpdateCheckOutcome: Equatable {
        case upToDate(version: String)
        case updateAvailable(version: String)
        case requiresNewerZC(version: String, minimumZC: String)
        /// The newest core recommends a newer
        /// zContainer (2.0.0.66): the check says
        /// "update zC first" plainly instead of
        /// failing, and the install stays allowed —
        /// only the minimum hard-blocks.
        case recommendsNewerZC(version: String, recommendedZC: String)
        case failed
    }
    @Published private(set) var lastCheckOutcome: UpdateCheckOutcome?
    @Published private(set) var selfCheck: SelfCheck = .notRun

    /// Called with the APK app waiting on a core download
    /// once the core is installed and checked, so the Home
    /// Screen opens it. HomeScreenModel sets this.
    var onLaunchRequested: ((LCAppModel) -> Void)?

    private weak var coordinator: AppLaunchCoordinator?
    private weak var sharedModel: SharedModel?
    private var latestRelease: ZCDroidCoreRelease?
    private var downloadTask: Task<Void, Never>?
    private var pendingLaunchApp: LCAppModel?

    var isBusy: Bool {
        switch phase {
        case .downloading, .installing, .selfChecking:
            return true
        case .idle, .failed:
            return false
        }
    }

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    /// Hands the manager the coordinator it installs through.
    /// HomeScreenModel calls this at launch.
    func configure(coordinator: AppLaunchCoordinator) {
        self.coordinator = coordinator
        sharedModel = coordinator.sharedModel
        refreshState()
    }

    // MARK: Finding the guest

    /// Whether ZCDroid is enabled, read from defaults for
    /// the nonisolated runtime routing (the published
    /// `enabled` writes through to the same key).
    nonisolated static var storedEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// The ZCDroid guest, placeholder or core, when one is
    /// installed.
    nonisolated static func guestApp(in sharedModel: SharedModel) -> LCAppModel? {
        (sharedModel.apps + sharedModel.hiddenApps).first {
            !$0.uiIsAPKApp && $0.bundleIdentifier == bundleID
        }
    }

    /// Whether an installed package is the real core:
    /// the core's bundle ID and no placeholder marker
    /// (2.0.0.26). Unlike `isStub`, an unreadable
    /// Info.plist fails here — the install is rejected
    /// rather than trusted.
    nonisolated static func verifyInstalledCore(_ app: LCAppModel) -> Bool {
        guard app.bundleIdentifier == bundleID,
              let bundlePath = app.appInfo.bundlePath(),
              let info = NSDictionary(contentsOf: URL(filePath: bundlePath).appending(path: "Info.plist", directoryHint: .notDirectory)) else {
            return false
        }
        return (info["ZCDroidStub"] as? NSNumber)?.boolValue != true
    }

    /// Whether this guest is the placeholder, by the marker
    /// in its Info.plist.
    nonisolated static func isStub(_ app: LCAppModel) -> Bool {
        guard let bundlePath = app.appInfo.bundlePath(),
              let info = NSDictionary(contentsOf: URL(filePath: bundlePath).appending(path: "Info.plist", directoryHint: .notDirectory)) else {
            return true
        }
        return (info["ZCDroidStub"] as? NSNumber)?.boolValue ?? false
    }

    /// The real core guest, when one is installed.
    nonisolated static func realCoreApp(in sharedModel: SharedModel) -> LCAppModel? {
        guard let guest = guestApp(in: sharedModel), !isStub(guest) else {
            return nil
        }
        return guest
    }

    /// The APK most recently opened through the core
    /// (2.0.0.46), for the JIT failure prompt's retry:
    /// the core guest's own relaunch would reopen
    /// whatever launch.json still names, so the retry
    /// goes through the APK's open instead.
    func lastOpenedAPKApp(in sharedModel: SharedModel) -> LCAppModel? {
        guard let bundleID = LCUtils.appGroupUserDefault.string(forKey: "zc.zcdroid.lastAPKBundleID") else {
            return nil
        }
        return (sharedModel.apps + sharedModel.hiddenApps).first {
            $0.uiIsAPKApp && $0.bundleIdentifier == bundleID
        }
    }

    /// The running core guest's pid, read from its
    /// window (2.0.0.46), for the settings page's
    /// reattach button. Nil when no core window is on
    /// stage.
    func runningCorePID() -> Int? {
        guard #available(iOS 16.0, *) else { return nil }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews.reversed() {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  Self.isCoreGuestBundleID(decorated.appSceneVC.bundleId),
                  decorated.appSceneVC.pid > 0 else {
                continue
            }
            return Int(decorated.appSceneVC.pid)
        }
        return nil
    }

    /// Re-reads the installed core's version from its bundle.
    /// Copies the core's logs into the host's
    /// Documents/Logs (2.0.0.29): the core writes them in
    /// its guest container (Documents root, its Logs
    /// folder, its ZCModules mirror), and its own mirror
    /// to the host Logs folder did not land on device —
    /// the guest-side path derivation resolves against
    /// the guest home, not the host's. The host knows
    /// every candidate location, so it gathers the
    /// newest copy of each log under its stable name.
    func syncLogsToHostLogs() {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel) else {
            return
        }
        let fm = FileManager.default
        let hostLogs = LCPath.docPath.appending(path: "Logs", directoryHint: .isDirectory)
        try? fm.createDirectory(at: hostLogs, withIntermediateDirectories: true)
        var sources: [URL] = []
        if let container = APKRuntimeSupport.container(of: guest) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            sources.append(documents)
            sources.append(documents.appending(path: "Logs", directoryHint: .isDirectory))
            sources.append(documents.appending(path: "ZCModules/ZCDroid/Logs", directoryHint: .isDirectory))
        }
        sources.append(LCPath.zcModulesPath.appending(path: "ZCDroid/Logs", directoryHint: .isDirectory))
        for name in ["zcdroid.log", "zcdroid-prev.log", "zcdroid-native.log", "zcdroid-native-prev.log"] {
            var best: (url: URL, date: Date)?
            for dir in sources {
                let candidate = dir.appending(path: name, directoryHint: .notDirectory)
                guard let attrs = try? fm.attributesOfItem(atPath: candidate.path),
                      let date = attrs[.modificationDate] as? Date,
                      (attrs[.size] as? Int64 ?? 0) > 0 else {
                    continue
                }
                if best == nil || date > best!.date {
                    best = (candidate, date)
                }
            }
            guard let best else {
                continue
            }
            let destination = hostLogs.appending(path: name, directoryHint: .notDirectory)
            if best.url.standardizedFileURL == destination.standardizedFileURL {
                continue
            }
            if let destDate = (try? fm.attributesOfItem(atPath: destination.path))?[.modificationDate] as? Date,
               destDate >= best.date {
                continue
            }
            try? fm.removeItem(at: destination)
            do {
                try fm.copyItem(at: best.url, to: destination)
                LCUtils.zcLog("[ZC] zcdroid log synced \(name) to Documents/Logs")
            } catch {
                LCUtils.zcLog("[ZC] zcdroid log sync failed \(name): \(error.localizedDescription)")
            }
        }
    }

    /// The running app's system-bar colors, as the core
    /// reports them (core 1.0.17+): the window attributes
    /// it declared and the edge colors sampled from its
    /// own rendered frame, in
    /// `Documents/ZCModules/ZCDroid/bar-colors.json` in
    /// the guest container. The host's immersive bars
    /// wear these (2.0.0.36) — the core owns the frame,
    /// so its colors are the ones a host-side snapshot
    /// of a remote scene cannot be trusted to give.
    struct CoreBarColors {
        /// The package the colors belong to, when the
        /// core names it (2.0.0.47): a switch inside
        /// the core (recents) moves this without
        /// launch.json moving, and the host resets
        /// its immersive colors on it.
        var package: String?
        var statusBarColor: UIColor?
        var navigationBarColor: UIColor?
        var statusBarColorSet = false
        var navigationBarColorSet = false
        var sampledTopColor: UIColor?
        var sampledBottomColor: UIColor?
        var lightStatusBars: Bool?
        var lightNavigationBars: Bool?
        var statusBarVisible = true
        var navigationBarVisible = true
    }

    /// Where the core writes its bar colors, when a real
    /// core guest is installed.
    func barColorsFileURL() -> URL? {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return nil
        }
        return container.containerURL
            .appending(path: "Documents", directoryHint: .isDirectory)
            .appending(path: "ZCModules/ZCDroid/bar-colors.json", directoryHint: .notDirectory)
    }

    /// The core guest's Documents, where the launch
    /// contract (launch.json, the staged APKs and their
    /// icons) lives (2.0.0.39). Host surfaces that read
    /// the contract — the dock's running-APK icon —
    /// resolve it here; reading the host's own Documents
    /// finds nothing and the dock fell back to the
    /// core's generic mark.
    func guestDocumentsURL() -> URL? {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return nil
        }
        return container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
    }

    /// The package launch.json currently names — the
    /// APK the core is running (2.0.0.45). The nav
    /// bar keys its immersive colors to it, so an app
    /// switch resets them instead of wearing the
    /// previous app's.
    func launchPackage() -> String? {
        guard let docs = guestDocumentsURL() else { return nil }
        let url = docs.appending(path: "ZCModules/ZCDroid/launch.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["package"] as? String
    }

    /// Parses the core's bar-colors file. Colors arrive
    /// as "#AARRGGBB"; a missing or malformed file reads
    /// as no colors, never as a guess.
    static func parseBarColors(at url: URL) -> CoreBarColors? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        func color(_ key: String) -> UIColor? {
            guard let text = json[key] as? String, text.hasPrefix("#"), text.count == 9,
                  let value = UInt32(text.dropFirst(), radix: 16) else {
                return nil
            }
            return UIColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: CGFloat((value >> 24) & 0xFF) / 255
            )
        }
        var colors = CoreBarColors()
        colors.package = json["package"] as? String
        colors.statusBarColor = color("statusBarColor")
        colors.navigationBarColor = color("navigationBarColor")
        colors.statusBarColorSet = json["statusBarColorSet"] as? Bool ?? false
        colors.navigationBarColorSet = json["navigationBarColorSet"] as? Bool ?? false
        colors.sampledTopColor = color("sampledTopColor")
        colors.sampledBottomColor = color("sampledBottomColor")
        colors.lightStatusBars = json["lightStatusBars"] as? Bool
        colors.lightNavigationBars = json["lightNavigationBars"] as? Bool
        colors.statusBarVisible = json["statusBarVisible"] as? Bool ?? true
        colors.navigationBarVisible = json["navigationBarVisible"] as? Bool ?? true
        return colors
    }

    /// The death marker the core guest last wrote, if any.
    /// The core writes it beside its log: "clean …" on
    /// orderly exits, "crash …" from its handlers, "fatal
    /// …" on an unrecoverable crash it exits 70 from
    /// (core 1.0.19), still "running" after a SIGKILL.
    func deathMarkerText() -> String? {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return nil
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        for dir in Self.deathMarkerDirs(documents: documents) {
            if let text = try? String(contentsOf: dir.appending(path: "zcdroid-death-marker.txt"), encoding: .utf8) {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func deathMarkerDirs(documents: URL) -> [URL] {
        [
            documents,
            documents.appending(path: "Logs", directoryHint: .isDirectory),
            documents.appending(path: "ZCModules/ZCDroid/Logs", directoryHint: .isDirectory),
        ]
    }

    /// Whether the core's last run ended in a fatal crash
    /// (2.0.0.37, core 1.0.19): the core wrote a "fatal"
    /// death marker and exited 70, meaning relaunching
    /// the same APK would walk into the same crash. A
    /// fatal death is never auto-relaunched — the
    /// terminated screen shows instead — and the marker
    /// stands until the person opens an APK themselves,
    /// which clears it (see `clearDeathMarker`).
    func previousRunDiedFatally() -> Bool {
        deathMarkerText()?.hasPrefix("fatal") ?? false
    }

    /// Removes the death marker. Opening an APK by hand
    /// clears it (2.0.0.37): a manual launch is a fresh
    /// start the person asked for, fatal or not, and the
    /// core writes a new marker for the run it begins.
    func clearDeathMarker() {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        for dir in Self.deathMarkerDirs(documents: documents) {
            try? FileManager.default.removeItem(at: dir.appending(path: "zcdroid-death-marker.txt"))
        }
    }

    /// Whether the core guest's last run died without a
    /// clean exit, recently enough that it was the session
    /// in front (2.0.0.31). The log's heartbeat keeps its
    /// mtime fresh while the core lives, so an unclean
    /// marker with a log touched in the last minute means
    /// the guest died under the person, not that they
    /// swiped it away hours ago.
    func previousRunDiedUncleanly() -> Bool {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return false
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        let fm = FileManager.default
        let markerDirs = Self.deathMarkerDirs(documents: documents)
        guard let marker = deathMarkerText(), !marker.isEmpty, !marker.hasPrefix("clean") else {
            return false
        }
        var logDate: Date?
        for dir in markerDirs {
            let candidate = dir.appending(path: "zcdroid.log")
            if let date = (try? fm.attributesOfItem(atPath: candidate.path))?[.modificationDate] as? Date,
               logDate == nil || date > logDate! {
                logDate = date
            }
        }
        guard let logDate, Date().timeIntervalSince(logDate) < 120 else {
            return false
        }
        LCUtils.zcLog("[ZC] zcdroid previous run died uncleanly (\(marker))")
        return true
    }

    /// Reopens the APK the core was running when it died
    /// (2.0.0.31), through the ordinary APK open so the
    /// launch staging, JIT and window identity are the
    /// same as a fresh tap. Capped at three deaths per
    /// APK inside five minutes (2.0.0.33, windowed like
    /// the multitask relaunch cap); a boot that finds
    /// the previous run clean clears the count. Returns
    /// true when a relaunch was started. In-session
    /// only (2.0.0.49): cold start lands on the desktop
    /// and never calls this, so a failed APK start is
    /// not restored on the next launch.
    @discardableResult
    func relaunchLastAPKIfDied() async -> Bool {
        guard enabled, let coordinator, let sharedModel,
              let bundleID = LCUtils.appGroupUserDefault.string(forKey: "zc.zcdroid.lastAPKBundleID")
        else {
            return false
        }
        let attemptsKey = "zc.zcdroid.relaunchAttempts.\(bundleID)"
        let windowKey = "zc.zcdroid.relaunchWindowStart.\(bundleID)"
        if previousRunDiedFatally() {
            // A fatal crash (2.0.0.37): relaunching walks
            // into the same crash, so the death streak
            // ends here and the terminated screen is the
            // whole answer. The marker stands until the
            // person opens an APK themselves.
            LCUtils.zcLog("[ZC] zcdroid previous run died fatally (\(deathMarkerText() ?? "fatal")); not relaunching \(bundleID)")
            LCUtils.appGroupUserDefault.removeObject(forKey: attemptsKey)
            LCUtils.appGroupUserDefault.removeObject(forKey: windowKey)
            return false
        }
        guard previousRunDiedUncleanly() else {
            // The previous run ended cleanly (or long
            // ago): whatever death streak there was is
            // over.
            LCUtils.appGroupUserDefault.removeObject(forKey: attemptsKey)
            LCUtils.appGroupUserDefault.removeObject(forKey: windowKey)
            return false
        }
        guard let app = (sharedModel.apps + sharedModel.hiddenApps).first(where: { $0.uiIsAPKApp && $0.bundleIdentifier == bundleID }) else {
            return false
        }
        let now = Date().timeIntervalSince1970
        var attempts = LCUtils.appGroupUserDefault.integer(forKey: attemptsKey)
        let windowStart = LCUtils.appGroupUserDefault.double(forKey: windowKey)
        if windowStart == 0 || now - windowStart > 300 {
            attempts = 0
            LCUtils.appGroupUserDefault.set(now, forKey: windowKey)
        }
        guard attempts < 3 else {
            LCUtils.zcLog("[ZC] zcdroid relaunch cap reached for \(bundleID)")
            return false
        }
        LCUtils.appGroupUserDefault.set(attempts + 1, forKey: attemptsKey)
        LCUtils.zcLog("[ZC] zcdroid guest died; relaunching \(bundleID) (attempt \(attempts + 1))")
        return await coordinator.openAPKApp(app, willLaunch: nil)
    }

    // MARK: - App-switch launch requests (2.0.0.48, core 1.0.29)

    private var launchRequestWatcher: Task<Void, Never>?

    /// The core guest's Documents, where launch.json
    /// and launch-request.json live.
    private func coreGuestDocuments() -> URL? {
        guard let sharedModel, let guest = Self.realCoreApp(in: sharedModel),
              let container = APKRuntimeSupport.container(of: guest) else {
            return nil
        }
        return container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
    }

    /// A pending app-switch request (core 1.0.29): the
    /// core writes launch-request.json beside
    /// launch.json, naming the package to open next,
    /// then exits cleanly; the host consumes the file
    /// and relaunches the core on that package, so an
    /// Android app can hand over to another.
    private func launchRequestURL() -> URL? {
        guard let documents = coreGuestDocuments() else { return nil }
        let fm = FileManager.default
        let candidates = [
            documents.appending(path: "ZCModules/ZCDroid/launch-request.json", directoryHint: .notDirectory),
            documents.appending(path: "launch-request.json", directoryHint: .notDirectory),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// Watches for app-switch requests while zContainer
    /// runs (2.0.0.48): half-second ticks, consuming a
    /// request once the core guest is down — the core
    /// exits cleanly after writing it, and the switch
    /// relaunches a fresh core process on the named
    /// package.
    func startLaunchRequestWatcher() {
        guard launchRequestWatcher == nil else { return }
        launchRequestWatcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // 1.5s polls, and only while the core
                // feature is on (2.0.0.49): the request
                // file appears at a core exit, where a
                // second of latency is invisible, and
                // half-second main-actor wakeups forever
                // were pure idle cost.
                if let self, self.enabled, self.launchRequestURL() != nil, self.runningCorePID() == nil {
                    await self.consumeLaunchRequestIfPending()
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    /// Consumes a pending app-switch request: reads
    /// and removes the file (exactly once), then
    /// opens the named package through the ordinary
    /// APK open, which rewrites launch.json and
    /// relaunches the core. A settings request opens
    /// the core settings page. Requests older than
    /// two minutes are stale (zContainer was gone
    /// when the core exited) and drop. Switches are
    /// capped at five a minute so two apps cannot
    /// bounce the core between them forever.
    @discardableResult
    func consumeLaunchRequestIfPending() async -> Bool {
        guard enabled, let coordinator, let sharedModel, let url = launchRequestURL() else {
            return false
        }
        let fm = FileManager.default
        let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let data = try? Data(contentsOf: url)
        try? fm.removeItem(at: url)
        if let modified, Date().timeIntervalSince(modified) > 120 {
            LCUtils.zcLog("[ZC] zcdroid launch request stale; dropped")
            return false
        }
        guard let data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            LCUtils.zcLog("[ZC] zcdroid launch request unreadable; dropped")
            return false
        }
        let countKey = "zc.zcdroid.appSwitchCount"
        let windowKey = "zc.zcdroid.appSwitchWindowStart"
        let now = Date().timeIntervalSince1970
        var count = LCUtils.appGroupUserDefault.integer(forKey: countKey)
        let windowStart = LCUtils.appGroupUserDefault.double(forKey: windowKey)
        if windowStart == 0 || now - windowStart > 60 {
            count = 0
            LCUtils.appGroupUserDefault.set(now, forKey: windowKey)
        }
        guard count < 5 else {
            LCUtils.zcLog("[ZC] zcdroid launch request dropped: app-switch cap reached")
            return false
        }
        LCUtils.appGroupUserDefault.set(count + 1, forKey: countKey)
        let package = json["package"] as? String
        if (json["mode"] as? String) == "settings" || package == APKRuntimeSupport.coreSettingsPackage {
            LCUtils.zcLog("[ZC] zcdroid launch request: core settings")
            return await coordinator.openCoreSettings()
        }
        guard let package,
              let app = (sharedModel.apps + sharedModel.hiddenApps).first(where: {
                  $0.uiIsAPKApp && $0.appInfo.apkPackage == package
              }) else {
            LCUtils.zcLog("[ZC] zcdroid launch request dropped: no APK app for package \(package ?? "?")")
            return false
        }
        LCUtils.zcLog("[ZC] zcdroid launch request: app-switch to \(package)")
        return await coordinator.openAPKApp(app, willLaunch: nil)
    }

    func refreshState() {
        guard let sharedModel else {
            return
        }
        if let core = Self.realCoreApp(in: sharedModel) {
            coreInstalled = true
            coreVersion = core.appInfo.version()
            coreSize = Self.installedCoreSize(core)
        } else {
            coreInstalled = false
            coreVersion = nil
            coreSize = nil
        }
        // An update counts only when this host can
        // install it (2.0.0.46): a newest core whose
        // minimum zContainer is past this build is
        // reported by the check outcome, never
        // offered as an installable update — the
        // settings auto-update keys off this flag,
        // so an incompatible core can't loop a
        // failing download on every page entry.
        let compatible = latestRelease?.minimumZCVersion.map {
            Self.compareVersions(Self.hostVersion, $0) >= 0
        } ?? true
        updateAvailable = compatible
            && (latestVersion.map { Self.compareVersions($0, coreVersion ?? "0") > 0 } ?? false)
        // The displayed check outcome follows the
        // installed core, not the moment of the last
        // check (2.0.0.47): a hot update refreshed
        // coreVersion and updateAvailable while
        // lastCheckOutcome still said the version just
        // installed was waiting, so settings showed
        // "new version X" with X already installed. A
        // failed check keeps its own verdict; every
        // other state is re-derived from the known
        // release whenever the installed state moves.
        if lastCheckOutcome != .failed {
            refreshCheckOutcomeFromKnownRelease()
        }
        // One font-size store (2.0.0.50): a value the
        // core's settings page wrote back is adopted
        // here, so the host picker shows it.
        if let core = Self.realCoreApp(in: sharedModel),
           let container = APKRuntimeSupport.container(of: core) {
            let zcdroidDir = container.containerURL
                .appending(path: "Documents", directoryHint: .isDirectory)
                .appending(path: "ZCModules", directoryHint: .isDirectory)
                .appending(path: "ZCDroid", directoryHint: .isDirectory)
            APKRuntimeSupport.adoptCoreFontScale(in: zcdroidDir)
        }
        syncLogsToHostLogs()
    }

    /// Re-derives `lastCheckOutcome` from the newest
    /// release already fetched and the core now
    /// installed (2.0.0.47), so the settings prompt
    /// always names the real state: the installed
    /// version once it catches up, a waiting update
    /// while one is genuinely newer, or the
    /// newer-zContainer verdict for a core this host
    /// cannot install.
    private func refreshCheckOutcomeFromKnownRelease() {
        guard let release = latestRelease else {
            return
        }
        let newer = Self.compareVersions(release.version, coreVersion ?? "0") > 0
        if newer, let minimum = release.minimumZCVersion,
           Self.compareVersions(Self.hostVersion, minimum) < 0 {
            lastCheckOutcome = .requiresNewerZC(version: release.version, minimumZC: minimum)
        } else if newer, let recommended = release.recommendedZCVersion,
                  Self.compareVersions(Self.hostVersion, recommended) < 0 {
            lastCheckOutcome = .recommendsNewerZC(version: release.version, recommendedZC: recommended)
        } else if newer {
            lastCheckOutcome = .updateAvailable(version: release.version)
        } else {
            lastCheckOutcome = .upToDate(version: coreVersion ?? release.version)
        }
    }

    // MARK: Enabling and the placeholder

    /// Turns ZCDroid on or off. Turning it on seeds the
    /// placeholder guest, so the core's install has a copy
    /// to replace and its container exists.
    func setEnabled(_ on: Bool) {
        enabled = on
        LCUtils.zcLog("[ZC] zcdroid \(on ? "enabled" : "disabled")")
        if on {
            ensureStubSeeded()
            refreshState()
        }
    }

    /// Seeds the placeholder as a hidden guest when no
    /// ZCDroid guest is installed yet. The placeholder never
    /// stands on the desktop: it is hidden from the start,
    /// and the core's install keeps it hidden.
    func ensureStubSeeded() {
        guard let sharedModel, let coordinator else {
            return
        }
        guard Self.guestApp(in: sharedModel) == nil else {
            return
        }
        let fm = FileManager.default
        let stub = Bundle.main.bundleURL.appending(path: "ZCDroidStub.app", directoryHint: .isDirectory)
        guard fm.fileExists(atPath: stub.appending(path: "ZCDroidStub", directoryHint: .notDirectory).path) else {
            LCUtils.zcLog("[ZC] zcdroid stub missing from bundle")
            return
        }
        let folderName = coordinator.newAppFolderName(for: Self.bundleID.sanitizeNonACSII())
        let destination = LCPath.bundlePath.appending(path: folderName, directoryHint: .isDirectory)
        do {
            try fm.copyItem(at: stub, to: destination)
            guard let info = LCAppInfo(bundlePath: destination.path) else {
                throw "lc.appList.appInfoInitError".loc
            }
            info.relativeBundlePath = folderName
            info.isHidden = true
            let containerFolder = UUID().uuidString
            let container = LCContainer(folderName: containerFolder, name: containerFolder, isShared: false)
            container.makeLCContainerInfoPlist(
                appIdentifier: Self.bundleID,
                keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount)
            )
            try fm.createDirectory(
                at: container.containerURL.appending(path: "Documents", directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
            info.containers = [container]
            info.dataUUID = containerFolder
            info.save()
            let model = LCAppModel(appInfo: info, delegate: coordinator)
            sharedModel.hiddenApps.append(model)
            coordinator.refreshGuestURLSchemes()
            LCUtils.zcLog("[ZC] zcdroid stub seeded hidden folder=\(folderName)")
        } catch {
            try? fm.removeItem(at: destination)
            LCUtils.zcLog("[ZC] zcdroid stub seed failed: \(error.localizedDescription)")
        }
    }

    // MARK: Update check

    /// Fetches the version manifest and notes the newest
    /// release. Returns it, or nil when the fetch failed.
    @discardableResult
    func checkUpdate() async -> ZCDroidCoreRelease? {
        checkingUpdate = true
        updateCheckError = nil
        defer { checkingUpdate = false }
        do {
            let release = try await Self.fetchLatestRelease()
            latestRelease = release
            latestVersion = release.version
            latestSize = release.size
            refreshState()
            // The outcome names the real state
            // (2.0.0.46): newer but incompatible is
            // its own verdict, and "current" reports
            // the installed version when it is the
            // newer of the two. A successful check
            // always re-derives it, even over an
            // earlier failure (2.0.0.47).
            refreshCheckOutcomeFromKnownRelease()
            LCUtils.zcLog("[ZC] zcdroid update check latest=\(release.version) installed=\(coreVersion ?? "none") outcome=\(String(describing: lastCheckOutcome))")
            return release
        } catch {
            // The specific reason, in the page and the
            // log (2.0.0.66): network, HTTP status,
            // decode field, or version gate — never a
            // bare "check failed" again.
            let checkError = ZCDroidCoreCheckError.classify(error)
            updateCheckError = checkError.userText
            lastCheckOutcome = .failed
            LCUtils.zcLog("[ZC] zcdroid update check failed: \(checkError.logText) (\(String(describing: error)))")
            return nil
        }
    }

    /// The manifest through the GitHub API (2.0.0.66),
    /// the fallback when the raw host is unreachable
    /// (a proxy fake-IP break hits raw.githubusercontent
    /// first): the contents endpoint with the raw
    /// media type returns the file itself.
    private static let manifestAPIURL = URL(string: "https://api.github.com/repos/Jonny-Zhou/Source/contents/ZCDroid/core/version.json?ref=main")!

    private static func fetchLatestRelease() async throws -> ZCDroidCoreRelease {
        // Attempts (2.0.0.66): the raw file through
        // the download engine, once more after a
        // breath, then the GitHub API. Every attempt
        // is logged with its classification, and the
        // last error is the one reported.
        var lastError: Error = ZCDroidCoreCheckError.empty
        for attempt in 1...3 {
            do {
                let data: Data
                if attempt < 3 {
                    // The manifest bypasses every cache: a cached
                    // copy from minutes ago hides a new core
                    // (2.0.0.43).
                    data = try await ZCDownloadEngine.shared.data(from: manifestURL, bypassCache: true)
                } else {
                    data = try await fetchManifestViaAPI()
                }
                let release = try parseManifest(data)
                LCUtils.zcLog("[ZC] zcdroid manifest fetched attempt=\(attempt) latest=\(release.version)")
                return release
            } catch {
                lastError = error
                LCUtils.zcLog("[ZC] zcdroid manifest attempt \(attempt) failed: \(ZCDroidCoreCheckError.classify(error).logText)")
                if attempt == 1 {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                }
            }
        }
        throw ZCDroidCoreCheckError.classify(lastError)
    }

    private static func fetchManifestViaAPI() async throws -> Data {
        var request = URLRequest(url: manifestAPIURL)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw ZCDroidCoreCheckError.http(http.statusCode)
        }
        return data
    }

    /// Reads either manifest shape (2.0.0.66): the
    /// `releases` array, or the flat version file the
    /// Source repo publishes. A decode failure names
    /// the field path, so the log says what broke.
    private static func parseManifest(_ data: Data) throws -> ZCDroidCoreRelease {
        let decoder = JSONDecoder()
        if let manifest = try? decoder.decode(ZCDroidCoreManifest.self, from: data) {
            guard let release = manifest.releases.first(where: { $0.version == manifest.latest })
                ?? manifest.releases.max(by: { compareVersions($0.version, $1.version) < 0 }) else {
                throw ZCDroidCoreCheckError.empty
            }
            return release
        }
        do {
            return try decoder.decode(ZCDroidCoreFlatManifest.self, from: data).release
        } catch let error as DecodingError {
            throw ZCDroidCoreCheckError.decode(describe(error))
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "missing \(key.stringValue) at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "\(context.debugDescription) at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
        case .dataCorrupted(let context):
            return context.debugDescription
        @unknown default:
            return String(describing: error)
        }
    }

    /// Dotted version comparison: -1, 0 or 1.
    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y {
                return x < y ? -1 : 1
            }
        }
        return 0
    }

    // MARK: Download and install

    /// Downloads the newest core, installs it over the
    /// placeholder (or the older core), self-checks it, and
    /// opens `thenLaunch` when one is waiting. Enabling is
    /// implied: asking for the core turns ZCDroid on.
    func downloadAndInstall(thenLaunch app: LCAppModel? = nil) {
        guard !isBusy else {
            return
        }
        enabled = true
        ensureStubSeeded()
        pendingLaunchApp = app
        downloadTask = Task { await performDownloadAndInstall() }
    }

    /// How an automatic core update ended (2.0.0.50).
    enum AutoUpdateOutcome: Equatable {
        case updated(version: String, notes: String?)
        case upToDate
        case deferredCoreRunning
        case busy
        case notInstalled
        case failed
    }

    /// The newest release's notes, for the update
    /// notice (2.0.0.50).
    var latestNotes: String? {
        latestRelease?.notes
    }

    /// The cold-start automatic update (2.0.0.50):
    /// checks the channel and, when a newer core
    /// this host can install waits, downloads and
    /// installs it without being asked — the same
    /// silent pipeline the settings update uses, no
    /// Face ID, as core updates have always run.
    /// Only an installed core updates itself: the
    /// first install still comes from enabling
    /// ZCDroid or tapping an APK. A core guest on
    /// stage defers the update — swapping the core
    /// under a running Android app would kill it —
    /// and the caller retries once the guest is
    /// gone.
    func autoUpdateAndWait() async -> AutoUpdateOutcome {
        guard coreInstalled else {
            return .notInstalled
        }
        guard !isBusy else {
            return .busy
        }
        await checkUpdate()
        guard updateAvailable, let release = latestRelease else {
            return lastCheckOutcome == .failed ? .failed : .upToDate
        }
        if runningCorePID() != nil {
            LCUtils.zcLog("[ZC] zcdroid auto-update deferred: core guest running")
            return .deferredCoreRunning
        }
        let before = coreVersion
        pendingLaunchApp = nil
        await performDownloadAndInstall()
        if phase == .idle, let installed = coreVersion, installed != before {
            return .updated(version: installed, notes: release.notes)
        }
        return .failed
    }

    /// Stops a download in progress. An install already
    /// running finishes; the phase says which.
    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        pendingLaunchApp = nil
        if phase == .downloading {
            phase = .idle
            downloadProgress = 0
            downloadSpeed = 0
        }
        LCUtils.zcLog("[ZC] zcdroid download cancelled")
    }

    private func performDownloadAndInstall() async {
        guard let coordinator else {
            phase = .failed("zc.zcdroid.manifestFailed".loc)
            return
        }
        phase = .downloading
        downloadProgress = 0
        downloadSpeed = 0
        do {
            let release: ZCDroidCoreRelease
            if let latestRelease {
                release = latestRelease
            } else if let fetched = await checkUpdate() {
                release = fetched
            } else {
                throw "zc.zcdroid.manifestFailed".loc
            }
            if let minimum = release.minimumZCVersion,
               Self.compareVersions(Self.hostVersion, minimum) < 0 {
                LCUtils.zcLog("[ZC] zcdroid install blocked: core \(release.version) needs zC \(minimum), host \(Self.hostVersion)")
                throw "zc.zcdroid.minimumZC %@".localizeWithFormat(minimum)
            }
            if let recommended = release.recommendedZCVersion,
               Self.compareVersions(Self.hostVersion, recommended) < 0 {
                // Recommended, not required (2.0.0.66):
                // the install proceeds, the log notes
                // the host is behind the recommendation.
                LCUtils.zcLog("[ZC] zcdroid core \(release.version) recommends zC \(recommended), host \(Self.hostVersion); installing anyway")
            }
            LCUtils.zcLog("[ZC] zcdroid download start version=\(release.version) size=\(release.size ?? -1)")
            let file = try await download(release: release)
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()

            let digest = try Self.sha256Hex(of: file)
            guard digest.lowercased() == release.sha256.lowercased() else {
                LCUtils.zcLog("[ZC] zcdroid sha256 mismatch got=\(digest) want=\(release.sha256)")
                throw "zc.zcdroid.checksumFailed".loc
            }
            LCUtils.zcLog("[ZC] zcdroid download verified sha256")

            phase = .installing
            let outcome = try await coordinator.installCoreIPA(file)
            let installed: LCAppModel
            switch outcome {
            case .added(let app), .replaced(let app):
                installed = app
            case .cancelled:
                throw "zc.zcdroid.installFailed %@".localizeWithFormat("cancelled")
            }
            // The installed package must be the core
            // itself (2.0.0.26): its bundle ID is the
            // core's and the placeholder marker is gone.
            // A package that fails this would leave the
            // manager offering the download forever.
            guard Self.verifyInstalledCore(installed) else {
                LCUtils.zcLog("[ZC] zcdroid installed package rejected bundleID=\(installed.bundleIdentifier)")
                throw "zc.zcdroid.installFailed %@".localizeWithFormat("bundleID")
            }
            if !installed.appInfo.isHidden {
                await installed.toggleHidden()
            }
            LCUtils.zcLog("[ZC] zcdroid core installed version=\(installed.appInfo.version() ?? "?")")

            phase = .selfChecking
            let check = Self.selfCheck(core: installed)
            selfCheck = check
            guard check == .passed else {
                if case .failed(let detail) = check {
                    throw "zc.zcdroid.selfCheckFailed %@".localizeWithFormat(detail)
                }
                throw "zc.zcdroid.selfCheckFailed %@".localizeWithFormat("")
            }
            LCUtils.zcLog("[ZC] zcdroid self-check passed")

            phase = .idle
            downloadProgress = 0
            downloadSpeed = 0
            refreshState()
            // The install just landed (2.0.0.47):
            // settle the check prompt on the version
            // now installed at once, even when the
            // state before the update was a failed
            // check — the settings page must not keep
            // offering the update it just applied.
            refreshCheckOutcomeFromKnownRelease()
            LCUtils.zcLog("[ZC] zcdroid update prompt refreshed installed=\(coreVersion ?? "none") outcome=\(String(describing: lastCheckOutcome))")
            if let app = pendingLaunchApp {
                pendingLaunchApp = nil
                onLaunchRequested?(app)
            }
        } catch is CancellationError {
            phase = .idle
            downloadProgress = 0
            downloadSpeed = 0
            pendingLaunchApp = nil
        } catch {
            phase = .failed(error.localizedDescription)
            downloadProgress = 0
            downloadSpeed = 0
            pendingLaunchApp = nil
            LCUtils.zcLog("[ZC] zcdroid install failed: \(error.localizedDescription)")
        }
        downloadTask = nil
    }

    /// zContainer's own version, for the core's minimum.
    private static var hostVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    // MARK: Downloading

    /// Downloads the release's IPA through the global
    /// download engine (2.0.0.30): immediate start,
    /// multi-connection ramp, stall watchdog, chunk
    /// resume and background handoff all live there now.
    private func download(release: ZCDroidCoreRelease) async throws -> URL {
        guard let url = URL(string: release.downloadURL) else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let destination = FileManager.default.temporaryDirectory
            .appending(path: "ZCDroidCore-\(release.version).ipa", directoryHint: .notDirectory)
        do {
            try await ZCDownloadEngine.shared.download(from: url, to: destination) { [weak self] progress in
                self?.downloadProgress = progress.fraction
                self?.downloadSpeed = progress.speed
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            LCUtils.zcLog("[ZC] zcdroid download failed: \(error.localizedDescription)")
            throw "zc.zcdroid.manifestFailed".loc
        }
        downloadProgress = 1
        return destination
    }

    // MARK: Self-check

    /// Verifies the installed core against the
    /// core-manifest.json in its bundle. Every listed file
    /// must be present. Data files must also match the size
    /// and SHA-256 the manifest says. Mach-O entries are
    /// checked for presence and non-zero size only:
    /// zContainer re-signs guests at install, so a Mach-O's
    /// bytes (and size) after signing never match the
    /// manifest recorded before signing.
    /// The installed core's payload size (2.0.0.47):
    /// the on-disk sizes of the files its bundle
    /// manifest lists, summed. On-disk, not the
    /// manifest's recorded sizes — re-signing
    /// changes Mach-O sizes, and the number beside
    /// the version should be the core as it stands.
    nonisolated static func installedCoreSize(_ core: LCAppModel) -> Int64? {
        guard let bundlePath = core.appInfo.bundlePath() else {
            return nil
        }
        let bundle = URL(filePath: bundlePath)
        let manifestURL = bundle.appending(path: "core-manifest.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(ZCDroidCoreBundleManifest.self, from: data) else {
            return nil
        }
        var total: Int64 = 0
        for file in manifest.files {
            let url = bundle.appending(path: file.path, directoryHint: .notDirectory)
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 {
                total += size
            }
        }
        return total > 0 ? total : nil
    }

    nonisolated static func selfCheck(core: LCAppModel) -> SelfCheck {
        guard let bundlePath = core.appInfo.bundlePath() else {
            return .failed("bundle")
        }
        let bundle = URL(filePath: bundlePath)
        let manifestURL = bundle.appending(path: "core-manifest.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(ZCDroidCoreBundleManifest.self, from: data) else {
            LCUtils.zcLog("[ZC] zcdroid self-check failed: core-manifest.json unreadable")
            return .failed("core-manifest.json")
        }
        if let version = core.appInfo.version(), version != manifest.version {
            LCUtils.zcLog("[ZC] zcdroid self-check failed: manifest version \(manifest.version) != bundle \(version)")
            return .failed("version")
        }
        let executableName = (NSDictionary(contentsOf: bundle.appending(path: "Info.plist", directoryHint: .notDirectory))?["CFBundleExecutable"] as? String)
        for file in manifest.files {
            let url = bundle.appending(path: file.path, directoryHint: .notDirectory)
            guard FileManager.default.fileExists(atPath: url.path) else {
                LCUtils.zcLog("[ZC] zcdroid self-check failed: missing \(file.path)")
                return .failed(file.path)
            }
            let actualSize = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
            if isMachO(path: file.path, url: url, executableName: executableName) {
                guard let actualSize, actualSize > 0 else {
                    LCUtils.zcLog("[ZC] zcdroid self-check failed: empty mach-o \(file.path)")
                    return .failed(file.path)
                }
                continue
            }
            if let size = file.size, actualSize != size {
                LCUtils.zcLog("[ZC] zcdroid self-check failed: size \(file.path)")
                return .failed(file.path)
            }
            guard let digest = try? sha256Hex(of: url), digest.lowercased() == file.sha256.lowercased() else {
                LCUtils.zcLog("[ZC] zcdroid self-check failed: sha256 \(file.path)")
                return .failed(file.path)
            }
        }
        return .passed
    }

    /// Whether a manifest entry is a Mach-O binary: by its
    /// magic bytes (fat CAFEBABE/CAFEBABF, 64-bit
    /// FEEDFACF/CFFAEDFE, 32-bit FEEDFACE/CEFAEDFE), or by
    /// where it sits (under Frameworks/, or the bundle's
    /// executable). Re-signing rewrites a Mach-O, so the
    /// self-check must not hash it.
    nonisolated static func isMachO(path: String, url: URL, executableName: String?) -> Bool {
        if path.hasPrefix("Frameworks/") || path.contains("/Frameworks/") {
            return true
        }
        if let executableName, path == executableName {
            return true
        }
        guard let handle = try? FileHandle(forReadingFrom: url),
              let magic = try? handle.read(upToCount: 4), magic.count == 4 else {
            return false
        }
        try? handle.close()
        let bytes = [UInt8](magic)
        let magics: [[UInt8]] = [
            [0xCA, 0xFE, 0xBA, 0xBE], // fat
            [0xCA, 0xFE, 0xBA, 0xBF], // fat64
            [0xFE, 0xED, 0xFA, 0xCF], // 64-bit, big-endian
            [0xCF, 0xFA, 0xED, 0xFE], // 64-bit, little-endian
            [0xFE, 0xED, 0xFA, 0xCE], // 32-bit, big-endian
            [0xCE, 0xFA, 0xED, 0xFE], // 32-bit, little-endian
        ]
        return magics.contains(bytes)
    }

    /// Runs the self-check again, for the settings page.
    func runSelfCheck() {
        guard let sharedModel, let core = Self.realCoreApp(in: sharedModel) else {
            selfCheck = .notRun
            return
        }
        selfCheck = Self.selfCheck(core: core)
        LCUtils.zcLog("[ZC] zcdroid self-check rerun: \(selfCheck)")
    }

    /// A file's SHA-256 as lowercase hex, read in chunks.
    nonisolated static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Uninstalling

    /// Removes the core: its windows close, its staged
    /// APK copies go, and the placeholder takes its
    /// bundle's place in the same folder, keeping the
    /// container link. ZCDroid turns off; the APK apps
    /// stay on the desktop. Their data at Android/data/
    /// <package> (2.0.0.57) stays too — it belongs to the
    /// apps, not the core, so reinstalling the core finds
    /// every app's data where it left it; uninstalling an
    /// APK app is what removes its data.
    func uninstallCore() async {
        guard let sharedModel, let coordinator, let guest = Self.guestApp(in: sharedModel),
              let bundlePath = guest.appInfo.bundlePath() else {
            enabled = false
            return
        }
        await coordinator.terminateRunningWindows(of: guest)
        // The core's last logs reach the host Logs folder
        // before its container data goes (2.0.0.29).
        syncLogsToHostLogs()

        let fm = FileManager.default
        if let container = APKRuntimeSupport.container(of: guest) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            // The core's data home (ZCModules/ZCDroid since
            // 2.0.0.25) and the pre-.25 loose folders.
            try? fm.removeItem(at: documents
                .appending(path: "ZCModules", directoryHint: .isDirectory)
                .appending(path: "ZCDroid", directoryHint: .isDirectory))
            for name in ["ZCDroidApps", "ZCDroidData", "zcdroid-launch.json"] {
                try? fm.removeItem(at: documents.appending(path: name, directoryHint: .isDirectory))
            }
            // What the core itself writes at its
            // container's Documents root (2.0.0.26):
            // its logs and data folders, outside the
            // ZCModules layout. They go with the core.
            for name in ["zcdroid.log", "zcdroid-prev.log", "zcdroid-native.log", "Shared Storage", "CJKFonts"] {
                try? fm.removeItem(at: documents.appending(path: name, directoryHint: .isDirectory))
            }
            // Android app data lives at Android/data/
            // <package> since 2.0.0.57, outside this
            // container: it is the apps' data, not the
            // core's, and survives the core's removal.
            let androidRoot = APKRuntimeSupport.androidDataRoot(isShared: container.isShared)
            let kept = ((try? fm.contentsOfDirectory(atPath: androidRoot.path)) ?? []).count
            LCUtils.zcLog("[ZC] zcdroid uninstall: kept Android app data for \(kept) package(s) at Android/data")
        }

        let bundle = URL(filePath: bundlePath)
        let stub = Bundle.main.bundleURL.appending(path: "ZCDroidStub.app", directoryHint: .isDirectory)
        do {
            let settings = try? Data(contentsOf: bundle.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory))
            for name in try fm.contentsOfDirectory(atPath: bundle.path) {
                try fm.removeItem(at: bundle.appending(path: name, directoryHint: .isDirectory))
            }
            for name in try fm.contentsOfDirectory(atPath: stub.path) where name != "_CodeSignature" {
                try fm.copyItem(
                    at: stub.appending(path: name, directoryHint: .isDirectory),
                    to: bundle.appending(path: name, directoryHint: .isDirectory)
                )
            }
            if let settings {
                try settings.write(to: bundle.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory))
            }
            guard let info = LCAppInfo(bundlePath: bundle.path) else {
                throw "lc.appList.appInfoInitError".loc
            }
            info.relativeBundlePath = guest.appInfo.relativeBundlePath
            let model = LCAppModel(appInfo: info, delegate: coordinator)
            if let index = sharedModel.hiddenApps.firstIndex(of: guest) {
                sharedModel.hiddenApps[index] = model
            } else if let index = sharedModel.apps.firstIndex(of: guest) {
                sharedModel.apps[index] = model
            }
            coordinator.refreshGuestURLSchemes()
            LCUtils.zcLog("[ZC] zcdroid core uninstalled, stub restored")
        } catch {
            phase = .failed(error.localizedDescription)
            LCUtils.zcLog("[ZC] zcdroid uninstall failed: \(error.localizedDescription)")
            return
        }
        enabled = false
        selfCheck = .notRun
        phase = .idle
        refreshState()
    }
}
