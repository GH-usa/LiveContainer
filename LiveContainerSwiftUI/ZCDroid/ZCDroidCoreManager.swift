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
//  it, and opens the guest with
//  zcdroid://run?package=<package> (layout since 2.0.0.25;
//  pre-.25 staging migrates in on first stage).
//

import CryptoKit
import Foundation

/// One core release in the version manifest.
struct ZCDroidCoreRelease: Decodable {
    let version: String
    let build: String?
    let downloadURL: String
    let size: Int64?
    let sha256: String
    let date: String?
    let minimumZCVersion: String?

    enum CodingKeys: String, CodingKey {
        case version, build, downloadURL, size, sha256, date, minimumZCVersion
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
    }
}

/// The core's version manifest at ZCDroidCoreManager.manifestURL.
struct ZCDroidCoreManifest: Decodable {
    let latest: String
    let releases: [ZCDroidCoreRelease]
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
    /// The newest core version the manifest names, once checked.
    @Published private(set) var latestVersion: String?
    @Published private(set) var updateAvailable = false
    @Published private(set) var checkingUpdate = false
    @Published private(set) var updateCheckError: String?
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

    func refreshState() {
        guard let sharedModel else {
            return
        }
        if let core = Self.realCoreApp(in: sharedModel) {
            coreInstalled = true
            coreVersion = core.appInfo.version()
        } else {
            coreInstalled = false
            coreVersion = nil
        }
        updateAvailable = latestVersion.map { Self.compareVersions($0, coreVersion ?? "0") > 0 } ?? false
        syncLogsToHostLogs()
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
            refreshState()
            LCUtils.zcLog("[ZC] zcdroid update check latest=\(release.version) installed=\(coreVersion ?? "none")")
            return release
        } catch {
            updateCheckError = "zc.zcdroid.manifestFailed".loc
            // The full error, not its localized summary
            // (2.0.0.26): a DecodingError's field path is
            // what names the manifest field that broke.
            LCUtils.zcLog("[ZC] zcdroid update check failed: \(String(describing: error))")
            return nil
        }
    }

    private static func fetchLatestRelease() async throws -> ZCDroidCoreRelease {
        var request = URLRequest(url: manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let manifest = try JSONDecoder().decode(ZCDroidCoreManifest.self, from: data)
        guard let release = manifest.releases.first(where: { $0.version == manifest.latest })
            ?? manifest.releases.max(by: { compareVersions($0.version, $1.version) < 0 }) else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        return release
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
                throw "zc.zcdroid.minimumZC %@".localizeWithFormat(minimum)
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

    /// Downloads the release's IPA: a multi-connection ranged
    /// download when the server allows ranges, else one
    /// stream. The ranged path follows the FluxDown model
    /// (2.0.0.29): a pool of URLSessions (one data task per
    /// session = one real TCP connection each), workers
    /// pulling segments with work-stealing splits, and a
    /// 4 -> 32 connection ramp on throughput feedback.
    /// The .28 downloader ran every chunk on
    /// `URLSession.shared` and iterated `bytes(for:)` one
    /// byte at a time: HTTP/2 collapsed all chunks onto a
    /// single TCP connection and the byte loop capped what
    /// little was left, so the core arrived at ~0.5 MB/s —
    /// one connection's worth — on a 54 MB/s line.
    private func download(release: ZCDroidCoreRelease) async throws -> URL {
        guard let url = URL(string: release.downloadURL) else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let destination = FileManager.default.temporaryDirectory
            .appending(path: "ZCDroidCore-\(release.version)-\(UUID().uuidString).ipa", directoryHint: .notDirectory)
        // Two ranged attempts: the second re-probes, which
        // re-walks the redirect chain — GitHub's signed CDN
        // URLs expire, and a stale one fails every segment.
        for attempt in 1...2 {
            guard let probe = try? await Self.probe(url: url), probe.length > 0 else {
                break
            }
            let meter = DownloadMeter(total: probe.length)
            meter.onUpdate = { [weak self] progress, speed in
                self?.downloadProgress = progress
                self?.downloadSpeed = speed
            }
            let engine = CoreDownloadEngine(finalURL: probe.finalURL, length: probe.length, destination: destination, meter: meter)
            do {
                try await withTaskCancellationHandler {
                    try await engine.run()
                } onCancel: {
                    engine.cancel()
                }
                downloadProgress = 1
                return destination
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                LCUtils.zcLog("[ZC] zcdroid ranged download failed (\(error.localizedDescription)) attempt \(attempt)")
                try? FileManager.default.removeItem(at: destination)
                try Task.checkCancellation()
            }
        }
        try await singleStreamDownload(url: url, to: destination)
        return destination
    }

    /// Resolves the download URL: walks redirects manually
    /// (GitHub Releases 302s to a signed CDN URL) and
    /// probes `Range: bytes=0-0` on the final URL, reading
    /// the total length from Content-Range. Segment
    /// requests then go straight to the final URL instead
    /// of re-walking the chain per chunk.
    private static func probe(url: URL) async throws -> (finalURL: URL, length: Int64)? {
        var current = url
        for _ in 0..<6 {
            let hop = try await probeHop(url: current)
            switch hop {
            case .redirect(let next):
                current = next
            case .range(let total):
                return (current, total)
            case .unsupported:
                return nil
            }
        }
        return nil
    }

    private enum ProbeHop {
        case redirect(URL)
        case range(Int64)
        case unsupported
    }

    private static func probeHop(url: URL) async throws -> ProbeHop {
        let stopper = RedirectStopper()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        let session = URLSession(configuration: config, delegate: stopper, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: request)
        let response = try await stopper.response(for: task)
        guard let http = response as? HTTPURLResponse else {
            return .unsupported
        }
        if (300..<400).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"),
           let next = URL(string: location, relativeTo: url)?.absoluteURL {
            return .redirect(next)
        }
        guard http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int64($0) }),
              total > 0 else {
            return .unsupported
        }
        return .range(total)
    }

    /// Stops URLSession from following redirects and
    /// surfaces the first response, so the probe can walk
    /// the chain itself.
    private final class RedirectStopper: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private var continuation: CheckedContinuation<URLResponse, Error>?
        private var resumed = false
        private let lock = NSLock()

        func response(for task: URLSessionDataTask) async throws -> URLResponse {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                task.resume()
            }
        }

        private func finish(_ result: Result<URLResponse, Error>) {
            lock.lock()
            guard !resumed, let continuation else {
                lock.unlock()
                return
            }
            resumed = true
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            finish(.success(response))
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            finish(.success(response))
            completionHandler(.cancel)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
            }
        }
    }

    /// Counts downloaded bytes across connections and reports
    /// progress and speed to the manager. Speed is measured
    /// over a rolling window (2.0.0.28): the old total-over-
    /// elapsed average decayed toward 0 while chunks were in
    /// flight, so a working download read as 0 KB/s.
    private final class DownloadMeter: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Int64 = 0
        private var samples: [(Date, Int64)] = []
        private var lastReport = Date.distantPast
        let total: Int64
        var onUpdate: (@MainActor (Double, Double) -> Void)?

        init(total: Int64) {
            self.total = total
        }

        func add(_ count: Int64) {
            let now = Date()
            lock.lock()
            bytes += count
            let done = bytes
            samples.append((now, done))
            while samples.count > 2, let first = samples.first, now.timeIntervalSince(first.0) > 2 {
                samples.removeFirst()
            }
            let speed: Double
            if let first = samples.first, samples.count > 1, now.timeIntervalSince(first.0) > 0.2 {
                speed = Double(done - first.1) / now.timeIntervalSince(first.0)
            } else {
                speed = 0
            }
            let shouldReport = now.timeIntervalSince(lastReport) >= 0.25
            if shouldReport {
                lastReport = now
            }
            lock.unlock()
            guard shouldReport else {
                return
            }
            let progress = total > 0 ? Double(done) / Double(total) : 0
            let update = onUpdate
            Task { @MainActor in update?(progress, speed) }
        }

        var totalBytes: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return bytes
        }
    }

    /// The ranged download engine (2.0.0.29, FluxDown
    /// model, after SourceBox's proven engine):
    ///
    /// - A pool of up to 32 ephemeral URLSessions, one data
    ///   task per session. Each session owns an independent
    ///   connection pool, so N sessions yield N real TCP
    ///   connections; HTTP/2 cannot collapse them onto one
    ///   (the .28 single-shared-session failure).
    /// - Segments of ~2 MB are pulled by workers, not
    ///   pre-assigned. An idle worker steals: the segment
    ///   with the most bytes left is split at its midpoint,
    ///   the donor reissues its shrunk remainder and the
    ///   thief takes the tail, so one slow connection never
    ///   gates the finish.
    /// - Worker count ramps 4 -> 8 -> 16 -> 32 on 2-second
    ///   throughput feedback (grow while throughput improves
    ///   >5%, halve on collapse).
    /// - Watchdogs: a connection with no byte for 5s (10s
    ///   before its first byte) is cut and its segment
    ///   retried from the written offset with backoff; a
    ///   download with zero bytes after 10s fails over to
    ///   the single-stream path.
    /// - Bytes arrive through the data delegate in system
    ///   chunks and land at segment offsets in one
    ///   preallocated file.
    private final class CoreDownloadEngine: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private struct Segment {
            var start: Int64
            var end: Int64
            var written: Int64 = 0
            var attempts = 0
            var retryAt = Date.distantPast
            var owner: Int? = nil
            var length: Int64 { end - start + 1 }
            var remaining: Int64 { length - written }
            var isComplete: Bool { written >= length }
        }

        private final class Worker {
            let session: URLSession
            var task: URLSessionDataTask?
            var segment: Int?
            var handle: FileHandle?
            var taskStartedAt = Date()
            var lastByteAt = Date()
            var gotFirstByte = false
            var stealReissue = false
            init(session: URLSession) { self.session = session }
        }

        private let finalURL: URL
        private let length: Int64
        private let destination: URL
        private let meter: DownloadMeter
        private let lock = NSLock()
        private var segments: [Segment] = []
        private var workers: [Worker] = []
        private var workerCap = 4
        private var continuation: CheckedContinuation<Void, Error>?
        private var finished = false
        private var cancelled = false
        private var startedAt = Date()
        private var rampWindowStart = Date()
        private var rampWindowBytes: Int64 = 0
        private var rampPrevRate: Double = 0
        private var tickTask: Task<Void, Never>?

        private static let maxWorkers = 32
        private static let segmentSize: Int64 = 2 * 1024 * 1024
        private static let stealMinRemaining: Int64 = 1024 * 1024
        private static let stallSeconds: TimeInterval = 5
        private static let firstByteSeconds: TimeInterval = 10
        private static let segmentAttempts = 5

        init(finalURL: URL, length: Int64, destination: URL, meter: DownloadMeter) {
            self.finalURL = finalURL
            self.length = length
            self.destination = destination
            self.meter = meter
            super.init()
        }

        func run() async throws {
            let fm = FileManager.default
            fm.createFile(atPath: destination.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destination)
            try handle.truncate(atOffset: UInt64(length))
            try handle.close()

            var start: Int64 = 0
            while start < length {
                let end = min(start + Self.segmentSize, length) - 1
                segments.append(Segment(start: start, end: end))
                start = end + 1
            }
            startedAt = Date()
            rampWindowStart = startedAt
            LCUtils.zcLog("[ZC] zcdroid ranged download segments=\(segments.count) connections=4..32")

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = continuation
                lock.unlock()
                tickTask = Task { [weak self] in
                    while let self, !self.isFinished {
                        self.tick()
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                tick()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let tasks = workers.compactMap(\.task)
            lock.unlock()
            tasks.forEach { $0.cancel() }
            finish(.failure(CancellationError()))
        }

        private var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            guard !finished, let continuation else {
                lock.unlock()
                return
            }
            finished = true
            self.continuation = nil
            let sessions = workers.map(\.session)
            lock.unlock()
            tickTask?.cancel()
            sessions.forEach { $0.invalidateAndCancel() }
            continuation.resume(with: result)
        }

        // MARK: Coordinator tick

        private func tick() {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            if cancelled {
                finishLocked(.failure(CancellationError()))
                return
            }
            let now = Date()

            // Zero-byte watchdog: nothing landed at all.
            if meter.totalBytes == 0, now.timeIntervalSince(startedAt) > 10 {
                finishLocked(.failure("zc.zcdroid.manifestFailed".loc))
                return
            }

            // Stall watchdog.
            for worker in workers {
                guard worker.task != nil else { continue }
                let limit = worker.gotFirstByte ? Self.stallSeconds : Self.firstByteSeconds
                let reference = worker.gotFirstByte ? worker.lastByteAt : worker.taskStartedAt
                if now.timeIntervalSince(reference) > limit {
                    worker.task?.cancel()
                }
            }

            ramp(now: now)
            assign(now: now)

            if segments.allSatisfy(\.isComplete) {
                finishLocked(.success(()))
            }
        }

        private func finishLocked(_ result: Result<Void, Error>) {
            // Caller holds the lock; hop out before finishing
            // so session invalidation callbacks can re-enter.
            DispatchQueue.global().async { [weak self] in
                self?.finish(result)
            }
        }

        private func ramp(now: Date) {
            let elapsed = now.timeIntervalSince(rampWindowStart)
            guard elapsed >= 2 else { return }
            let bytes = meter.totalBytes
            let rate = Double(bytes - rampWindowBytes) / elapsed
            if rampPrevRate > 0 {
                if rate > rampPrevRate * 1.05, workerCap < Self.maxWorkers {
                    workerCap = min(Self.maxWorkers, workerCap * 2)
                    LCUtils.zcLog("[ZC] zcdroid download ramp connections=\(workerCap) rate=\(Int(rate / 1024))KB/s")
                } else if rate < rampPrevRate * 0.5, workerCap > 4 {
                    workerCap = max(4, workerCap / 2)
                    LCUtils.zcLog("[ZC] zcdroid download ramp rollback connections=\(workerCap) rate=\(Int(rate / 1024))KB/s")
                }
            }
            rampPrevRate = rate
            rampWindowBytes = bytes
            rampWindowStart = now
        }

        private func assign(now: Date) {
            var active = workers.filter { $0.task != nil }.count
            for worker in workers where worker.task == nil {
                guard active < workerCap else { return }
                if let index = segments.firstIndex(where: { $0.owner == nil && !$0.isComplete && $0.retryAt <= now }) {
                    start(worker: worker, segment: index, now: now)
                    active += 1
                } else if steal(into: worker, now: now) {
                    active += 1
                } else {
                    return
                }
            }
            while active < workerCap, workers.count < Self.maxWorkers {
                guard segments.contains(where: { $0.owner == nil && !$0.isComplete && $0.retryAt <= now }) || canSteal else {
                    return
                }
                let worker = makeWorker()
                workers.append(worker)
                if let index = segments.firstIndex(where: { $0.owner == nil && !$0.isComplete && $0.retryAt <= now }) {
                    start(worker: worker, segment: index, now: now)
                    active += 1
                } else if steal(into: worker, now: now) {
                    active += 1
                } else {
                    return
                }
            }
        }

        private var canSteal: Bool {
            segments.contains { $0.owner != nil && $0.remaining > Self.stealMinRemaining }
        }

        /// Splits the in-flight segment with the most bytes
        /// left: the donor reissues its shrunk remainder,
        /// the thief takes the tail.
        private func steal(into thief: Worker, now: Date) -> Bool {
            guard let donorIndex = segments.indices
                .filter({ segments[$0].owner != nil && segments[$0].remaining > Self.stealMinRemaining })
                .max(by: { segments[$0].remaining < segments[$1].remaining }),
                  let donorOwner = segments[donorIndex].owner else {
                return false
            }
            let donor = workers[donorOwner]
            let segment = segments[donorIndex]
            let writtenAt = segment.start + segment.written
            var split = writtenAt + segment.remaining / 2
            split -= split % (64 * 1024)
            guard split > writtenAt + 256 * 1024, split <= segment.end else {
                return false
            }
            segments[donorIndex].end = split - 1
            segments.append(Segment(start: split, end: segment.end))
            let tailIndex = segments.count - 1
            donor.stealReissue = true
            donor.task?.cancel()
            LCUtils.zcLog("[ZC] zcdroid download steal segment=\(donorIndex) split=\(split)")
            start(worker: thief, segment: tailIndex, now: now)
            return true
        }

        private func makeWorker() -> Worker {
            let config = URLSessionConfiguration.ephemeral
            config.httpMaximumConnectionsPerHost = 1
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            config.waitsForConnectivity = false
            config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            return Worker(session: session)
        }

        private func start(worker: Worker, segment index: Int, now: Date) {
            guard let workerIndex = workers.firstIndex(where: { $0 === worker }) else { return }
            segments[index].owner = workerIndex
            worker.segment = index
            worker.taskStartedAt = now
            worker.lastByteAt = now
            worker.gotFirstByte = false
            let from = segments[index].start + segments[index].written
            var request = URLRequest(url: finalURL)
            request.setValue("bytes=\(from)-\(segments[index].end)", forHTTPHeaderField: "Range")
            request.timeoutInterval = 60
            let task = worker.session.dataTask(with: request)
            worker.task = task
            task.resume()
        }

        // MARK: URLSessionDataDelegate

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            guard let worker = workers.first(where: { $0.session === session }),
                  let index = worker.segment else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            let http = response as? HTTPURLResponse
            guard http?.statusCode == 206 else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            do {
                let handle = try FileHandle(forWritingTo: destination)
                try handle.seek(toOffset: UInt64(segments[index].start + segments[index].written))
                worker.handle = handle
                lock.unlock()
                completionHandler(.allow)
            } catch {
                lock.unlock()
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard let worker = workers.first(where: { $0.session === session }),
                  let index = worker.segment,
                  let handle = worker.handle else {
                return
            }
            worker.gotFirstByte = true
            worker.lastByteAt = Date()
            // A donor shrunk by a steal may still deliver
            // bytes past its new end until the cancel lands;
            // cap the write at the segment end — the thief
            // fetches the tail itself.
            let room = segments[index].remaining
            guard room > 0 else { return }
            let slice = data.count <= room ? data : data.prefix(Int(room))
            do {
                try handle.write(contentsOf: slice)
                segments[index].written += Int64(slice.count)
                meter.add(Int64(slice.count))
            } catch {
                worker.task?.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            defer { lock.unlock() }
            guard let worker = workers.first(where: { $0.session === session }),
                  let index = worker.segment else {
                return
            }
            try? worker.handle?.close()
            worker.handle = nil
            worker.task = nil
            worker.segment = nil
            guard !finished, !cancelled else { return }

            if segments[index].isComplete {
                segments[index].owner = nil
                return
            }
            if worker.stealReissue {
                // The donor's segment was shrunk under it:
                // reissue the remainder immediately.
                worker.stealReissue = false
                start(worker: worker, segment: index, now: Date())
                return
            }
            segments[index].owner = nil
            segments[index].attempts += 1
            let attempts = segments[index].attempts
            if attempts >= Self.segmentAttempts {
                LCUtils.zcLog("[ZC] zcdroid segment \(segments[index].start)-\(segments[index].end) failed after \(attempts) attempts (\(error?.localizedDescription ?? "short read"))")
                finishLocked(.failure("zc.zcdroid.manifestFailed".loc))
                return
            }
            let backoff = min(16.0, pow(2.0, Double(attempts)))
            segments[index].retryAt = Date().addingTimeInterval(backoff)
            LCUtils.zcLog("[ZC] zcdroid segment \(segments[index].start)-\(segments[index].end) stalled at \(segments[index].written) bytes, retry \(attempts + 1)")
        }
    }

    /// One-stream fallback, delegate-streamed with a stall
    /// watchdog and Range resume (2.0.0.29; the .28 version
    /// iterated `bytes(for:)` byte by byte). A connection
    /// that goes 15s without a byte is cut and retried from
    /// where it stopped, up to 3 attempts.
    private func singleStreamDownload(url: URL, to destination: URL) async throws {
        let meter = DownloadMeter(total: 0)
        meter.onUpdate = { [weak self] _, speed in
            self?.downloadSpeed = speed
        }
        let downloader = SingleStreamDownloader(url: url, destination: destination, meter: meter)
        try await withTaskCancellationHandler {
            try await downloader.run()
        } onCancel: {
            downloader.cancel()
        }
        downloadProgress = 1
    }

    private final class SingleStreamDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let url: URL
        private let destination: URL
        private let meter: DownloadMeter
        private let lock = NSLock()
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var handle: FileHandle?
        private var written: Int64 = 0
        private var attempts = 0
        private var lastByteAt = Date()
        private var continuation: CheckedContinuation<Void, Error>?
        private var finished = false
        private var cancelled = false
        private var watchdog: Task<Void, Never>?

        init(url: URL, destination: URL, meter: DownloadMeter) {
            self.url = url
            self.destination = destination
            self.meter = meter
            super.init()
        }

        func run() async throws {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                self.continuation = continuation
                let wasCancelled = cancelled
                lock.unlock()
                if wasCancelled {
                    finish(.failure(CancellationError()))
                    return
                }
                watchdog = Task { [weak self] in
                    while let self, !self.isFinished {
                        try? await Task.sleep(for: .seconds(2))
                        self.lock.lock()
                        let stalled = Date().timeIntervalSince(self.lastByteAt) > 15
                        let task = self.task
                        self.lock.unlock()
                        if stalled {
                            task?.cancel()
                        }
                    }
                }
                startAttempt()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
            finish(.failure(CancellationError()))
        }

        private var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            guard !finished, let continuation else {
                lock.unlock()
                return
            }
            finished = true
            self.continuation = nil
            lock.unlock()
            watchdog?.cancel()
            session?.invalidateAndCancel()
            continuation.resume(with: result)
        }

        private func startAttempt() {
            lock.lock()
            attempts += 1
            lastByteAt = Date()
            let resumeFrom = written
            lock.unlock()
            var request = URLRequest(url: url)
            request.timeoutInterval = 60
            if resumeFrom > 0 {
                request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
            }
            let task = session?.dataTask(with: request)
            lock.lock()
            self.task = task
            lock.unlock()
            task?.resume()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            lock.lock()
            let resuming = written > 0 && http.statusCode == 206
            guard http.statusCode == 200 || resuming else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if !resuming {
                written = 0
            }
            do {
                let handle = try FileHandle(forWritingTo: destination)
                if resuming {
                    try handle.seek(toOffset: UInt64(written))
                } else {
                    try handle.truncate(atOffset: 0)
                }
                self.handle = handle
                lock.unlock()
                completionHandler(.allow)
            } catch {
                lock.unlock()
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            defer { lock.unlock() }
            guard let handle else { return }
            lastByteAt = Date()
            do {
                try handle.write(contentsOf: data)
                written += Int64(data.count)
                meter.add(Int64(data.count))
            } catch {
                task?.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            try? handle?.close()
            handle = nil
            self.task = nil
            let done = !cancelled && error == nil
            let attempts = self.attempts
            let written = self.written
            lock.unlock()
            if done {
                finish(.success(()))
                return
            }
            lock.lock()
            let isCancelled = cancelled
            lock.unlock()
            guard !isCancelled else { return }
            guard attempts < 3 else {
                LCUtils.zcLog("[ZC] zcdroid single-stream failed after \(attempts) attempts at \(written) bytes")
                finish(.failure(error ?? "zc.zcdroid.manifestFailed".loc))
                return
            }
            LCUtils.zcLog("[ZC] zcdroid single-stream stalled at \(written) bytes, retry \(attempts + 1)")
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.startAttempt()
            }
        }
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

    /// Removes the core: its windows close, its APK data
    /// goes, and the placeholder takes its bundle's place in
    /// the same folder, keeping the container link. ZCDroid
    /// turns off; the APK apps stay on the desktop.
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
