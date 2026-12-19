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
    /// download when the server allows ranges (8–16
    /// connections, FluxDown-style), else one stream.
    private func download(release: ZCDroidCoreRelease) async throws -> URL {
        guard let url = URL(string: release.downloadURL) else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let destination = FileManager.default.temporaryDirectory
            .appending(path: "ZCDroidCore-\(release.version)-\(UUID().uuidString).ipa", directoryHint: .notDirectory)
        if let length = try? await Self.probeLength(url: url), length > 0 {
            do {
                try await rangedDownload(url: url, length: length, to: destination)
                return destination
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                LCUtils.zcLog("[ZC] zcdroid ranged download failed (\(error.localizedDescription)), falling back to one stream")
                try? FileManager.default.removeItem(at: destination)
            }
        }
        try await singleStreamDownload(url: url, to: destination)
        return destination
    }

    /// The file's length when the server answers a range
    /// probe with one, else nil.
    private static func probeLength(url: URL) async throws -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 30
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        let ranges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
        guard ranges.contains("bytes"), http.expectedContentLength > 0 else {
            return nil
        }
        return http.expectedContentLength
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
    }

    /// One ranged chunk's live state, for the stall
    /// watchdog: bytes written so far and when the last
    /// byte arrived.
    private final class ChunkState: @unchecked Sendable {
        private let lock = NSLock()
        private var written: Int64 = 0
        private var lastByteAt = Date()
        private var finished = false

        func note(bytes: Int64) {
            lock.lock()
            written = bytes
            lastByteAt = Date()
            lock.unlock()
        }

        func markFinished() {
            lock.lock()
            finished = true
            lock.unlock()
        }

        var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }

        var secondsSinceByte: TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            return Date().timeIntervalSince(lastByteAt)
        }

        var bytesWritten: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return written
        }
    }

    /// How long a connection may go without a byte before
    /// the watchdog cuts it and retries (2.0.0.28). The
    /// old download had no watchdog: one hung chunk held
    /// the whole group, the meter sat at 0 KB/s, and only
    /// URLSession's 120-second idle timeout eventually
    /// rescued it — into a from-scratch fallback.
    private static let stallSeconds: TimeInterval = 15
    private static let chunkAttempts = 3

    private func rangedDownload(url: URL, length: Int64, to destination: URL) async throws {
        let fm = FileManager.default
        fm.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        try handle.truncate(atOffset: UInt64(length))
        try handle.close()

        let chunkCount = min(16, max(8, Int(length / (8 * 1024 * 1024))))
        let chunkSize = (length + Int64(chunkCount) - 1) / Int64(chunkCount)
        let meter = DownloadMeter(total: length)
        meter.onUpdate = { [weak self] progress, speed in
            self?.downloadProgress = progress
            self?.downloadSpeed = speed
        }
        LCUtils.zcLog("[ZC] zcdroid ranged download connections=\(chunkCount)")

        try await withThrowingTaskGroup(of: Void.self) { group in
            var start: Int64 = 0
            while start < length {
                let end = min(start + chunkSize, length) - 1
                let rangeStart = start
                let rangeEnd = end
                group.addTask {
                    try await Self.downloadChunk(
                        url: url, start: rangeStart, end: rangeEnd,
                        to: destination, meter: meter
                    )
                }
                start = end + 1
            }
            try await group.waitForAll()
        }
        downloadProgress = 1
    }

    /// Downloads one byte range, streaming bytes to the
    /// file as they arrive. A connection that goes
    /// `stallSeconds` without a byte is cut and the chunk
    /// retried from where it stopped (a fresh Range for
    /// the remainder), up to `chunkAttempts` times, so a
    /// hung connection never holds the download at 0.
    private static func downloadChunk(url: URL, start: Int64, end: Int64, to destination: URL, meter: DownloadMeter) async throws {
        let state = ChunkState()
        var attempt = 0
        while true {
            attempt += 1
            let from = start + state.bytesWritten
            if from > end {
                state.markFinished()
                return
            }
            let attemptTask = Task {
                try await streamRange(url: url, start: from, end: end, to: destination, state: state, meter: meter)
            }
            let watchdog = Task {
                while !state.isFinished {
                    try? await Task.sleep(for: .seconds(2))
                    if state.secondsSinceByte > stallSeconds {
                        attemptTask.cancel()
                        return
                    }
                }
            }
            do {
                // The user's cancel reaches the attempt
                // too: an unstructured task would
                // otherwise stream on past it.
                try await withTaskCancellationHandler {
                    try await attemptTask.value
                } onCancel: {
                    attemptTask.cancel()
                }
                watchdog.cancel()
                state.markFinished()
                return
            } catch is CancellationError {
                watchdog.cancel()
                try Task.checkCancellation()
                // The watchdog cut a stalled connection:
                // retry the remainder while attempts last.
                guard attempt < chunkAttempts else {
                    LCUtils.zcLog("[ZC] zcdroid chunk \(start)-\(end) stalled out after \(attempt) attempts")
                    throw "zc.zcdroid.manifestFailed".loc
                }
                LCUtils.zcLog("[ZC] zcdroid chunk \(start)-\(end) stalled at \(state.bytesWritten) bytes, retry \(attempt + 1)")
            } catch {
                watchdog.cancel()
                guard attempt < chunkAttempts else {
                    throw error
                }
                LCUtils.zcLog("[ZC] zcdroid chunk \(start)-\(end) failed (\(error.localizedDescription)), retry \(attempt + 1)")
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Streams one Range response into the file at its
    /// offset, reporting bytes as they land.
    private static func streamRange(url: URL, start: Int64, end: Int64, to destination: URL, state: ChunkState, meter: DownloadMeter) async throws {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 60
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206 else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seek(toOffset: UInt64(start))
        // The chunk-relative count the retry resumes
        // from: what earlier attempts wrote, plus this
        // attempt's bytes as they land.
        let base = state.bytesWritten
        var written: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 256 * 1024 {
                try writer.write(contentsOf: buffer)
                written += Int64(buffer.count)
                state.note(bytes: base + written)
                meter.add(Int64(buffer.count))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try writer.write(contentsOf: buffer)
            written += Int64(buffer.count)
            state.note(bytes: base + written)
            meter.add(Int64(buffer.count))
        }
        guard written == end - start + 1 else {
            throw "zc.zcdroid.manifestFailed".loc
        }
    }

    /// One-stream fallback, streamed with the same stall
    /// watchdog (2.0.0.28): the old `download(from:)`
    /// reported nothing until it finished, so the UI sat
    /// at 0 KB/s for the whole transfer. A stall retries
    /// with a Range resume when the server allows it.
    private func singleStreamDownload(url: URL, to destination: URL) async throws {
        let meter = DownloadMeter(total: 0)
        meter.onUpdate = { [weak self] _, speed in
            self?.downloadSpeed = speed
        }
        let state = ChunkState()
        var attempt = 0
        while true {
            attempt += 1
            let attemptTask = Task {
                try await Self.streamWhole(url: url, to: destination, state: state, meter: meter)
            }
            let watchdog = Task {
                while !state.isFinished {
                    try? await Task.sleep(for: .seconds(2))
                    if state.secondsSinceByte > Self.stallSeconds {
                        attemptTask.cancel()
                        return
                    }
                }
            }
            do {
                try await withTaskCancellationHandler {
                    try await attemptTask.value
                } onCancel: {
                    attemptTask.cancel()
                }
                watchdog.cancel()
                state.markFinished()
                break
            } catch is CancellationError {
                watchdog.cancel()
                try Task.checkCancellation()
                guard attempt < Self.chunkAttempts else {
                    LCUtils.zcLog("[ZC] zcdroid single-stream stalled out after \(attempt) attempts")
                    throw "zc.zcdroid.manifestFailed".loc
                }
                LCUtils.zcLog("[ZC] zcdroid single-stream stalled at \(state.bytesWritten) bytes, retry \(attempt + 1)")
            } catch {
                watchdog.cancel()
                guard attempt < Self.chunkAttempts else {
                    throw error
                }
                LCUtils.zcLog("[ZC] zcdroid single-stream failed (\(error.localizedDescription)), retry \(attempt + 1)")
                try? await Task.sleep(for: .seconds(1))
            }
        }
        downloadProgress = 1
    }

    /// Streams the whole file (resuming from the bytes
    /// already written when the server honors Range),
    /// reporting progress as bytes land.
    private static func streamWhole(url: URL, to destination: URL, state: ChunkState, meter: DownloadMeter) async throws {
        let resumeFrom = state.bytesWritten
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if resumeFrom > 0 {
            request.setValue("bytes=\(resumeFrom)-", forHTTPHeaderField: "Range")
        }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let resuming = resumeFrom > 0 && http.statusCode == 206
        guard http.statusCode == 200 || resuming else {
            throw "zc.zcdroid.manifestFailed".loc
        }
        let fm = FileManager.default
        if !resuming {
            fm.createFile(atPath: destination.path, contents: nil)
            state.note(bytes: 0)
        }
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        try writer.seek(toOffset: UInt64(resuming ? resumeFrom : 0))
        var written: Int64 = resuming ? resumeFrom : 0
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 256 * 1024 {
                try writer.write(contentsOf: buffer)
                written += Int64(buffer.count)
                state.note(bytes: written)
                meter.add(Int64(buffer.count))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            try writer.write(contentsOf: buffer)
            written += Int64(buffer.count)
            state.note(bytes: written)
            meter.add(Int64(buffer.count))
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
