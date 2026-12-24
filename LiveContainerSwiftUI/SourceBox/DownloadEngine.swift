import Foundation
import UIKit

enum DownloadState: String, Codable, Sendable {
    case queued
    case downloading
    case paused
    case failed
    case completed
}

enum DispatchState: String, Codable, Sendable {
    case notDispatched
    case dispatching
    case waitingResult
    /// Download kept; the host hand-off could not open
    /// from the background and retries automatically
    /// when the box returns to the foreground (1.0.52).
    case deferred
    case succeeded
    case failed
}

struct DownloadJob: Codable, Identifiable, Sendable {
    var id: UUID
    var bundleIdentifier: String
    var appName: String
    var version: String
    var build: String?
    var urlString: String
    var totalBytes: Int64
    var state: DownloadState
    var errorMessage: String?
    var dispatchState: DispatchState
    var dispatchMessage: String?
    /// When the current install dispatch started; drives the
    /// 安装中… elapsed readout. Optional so jobs saved by older
    /// builds still decode.
    var dispatchStartedAt: Date?
    var zeusRequestID: UUID?
    /// Foreground hand-off attempts that failed to open
    /// the host link. Background deferrals don't count;
    /// after the coordinator's cap the job fails for
    /// real. Optional so older jobs still decode.
    var handoffAttempts: Int?
    /// Batch group stamped by enqueueBatch (1.0.54): jobs from one
    /// multi-select install share an ID so the downloads page can
    /// show batch progress. Optional so older jobs still decode.
    var batchID: UUID?
    /// True for Android packages: the payload lands as
    /// app.apk. Since 1.0.70 APK jobs are download-only —
    /// no container installs them, so completion keeps the
    /// file for sharing instead of dispatching. Optional so
    /// older jobs decode.
    var isAPK: Bool?
    var createdAt: Date
    var finishedAt: Date?
    /// Index into the mirror candidate list chosen by the speed probe.
    var candidateIndex: Int?
    /// Validators captured at plan time; resume reuses persisted
    /// segments only while these still match the server file.
    var etag: String?
    var lastModified: String?
    /// Consecutive segment failures on the current candidate.
    /// Mirror rotation requires a sustained streak (>= 2), never a
    /// single hiccup — per-retry rotation flapped between hosts and
    /// made speeds swing wildly.
    var candidateFailStreak: Int?
    /// True for jobs created from a pasted/shared link (no catalog entry).
    /// Their placeholder identity is replaced by the IPA's real bundle ID,
    /// name, and version after download. Optional so jobs saved by older
    /// builds still decode.
    var isLinkDownload: Bool?
    /// True when the job updates SourceBox itself. Self-updates never
    /// replace in-process: the downloaded IPA is handed to the zContainer
    /// host (Zeus silent + terminateRunning + relaunch), which terminates
    /// this guest, swaps the bundle, and relaunches the box. Optional so
    /// jobs saved by older builds still decode.
    var isSelfUpdate: Bool?
    /// Catalog artwork for the download card (link jobs fill this
    /// from the IPA after completion when possible).
    var iconURL: String?
    /// Final URL after the manual redirect walk (GitHub Releases ->
    /// signed S3). Segment requests go straight here; re-walked when
    /// a 403 suggests the signed URL expired. Optional for old jobs.
    var finalURLString: String?

    var url: URL? { URL(string: urlString) }
    var finalURL: URL? { finalURLString.flatMap { URL(string: $0) } }

    var selfUpdate: Bool { isSelfUpdate == true || bundleIdentifier == SelfUpdate.bundleID }
}

/// SourceBox's own identity, for self-update detection and reconciliation.
/// Embedded in zContainer (2.0.0.100): Bundle.main is the host, so the
/// box's identity is the fixed ZCSourceBoxIdentity constants. Self-update
/// dispatch is disabled (see ContainerBridge.dispatchSelfUpdate); these
/// values only classify the box's own catalog entry as built-in/current.
enum SelfUpdate {
    static var bundleID: String { ZCSourceBoxIdentity.bundleID }
    static var currentVersion: String { ZCSourceBoxIdentity.version }
    static var currentBuild: String? { ZCSourceBoxIdentity.build }

    /// Whether the running build already is the job's target version.
    static func isCurrent(version: String, build: String?) -> Bool {
        guard VersionCompare.compare(version, currentVersion) == .orderedSame else { return false }
        guard let build, let currentBuild else { return true }
        return build == currentBuild
    }
}

struct SegmentState: Codable, Sendable {
    var start: Int64
    var end: Int64 // inclusive; -1 when unknown (single stream)
    /// Bytes for [start, start+written) are in the part file AND
    /// covered by the last fsync before this map was persisted
    /// (persisted written never exceeds fsync-covered bytes).
    var written: Int64
    /// Legacy (<= 1.0.8 resume-data blobs). Kept so old segment
    /// maps still decode; the 1.0.9 engine writes bytes directly
    /// and migrates part files instead.
    var hasResumeData: Bool? = nil

    var length: Int64 { end >= start ? end - start + 1 : 0 }
    var isComplete: Bool { end >= start && written >= length }
    var remaining: Int64 { max(0, length - written) }
    var nextByte: Int64 { start + written }
}

/// Pure resume planning: which byte ranges still need fetching.
/// Kept free of engine state so it is unit-testable (pause at 30%
/// must request only the missing 70%).
enum ResumePlanner {
    struct MissingRange: Equatable {
        var segment: Int
        var from: Int64
        var to: Int64 // inclusive; -1 = open-ended
    }

    static func missingRanges(segments: [SegmentState]) -> [MissingRange] {
        segments.enumerated().compactMap { index, segment in
            guard !segment.isComplete else { return nil }
            let from = segment.start + segment.written
            if segment.end >= 0, from > segment.end { return nil }
            return MissingRange(segment: index, from: from, to: segment.end)
        }
    }

    /// Whether persisted progress may be reused: only when the
    /// server file still matches the validators captured at plan
    /// time. A changed file (new ETag/Last-Modified/length) forces
    /// a clean restart instead of splicing two different files.
    static func canReuse(
        plannedLength: Int64, plannedETag: String?, plannedModified: String?,
        currentLength: Int64, currentETag: String?, currentModified: String?
    ) -> Bool {
        if plannedLength > 0, currentLength > 0, plannedLength != currentLength { return false }
        if let plannedETag, let currentETag, plannedETag != currentETag { return false }
        if let plannedModified, let currentModified, plannedModified != currentModified { return false }
        return true
    }

    /// Contiguous covered prefix [0, n) across segments (used when
    /// falling back to a single stream after a misaligned 206).
    static func contiguousPrefix(segments: [SegmentState]) -> Int64 {
        var covered: Int64 = 0
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            if segment.start > covered { break }
            covered = max(covered, segment.start + segment.written)
        }
        return covered
    }

    /// Full coverage check for finalize: segments tile [0, total)
    /// with no gaps and every segment is complete.
    static func coversFully(segments: [SegmentState], total: Int64) -> Bool {
        guard total > 0 else { return false }
        var covered: Int64 = 0
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard segment.isComplete, segment.start <= covered else { return false }
            covered = max(covered, segment.end + 1)
        }
        return covered >= total
    }
}

// MARK: - Per-domain connection learning (FluxDown cap/hint, 24h TTL)

struct DomainLearning: Codable {
    var cap: Int?
    var capAt: Date?
    var hint: Int?
    var hintAt: Date?
}

@MainActor
final class DomainLearningStore {
    private var entries: [String: DomainLearning] = [:]
    private let file: URL
    private let ttl: TimeInterval = 24 * 3600

    init(directory: URL) {
        file = directory.appending(path: "domain-learning.json", directoryHint: .notDirectory)
        if let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode([String: DomainLearning].self, from: data) {
            entries = decoded
        }
    }

    static func key(for url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        let port = url.port ?? (url.scheme == "https" ? 443 : 80)
        return "\(host):\(port)"
    }

    /// Live (unexpired) cap/hint for a host.
    func lookup(_ key: String) -> (cap: Int?, hint: Int?) {
        guard let entry = entries[key] else { return (nil, nil) }
        let now = Date()
        let cap = (entry.capAt.map { now.timeIntervalSince($0) < ttl } ?? false) ? entry.cap : nil
        let hint = (entry.hintAt.map { now.timeIntervalSince($0) < ttl } ?? false) ? entry.hint : nil
        return (cap, hint)
    }

    /// Penalty evidence (collapse rollback / 403 / 429): remember
    /// the reduced ceiling, keeping the lower of old/new.
    func recordCap(_ key: String, cap: Int) {
        var entry = entries[key] ?? DomainLearning()
        let now = Date()
        let liveCap = (entry.capAt.map { now.timeIntervalSince($0) < ttl } ?? false) ? entry.cap : nil
        entry.cap = min(liveCap ?? cap, cap)
        entry.capAt = now
        entries[key] = entry
        save()
    }

    /// Clean completion: remember the sustained scale, keeping the
    /// higher of old/new.
    func recordHint(_ key: String, hint: Int) {
        var entry = entries[key] ?? DomainLearning()
        let now = Date()
        let liveHint = (entry.hintAt.map { now.timeIntervalSince($0) < ttl } ?? false) ? entry.hint : nil
        entry.hint = max(liveHint ?? hint, hint)
        entry.hintAt = now
        entries[key] = entry
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: file, options: [.atomic])
    }
}

// MARK: - Multi-session pool (one real TCP connection per worker)

/// URLSession has no force-HTTP/1.1 switch, and HTTP/2 multiplexes
/// every Range stream onto one TCP connection (the 1.0.8 speed
/// ceiling: ~1.9 MB/s where FluxDown's 31 h1 connections got
/// 20.2 MB/s). Each pool session owns an independent connection
/// pool, so N sessions carrying one data task each yield N real
/// TCP connections. Sessions are created lazily and reused across
/// jobs (warm connections survive segment changes).
@MainActor
final class SessionPool {
    /// 5 concurrent jobs × 24 connections each (1.0.69).
    static let maxSessions = 120

    private var sessions: [URLSession] = []
    private var busy: [Bool] = []
    /// Slots whose session was discarded after a stall: the
    /// next acquire rebuilds a fresh session (fresh TCP) in
    /// the same slot, keeping pool indices stable.
    private var dead: [Bool] = []
    private weak var delegate: URLSessionDataDelegate?

    init(delegate: URLSessionDataDelegate) {
        self.delegate = delegate
    }

    private func makeSession(index: Int) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 32
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 6 * 3600
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        session.sessionDescription = "sourcebox-pool-\(index)"
        return session
    }

    /// Borrows a session index, creating sessions up to the cap.
    func acquire() -> (index: Int, session: URLSession)? {
        if let free = busy.indices.first(where: { !busy[$0] && !dead[$0] }) {
            busy[free] = true
            return (free, sessions[free])
        }
        if let slot = dead.firstIndex(of: true) {
            sessions[slot] = makeSession(index: slot)
            dead[slot] = false
            busy[slot] = true
            return (slot, sessions[slot])
        }
        guard sessions.count < Self.maxSessions else { return nil }
        let session = makeSession(index: sessions.count)
        sessions.append(session)
        busy.append(true)
        dead.append(false)
        return (sessions.count - 1, session)
    }

    func release(_ index: Int) {
        guard busy.indices.contains(index) else { return }
        busy[index] = false
    }

    /// Discards a stalled connection (DownCore discard,
    /// 1.0.69): invalidate the session so its TCP connection
    /// actually closes instead of being reused by the next
    /// worker on the same slot. The slot is rebuilt fresh on
    /// the next acquire.
    func discard(_ index: Int) {
        guard sessions.indices.contains(index) else { return }
        sessions[index].invalidateAndCancel()
        busy[index] = false
        dead[index] = true
    }

    func poolIndex(of session: URLSession) -> Int? {
        guard let description = session.sessionDescription,
              description.hasPrefix("sourcebox-pool-") else { return nil }
        return Int(description.dropFirst("sourcebox-pool-".count))
    }

    var busyCount: Int { busy.filter { $0 }.count }
}

// MARK: - Download engine

/// Multi-connection segmented downloader (1.0.9, FluxDown model).
///
/// - Foreground: data tasks on a pool of up to 120 URLSessions
///   (one worker per session = one real TCP connection each;
///   5 jobs × 24 connections, 1.0.69). Workers pull segments;
///   idle workers split the segment with the latest expected
///   completion (DEMS rate-balanced split point). Worker count
///   ramps 4 -> 8 -> 16 -> 24 on 2s
///   throughput feedback, rolls back on penalty collapse, and
///   remembers per-domain caps/hints for 24h.
/// - Bytes land in one preallocated part file at segment offsets.
///   The segment map persists every 3s and only after fsync, so
///   persisted offsets never exceed durable bytes; pause/kill/
///   background resume requests only the missing ranges.
/// - Background: unfinished ranges hand off to background-session
///   download tasks (one per segment remainder); completions
///   merge into the part file and the map. Foreground return
///   cancels background tasks and restarts the foreground engine
///   from the map.
/// - Probing walks redirects manually and probes Range 0-0 on the
///   FINAL url (concurrent HEAD for validators), so signed-URL
///   chains (GitHub Releases) segment correctly and HTTP errors
///   (404 etc.) surface immediately instead of sticking at 0%.
@MainActor
final class DownloadEngine: NSObject, ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var progress: [UUID: Double] = [:]
    @Published private(set) var speeds: [UUID: Double] = [:]
    /// Jobs still connecting (direct-route probe) before workers
    /// start. Set synchronously at enqueue so the tapped capsule
    /// flips to 连接中… in the same turn, never lingering on
    /// 更新/安装 while the probe runs.
    @Published private(set) var preparingJobIDs: Set<UUID> = []
    /// Transient in-progress status shown on the download card
    /// (watchdog fallback, mirror rotation) so a stuck-looking
    /// 0% always explains itself.
    @Published private(set) var statusNotes: [UUID: String] = [:]

    var onJobCompleted: ((DownloadJob) -> Void)?

    /// Set by the app delegate for background-session relaunch events.
    static var backgroundCompletionHandler: (() -> Void)?

    /// Simultaneous downloads (1.0.69: 2 → 5, Jonny 20:38 CST).
    private let maxConcurrentJobs = 5
    private var pool: SessionPool!
    private var backgroundSession: URLSession!
    private var domainLearning: DomainLearningStore!
    private var runtimes: [UUID: JobRuntime] = [:]
    private var activeJobIDs: Set<UUID> = []
    private var lastProgressPublish: [UUID: Date] = [:]

    /// Background handoff tasks by taskIdentifier.
    private var backgroundTasks: [Int: BackgroundTaskInfo] = [:]

    private struct BackgroundTaskInfo: Codable {
        var jobID: UUID
        var segment: Int
        var from: Int64
        var to: Int64
        /// Background retries already spent on this range.
        /// Optional so maps persisted by older builds decode.
        var retries: Int?
    }

    /// Per-job foreground runtime. All state lives on the main
    /// actor; data-delegate callbacks hop here in FIFO order, so
    /// chunk writes for a segment stay sequential.
    final class JobRuntime {
        let jobID: UUID
        var segments: [SegmentState] = []
        var fileHandle: FileHandle?
        var workers: [Int: Worker] = [:] // keyed by pool index
        var finalURL: URL?
        var rangeSupported = false
        var singleStream = false
        var backgrounded = false
        var tickTask: Task<Void, Never>?

        // Ramp state
        var workerCap = 4
        var ceiling = 24
        var windowBytes: Int64 = 0
        var windowStart = Date()
        var baselineThroughput: Double?
        var expandedPendingEval = false
        var preExpandCap = 4
        var preExpandThroughput: Double = 0
        var expansionWasProbe = false
        var softFrozen = false
        var freezeUntil = Date.distantPast
        var probesUsed = 0
        var probeBudget = 6
        var hardFrozen = false
        var peakThroughput: Double = 0
        var lowWindows = 0
        var shrinkPending = 0
        var preShrinkCap = 0
        var preShrinkThroughput: Double = 0
        var shrinkDisabled = false
        var penaltySeen = false
        var maxSustainedCap = 4
        var domainKey = ""
        var refreshedFinalURL = false
        var misalignmentCount = 0

        // Zero-byte watchdog (1.0.10): segmented mode that lands
        // no bytes at all must not sit at 0% silently retrying.
        // startedAt anchors the 10s zero-byte deadline; on fire
        // the job drops to a plain single stream on the ORIGINAL
        // url (system redirect following) and the card says so.
        var startedAt = Date()
        var watchdogFired = false
        var watchdogAt = Date.distantPast
        var plainStreamOnly = false
        var zeroByteStreak = 0
        var viableCandidates: [Int] = []

        // Speed meter (1s window, EMA 0.4)
        var speedWindowBytes: Int64 = 0
        var speedWindowStart = Date()
        var speedEMA: Double = 0
        var speedSeeded = false

        // Persistence / retries
        var dirtySincePersist = false
        var lastPersistAt = Date.distantPast
        var segmentAttempts: [Int: Int] = [:]
        var segmentRequeues: [Int: Int] = [:]
        var retryReadyAt: [Int: Date] = [:]
        var connectEWMA: TimeInterval = 0.3
        var tickCount = 0

        init(jobID: UUID) { self.jobID = jobID }

        var writtenTotal: Int64 { segments.reduce(0) { $0 + $1.written } }
        var activeWorkerCount: Int { workers.values.filter { $0.task != nil }.count }

        func worker(forSegment index: Int) -> Worker? {
            workers.values.first { $0.segmentIndex == index && $0.task != nil }
        }
    }

    final class Worker {
        let poolIndex: Int
        var segmentIndex: Int
        var task: URLSessionDataTask?
        var startedAt = Date()
        var firstByteAt: Date?
        var lastDataAt = Date()
        var bytesThisAttempt: Int64 = 0
        var lastTickBytes: Int64 = 0
        var rateEWMA: Double = 0
        var rangeRequested = false
        var requestedFrom: Int64 = 0
        /// Set when we cancel the task ourselves (split reached,
        /// pause, fallback): completion is not a failure.
        var selfCancelled = false
        /// Response headers already processed for this attempt.
        var headersProcessed = false

        init(poolIndex: Int, segmentIndex: Int) {
            self.poolIndex = poolIndex
            self.segmentIndex = segmentIndex
        }
    }

    override init() {
        super.init()
        pool = SessionPool(delegate: self)
        let config = URLSessionConfiguration.background(withIdentifier: "com.jonny.sourcebox.downloads")
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.shouldUseExtendedBackgroundIdleMode = true
        backgroundSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        domainLearning = DomainLearningStore(directory: downloadsRoot)
        loadJobs()
        pickUpBackgroundManifest()
        reattachBackgroundTasks()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Synchronous on purpose (1.0.33): the old Task hop
            // could lose the race against process suspension, so
            // the handoff never ran and downloads simply stopped
            // in the background. The observer queue is .main, so
            // assumeIsolated is sound.
            MainActor.assumeIsolated { self?.handleAppBackground() }
        }
    }

    // MARK: Paths

    private var downloadsRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let root = base.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func jobDirectory(_ id: UUID) -> URL {
        downloadsRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func finalFileURL(_ job: DownloadJob) -> URL {
        jobDirectory(job.id).appending(path: job.isAPK == true ? "app.apk" : "app.ipa", directoryHint: .notDirectory)
    }

    /// Share-sheet copy named 软件名称_版本.ipa (Jonny 2026-12-23);
    /// the payload on disk stays app.ipa. Hard link first so large
    /// packages share instantly, copy as fallback, original file if
    /// both fail.
    func shareFileURL(_ job: DownloadJob) -> URL {
        let source = finalFileURL(job)
        let ext = job.isAPK == true ? "apk" : "ipa"
        let name = Self.sanitizedFileComponent(job.appName)
        let version = Self.sanitizedFileComponent(job.version)
        let fileName = version.isEmpty ? "\(name).\(ext)" : "\(name)_\(version).\(ext)"
        let dir = jobDirectory(job.id).appending(path: "share", directoryHint: .isDirectory)
        let dest = dir.appending(path: fileName, directoryHint: .notDirectory)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path),
           (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)??
               .int64Value == (try? fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)??.int64Value {
            return dest
        }
        try? fm.removeItem(at: dest)
        if (try? fm.linkItem(at: source, to: dest)) != nil { return dest }
        if (try? fm.copyItem(at: source, to: dest)) != nil { return dest }
        return source
    }

    private static func sanitizedFileComponent(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
        let cleaned = raw.unicodeScalars
            .map { illegal.contains($0) ? "_" : Character($0) }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "app" : trimmed
    }

    private func partFileURL(_ jobID: UUID) -> URL {
        jobDirectory(jobID).appending(path: "app.ipa.part", directoryHint: .notDirectory)
    }

    /// Legacy (<= 1.0.8) per-segment part file, migration only.
    private func legacyPartURL(_ jobID: UUID, _ index: Int) -> URL {
        jobDirectory(jobID).appending(path: "part-\(index)", directoryHint: .notDirectory)
    }

    private func legacyResumeDataURL(_ jobID: UUID, _ index: Int) -> URL {
        jobDirectory(jobID).appending(path: "resume-\(index).data", directoryHint: .notDirectory)
    }

    private var jobsFile: URL {
        downloadsRoot.appending(path: "jobs.json", directoryHint: .notDirectory)
    }

    private func segmentsFile(_ jobID: UUID) -> URL {
        jobDirectory(jobID).appending(path: "segments.json", directoryHint: .notDirectory)
    }

    // MARK: Queue API

    func enqueue(app: CatalogApp, version: AltVersion) {
        enqueue(app: app, version: version, batchID: nil)
    }

    /// Batch install (1.0.54): queue every selected app in one go.
    /// Downloads run through the normal queue (max 5 concurrent);
    /// dispatch to the host is serialized by DispatchCoordinator,
    /// so installs land one by one and a single failure never
    /// blocks the rest of the queue. Returns how many jobs were
    /// actually queued (already-active/completed siblings absorb
    /// their tap inside enqueue, as with a single install).
    @discardableResult
    func enqueueBatch(entries: [CatalogApp]) -> Int {
        let batchID = UUID()
        var queued = 0
        for entry in entries {
            let target = entry.bestEntry
            guard let latest = target.latest, !target.locked else { continue }
            let before = jobs.count
            enqueue(app: target, version: latest, batchID: batchID)
            if jobs.count > before { queued += 1 }
        }
        return queued
    }

    private func enqueue(app: CatalogApp, version: AltVersion, batchID: UUID?) {
        // The box is built into zContainer: its catalog entry never
        // downloads, so a guest copy can never be installed back.
        guard app.app.bundleIdentifier != SelfUpdate.bundleID else { return }
        // One record per app+version: an active job absorbs the tap, a
        // completed job re-dispatches instead of downloading again (this
        // used to stack duplicate rows: one 已安装, one 发送失败).
        let siblings = jobs.filter { $0.bundleIdentifier == app.app.bundleIdentifier && $0.version == version.version }
        if siblings.contains(where: { $0.state == .downloading || $0.state == .queued || $0.state == .paused }) {
            return
        }
        if let done = siblings.first(where: { $0.state == .completed }) {
            removeSiblings(of: done)
            if done.dispatchState == .succeeded {
                return
            }
            onJobCompleted?(done)
            return
        }
        // Failed sibling: reuse the job and its downloaded
        // segments (equivalent to resume) instead of deleting
        // the directory and re-downloading from zero
        // (defense-audit #5, Jonny 2026-12-22). Other failed
        // siblings are stale duplicates and go away.
        if let failed = siblings.first(where: { $0.state == .failed }) {
            for stale in siblings where stale.state == .failed && stale.id != failed.id {
                try? FileManager.default.removeItem(at: jobDirectory(stale.id))
                jobs.removeAll { $0.id == stale.id }
            }
            update(failed.id) {
                $0.state = .queued
                $0.errorMessage = nil
                $0.urlString = version.downloadURL
                $0.totalBytes = version.size ?? $0.totalBytes
                $0.iconURL = app.app.iconURL
            }
            preparingJobIDs.insert(failed.id)
            saveJobs()
            pumpQueue()
            return
        }
        let job = DownloadJob(
            id: UUID(),
            bundleIdentifier: app.app.bundleIdentifier,
            appName: app.app.name,
            version: version.version,
            build: version.buildVersion,
            urlString: version.downloadURL,
            totalBytes: version.size ?? 0,
            state: .queued,
            errorMessage: nil,
            dispatchState: .notDispatched,
            dispatchMessage: nil,
            zeusRequestID: nil,
            batchID: batchID,
            isAPK: version.isAPKPackage,
            createdAt: Date(),
            finishedAt: nil,
            candidateIndex: nil,
            isLinkDownload: false,
            isSelfUpdate: app.app.bundleIdentifier == SelfUpdate.bundleID,
            iconURL: app.app.iconURL
        )
        jobs.insert(job, at: 0)
        preparingJobIDs.insert(job.id)
        progress[job.id] = 0
        try? FileManager.default.createDirectory(at: jobDirectory(job.id), withIntermediateDirectories: true)
        saveJobs()
        pumpQueue()
    }

    /// Enqueues a download from a pasted/shared IPA link. Identity starts
    /// as a URL-derived placeholder and is replaced by the IPA's real
    /// bundle ID/name/version once the file lands (see finalize).
    func enqueueLink(url: URL, name: String, version: String?) {
        let bundleID = LinkDownloadParser.syntheticID(for: url)
        let siblings = jobs.filter { $0.bundleIdentifier == bundleID || $0.urlString == url.absoluteString }
        if siblings.contains(where: { $0.state == .downloading || $0.state == .queued || $0.state == .paused }) {
            return
        }
        if let done = siblings.first(where: { $0.state == .completed }) {
            if done.dispatchState == .succeeded { return }
            onJobCompleted?(done)
            return
        }
        for stale in siblings where stale.state == .failed {
            try? FileManager.default.removeItem(at: jobDirectory(stale.id))
            jobs.removeAll { $0.id == stale.id }
        }
        let job = DownloadJob(
            id: UUID(),
            bundleIdentifier: bundleID,
            appName: name,
            version: version ?? "未知版本",
            build: nil,
            urlString: url.absoluteString,
            totalBytes: 0,
            state: .queued,
            errorMessage: nil,
            dispatchState: .notDispatched,
            dispatchMessage: nil,
            zeusRequestID: nil,
            isAPK: url.pathExtension.lowercased() == "apk",
            createdAt: Date(),
            finishedAt: nil,
            candidateIndex: nil,
            isLinkDownload: true,
            isSelfUpdate: false
        )
        jobs.insert(job, at: 0)
        preparingJobIDs.insert(job.id)
        progress[job.id] = 0
        try? FileManager.default.createDirectory(at: jobDirectory(job.id), withIntermediateDirectories: true)
        saveJobs()
        pumpQueue()
    }

    /// Batch import install (1.0.55): multi-selected IPA
    /// files become download-page jobs under one batch ID.
    /// Cards appear immediately in the queued state; files copy
    /// in one by one (chunked, with progress), each finished
    /// copy dispatches through the serial install chain, and a
    /// failed file never stops the rest. Cleanup reuses the
    /// downloads page's 清除已完成 like any other job. APK
    /// files are no longer imported (1.0.70): nothing can
    /// install them, and a local APK gains nothing by being
    /// copied into the box.
    @discardableResult
    func enqueueLocalFiles(_ fileURLs: [URL]) -> Int {
        let batchID = UUID()
        var queued: [(jobID: UUID, source: URL)] = []
        for fileURL in fileURLs {
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "ipa" else { continue }
            let job = DownloadJob(
                id: UUID(),
                bundleIdentifier: LinkDownloadParser.syntheticID(for: fileURL),
                appName: fileURL.deletingPathExtension().lastPathComponent,
                version: "未知版本",
                build: nil,
                urlString: fileURL.absoluteString,
                totalBytes: 0,
                state: .queued,
                errorMessage: nil,
                dispatchState: .notDispatched,
                dispatchMessage: nil,
                zeusRequestID: nil,
                batchID: batchID,
                createdAt: Date(),
                finishedAt: nil,
                candidateIndex: nil,
                isLinkDownload: true,
                isSelfUpdate: false
            )
            jobs.insert(job, at: 0)
            progress[job.id] = 0
            try? FileManager.default.createDirectory(at: jobDirectory(job.id), withIntermediateDirectories: true)
            queued.append((job.id, fileURL))
        }
        guard !queued.isEmpty else { return 0 }
        saveJobs()
        Task { @MainActor in
            for item in queued {
                await importLocalFile(jobID: item.jobID, source: item.source)
            }
        }
        return queued.count
    }

    /// Chunked copy of one imported file into its job directory,
    /// reporting progress on the job's card, then dispatch.
    private func importLocalFile(jobID: UUID, source: URL) async {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        update(jobID) { $0.state = .downloading }
        let destination = finalFileURL(job)
        let copied = await Task.detached(priority: .userInitiated) { () -> Result<Int64, Error> in
            let accessing = source.startAccessingSecurityScopedResource()
            defer { if accessing { source.stopAccessingSecurityScopedResource() } }
            do {
                let total = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? NSNumber
                let totalBytes = total?.int64Value ?? 0
                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                FileManager.default.createFile(atPath: destination.path, contents: nil)
                let output = try FileHandle(forWritingTo: destination)
                defer { try? output.close() }
                var written: Int64 = 0
                while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                    try output.write(contentsOf: chunk)
                    written += Int64(chunk.count)
                    if totalBytes > 0 {
                        let fraction = Double(written) / Double(totalBytes)
                        await MainActor.run { [weak self] in
                            self?.progress[jobID] = fraction
                        }
                    }
                }
                return .success(written)
            } catch {
                return .failure(error)
            }
        }.value
        switch copied {
        case .failure(let error):
            update(jobID) { $0.state = .failed; $0.errorMessage = "文件导入失败：\(error.localizedDescription)" }
            saveJobs()
        case .success(let bytes):
            update(jobID) {
                $0.state = .completed
                $0.totalBytes = bytes
                $0.finishedAt = Date()
            }
            applyIPAIdentity(jobID: jobID)
            progress[jobID] = 1
            saveJobs()
            if let done = jobs.first(where: { $0.id == jobID }), done.dispatchState != .succeeded {
                onJobCompleted?(done)
            }
        }
        // 1.0.57: share-extension inbox copies are single-use —
        // remove the parked file once its import copy finished
        // (success or failure) so the group inbox never grows.
        if source.path.contains("/SourceBoxShareInbox/") {
            try? FileManager.default.removeItem(at: source)
        }
    }

    /// Replaces a link job's placeholder identity with the downloaded
    /// IPA's real bundle ID/name/version. When the same app+version was
    /// already installed through a catalog download, the link job is
    /// marked installed instead of dispatching a duplicate.
    private func applyIPAIdentity(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }), job.isLinkDownload == true else { return }
        let ipaInfo = IPAInspector.inspect(finalFileURL(job))
        if ipaInfo == nil {
            // Not an IPA: an extensionless URL can still
            // have served an APK. Flag it so completion
            // keeps the file as a download instead of
            // dispatching it to a container (1.0.70).
            if IPAInspector.isAPKPackage(finalFileURL(job)) {
                update(jobID) { $0.isAPK = true }
            }
            return
        }
        guard let info = ipaInfo else { return }
        update(jobID) {
            if let bid = info.bundleIdentifier, !bid.isEmpty { $0.bundleIdentifier = bid }
            if let name = info.name, !name.isEmpty { $0.appName = name }
            if let version = info.version, !version.isEmpty { $0.version = version }
            if let build = info.build, !build.isEmpty { $0.build = build }
            if $0.bundleIdentifier == SelfUpdate.bundleID { $0.isSelfUpdate = true }
        }
        if let iconData = info.iconData, !iconData.isEmpty {
            let iconFile = jobDirectory(jobID).appending(path: "icon.png", directoryHint: .notDirectory)
            if (try? iconData.write(to: iconFile, options: [.atomic])) != nil {
                update(jobID) { $0.iconURL = iconFile.absoluteString }
            }
        }
        guard let updated = jobs.first(where: { $0.id == jobID }) else { return }
        // A link download of SourceBox itself becomes a self-update: the
        // host performs the swap. Already-current builds need no dispatch.
        if updated.selfUpdate {
            if SelfUpdate.isCurrent(version: updated.version, build: updated.build) {
                update(jobID) {
                    $0.dispatchState = .succeeded
                    $0.dispatchMessage = "已是当前版本，无需更新"
                }
            }
            return
        }
        let installedSibling = jobs.first {
            $0.id != jobID && $0.bundleIdentifier == updated.bundleIdentifier
                && $0.version == updated.version && $0.state == .completed
                && $0.dispatchState == .succeeded
        }
        if installedSibling != nil {
            update(jobID) {
                $0.dispatchState = .succeeded
                $0.dispatchMessage = "相同版本已在容器中"
            }
        } else {
            removeSiblings(of: updated)
        }
    }

    func pause(_ job: DownloadJob) {
        let jobID = job.id
        if let runtime = runtimes[jobID] {
            stopRuntime(runtime, persist: true)
            runtimes[jobID] = nil
        }
        cancelBackgroundTasks(jobID: jobID)
        activeJobIDs.remove(jobID)
        preparingJobIDs.remove(jobID)
        speeds[jobID] = nil
        statusNotes[jobID] = nil
        update(jobID) { $0.state = .paused }
        saveJobs()
        pumpQueue()
    }

    func resume(_ job: DownloadJob) {
        preparingJobIDs.insert(job.id)
        update(job.id) { $0.state = .queued; $0.errorMessage = nil }
        saveJobs()
        pumpQueue()
    }

    /// Forgets a job completely (DownCore discard(destination:)
    /// port, 1.0.69): runtime and its tasks die, background
    /// tasks cancel, the job folder goes, and every in-memory
    /// trace is dropped — deleting only the folder behind the
    /// engine's back would leave a zombie job whose writes
    /// land nowhere.
    private func discardJob(_ job: DownloadJob) {
        if let runtime = runtimes[job.id] {
            stopRuntime(runtime, persist: false)
            runtimes[job.id] = nil
        }
        cancelBackgroundTasks(jobID: job.id)
        activeJobIDs.remove(job.id)
        try? FileManager.default.removeItem(at: jobDirectory(job.id))
        jobs.removeAll { $0.id == job.id }
        progress[job.id] = nil
        speeds[job.id] = nil
        preparingJobIDs.remove(job.id)
        statusNotes[job.id] = nil
        saveJobs()
    }

    func cancel(_ job: DownloadJob) {
        discardJob(job)
        pumpQueue()
    }

    func deleteCompleted(_ job: DownloadJob) {
        discardJob(job)
    }

    func clearFinished() {
        for job in jobs.filter({ $0.state == .completed }) {
            discardJob(job)
        }
    }

    func updateDispatch(_ jobID: UUID, state: DispatchState, message: String?, zeusRequestID: UUID? = nil) {
        update(jobID) {
            if state == .dispatching || state == .deferred,
               $0.dispatchState != .dispatching, $0.dispatchState != .waitingResult, $0.dispatchState != .deferred {
                $0.dispatchStartedAt = Date()
            }
            $0.dispatchState = state
            $0.dispatchMessage = message
            if let zeusRequestID { $0.zeusRequestID = zeusRequestID }
            if state == .waitingResult || state == .succeeded {
                $0.handoffAttempts = nil
            }
        }
        if state == .succeeded, let job = jobs.first(where: { $0.id == jobID }) {
            removeSiblings(of: job)
        }
        saveJobs()
    }

    /// Counts one foreground hand-off attempt that failed
    /// to open the host; returns the running total.
    func noteHandoffAttempt(_ jobID: UUID) -> Int {
        var total = 0
        update(jobID) {
            total = ($0.handoffAttempts ?? 0) + 1
            $0.handoffAttempts = total
        }
        saveJobs()
        return total
    }

    func resetHandoffAttempts(_ jobID: UUID) {
        update(jobID) { $0.handoffAttempts = nil }
        saveJobs()
    }

    /// Drops other records for the same app+version (and their files),
    /// keeping exactly one row per install.
    private func removeSiblings(of job: DownloadJob) {
        let siblings = jobs.filter {
            $0.id != job.id && $0.bundleIdentifier == job.bundleIdentifier && $0.version == job.version
        }
        guard !siblings.isEmpty else { return }
        for sibling in siblings {
            if let runtime = runtimes[sibling.id] {
                stopRuntime(runtime, persist: false)
                runtimes[sibling.id] = nil
            }
            cancelBackgroundTasks(jobID: sibling.id)
            activeJobIDs.remove(sibling.id)
            try? FileManager.default.removeItem(at: jobDirectory(sibling.id))
            progress[sibling.id] = nil
            speeds[sibling.id] = nil
            preparingJobIDs.remove(sibling.id)
        }
        let ids = Set(siblings.map { $0.id })
        jobs.removeAll { ids.contains($0.id) }
    }

    func job(forBundleID bundleID: String, version: String) -> DownloadJob? {
        jobs.first { $0.bundleIdentifier == bundleID && $0.version == version && $0.state != .completed }
    }

    /// Active transfer for an app regardless of version-string
    /// spelling: the capsule must reflect a running transfer even
    /// when the catalog's latest version string and the job's
    /// recorded version drift apart (grouped alternates, link-job
    /// identity replacement). Exact-version matches win.
    func activeJob(forBundleID bundleID: String, version: String? = nil) -> DownloadJob? {
        // Early-exit scans, no filtered-array allocation: this runs
        // per visible row per render (installState, capsule speed),
        // and the 1.0.11 filter-based version allocated on every call.
        if let version, let exact = jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.version == version
                && ($0.state == .downloading || $0.state == .queued || $0.state == .paused)
        }) {
            return exact
        }
        return jobs.first(where: {
            $0.bundleIdentifier == bundleID
                && ($0.state == .downloading || $0.state == .queued || $0.state == .paused)
        })
    }

    /// A finished download whose install is in flight at the host.
    /// The catalog capsule keys off this so it stays up as 安装中…
    /// instead of falling back to 安装/更新 the moment bytes land.
    /// Progress of the newest batch (1.0.54): total queued,
    /// finished (downloaded or failed), and still-active count.
    /// Nil when no batch exists or every batch job is long done
    /// and dispatched — the strip hides itself then.
    var latestBatch: (total: Int, finished: Int, active: Int, failed: Int)? {
        let batches = Dictionary(grouping: jobs.filter { $0.batchID != nil }, by: { $0.batchID! })
        guard let newest = batches.values.max(by: { ($0.map(\.createdAt).max() ?? .distantPast) < ($1.map(\.createdAt).max() ?? .distantPast) }) else { return nil }
        let active = newest.filter { $0.state == .queued || $0.state == .downloading || $0.state == .paused }.count
        let failed = newest.filter { $0.state == .failed || $0.dispatchState == .failed }.count
        let finished = newest.count - active
        if active == 0, newest.allSatisfy({ $0.dispatchState == .succeeded || $0.dispatchState == .failed || $0.state == .failed }) {
            // Keep the strip while any batch job still awaits a
            // result; hide only when everything settled.
            let settled = newest.allSatisfy { $0.dispatchState == .succeeded || $0.dispatchState == .failed || $0.state == .failed }
            if settled { return nil }
        }
        return (newest.count, finished, active, failed)
    }

    func installingJob(forBundleID bundleID: String, version: String? = nil) -> DownloadJob? {
        if let version, let exact = jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.version == version
                && $0.state == .completed
                && ($0.dispatchState == .dispatching || $0.dispatchState == .waitingResult || $0.dispatchState == .deferred)
        }) {
            return exact
        }
        return jobs.first(where: {
            $0.bundleIdentifier == bundleID
                && $0.state == .completed
                && ($0.dispatchState == .dispatching || $0.dispatchState == .waitingResult || $0.dispatchState == .deferred)
        })
    }

    /// The most recent finished download whose install failed; its
    /// message is the visible failure reason and a tap retries it.
    func failedInstallJob(forBundleID bundleID: String, version: String? = nil) -> DownloadJob? {
        if let version, let exact = jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.version == version
                && $0.state == .completed && $0.dispatchState == .failed
        }) {
            return exact
        }
        var best: DownloadJob?
        for job in jobs where job.bundleIdentifier == bundleID && job.state == .completed && job.dispatchState == .failed {
            if let current = best,
               (current.dispatchStartedAt ?? current.createdAt) >= (job.dispatchStartedAt ?? job.createdAt) {
                continue
            }
            best = job
        }
        return best
    }

    /// The most recent download that failed outright (state .failed,
    /// e.g. HTTP 404). Catalog capsules key off this so a failure
    /// shows on 软件/更新 too, not only on the 下载 page. Exact
    /// version wins; without a version the newest failure returns.
    func failedDownloadJob(forBundleID bundleID: String, version: String? = nil) -> DownloadJob? {
        if let version, let exact = jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.version == version && $0.state == .failed
        }) {
            return exact
        }
        var best: DownloadJob?
        for job in jobs where job.bundleIdentifier == bundleID && job.state == .failed {
            if let current = best, current.createdAt >= job.createdAt {
                continue
            }
            best = job
        }
        return best
    }

    /// A finished download kept on the downloads page
    /// (exact version preferred). Catalog capsules key off
    /// this for APK entries, whose completed state is
    /// 已下载 rather than an installed app (1.0.70).
    func completedJob(forBundleID bundleID: String, version: String? = nil) -> DownloadJob? {
        if let version, let exact = jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.version == version && $0.state == .completed
        }) {
            return exact
        }
        return jobs.first(where: {
            $0.bundleIdentifier == bundleID && $0.state == .completed
        })
    }

    /// Settles an APK job as download-only (1.0.70): the
    /// file stays on the downloads page for sharing and no
    /// install is dispatched. A payload sniffed as APK
    /// under an app.ipa name (extensionless URL) is renamed
    /// to app.apk first so sharing hands out the right
    /// extension. Also heals APK jobs older builds left
    /// waiting on a host install that can no longer happen.
    func markAPKDownloadOnly(_ jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        if job.isAPK != true {
            let current = finalFileURL(job)
            let target = jobDirectory(job.id).appending(path: "app.apk", directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: current.path),
               !FileManager.default.fileExists(atPath: target.path) {
                try? FileManager.default.moveItem(at: current, to: target)
            }
            update(jobID) { $0.isAPK = true }
        }
        updateDispatch(jobID, state: .succeeded, message: "APK 已下载，不再安装到容器，可分享保存")
    }

    func downloadedBytes(_ job: DownloadJob) -> Int64 {
        if job.state == .completed { return job.totalBytes }
        if let runtime = runtimes[job.id] { return runtime.writtenTotal }
        return loadSegments(job.id).reduce(0) { $0 + $1.written }
    }

    // MARK: Engine log (diagnosis: Downloads/engine.log)

    private var engineLogFile: URL {
        downloadsRoot.appending(path: "engine.log", directoryHint: .notDirectory)
    }

    /// Append-only diagnostic log, capped by tail-truncation.
    /// Probe winner, first byte, stalls, watchdog and failures
    /// land here so a stuck download is explainable after the
    /// fact instead of guesswork.
    private func log(_ jobID: UUID?, _ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let tag = jobID.map { String($0.uuidString.prefix(8)) } ?? "engine"
        let line = "\(stamp) [\(tag)] \(message)\n"
        let file = engineLogFile
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file, options: [.atomic])
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
           size.intValue > 512 * 1024,
           let data = try? Data(contentsOf: file) {
            try? data.suffix(256 * 1024).write(to: file, options: [.atomic])
        }
    }

    // MARK: Mirror candidates + probing

    /// GitHub-hosted IPAs get mirror fallbacks (CN networks often stall on
    /// the direct route). Non-GitHub URLs have a single candidate.
    private func candidateURLs(for url: URL) -> [URL] {
        var urls = [url]
        let host = url.host?.lowercased() ?? ""
        if host == "raw.githubusercontent.com" || host == "github.com" || host.hasSuffix(".githubusercontent.com") {
            for mirror in ["https://gh-proxy.com/", "https://ghfast.top/", "https://mirror.ghproxy.com/"] {
                if let mirrored = URL(string: mirror + url.absoluteString) {
                    urls.append(mirrored)
                }
            }
        }
        return urls
    }

    private struct ProbeResult {
        var index: Int
        var finalURL: URL
        var length: Int64
        var acceptRanges: Bool
        var elapsed: TimeInterval
        var etag: String?
        var lastModified: String?
        var status: Int
    }

    private struct ProbeOutcome {
        var best: ProbeResult?
        /// Candidate indices that answered with a usable
        /// response (status < 400). Mirror rotation only ever
        /// targets these — rotating onto a dead mirror was one
        /// of the 1.0.9 zero-byte stall loops.
        var viable: [Int]
    }

    /// Direct-first probing (1.0.34): the direct route is
    /// probed alone and, when it answers usable, workers start
    /// immediately — no waiting on mirror speed tests before
    /// the first byte. Speed comes from the ramp (connections
    /// added while downloading, slow ones stall-dropped), not
    /// from picking a route up front. Mirrors are probed only
    /// when the direct route fails to answer usable; mid-
    /// download rotation still probe-gates each mirror before
    /// switching, so listing every candidate as viable here
    /// cannot wedge the job on a dead mirror. When every
    /// candidate fails at HTTP level the direct result is
    /// returned so the job fails with its status code.
    private func probeCandidates(_ candidates: [URL]) async -> ProbeOutcome {
        guard !candidates.isEmpty else { return ProbeOutcome(best: nil, viable: []) }
        let allIndices = Array(candidates.indices)
        let direct = await probeOne(candidates[0], index: 0)
        if let direct, direct.status < 400 {
            return ProbeOutcome(best: direct, viable: allIndices)
        }
        guard candidates.count > 1 else {
            return ProbeOutcome(best: direct, viable: [])
        }
        // Direct route unusable: race the mirrors, first usable
        // answer wins (ranged answers preferred as they arrive).
        return await withTaskGroup(of: ProbeResult?.self) { group in
            for index in 1..<candidates.count {
                group.addTask { await self.probeOne(candidates[index], index: index) }
            }
            var fallback: ProbeResult?
            var bestError = direct
            for await result in group {
                guard let result else { continue }
                if result.status < 400 {
                    if result.acceptRanges && result.length > 0 {
                        group.cancelAll()
                        return ProbeOutcome(best: result, viable: allIndices)
                    }
                    if fallback == nil { fallback = result }
                } else if bestError == nil {
                    bestError = result
                }
            }
            if let fallback {
                return ProbeOutcome(best: fallback, viable: allIndices)
            }
            return ProbeOutcome(best: bestError, viable: [])
        }
    }

    /// One candidate: manual redirect walk with Range 0-0, then a
    /// concurrent HEAD on the final URL for validators/length.
    /// The Range response is decisive for range support and total
    /// length; HEAD only fills gaps (and NAS hosts that 501 HEAD
    /// still probe correctly through the Range leg).
    private func probeOne(_ url: URL, index: Int) async -> ProbeResult? {
        let started = Date()
        // Range walk and HEAD walk run concurrently; the Range
        // leg is decisive, so HEAD gets only a 1s grace window
        // after Range answers (FluxDown probe shape).
        let rangeTask = Task { await self.walkRedirects(url, method: "GET", range: true) }
        let headTask = Task { await self.walkRedirects(url, method: "HEAD", range: false) }
        guard let walked = await rangeTask.value else {
            headTask.cancel()
            return nil
        }
        let finalURL = walked.finalURL
        let rangeResponse = walked.response
        let status = rangeResponse.statusCode
        var length: Int64 = -1
        var acceptRanges = false
        if status == 206 {
            acceptRanges = true
            if let range = rangeResponse.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                length = Int64(range[range.index(after: slash)...]) ?? -1
            }
        } else if status == 200 {
            length = rangeResponse.expectedContentLength
            acceptRanges = (rangeResponse.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                .lowercased().contains("bytes")
        }
        // 1.0.34: when the Range leg already settled length and
        // range support, don't wait on HEAD at all — validators
        // it might add are optional (resume comparison only
        // fires when both sides carry them). HEAD is awaited
        // (1s grace) only to fill a missing length.
        var headResponse: HTTPURLResponse?
        if length > 0 {
            headTask.cancel()
        } else {
            headResponse = await withGrace(seconds: 1, headTask)?.response
        }
        let elapsed = Date().timeIntervalSince(started)
        if length <= 0, let headResponse, headResponse.statusCode == 200 {
            length = headResponse.expectedContentLength
            if !acceptRanges {
                acceptRanges = (headResponse.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                    .lowercased().contains("bytes")
            }
        }
        return ProbeResult(
            index: index,
            finalURL: finalURL,
            length: length,
            acceptRanges: acceptRanges,
            elapsed: elapsed,
            etag: rangeResponse.value(forHTTPHeaderField: "ETag") ?? headResponse?.value(forHTTPHeaderField: "ETag"),
            lastModified: rangeResponse.value(forHTTPHeaderField: "Last-Modified") ?? headResponse?.value(forHTTPHeaderField: "Last-Modified"),
            status: status
        )
    }

    private struct WalkResult: @unchecked Sendable {
        var finalURL: URL
        var response: HTTPURLResponse
    }

    /// Follows redirects hop by hop (stopping at each redirect
    /// response) up to 10 hops. Returns the final URL and its
    /// response headers.
    private func walkRedirects(_ url: URL, method: String, range: Bool) async -> WalkResult? {
        var current = url
        for _ in 0..<10 {
            guard let response = await fetchHeaders(current, method: method, range: range, timeout: 15) else {
                return nil
            }
            if (300..<400).contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: current)?.absoluteURL {
                current = next
                continue
            }
            return WalkResult(finalURL: current, response: response)
        }
        return nil
    }

    /// Header-only fetch: the delegate captures the response and
    /// cancels before the body streams, and refuses redirect
    /// following so the caller can walk hops itself.
    private func fetchHeaders(_ url: URL, method: String, range: Bool, timeout: TimeInterval) async -> HTTPURLResponse? {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if range { request.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = timeout
        let probe = HeaderProbe()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config, delegate: probe, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withCheckedContinuation { continuation in
            probe.continuation = continuation
            let task = session.dataTask(with: request)
            probe.task = task
            task.resume()
        }
    }

    /// Awaits a probe walk with a grace deadline; nil on overrun.
    private func withGrace(seconds: Double, _ task: Task<WalkResult?, Never>) async -> WalkResult? {
        await withTaskGroup(of: WalkResult?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// User-facing HTTP error text with the status code.
    private static func httpErrorMessage(_ status: Int) -> String {
        switch status {
        case 404, 410: return "HTTP \(status)：文件不存在或已被删除"
        case 401, 403: return "HTTP \(status)：服务器拒绝访问（可能需要解锁或链接已过期）"
        case 429: return "HTTP 429：服务器限流，请稍后再试"
        case 416: return "HTTP 416：文件范围无效"
        case 500...599: return "HTTP \(status)：服务器错误，请稍后再试"
        default: return "HTTP \(status)：下载失败"
        }
    }

    // MARK: Scheduling

    private func pumpQueue() {
        for job in jobs.reversed() where job.state == .queued {
            guard activeJobIDs.count < maxConcurrentJobs else { return }
            activeJobIDs.insert(job.id)
            update(job.id) { $0.state = .downloading }
            Task { await start(jobID: job.id) }
        }
    }

    private func start(jobID: UUID) async {
        guard let job = jobs.first(where: { $0.id == jobID }), let url = job.url else {
            fail(jobID, message: "下载地址无效")
            return
        }
        let runtime = JobRuntime(jobID: jobID)
        runtimes[jobID] = runtime
        runtime.segments = loadSegments(jobID)
        migrateLegacyParts(runtime: runtime)
        // Reuse persisted segments only while the server file is
        // the same file (length + ETag/Last-Modified). A changed
        // file restarts clean instead of splicing two versions.
        let hasProgress = runtime.segments.contains { $0.written > 0 }
        var probe: ProbeResult?
        if hasProgress {
            let candidates = candidateURLs(for: url)
            let candidateIndex = min(max(0, job.candidateIndex ?? 0), candidates.count - 1)
            probe = await probeOne(candidates[candidateIndex], index: candidateIndex)
            if let probe, probe.status < 400,
               !ResumePlanner.canReuse(
                   plannedLength: job.totalBytes, plannedETag: job.etag, plannedModified: job.lastModified,
                   currentLength: probe.length, currentETag: probe.etag, currentModified: probe.lastModified
               ) {
                wipePartFile(jobID: jobID)
                runtime.segments = []
            }
        }
        if runtime.segments.isEmpty {
            let planned = await planSegments(job: job, url: url)
            guard let planned else {
                runtimes[jobID] = nil
                activeJobIDs.remove(jobID)
                pumpQueue()
                return
            }
            runtime.segments = planned.segments
            runtime.finalURL = planned.finalURL
            runtime.rangeSupported = planned.rangeSupported
            runtime.singleStream = planned.singleStream
            runtime.viableCandidates = planned.viableCandidates
            update(jobID) {
                if planned.total > 0 { $0.totalBytes = planned.total }
                $0.candidateIndex = planned.candidateIndex
                $0.etag = planned.etag
                $0.lastModified = planned.lastModified
                $0.candidateFailStreak = 0
                $0.finalURLString = planned.finalURL.absoluteString
            }
            preparePartFile(runtime: runtime, total: planned.total)
            persistSegments(runtime: runtime, fsync: true)
            saveJobs()
        } else {
            // Resuming: refresh the final URL (signed URLs expire)
            // and range support from the probe when available.
            if let probe, probe.status < 400 {
                runtime.finalURL = probe.finalURL
                runtime.rangeSupported = probe.acceptRanges
                runtime.singleStream = !probe.acceptRanges || runtime.segments.count == 1
                update(jobID) { $0.finalURLString = probe.finalURL.absoluteString }
            } else {
                runtime.finalURL = job.finalURL ?? url
                runtime.rangeSupported = runtime.segments.count > 1
                runtime.singleStream = runtime.segments.count == 1
            }
            if !FileManager.default.fileExists(atPath: partFileURL(jobID).path) {
                // Segment map survived but the bytes did not: restart
                // the ranges from zero rather than trusting the map.
                for index in runtime.segments.indices { runtime.segments[index].written = 0 }
                preparePartFile(runtime: runtime, total: job.totalBytes)
                persistSegments(runtime: runtime, fsync: true)
            }
        }
        guard let current = jobs.first(where: { $0.id == jobID }), current.state == .downloading,
              runtimes[jobID] === runtime else { return }
        if runtime.segments.allSatisfy({ $0.isComplete }), !runtime.segments.isEmpty {
            finalize(runtime: runtime)
            return
        }
        configureRamp(runtime: runtime, total: current.totalBytes)
        openPartFile(runtime: runtime)
        runtime.startedAt = Date()
        runtime.windowStart = Date()
        runtime.speedWindowStart = Date()
        statusNotes[jobID] = nil
        log(jobID, "workers starting segments=\(runtime.segments.count) cap=\(runtime.workerCap) single=\(runtime.singleStream) written=\(runtime.writtenTotal)")
        preparingJobIDs.remove(jobID)
        startTickLoop(runtime: runtime)
        assignWork(runtime: runtime)
        updateProgress(runtime: runtime)
    }

    private struct Plan {
        var segments: [SegmentState]
        var total: Int64
        var candidateIndex: Int
        var viableCandidates: [Int]
        var etag: String?
        var lastModified: String?
        var finalURL: URL
        var rangeSupported: Bool
        var singleStream: Bool
    }

    /// Plans segments from the probe. HTTP errors fail the job
    /// immediately with the status code (never a stuck 0%).
    /// Returns nil when the job was failed here.
    private func planSegments(job: DownloadJob, url: URL) async -> Plan? {
        let candidates = candidateURLs(for: url)
        let outcome = await probeCandidates(candidates)
        guard let probe = outcome.best else {
            log(job.id, "probe failed: no candidate answered")
            fail(job.id, message: "无法连接下载服务器，请检查网络后重试")
            return nil
        }
        log(job.id, "probe winner candidate=\(probe.index) status=\(probe.status) length=\(probe.length) ranges=\(probe.acceptRanges) viable=\(outcome.viable) final=\(probe.finalURL.host ?? "?")")
        if probe.status >= 400 {
            fail(job.id, message: Self.httpErrorMessage(probe.status))
            return nil
        }
        let length = probe.length
        if length > 2 * 1024 * 1024, probe.acceptRanges {
            // Initial segment table: uniform split into the
            // starting ceiling (min(size/1MB, 24)); workers and
            // segments are decoupled — splits add segments later.
            let count = min(24, max(2, Int(length / (1024 * 1024))))
            var segs: [SegmentState] = []
            let chunk = length / Int64(count)
            for i in 0..<count {
                let start = Int64(i) * chunk
                let end = i == count - 1 ? length - 1 : start + chunk - 1
                segs.append(SegmentState(start: start, end: end, written: 0))
            }
            return Plan(segments: segs, total: length, candidateIndex: probe.index,
                        viableCandidates: outcome.viable,
                        etag: probe.etag, lastModified: probe.lastModified,
                        finalURL: probe.finalURL, rangeSupported: true, singleStream: false)
        }
        if length > 0 {
            return Plan(segments: [SegmentState(start: 0, end: length - 1, written: 0)],
                        total: length, candidateIndex: probe.index,
                        viableCandidates: outcome.viable,
                        etag: probe.etag, lastModified: probe.lastModified,
                        finalURL: probe.finalURL, rangeSupported: probe.acceptRanges, singleStream: true)
        }
        // Unknown size: plain GET learning — the first response's
        // headers decide total/range support and may convert to
        // segmented mid-stream (see handleResponseHeaders).
        let end: Int64 = job.totalBytes > 0 ? job.totalBytes - 1 : -1
        return Plan(segments: [SegmentState(start: 0, end: end, written: 0)],
                    total: job.totalBytes, candidateIndex: probe.index,
                    viableCandidates: outcome.viable,
                    etag: probe.etag, lastModified: probe.lastModified,
                    finalURL: probe.finalURL, rangeSupported: false, singleStream: true)
    }

    /// Ramp starting point from domain learning: hint starts at
    /// the remembered scale (ceiling hint x2, cap 24), cap clamps
    /// the ceiling, otherwise 4 workers under a 24 ceiling
    /// (1.0.69: default max connections 24, ramp ceiling aligned).
    private func configureRamp(runtime: JobRuntime, total: Int64) {
        guard let finalURL = runtime.finalURL else { return }
        let key = DomainLearningStore.key(for: finalURL)
        runtime.domainKey = key
        let learned = domainLearning.lookup(key)
        var ceiling = 24
        var start = 4
        if let hint = learned.hint {
            ceiling = min(24, max(ceiling, hint * 2))
            start = min(hint, 24)
        }
        if let cap = learned.cap {
            ceiling = min(ceiling, cap)
            start = min(start, cap)
        }
        if runtime.singleStream {
            ceiling = 1
            start = 1
        }
        runtime.ceiling = max(1, ceiling)
        runtime.workerCap = min(max(1, start), runtime.ceiling)
        runtime.maxSustainedCap = runtime.workerCap
        runtime.preExpandCap = runtime.workerCap
    }

    // MARK: Part file

    /// Recreates the job folder when it vanished (deleted
    /// behind the engine's back); existing bytes are never
    /// touched. Mirrors DownCore ensureStorage.
    private func ensureJobStorage(_ jobID: UUID) {
        try? FileManager.default.createDirectory(at: jobDirectory(jobID), withIntermediateDirectories: true)
    }

    private func preparePartFile(runtime: JobRuntime, total: Int64) {
        ensureJobStorage(runtime.jobID)
        let url = partFileURL(runtime.jobID)
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        if total > 0, let handle = try? FileHandle(forWritingTo: url) {
            // Sparse preallocation: segment writes land at offsets.
            try? handle.truncate(atOffset: UInt64(total))
            try? handle.close()
        }
    }

    private func wipePartFile(jobID: UUID) {
        try? FileManager.default.removeItem(at: partFileURL(jobID))
    }

    private func openPartFile(runtime: JobRuntime) {
        ensureJobStorage(runtime.jobID)
        let url = partFileURL(runtime.jobID)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        runtime.fileHandle = try? FileHandle(forWritingTo: url)
    }

    /// Migrates <= 1.0.8 per-segment part files into the single
    /// offset-addressed part file. Resume-blob segments lose
    /// their in-blob bytes (opaque to us) and restart their range.
    private func migrateLegacyParts(runtime: JobRuntime) {
        let jobID = runtime.jobID
        guard !runtime.segments.isEmpty,
              !FileManager.default.fileExists(atPath: partFileURL(jobID).path),
              FileManager.default.fileExists(atPath: legacyPartURL(jobID, 0).path) else { return }
        let total = runtime.segments.map { $0.end + 1 }.max() ?? 0
        preparePartFile(runtime: runtime, total: total)
        guard let out = try? FileHandle(forWritingTo: partFileURL(jobID)) else { return }
        for index in runtime.segments.indices {
            if runtime.segments[index].hasResumeData == true {
                runtime.segments[index].written = 0
                runtime.segments[index].hasResumeData = false
                continue
            }
            let part = legacyPartURL(jobID, index)
            guard let input = try? FileHandle(forReadingFrom: part) else {
                runtime.segments[index].written = 0
                continue
            }
            var copied: Int64 = 0
            try? out.seek(toOffset: UInt64(runtime.segments[index].start))
            while let chunk = try? input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try? out.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            try? input.close()
            runtime.segments[index].written = runtime.segments[index].end >= 0
                ? min(copied, runtime.segments[index].length) : copied
        }
        try? out.synchronize()
        try? out.close()
        for index in runtime.segments.indices {
            try? FileManager.default.removeItem(at: legacyPartURL(jobID, index))
            try? FileManager.default.removeItem(at: legacyResumeDataURL(jobID, index))
        }
        persistSegments(runtime: runtime, fsync: false)
    }

    // MARK: Worker assignment + splitting

    /// Gives work to idle capacity: pending segments first, then
    /// work-stealing splits of the latest-ETA active segment,
    /// then tail micro-splits. Respects the ramp worker cap and
    /// the shared 120-session pool.
    private func assignWork(runtime: JobRuntime) {
        guard let job = jobs.first(where: { $0.id == runtime.jobID }),
              job.state == .downloading, !runtime.backgrounded, runtime.finalURL != nil else { return }
        while runtime.activeWorkerCount < runtime.workerCap {
            guard let segmentIndex = nextWorkSegment(runtime: runtime) else { return }
            guard let borrowed = pool.acquire() else { return }
            let worker = Worker(poolIndex: borrowed.index, segmentIndex: segmentIndex)
            runtime.workers[borrowed.index] = worker
            if !startWorkerTask(runtime: runtime, worker: worker, session: borrowed.session) { return }
        }
    }

    private func nextWorkSegment(runtime: JobRuntime) -> Int? {
        let now = Date()
        // 1. Pending segments (not assigned, retry time reached).
        for (index, segment) in runtime.segments.enumerated() where !segment.isComplete {
            if runtime.worker(forSegment: index) != nil { continue }
            if let ready = runtime.retryReadyAt[index], ready > now { continue }
            return index
        }
        if runtime.singleStream { return nil }
        // 2. Split the active segment with the latest expected
        // completion (remaining / rate), DEMS-balanced.
        let threshold = splitThreshold(runtime: runtime)
        var best: (index: Int, eta: Double)?
        for (index, segment) in runtime.segments.enumerated() where !segment.isComplete {
            guard let worker = runtime.worker(forSegment: index) else { continue }
            let rate = worker.rateEWMA > 0 ? worker.rateEWMA : 1
            let eta = Double(segment.remaining) / rate
            if best == nil || eta > best!.eta { best = (index, eta) }
        }
        if let best, runtime.segments[best.index].remaining > threshold,
           let newIndex = splitSegment(runtime: runtime, index: best.index, minKeep: 64 * 1024) {
            return newIndex
        }
        // 3. Tail micro-split: only when the largest remainder is
        // at least 128KB (prevents tail split cascades).
        if let best, runtime.segments[best.index].remaining >= 128 * 1024,
           let newIndex = splitSegment(runtime: runtime, index: best.index, minKeep: 64 * 1024) {
            return newIndex
        }
        return nil
    }

    private func splitThreshold(runtime: JobRuntime) -> Int64 {
        let throughput = currentThroughput(runtime: runtime)
        if throughput < 1024 * 1024 { return 512 * 1024 }
        if throughput <= 10 * 1024 * 1024 { return 1024 * 1024 }
        return 2 * 1024 * 1024
    }

    private func currentThroughput(runtime: JobRuntime) -> Double {
        let elapsed = Date().timeIntervalSince(runtime.windowStart)
        guard elapsed > 0.5 else { return runtime.peakThroughput }
        return Double(runtime.windowBytes) / elapsed
    }

    /// DEMS split: the holder keeps keep = h*(setup*g + R)/(h+g)
    /// bytes so both sides finish together, accounting for the
    /// helper's connection setup time. No split when the holder
    /// alone finishes before the helper could even connect.
    private func splitSegment(runtime: JobRuntime, index: Int, minKeep: Int64) -> Int? {
        var segment = runtime.segments[index]
        let remaining = segment.remaining
        guard remaining > minKeep * 2 else { return nil }
        let holder = runtime.worker(forSegment: index)
        let h = max(holder?.rateEWMA ?? 0, 1)
        let rates = runtime.workers.values.filter { $0.task != nil && $0.rateEWMA > 0 }.map { $0.rateEWMA }
        let g = rates.isEmpty ? h : rates.sorted()[rates.count / 2]
        let setup = runtime.connectEWMA
        if Double(remaining) / h <= setup { return nil }
        var keep = Int64(h * (setup * g + Double(remaining)) / (h + g))
        keep = min(max(keep, minKeep), remaining - minKeep)
        let splitAbs = segment.nextByte + keep
        let newSegment = SegmentState(start: splitAbs, end: segment.end, written: 0)
        segment.end = splitAbs - 1
        runtime.segments[index] = segment
        runtime.segments.append(newSegment)
        persistSegments(runtime: runtime, fsync: true)
        return runtime.segments.count - 1
    }

    /// Proactive split (2s tick): pre-splits a pending segment so
    /// a finishing worker never waits on split bookkeeping.
    private func proactiveSplit(runtime: JobRuntime) {
        guard !runtime.singleStream else { return }
        let pending = runtime.segments.enumerated().filter {
            !$0.element.isComplete && runtime.worker(forSegment: $0.offset) == nil
        }
        guard pending.count < runtime.workerCap,
              let largest = pending.max(by: { $0.element.remaining < $1.element.remaining }),
              largest.element.remaining > splitThreshold(runtime: runtime) * 2 else { return }
        let segment = largest.element
        let mid = segment.nextByte + segment.remaining / 2
        runtime.segments[largest.offset].end = mid - 1
        runtime.segments.append(SegmentState(start: mid, end: segment.end, written: 0))
        persistSegments(runtime: runtime, fsync: true)
    }

    private func startWorkerTask(runtime: JobRuntime, worker: Worker, session: URLSession) -> Bool {
        guard let finalURL = runtime.finalURL,
              runtime.segments.indices.contains(worker.segmentIndex) else {
            releaseWorker(runtime: runtime, worker: worker)
            return false
        }
        let segment = runtime.segments[worker.segmentIndex]
        var request = URLRequest(url: finalURL)
        request.timeoutInterval = 60
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let from = segment.nextByte
        worker.requestedFrom = from
        worker.rangeRequested = false
        if runtime.plainStreamOnly {
            // Watchdog stream: plain GET (redirects followed by
            // URLSession); resume uses an open-ended range so
            // offset writes stay aligned.
            if segment.written > 0 {
                request.setValue("bytes=\(from)-", forHTTPHeaderField: "Range")
                worker.rangeRequested = true
            }
        } else if segment.end >= from, runtime.rangeSupported || segment.written > 0 || runtime.segments.count > 1 {
            request.setValue("bytes=\(from)-\(segment.end)", forHTTPHeaderField: "Range")
            worker.rangeRequested = true
        } else if segment.end < 0, segment.written > 0 {
            // Unknown-size stream resume: open-ended range from
            // the persisted offset (a plain GET would restart at
            // byte 0 and corrupt the offset writes).
            request.setValue("bytes=\(from)-", forHTTPHeaderField: "Range")
            worker.rangeRequested = true
        }
        if let etag = jobs.first(where: { $0.id == runtime.jobID })?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-Range")
        }
        worker.startedAt = Date()
        worker.lastDataAt = Date()
        worker.firstByteAt = nil
        worker.bytesThisAttempt = 0
        worker.lastTickBytes = 0
        worker.selfCancelled = false
        worker.headersProcessed = false
        let task = session.dataTask(with: request)
        worker.task = task
        task.resume()
        return true
    }

    /// Releases a worker. The task is always cancelled first:
    /// merely dropping the reference left a stalled task
    /// running on the pooled session, where the next worker
    /// would share its connection. With `discardConnection`
    /// the pooled session itself is invalidated (stall
    /// discard), so the segment's retry starts on fresh TCP.
    private func releaseWorker(runtime: JobRuntime, worker: Worker, discardConnection: Bool = false) {
        worker.task?.cancel()
        worker.task = nil
        runtime.workers[worker.poolIndex] = nil
        if discardConnection {
            pool.discard(worker.poolIndex)
        } else {
            pool.release(worker.poolIndex)
        }
    }

    private func stopRuntime(_ runtime: JobRuntime, persist: Bool) {
        runtime.tickTask?.cancel()
        runtime.tickTask = nil
        for worker in runtime.workers.values {
            worker.selfCancelled = true
            worker.task?.cancel()
            pool.release(worker.poolIndex)
        }
        runtime.workers = [:]
        if persist {
            persistSegments(runtime: runtime, fsync: true)
        }
        try? runtime.fileHandle?.close()
        runtime.fileHandle = nil
    }

    // MARK: Tick loop (speed, stall, ramp, persist)

    private func startTickLoop(runtime: JobRuntime) {
        runtime.tickTask?.cancel()
        runtime.tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.runtimes[runtime.jobID] === runtime, !runtime.backgrounded else { return }
                self.tick(runtime: runtime)
            }
        }
    }

    private func tick(runtime: JobRuntime) {
        runtime.tickCount += 1
        let now = Date()
        // Speed meter: 300ms seed window, then fixed 1s windows,
        // EMA alpha 0.4, zero-byte windows decay x0.5, <1KB/s -> 0.
        let speedElapsed = now.timeIntervalSince(runtime.speedWindowStart)
        if !runtime.speedSeeded {
            if speedElapsed >= 0.3 {
                runtime.speedEMA = Double(runtime.speedWindowBytes) / speedElapsed
                runtime.speedSeeded = true
                runtime.speedWindowBytes = 0
                runtime.speedWindowStart = now
            }
        } else if speedElapsed >= 1.0 {
            let instant = Double(runtime.speedWindowBytes) / speedElapsed
            if runtime.speedWindowBytes == 0 {
                runtime.speedEMA *= 0.5
            } else {
                runtime.speedEMA = runtime.speedEMA * 0.6 + instant * 0.4
            }
            if runtime.speedEMA < 1024 { runtime.speedEMA = 0 }
            runtime.speedWindowBytes = 0
            runtime.speedWindowStart = now
        }
        speeds[runtime.jobID] = runtime.speedEMA > 0 ? runtime.speedEMA : nil
        // Worker rates (first window skipped: TCP slow start).
        // Snapshot: failAttempt releases workers mid-loop.
        for worker in Array(runtime.workers.values) where worker.task != nil {
            let delta = worker.bytesThisAttempt - worker.lastTickBytes
            worker.lastTickBytes = worker.bytesThisAttempt
            if let first = worker.firstByteAt, now.timeIntervalSince(first) > 1 {
                let instant = Double(max(0, delta))
                worker.rateEWMA = worker.rateEWMA == 0 ? instant : worker.rateEWMA * 0.5 + instant * 0.5
            }
            // Stall: 10s to first byte, then 5s without data.
            if worker.firstByteAt == nil {
                if now.timeIntervalSince(worker.startedAt) > 10 {
                    log(runtime.jobID, "stall: segment \(worker.segmentIndex) no first byte in 10s")
                    failAttempt(runtime: runtime, worker: worker, error: URLError(.timedOut), stalled: true)
                }
            } else if now.timeIntervalSince(worker.lastDataAt) > 5 {
                log(runtime.jobID, "stall: segment \(worker.segmentIndex) no data in 5s at \(worker.bytesThisAttempt) bytes")
                failAttempt(runtime: runtime, worker: worker, error: URLError(.timedOut), stalled: true)
            }
        }
        // A stall failure may have failed the whole job above.
        guard runtimes[runtime.jobID] === runtime else { return }
        // Zero-byte watchdog: no bytes at all 10s after workers
        // started means the segmented path is wedged (dead
        // mirror, penalty hang, broken range handling) — drop
        // to a plain single stream on the original URL and say
        // so on the card. If even that lands nothing in 15s,
        // fail loudly instead of sitting at 0% forever.
        if runtime.writtenTotal == 0 {
            if !runtime.watchdogFired, now.timeIntervalSince(runtime.startedAt) > 10 {
                fireZeroByteWatchdog(runtime: runtime)
                guard runtimes[runtime.jobID] === runtime else { return }
            } else if runtime.watchdogFired, now.timeIntervalSince(runtime.watchdogAt) > 15 {
                log(runtime.jobID, "watchdog: single-stream fallback also landed 0 bytes, failing")
                fail(runtime.jobID, message: "服务器无响应（一直 0 字节），请检查网络或换源后重试")
                return
            }
        }
        // 2s cadence: ramp evaluation + proactive split.
        if runtime.tickCount % 2 == 0 {
            rampEval(runtime: runtime)
            proactiveSplit(runtime: runtime)
        }
        // Storage lost mid-flight (folder deleted behind the
        // engine's back): the open handle writes to an unlinked
        // inode and every byte is silently lost. Discard the
        // connections, reset the ranges, and restart the bytes
        // on recreated storage instead of finalizing a hollow
        // file (DownCore discard/reconcile port).
        if runtime.writtenTotal > 0,
           !FileManager.default.fileExists(atPath: partFileURL(runtime.jobID).path) {
            storageLostRestart(runtime: runtime)
            return
        }
        // Segment map persists every 3s, after fsync.
        if runtime.dirtySincePersist, now.timeIntervalSince(runtime.lastPersistAt) >= 3 {
            persistSegments(runtime: runtime, fsync: true)
        }
        assignWork(runtime: runtime)
        updateProgress(runtime: runtime)
    }

    // MARK: Ramp (FluxDown: 4 -> x2 on >1.05 gain, rollback <0.5)

    private func rampEval(runtime: JobRuntime) {
        let now = Date()
        let elapsed = max(0.1, now.timeIntervalSince(runtime.windowStart))
        let throughput = Double(runtime.windowBytes) / elapsed
        runtime.windowBytes = 0
        runtime.windowStart = now
        runtime.peakThroughput = max(runtime.peakThroughput * 0.99, throughput)
        let total = jobs.first(where: { $0.id == runtime.jobID })?.totalBytes ?? 0
        let remaining = total > 0 ? total - runtime.writtenTotal : Int64.max
        // Tail: freeze ramp/shrink/learning so end-of-file speed
        // does not collapse from worker retirement.
        let isTail = total > 0 && remaining < Int64(runtime.workerCap) * 2 * 1024 * 1024 && remaining < total / 50
        if isTail || runtime.singleStream { return }
        if runtime.baselineThroughput == nil {
            if throughput > 0 {
                runtime.baselineThroughput = throughput
                expandRamp(runtime: runtime, throughput: throughput)
            }
            return
        }
        if runtime.expandedPendingEval {
            runtime.expandedPendingEval = false
            let pre = runtime.preExpandThroughput
            let gain = pre > 0 ? throughput / pre : (throughput > 0 ? 2 : 0)
            if gain > 1.05 {
                runtime.maxSustainedCap = max(runtime.maxSustainedCap, runtime.workerCap)
                runtime.probesUsed = 0
                if runtime.workerCap >= runtime.ceiling {
                    // Uncap: near-linear gain at a learned ceiling
                    // below 24 doubles it toward the 24 maximum
                    // when enough bytes remain (1.0.69).
                    let connRatio = Double(runtime.workerCap) / Double(max(1, runtime.preExpandCap))
                    if gain >= connRatio * 0.8, runtime.ceiling < 24,
                       remaining >= Int64(runtime.ceiling * 2) * 2 * 1024 * 1024 {
                        runtime.ceiling = min(24, runtime.ceiling * 2)
                        expandRamp(runtime: runtime, throughput: throughput)
                    } else {
                        runtime.hardFrozen = true
                    }
                } else {
                    expandRamp(runtime: runtime, throughput: throughput)
                }
            } else if gain < 0.5 {
                // Penalty collapse: roll back to the pre-expansion
                // scale and remember the domain cap. Probe failures
                // never write the domain cache. Excess connections
                // close immediately (bytes already written persist):
                // penalty servers count live connections, so natural
                // retirement would keep the penalty triggered.
                runtime.workerCap = runtime.preExpandCap
                runtime.ceiling = min(runtime.ceiling, runtime.workerCap)
                retireExcessWorkers(runtime: runtime)
                if !runtime.expansionWasProbe {
                    runtime.penaltySeen = true
                    domainLearning.recordCap(runtime.domainKey, cap: runtime.workerCap)
                }
                runtime.hardFrozen = true
                runtime.softFrozen = false
            } else {
                softFreeze(runtime: runtime)
            }
            return
        }
        if runtime.softFrozen {
            if now >= runtime.freezeUntil, runtime.probesUsed < 2, runtime.probeBudget > 0,
               runtime.workerCap < runtime.ceiling {
                runtime.probesUsed += 1
                runtime.probeBudget -= 1
                runtime.preExpandCap = runtime.workerCap
                runtime.preExpandThroughput = throughput
                runtime.expansionWasProbe = true
                runtime.workerCap = min(runtime.ceiling, runtime.workerCap + 1)
                runtime.expandedPendingEval = true
                runtime.softFrozen = false
                return
            }
            shrinkCheck(runtime: runtime, throughput: throughput)
            return
        }
        shrinkCheck(runtime: runtime, throughput: throughput)
    }

    private func expandRamp(runtime: JobRuntime, throughput: Double) {
        runtime.preExpandCap = runtime.workerCap
        runtime.preExpandThroughput = throughput
        runtime.expansionWasProbe = false
        runtime.workerCap = min(runtime.ceiling, runtime.workerCap * 2)
        if runtime.workerCap == runtime.preExpandCap {
            runtime.hardFrozen = true
        } else {
            runtime.expandedPendingEval = true
        }
    }

    private func softFreeze(runtime: JobRuntime) {
        if runtime.probesUsed >= 2 || runtime.probeBudget <= 0 {
            runtime.hardFrozen = true
            runtime.softFrozen = false
            return
        }
        runtime.softFrozen = true
        runtime.freezeUntil = Date().addingTimeInterval(30)
    }

    /// Sustained degradation shrink: 2 windows under peak x0.5
    /// halves the cap; if throughput does not recover x1.05 in
    /// the next 2 windows it was link noise — revert and disable.
    private func shrinkCheck(runtime: JobRuntime, throughput: Double) {
        guard !runtime.shrinkDisabled, runtime.workerCap > 1 else { return }
        if runtime.shrinkPending > 0 {
            runtime.shrinkPending -= 1
            if runtime.shrinkPending == 0, throughput <= runtime.preShrinkThroughput * 1.05 {
                runtime.workerCap = runtime.preShrinkCap
                runtime.shrinkDisabled = true
            }
            return
        }
        if runtime.peakThroughput > 0, throughput < runtime.peakThroughput * 0.5 {
            runtime.lowWindows += 1
        } else {
            runtime.lowWindows = 0
        }
        if runtime.lowWindows >= 2 {
            runtime.preShrinkCap = runtime.workerCap
            runtime.preShrinkThroughput = throughput
            runtime.workerCap = max(1, runtime.workerCap / 2)
            runtime.shrinkPending = 2
            runtime.lowWindows = 0
            retireExcessWorkers(runtime: runtime)
        }
    }

    /// Cancels the slowest workers beyond the cap so their TCP
    /// connections actually close; segment bytes already written
    /// stay in the map and the ranges re-queue from their offsets.
    private func retireExcessWorkers(runtime: JobRuntime) {
        let active = runtime.workers.values.filter { $0.task != nil }
        guard active.count > runtime.workerCap else { return }
        let excess = active.sorted { $0.rateEWMA < $1.rateEWMA }.prefix(active.count - runtime.workerCap)
        for worker in excess {
            worker.selfCancelled = true
            worker.task?.cancel()
            releaseWorker(runtime: runtime, worker: worker)
        }
        persistSegments(runtime: runtime, fsync: true)
    }

    // MARK: Segment lifecycle

    private func completeSegment(runtime: JobRuntime, worker: Worker) {
        runtime.segmentAttempts[worker.segmentIndex] = 0
        runtime.retryReadyAt[worker.segmentIndex] = nil
        releaseWorker(runtime: runtime, worker: worker)
        update(runtime.jobID) { $0.candidateFailStreak = 0 }
        updateProgress(runtime: runtime)
        if runtime.segments.allSatisfy({ $0.isComplete }) {
            finalize(runtime: runtime)
        } else {
            assignWork(runtime: runtime)
        }
    }

    private func failAttempt(runtime: JobRuntime, worker: Worker, error: Error, httpStatus: Int? = nil, stalled: Bool = false) {
        let segmentIndex = worker.segmentIndex
        let bytesThisAttempt = worker.bytesThisAttempt
        // Stall discard (1.0.69): a connection that stopped
        // delivering bytes is cut for real (session invalidated)
        // and its segment is reclaimed for immediate redispatch
        // on a fresh connection — no backoff wait. The attempt
        // budget below still applies, so a segment that stalls
        // forever still fails loudly instead of looping.
        let isStall = stalled || (error as? URLError)?.code == .timedOut
        if isStall {
            log(runtime.jobID, "stall discard: segment \(segmentIndex) connection cut, segment reclaimed")
        }
        releaseWorker(runtime: runtime, worker: worker, discardConnection: isStall)
        guard let job = jobs.first(where: { $0.id == runtime.jobID }), job.state == .downloading else { return }
        log(runtime.jobID, "attempt failed segment=\(segmentIndex) bytes=\(bytesThisAttempt) status=\(httpStatus.map(String.init) ?? "-") error=\(error.localizedDescription)")
        // Three consecutive zero-byte attempts with nothing
        // landed at all: the segmented path is wedged — fire
        // the watchdog now instead of burning the full retry
        // ladder at 0%.
        if bytesThisAttempt == 0, runtime.writtenTotal == 0 {
            runtime.zeroByteStreak += 1
            if runtime.zeroByteStreak >= 3, !runtime.watchdogFired {
                fireZeroByteWatchdog(runtime: runtime)
                return
            }
        } else if bytesThisAttempt > 0 {
            runtime.zeroByteStreak = 0
        }
        // An attempt that landed >= 256KB resets the retry budget.
        if bytesThisAttempt >= 256 * 1024 { runtime.segmentAttempts[segmentIndex] = 0 }
        let attempts = (runtime.segmentAttempts[segmentIndex] ?? 0) + 1
        runtime.segmentAttempts[segmentIndex] = attempts
        // Sticky mirror: rotate hosts only on a sustained streak,
        // and only onto candidates that probed viable for this
        // job. Rotating onto a dead mirror (and never calling
        // assignWork when its probe failed) wedged 1.0.9 at 0%.
        let streak = (job.candidateFailStreak ?? 0) + 1
        update(runtime.jobID) { $0.candidateFailStreak = streak }
        if streak >= 2, let url = job.url, !runtime.plainStreamOnly {
            let candidates = candidateURLs(for: url)
            let viable = runtime.viableCandidates.isEmpty
                ? Array(candidates.indices) : runtime.viableCandidates
            let targets = viable.filter { $0 != (job.candidateIndex ?? 0) }
            if !targets.isEmpty {
                update(runtime.jobID) { $0.candidateFailStreak = 0; $0.etag = nil }
                statusNotes[runtime.jobID] = "当前线路无响应，正在切换线路"
                Task { [weak self] in
                    guard let self else { return }
                    for next in targets {
                        guard self.runtimes[runtime.jobID] === runtime else { return }
                        if let probe = await self.probeOne(candidates[next], index: next),
                           probe.status < 400, self.runtimes[runtime.jobID] === runtime {
                            runtime.finalURL = probe.finalURL
                            self.update(runtime.jobID) {
                                $0.candidateIndex = next
                                $0.finalURLString = probe.finalURL.absoluteString
                                $0.etag = probe.etag
                            }
                            self.log(runtime.jobID, "rotated to candidate \(next)")
                            self.saveJobs()
                            break
                        }
                    }
                    if self.runtimes[runtime.jobID] === runtime {
                        self.assignWork(runtime: runtime)
                    }
                }
            }
        }
        saveJobs()
        if attempts > 5 {
            let requeues = (runtime.segmentRequeues[segmentIndex] ?? 0) + 1
            runtime.segmentRequeues[segmentIndex] = requeues
            if requeues > 3 {
                let message = httpStatus.map { Self.httpErrorMessage($0) } ?? "下载失败：\(error.localizedDescription)"
                fail(runtime.jobID, message: message)
                return
            }
            runtime.segmentAttempts[segmentIndex] = 0
            runtime.retryReadyAt[segmentIndex] = Date().addingTimeInterval(Double(5 * requeues))
        } else if isStall {
            runtime.retryReadyAt[segmentIndex] = nil
        } else {
            let backoff: [TimeInterval] = [2, 4, 8, 16, 16]
            runtime.retryReadyAt[segmentIndex] = Date().addingTimeInterval(backoff[attempts - 1])
        }
        assignWork(runtime: runtime)
    }

    /// 403/429 penalty: halve the cap, freeze expansion, remember
    /// the domain cap. (Expired signed URLs re-walk first — see
    /// handleResponseHeaders.)
    private func applyDomainPenalty(runtime: JobRuntime) {
        runtime.penaltySeen = true
        runtime.workerCap = max(1, runtime.workerCap / 2)
        runtime.ceiling = min(runtime.ceiling, runtime.workerCap)
        runtime.hardFrozen = true
        runtime.expandedPendingEval = false
        domainLearning.recordCap(runtime.domainKey, cap: runtime.workerCap)
        retireExcessWorkers(runtime: runtime)
    }

    /// Misaligned 206 twice: the server's ranges cannot be
    /// trusted — fall back to one stream from the covered prefix.
    private func singleStreamFallback(runtime: JobRuntime) {
        for worker in runtime.workers.values {
            worker.selfCancelled = true
            worker.task?.cancel()
            pool.release(worker.poolIndex)
        }
        runtime.workers = [:]
        let total = jobs.first(where: { $0.id == runtime.jobID })?.totalBytes ?? 0
        let prefix = ResumePlanner.contiguousPrefix(segments: runtime.segments)
        runtime.segments = [SegmentState(start: 0, end: total > 0 ? total - 1 : -1, written: prefix)]
        runtime.singleStream = true
        runtime.rangeSupported = false
        runtime.workerCap = 1
        runtime.ceiling = 1
        persistSegments(runtime: runtime, fsync: true)
        assignWork(runtime: runtime)
    }

    /// Storage-lost restart: the part file vanished mid-flight
    /// (folder deleted externally). Every connection is
    /// discarded, ranges restart from zero on recreated
    /// storage, and the card says why instead of sitting at a
    /// frozen percentage.
    private func storageLostRestart(runtime: JobRuntime) {
        log(runtime.jobID, "storage lost: part file missing with \(runtime.writtenTotal) bytes written, discarding connections and restarting ranges")
        for worker in runtime.workers.values {
            worker.selfCancelled = true
            releaseWorker(runtime: runtime, worker: worker, discardConnection: true)
        }
        runtime.workers = [:]
        for index in runtime.segments.indices { runtime.segments[index].written = 0 }
        runtime.segmentAttempts = [:]
        runtime.segmentRequeues = [:]
        runtime.retryReadyAt = [:]
        runtime.zeroByteStreak = 0
        try? runtime.fileHandle?.close()
        runtime.fileHandle = nil
        let total = jobs.first(where: { $0.id == runtime.jobID })?.totalBytes ?? 0
        preparePartFile(runtime: runtime, total: total)
        openPartFile(runtime: runtime)
        persistSegments(runtime: runtime, fsync: true)
        statusNotes[runtime.jobID] = "缓存被清理，正在重新下载"
        assignWork(runtime: runtime)
        updateProgress(runtime: runtime)
    }

    /// Zero-byte watchdog fallback: abandon the segmented plan
    /// and stream the ORIGINAL url plainly (URLSession follows
    /// the redirect chain itself). This is the path that always
    /// worked pre-1.0.9; segmented cleverness must never be
    /// able to wedge a download at 0% with no explanation.
    private func fireZeroByteWatchdog(runtime: JobRuntime) {
        guard let job = jobs.first(where: { $0.id == runtime.jobID }), let url = job.url else { return }
        runtime.watchdogFired = true
        runtime.watchdogAt = Date()
        log(runtime.jobID, "watchdog: 0 bytes after 10s, falling back to plain single stream on original URL")
        for worker in runtime.workers.values {
            worker.selfCancelled = true
            worker.task?.cancel()
            pool.release(worker.poolIndex)
        }
        runtime.workers = [:]
        runtime.segmentAttempts = [:]
        runtime.retryReadyAt = [:]
        let total = job.totalBytes
        runtime.segments = [SegmentState(start: 0, end: total > 0 ? total - 1 : -1, written: 0)]
        runtime.singleStream = true
        runtime.plainStreamOnly = true
        runtime.rangeSupported = false
        runtime.workerCap = 1
        runtime.ceiling = 1
        runtime.finalURL = url
        statusNotes[runtime.jobID] = "连接无响应，已切换单流重试"
        preparePartFile(runtime: runtime, total: total)
        openPartFile(runtime: runtime)
        persistSegments(runtime: runtime, fsync: true)
        assignWork(runtime: runtime)
    }

    /// Server file changed mid-download (ETag flip): restart the
    /// job clean instead of splicing two versions together.
    private func fileChangedRestart(runtime: JobRuntime) {
        let jobID = runtime.jobID
        stopRuntime(runtime, persist: false)
        runtimes[jobID] = nil
        wipePartFile(jobID: jobID)
        try? FileManager.default.removeItem(at: segmentsFile(jobID))
        update(jobID) {
            $0.state = .queued
            $0.etag = nil
            $0.lastModified = nil
            $0.totalBytes = 0
            $0.finalURLString = nil
            $0.candidateFailStreak = 0
        }
        activeJobIDs.remove(jobID)
        saveJobs()
        pumpQueue()
    }

    private func finalize(runtime: JobRuntime) {
        let jobID = runtime.jobID
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        var total = job.totalBytes
        if total <= 0 { total = runtime.writtenTotal }
        guard ResumePlanner.coversFully(segments: runtime.segments, total: total) else {
            fail(jobID, message: "文件完整性校验失败")
            return
        }
        persistSegments(runtime: runtime, fsync: true)
        try? runtime.fileHandle?.close()
        runtime.fileHandle = nil
        let final = finalFileURL(job)
        try? FileManager.default.removeItem(at: final)
        do {
            try FileManager.default.moveItem(at: partFileURL(jobID), to: final)
        } catch {
            fail(jobID, message: "无法合并下载文件：\(error.localizedDescription)")
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: final.path))?[.size] as? NSNumber
        if let size, size.int64Value != total {
            fail(jobID, message: "文件大小校验失败（\(size.int64Value)/\(total)）")
            return
        }
        if !runtime.penaltySeen, !runtime.domainKey.isEmpty {
            domainLearning.recordHint(runtime.domainKey, hint: runtime.maxSustainedCap)
        }
        stopRuntime(runtime, persist: false)
        runtimes[jobID] = nil
        activeJobIDs.remove(jobID)
        update(jobID) {
            $0.state = .completed
            $0.totalBytes = total
            $0.finishedAt = Date()
            $0.errorMessage = nil
        }
        progress[jobID] = 1
        speeds[jobID] = nil
        preparingJobIDs.remove(jobID)
        // Link jobs learn their real identity from the IPA itself before
        // dispatch (catalog jobs keep the source-provided identity).
        applyIPAIdentity(jobID: jobID)
        saveJobs()
        if let done = jobs.first(where: { $0.id == jobID }), done.dispatchState != .succeeded {
            onJobCompleted?(done)
        }
        pumpQueue()
    }

    private func fail(_ jobID: UUID, message: String) {
        log(jobID, "job failed: \(message)")
        statusNotes[jobID] = nil
        preparingJobIDs.remove(jobID)
        if let runtime = runtimes[jobID] {
            stopRuntime(runtime, persist: true)
            runtimes[jobID] = nil
        }
        cancelBackgroundTasks(jobID: jobID)
        activeJobIDs.remove(jobID)
        speeds[jobID] = nil
        update(jobID) { $0.state = .failed; $0.errorMessage = message }
        saveJobs()
        pumpQueue()
    }

    private func updateProgress(runtime: JobRuntime) {
        guard let job = jobs.first(where: { $0.id == runtime.jobID }) else { return }
        let written = runtime.writtenTotal
        let total = job.totalBytes > 0 ? job.totalBytes : runtime.segments.reduce(0) { $0 + $1.length }
        let now = Date()
        if total > 0, now.timeIntervalSince(lastProgressPublish[runtime.jobID] ?? .distantPast) >= 0.25 {
            progress[runtime.jobID] = min(1, Double(written) / Double(total))
            lastProgressPublish[runtime.jobID] = now
        }
    }

    private func persistSegments(runtime: JobRuntime, fsync: Bool) {
        ensureJobStorage(runtime.jobID)
        if fsync { try? runtime.fileHandle?.synchronize() }
        guard let data = try? JSONEncoder().encode(runtime.segments) else { return }
        try? data.write(to: segmentsFile(runtime.jobID), options: [.atomic])
        runtime.dirtySincePersist = false
        runtime.lastPersistAt = Date()
    }

    // MARK: Response handling

    /// Validates response headers before any body bytes land.
    /// Returns whether the body may stream (.allow) or the task
    /// must die (.cancel) — errors route through failAttempt /
    /// fallbacks here so a 404 never sits at 0%.
    private func handleResponseHeaders(runtime: JobRuntime, worker: Worker, response: HTTPURLResponse) -> URLSession.ResponseDisposition {
        let status = response.statusCode
        let job = jobs.first(where: { $0.id == runtime.jobID })
        // File changed under us: restart clean. ETag alone is
        // not proof — mirrors/CDN edges wobble ETags (weak
        // prefixes, regenerated validators) while serving the
        // same bytes, and restarting on every wobble loops the
        // job at 0% forever. Length is the splice guard: only
        // an ETag change WITH a length change restarts.
        if let etag = response.value(forHTTPHeaderField: "ETag"),
           let planned = job?.etag, etag != planned, status == 206 || status == 200 {
            let plannedTotal = job?.totalBytes ?? 0
            var responseTotal: Int64 = -1
            if status == 206, let range = response.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                responseTotal = Int64(range[range.index(after: slash)...]) ?? -1
            } else if status == 200 {
                responseTotal = response.expectedContentLength
            }
            if plannedTotal > 0, responseTotal > 0, responseTotal != plannedTotal {
                log(runtime.jobID, "etag flip with length change \(plannedTotal)->\(responseTotal), restarting clean")
                worker.selfCancelled = true
                fileChangedRestart(runtime: runtime)
                return .cancel
            }
            log(runtime.jobID, "etag wobble ignored (length unchanged), adopting new etag")
            update(runtime.jobID) { $0.etag = etag }
            saveJobs()
        }
        switch status {
        case 206:
            var rangeStart: Int64 = -1
            if let range = response.value(forHTTPHeaderField: "Content-Range") {
                // bytes <start>-<end>/<total>
                let afterBytes = range.replacingOccurrences(of: "bytes ", with: "")
                if let dash = afterBytes.firstIndex(of: "-") {
                    rangeStart = Int64(afterBytes[..<dash]) ?? -1
                }
            }
            if rangeStart != worker.requestedFrom {
                worker.selfCancelled = true
                runtime.misalignmentCount += 1
                if runtime.misalignmentCount >= 2 {
                    singleStreamFallback(runtime: runtime)
                } else {
                    failAttempt(runtime: runtime, worker: worker, error: URLError(.badServerResponse), httpStatus: status)
                }
                return .cancel
            }
            return .allow
        case 200:
            if worker.rangeRequested {
                // Server ignored Range: this body is the whole
                // file. Convert to a single stream on this worker.
                for other in Array(runtime.workers.values) where other.poolIndex != worker.poolIndex {
                    other.selfCancelled = true
                    other.task?.cancel()
                    pool.release(other.poolIndex)
                    runtime.workers[other.poolIndex] = nil
                }
                let total = response.expectedContentLength > 0 ? response.expectedContentLength : (job?.totalBytes ?? 0)
                runtime.segments = [SegmentState(start: 0, end: total > 0 ? total - 1 : -1, written: 0)]
                runtime.singleStream = true
                runtime.rangeSupported = false
                runtime.workerCap = 1
                runtime.ceiling = 1
                worker.segmentIndex = 0
                worker.requestedFrom = 0
                worker.rangeRequested = false
                if total > 0 { update(runtime.jobID) { $0.totalBytes = total } }
                preparePartFile(runtime: runtime, total: total)
                openPartFile(runtime: runtime)
                persistSegments(runtime: runtime, fsync: true)
                return .allow
            }
            // Plain GET learning (unknown size/ranges at plan).
            let total = response.expectedContentLength
            let acceptRanges = (response.value(forHTTPHeaderField: "Accept-Ranges") ?? "")
                .lowercased().contains("bytes")
            if runtime.plainStreamOnly {
                // Watchdog stream stays plain: never re-segment.
                if total > 0 {
                    update(runtime.jobID) { $0.totalBytes = total }
                    if runtime.segments.indices.contains(worker.segmentIndex) {
                        runtime.segments[worker.segmentIndex].end = total - 1
                    }
                    preparePartFile(runtime: runtime, total: total)
                    openPartFile(runtime: runtime)
                    persistSegments(runtime: runtime, fsync: true)
                }
                return .allow
            }
            if total > 2 * 1024 * 1024, acceptRanges {
                // Convert to segmented: this worker keeps segment
                // 0 and stops at its end; the rest become pending.
                update(runtime.jobID) { $0.totalBytes = total }
                runtime.rangeSupported = true
                runtime.singleStream = false
                let count = min(16, max(2, Int(total / (1024 * 1024))))
                var segs: [SegmentState] = []
                let chunk = total / Int64(count)
                for i in 0..<count {
                    let start = Int64(i) * chunk
                    let end = i == count - 1 ? total - 1 : start + chunk - 1
                    segs.append(SegmentState(start: start, end: end, written: 0))
                }
                runtime.segments = segs
                worker.segmentIndex = 0
                preparePartFile(runtime: runtime, total: total)
                openPartFile(runtime: runtime)
                configureRamp(runtime: runtime, total: total)
                persistSegments(runtime: runtime, fsync: true)
                assignWork(runtime: runtime)
                return .allow
            }
            if total > 0 {
                update(runtime.jobID) { $0.totalBytes = total }
                if runtime.segments.indices.contains(worker.segmentIndex) {
                    runtime.segments[worker.segmentIndex].end = total - 1
                }
                preparePartFile(runtime: runtime, total: total)
                openPartFile(runtime: runtime)
                persistSegments(runtime: runtime, fsync: true)
            }
            return .allow
        case 416:
            worker.selfCancelled = true
            let total = job?.totalBytes ?? 0
            if total > 0, worker.requestedFrom >= total,
               runtime.segments.indices.contains(worker.segmentIndex) {
                runtime.segments[worker.segmentIndex].written = runtime.segments[worker.segmentIndex].length
                completeSegment(runtime: runtime, worker: worker)
            } else {
                fail(runtime.jobID, message: Self.httpErrorMessage(416))
            }
            return .cancel
        case 403, 429:
            worker.selfCancelled = true
            if !runtime.refreshedFinalURL {
                // Signed URLs expire into 403: re-walk once before
                // treating it as a penalty signal.
                runtime.refreshedFinalURL = true
                let segmentIndex = worker.segmentIndex
                releaseWorker(runtime: runtime, worker: worker)
                runtime.retryReadyAt[segmentIndex] = Date().addingTimeInterval(1)
                Task { [weak self] in
                    guard let self, let job = self.jobs.first(where: { $0.id == runtime.jobID }), let url = job.url else { return }
                    let candidates = self.candidateURLs(for: url)
                    let index = min(max(0, job.candidateIndex ?? 0), candidates.count - 1)
                    if let probe = await self.probeOne(candidates[index], index: index), probe.status < 400,
                       self.runtimes[runtime.jobID] === runtime {
                        runtime.finalURL = probe.finalURL
                        self.update(runtime.jobID) { $0.finalURLString = probe.finalURL.absoluteString }
                        self.saveJobs()
                    }
                    if self.runtimes[runtime.jobID] === runtime { self.assignWork(runtime: runtime) }
                }
            } else {
                applyDomainPenalty(runtime: runtime)
                failAttempt(runtime: runtime, worker: worker, error: URLError(.badServerResponse), httpStatus: status)
            }
            return .cancel
        case 404, 410:
            worker.selfCancelled = true
            fail(runtime.jobID, message: Self.httpErrorMessage(status))
            return .cancel
        case 400...599:
            worker.selfCancelled = true
            failAttempt(runtime: runtime, worker: worker, error: URLError(.badServerResponse), httpStatus: status)
            return .cancel
        default:
            return .allow
        }
    }

    // MARK: Background handoff

    /// Entry point for every backgrounding signal (scenePhase
    /// .background, delayed .inactive, didEnterBackground).
    /// Runs under a background-task assertion so suspension
    /// cannot cut the handoff off midway (1.0.33).
    func handleAppBackground() {
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "sourcebox-bg-handoff") {
            if assertion != .invalid {
                UIApplication.shared.endBackgroundTask(assertion)
                assertion = .invalid
            }
        }
        handOffToBackground()
        if assertion != .invalid {
            UIApplication.shared.endBackgroundTask(assertion)
        }
    }

    /// App backgrounded: foreground data tasks stop, the segment
    /// map persists, and each unfinished segment remainder hands
    /// off to a background download task (system-scheduled, runs
    /// while suspended/terminated). Every missing range hands
    /// off (the background session queues them), so a download
    /// can finish entirely in the background. Idempotent: the
    /// scene and app-level signals both fire, the second is a
    /// no-op.
    private func handOffToBackground() {
        for runtime in runtimes.values {
            guard let job = jobs.first(where: { $0.id == runtime.jobID }), job.state == .downloading else { continue }
            guard !runtime.backgrounded else { continue }
            runtime.backgrounded = true
            runtime.tickTask?.cancel()
            runtime.tickTask = nil
            for worker in runtime.workers.values {
                worker.selfCancelled = true
                worker.task?.cancel()
                pool.release(worker.poolIndex)
            }
            runtime.workers = [:]
            persistSegments(runtime: runtime, fsync: true)
            try? runtime.fileHandle?.close()
            runtime.fileHandle = nil
            guard let finalURL = runtime.finalURL else {
                log(runtime.jobID, "bg handoff deferred: still probing, foreground restart will resume")
                continue
            }
            let missing = ResumePlanner.missingRanges(segments: runtime.segments)
            log(runtime.jobID, "bg handoff: \(missing.count) ranges to background session")
            for range in missing {
                makeBackgroundTask(
                    info: BackgroundTaskInfo(jobID: runtime.jobID, segment: range.segment, from: range.from, to: range.to),
                    finalURL: finalURL
                )
            }
        }
        // Persist task identities: when the zContainer host courier
        // receives a finished background task instead of this guest
        // (foreground classic guest / wake timeout), its manifest
        // carries only the taskIdentifier — this map is how the
        // pickup knows which segment range the file belongs to.
        var map = loadBackgroundTaskMap()
        for (taskID, info) in backgroundTasks { map[String(taskID)] = info }
        saveBackgroundTaskMap(map)
        saveJobs()
    }

    /// Creates and resumes one background download task for a
    /// segment range, registering it for delegate routing and
    /// the persisted courier map.
    private func makeBackgroundTask(info: BackgroundTaskInfo, finalURL: URL) {
        var request = URLRequest(url: finalURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if info.to >= info.from {
            request.setValue("bytes=\(info.from)-\(info.to)", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=\(info.from)-", forHTTPHeaderField: "Range")
        }
        let task = backgroundSession.downloadTask(with: request)
        task.taskDescription = "\(info.jobID.uuidString)|\(info.segment)|\(info.from)|\(info.to)"
        backgroundTasks[task.taskIdentifier] = info
        task.resume()
    }

    private var backgroundTaskMapFile: URL {
        downloadsRoot.appending(path: "bg-tasks.json", directoryHint: .notDirectory)
    }

    private func loadBackgroundTaskMap() -> [String: BackgroundTaskInfo] {
        guard let data = try? Data(contentsOf: backgroundTaskMapFile),
              let map = try? JSONDecoder().decode([String: BackgroundTaskInfo].self, from: data) else { return [:] }
        return map
    }

    private func saveBackgroundTaskMap(_ map: [String: BackgroundTaskInfo]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: backgroundTaskMapFile, options: [.atomic])
    }

    /// Picks up background downloads the zContainer host courier
    /// received on this guest's behalf (ZC 2.0.0.10
    /// BackgroundSessionRouter): finished files sit in the shared
    /// group's BackgroundDownloads inbox with a manifest.json.
    /// Each entry merges into its segment range; consumed entries
    /// and files are removed. Runs on launch and foreground
    /// return. Standalone installs (no host) simply find nothing.
    private func pickUpBackgroundManifest() {
        guard let groupRoot = ContainerBridge.shared.zeusGroupRoot() else { return }
        let inbox = groupRoot.appending(path: "BackgroundDownloads", directoryHint: .isDirectory)
        let manifestURL = inbox.appending(path: "manifest.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: manifestURL),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        let sessionID = "com.jonny.sourcebox.downloads"
        var taskMap = loadBackgroundTaskMap()
        var consumed: Set<Int> = []
        for entry in entries where (entry["sessionID"] as? String) == sessionID {
            guard let taskID = entry["taskID"] as? Int else { continue }
            let fileRelative = entry["file"] as? String
            let status = entry["statusCode"] as? Int ?? 0
            if let fileRelative, status < 400 {
                let fileURL = groupRoot.appending(path: fileRelative, directoryHint: .notDirectory)
                if let fileData = try? Data(contentsOf: fileURL) {
                    var info = taskMap[String(taskID)]
                    if let found = info, !jobs.contains(where: { $0.id == found.jobID }) {
                        info = nil
                    }
                    if info == nil {
                        info = fallbackManifestMatch(entry: entry, byteCount: Int64(fileData.count))
                    }
                    if let info {
                        mergeBackgroundRange(info: info, data: fileData)
                    }
                    // Merged or stale (job gone / segment already
                    // complete via the guest-wake path): consume.
                    try? FileManager.default.removeItem(at: fileURL)
                }
                consumed.insert(taskID)
            } else if let fileRelative, status == 404 || status == 410 {
                let fileURL = groupRoot.appending(path: fileRelative, directoryHint: .notDirectory)
                try? FileManager.default.removeItem(at: fileURL)
                if let info = taskMap[String(taskID)], jobs.contains(where: { $0.id == info.jobID }) {
                    fail(info.jobID, message: Self.httpErrorMessage(status))
                }
                consumed.insert(taskID)
            } else {
                // Error entry or other HTTP status: the segment
                // stays incomplete and the foreground engine
                // retries it; just consume the entry.
                if let fileRelative {
                    try? FileManager.default.removeItem(at: groupRoot.appending(path: fileRelative, directoryHint: .notDirectory))
                }
                consumed.insert(taskID)
            }
            taskMap[String(taskID)] = nil
        }
        guard !consumed.isEmpty else { return }
        saveBackgroundTaskMap(taskMap)
        // Rewrite the manifest without our consumed entries,
        // re-reading first so entries the host appended meanwhile
        // survive.
        if let fresh = try? Data(contentsOf: manifestURL),
           let freshEntries = try? JSONSerialization.jsonObject(with: fresh) as? [[String: Any]] {
            let kept = freshEntries.filter { entry in
                guard (entry["sessionID"] as? String) == sessionID,
                      let taskID = entry["taskID"] as? Int else { return true }
                return !consumed.contains(taskID)
            }
            if let encoded = try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]) {
                try? encoded.write(to: manifestURL, options: .atomic)
            }
        }
    }

    /// Manifest match when the persisted task map has no entry
    /// (tasks created before the map existed): same final URL and
    /// a missing range of exactly the file's byte count.
    private func fallbackManifestMatch(entry: [String: Any], byteCount: Int64) -> BackgroundTaskInfo? {
        guard let url = entry["url"] as? String else { return nil }
        for job in jobs where job.state == .downloading {
            guard job.finalURLString == url || job.urlString == url else { continue }
            let segments = runtimes[job.id]?.segments ?? loadSegments(job.id)
            for range in ResumePlanner.missingRanges(segments: segments) {
                if range.to >= range.from, range.to - range.from + 1 == byteCount {
                    return BackgroundTaskInfo(jobID: job.id, segment: range.segment, from: range.from, to: range.to)
                }
                if range.to < 0 {
                    return BackgroundTaskInfo(jobID: job.id, segment: range.segment, from: range.from, to: range.to)
                }
            }
        }
        return nil
    }

    private func cancelBackgroundTasks(jobID: UUID) {
        let ids = backgroundTasks.filter { $0.value.jobID == jobID }.map { $0.key }
        guard !ids.isEmpty else { return }
        for id in ids { backgroundTasks[id] = nil }
        backgroundSession.getAllTasks { all in
            for task in all where ids.contains(task.taskIdentifier) {
                task.cancel()
            }
        }
    }

    /// Foreground return: background tasks stop (their merged
    /// bytes are already in the map), foreground runtimes restart
    /// from the persisted segment map.
    func resumeAfterForeground() {
        // Courier-delivered background ranges first: they merge
        // into the map before runtimes restart from it.
        pickUpBackgroundManifest()
        backgroundSession.getAllTasks { [weak self] all in
            Task { @MainActor in
                guard let self else { return }
                for task in all where self.backgroundTasks[task.taskIdentifier] != nil {
                    task.cancel()
                }
                self.backgroundTasks = [:]
                for job in self.jobs where job.state == .downloading {
                    if let runtime = self.runtimes[job.id] {
                        if runtime.backgrounded {
                            self.runtimes[job.id] = nil
                            self.activeJobIDs.insert(job.id)
                            Task { await self.start(jobID: job.id) }
                        } else {
                            self.assignWork(runtime: runtime)
                        }
                    } else {
                        self.activeJobIDs.insert(job.id)
                        Task { await self.start(jobID: job.id) }
                    }
                }
                self.pumpQueue()
            }
        }
    }

    /// Reattaches background tasks that survived termination;
    /// jobs without live tasks requeue for foreground resume.
    private func reattachBackgroundTasks() {
        backgroundSession.getAllTasks { [weak self] all in
            Task { @MainActor in
                guard let self else { return }
                var liveJobs: Set<UUID> = []
                for task in all {
                    guard let download = task as? URLSessionDownloadTask,
                          let description = download.taskDescription,
                          let info = Self.parseBackgroundDescription(description) else { continue }
                    guard self.jobs.contains(where: { $0.id == info.jobID }) else {
                        download.cancel()
                        continue
                    }
                    self.backgroundTasks[download.taskIdentifier] = info
                    liveJobs.insert(info.jobID)
                }
                for job in self.jobs where job.state == .downloading {
                    if liveJobs.contains(job.id) {
                        self.activeJobIDs.insert(job.id)
                    } else {
                        self.update(job.id) { $0.state = .queued }
                    }
                }
                self.saveJobs()
                self.pumpQueue()
            }
        }
    }

    private static func parseBackgroundDescription(_ description: String) -> BackgroundTaskInfo? {
        let parts = description.split(separator: "|")
        guard parts.count == 4, let jobID = UUID(uuidString: String(parts[0])),
              let segment = Int(parts[1]), let from = Int64(parts[2]), let to = Int64(parts[3]) else { return nil }
        return BackgroundTaskInfo(jobID: jobID, segment: segment, from: from, to: to)
    }

    /// Merges a finished background range into the part file and
    /// segment map (idempotent: same bytes at the same offset).
    private func mergeBackgroundRange(info: BackgroundTaskInfo, data: Data) {
        guard let job = jobs.first(where: { $0.id == info.jobID }), job.state == .downloading else { return }
        var segments = runtimes[info.jobID]?.segments ?? loadSegments(info.jobID)
        guard segments.indices.contains(info.segment) else { return }
        let partURL = partFileURL(info.jobID)
        if !FileManager.default.fileExists(atPath: partURL.path) {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            if job.totalBytes > 0, let handle = try? FileHandle(forWritingTo: partURL) {
                try? handle.truncate(atOffset: UInt64(job.totalBytes))
                try? handle.close()
            }
        }
        guard let handle = try? FileHandle(forWritingTo: partURL) else { return }
        try? handle.seek(toOffset: UInt64(info.from))
        try? handle.write(contentsOf: data)
        try? handle.synchronize()
        try? handle.close()
        var segment = segments[info.segment]
        let covered = (info.from - segment.start) + Int64(data.count)
        segment.written = max(segment.written, segment.length > 0 ? min(covered, segment.length) : covered)
        if segment.end < 0 {
            segment.end = info.from + Int64(data.count) - 1
            update(info.jobID) { $0.totalBytes = segment.end + 1 }
        }
        segments[info.segment] = segment
        if let runtime = runtimes[info.jobID] {
            runtime.segments = segments
            persistSegments(runtime: runtime, fsync: false)
            updateProgress(runtime: runtime)
        } else if let encoded = try? JSONEncoder().encode(segments) {
            try? encoded.write(to: segmentsFile(info.jobID), options: [.atomic])
            let written = segments.reduce(0) { $0 + $1.written }
            if job.totalBytes > 0 { progress[info.jobID] = min(1, Double(written) / Double(job.totalBytes)) }
        }
        if segments.allSatisfy({ $0.isComplete }) {
            let runtime = runtimes[info.jobID] ?? JobRuntime(jobID: info.jobID)
            runtime.segments = segments
            runtime.finalURL = job.finalURL
            runtimes[info.jobID] = runtime
            openPartFile(runtime: runtime)
            finalize(runtime: runtime)
        }
    }

    // MARK: Persistence

    private func update(_ jobID: UUID, _ mutate: (inout DownloadJob) -> Void) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        mutate(&jobs[idx])
    }

    private func saveJobs() {
        guard let data = try? JSONEncoder().encode(jobs) else { return }
        // Keep the previous good copy so a crash mid-write can't wipe the
        // download list (same last-good policy as SourceStore state).
        let backup = downloadsRoot.appending(path: "jobs.json.bak", directoryHint: .notDirectory)
        if FileManager.default.fileExists(atPath: jobsFile.path) {
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: jobsFile, to: backup)
        }
        try? data.write(to: jobsFile, options: [.atomic])
    }

    private func loadJobs() {
        let backup = downloadsRoot.appending(path: "jobs.json.bak", directoryHint: .notDirectory)
        var decoded: [DownloadJob]?
        for candidate in [jobsFile, backup] {
            if let data = try? Data(contentsOf: candidate),
               let value = try? JSONDecoder().decode([DownloadJob].self, from: data) {
                decoded = value
                break
            }
        }
        guard let decoded else { return }
        // Collapse duplicates from older builds: one record per app+version,
        // keeping the most-advanced state (installed > completed > active).
        func rank(_ job: DownloadJob) -> Int {
            switch (job.state, job.dispatchState) {
            case (.completed, .succeeded): return 5
            case (.completed, _): return 4
            case (.downloading, _), (.paused, _), (.queued, _): return 3
            case (.failed, _): return 1
            }
        }
        var best: [String: DownloadJob] = [:]
        for job in decoded {
            let key = job.bundleIdentifier + "|" + job.version
            if let existing = best[key], rank(existing) >= rank(job) { continue }
            best[key] = job
        }
        let keptIDs = Set(best.values.map { $0.id })
        for job in decoded where !keptIDs.contains(job.id) {
            try? FileManager.default.removeItem(at: jobDirectory(job.id))
        }
        // Downloading/queued jobs keep their state: reattachBackgroundTasks
        // either reattaches live tasks or requeues them for auto-resume.
        jobs = decoded.filter { keptIDs.contains($0.id) }
        for job in jobs where job.state == .completed {
            progress[job.id] = 1
        }
        for job in jobs where job.state == .downloading || job.state == .queued {
            preparingJobIDs.insert(job.id)
        }
        if jobs.count != decoded.count { saveJobs() }
    }

    private func loadSegments(_ jobID: UUID) -> [SegmentState] {
        guard let data = try? Data(contentsOf: segmentsFile(jobID)),
              let segs = try? JSONDecoder().decode([SegmentState].self, from: data) else { return [] }
        // Persisted written is fsync-covered by construction; clamp
        // defensively to the segment length.
        return segs.map { seg in
            var seg = seg
            if seg.length > 0 { seg.written = min(seg.written, seg.length) }
            return seg
        }
    }
}

// MARK: - Foreground data-task delegate

extension DownloadEngine: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                                didReceive response: URLResponse,
                                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.allow)
            return
        }
        Task { @MainActor in
            guard let poolIndex = self.pool.poolIndex(of: session),
                  let runtime = self.runtimes.values.first(where: { $0.workers[poolIndex]?.task === dataTask }),
                  let worker = runtime.workers[poolIndex] else {
                completionHandler(.cancel)
                return
            }
            worker.headersProcessed = true
            completionHandler(self.handleResponseHeaders(runtime: runtime, worker: worker, response: http))
        }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        Task { @MainActor in
            guard let poolIndex = self.pool.poolIndex(of: session),
                  let runtime = self.runtimes.values.first(where: { $0.workers[poolIndex]?.task === dataTask }),
                  let worker = runtime.workers[poolIndex],
                  runtime.segments.indices.contains(worker.segmentIndex),
                  let handle = runtime.fileHandle else { return }
            let now = Date()
            if worker.firstByteAt == nil {
                worker.firstByteAt = now
                let connect = now.timeIntervalSince(worker.startedAt)
                runtime.connectEWMA = runtime.connectEWMA * 0.5 + connect * 0.5
                self.log(runtime.jobID, "first byte segment=\(worker.segmentIndex) connect=\(String(format: "%.2f", connect))s")
                self.statusNotes[runtime.jobID] = nil
                runtime.zeroByteStreak = 0
            }
            worker.lastDataAt = now
            worker.bytesThisAttempt += Int64(data.count)
            runtime.windowBytes += Int64(data.count)
            runtime.speedWindowBytes += Int64(data.count)
            var segment = runtime.segments[worker.segmentIndex]
            let allowed = segment.end >= 0 ? segment.remaining : Int64.max
            let writeCount = min(Int64(data.count), allowed)
            if writeCount > 0 {
                try? handle.seek(toOffset: UInt64(segment.nextByte))
                try? handle.write(contentsOf: data.prefix(Int(writeCount)))
                segment.written += writeCount
                runtime.segments[worker.segmentIndex] = segment
                runtime.dirtySincePersist = true
            }
            if segment.isComplete {
                worker.selfCancelled = true
                worker.task?.cancel()
                self.completeSegment(runtime: runtime, worker: worker)
            } else {
                self.updateProgress(runtime: runtime)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if session.configuration.identifier == "com.jonny.sourcebox.downloads" {
            Task { @MainActor in
                guard let info = self.backgroundTasks[task.taskIdentifier] else { return }
                self.backgroundTasks[task.taskIdentifier] = nil
                // A background range that errors while the app is
                // still backgrounded retries in place (up to 2x);
                // foreground return restarts the fast engine from
                // the map, so no retry is needed there. Our own
                // cancels (foreground return, pause) never retry.
                guard let error, (error as NSError).code != NSURLErrorCancelled,
                      UIApplication.shared.applicationState != .active,
                      let job = self.jobs.first(where: { $0.id == info.jobID }), job.state == .downloading,
                      let finalURL = job.finalURL ?? job.url else { return }
                let retries = info.retries ?? 0
                guard retries < 2 else {
                    self.log(info.jobID, "bg range seg=\(info.segment) failed after retries: \(error.localizedDescription)")
                    return
                }
                self.log(info.jobID, "bg range seg=\(info.segment) retry \(retries + 1): \(error.localizedDescription)")
                var next = info
                next.retries = retries + 1
                self.makeBackgroundTask(info: next, finalURL: finalURL)
                var map = self.loadBackgroundTaskMap()
                for (taskID, value) in self.backgroundTasks { map[String(taskID)] = value }
                self.saveBackgroundTaskMap(map)
            }
            return
        }
        Task { @MainActor in
            guard let poolIndex = self.pool.poolIndex(of: session),
                  let runtime = self.runtimes.values.first(where: { $0.workers[poolIndex]?.task === task }),
                  let worker = runtime.workers[poolIndex] else { return }
            if worker.selfCancelled || (error as NSError?)?.code == NSURLErrorCancelled {
                // Our own cancel (split reached, pause, fallback).
                // Segment completion was handled at cancel time.
                if runtime.segments.indices.contains(worker.segmentIndex),
                   runtime.segments[worker.segmentIndex].isComplete {
                    self.completeSegment(runtime: runtime, worker: worker)
                } else {
                    self.releaseWorker(runtime: runtime, worker: worker)
                    self.assignWork(runtime: runtime)
                }
                return
            }
            if let error {
                self.failAttempt(runtime: runtime, worker: worker, error: error)
                return
            }
            // Clean finish: segment complete, unknown-size stream
            // ended, or a short read.
            guard runtime.segments.indices.contains(worker.segmentIndex) else {
                self.releaseWorker(runtime: runtime, worker: worker)
                return
            }
            var segment = runtime.segments[worker.segmentIndex]
            if segment.isComplete {
                self.completeSegment(runtime: runtime, worker: worker)
            } else if segment.end < 0 {
                segment.end = segment.nextByte - 1
                runtime.segments[worker.segmentIndex] = segment
                self.update(runtime.jobID) { $0.totalBytes = segment.written }
                self.persistSegments(runtime: runtime, fsync: true)
                self.completeSegment(runtime: runtime, worker: worker)
            } else {
                self.failAttempt(runtime: runtime, worker: worker, error: URLError(.networkConnectionLost))
            }
        }
    }
}

// MARK: - Background download-task delegate

extension DownloadEngine: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let taskID = downloadTask.taskIdentifier
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 200
        // Move the temp file out before this callback returns.
        let moved = FileManager.default.temporaryDirectory.appending(path: "sourcebox-bg-\(UUID().uuidString)")
        let movedOK = (try? FileManager.default.moveItem(at: location, to: moved)) != nil
        // Hold a background-task assertion across the merge so
        // a wake-for-events suspension cannot strand the range
        // unmerged in the temp directory (1.0.33).
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "sourcebox-bg-merge") {
            if assertion != .invalid {
                UIApplication.shared.endBackgroundTask(assertion)
                assertion = .invalid
            }
        }
        Task { @MainActor in
            defer {
                if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
            }
            guard let info = self.backgroundTasks[taskID] else {
                if movedOK { try? FileManager.default.removeItem(at: moved) }
                return
            }
            self.backgroundTasks[taskID] = nil
            guard movedOK, status < 400, let data = try? Data(contentsOf: moved) else {
                if movedOK { try? FileManager.default.removeItem(at: moved) }
                return
            }
            try? FileManager.default.removeItem(at: moved)
            self.log(info.jobID, "bg range seg=\(info.segment) merged \(data.count) bytes")
            self.mergeBackgroundRange(info: info, data: data)
        }
    }

    /// Background progress: publish an approximate fraction from
    /// in-flight background bytes so the card is already current
    /// when the user returns (merged bytes stay authoritative).
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let info = self.backgroundTasks[taskID],
                  let job = self.jobs.first(where: { $0.id == info.jobID }),
                  job.totalBytes > 0 else { return }
            let merged = self.downloadedBytes(job)
            let inFlight = max(0, totalBytesWritten)
            let fraction = min(1, Double(merged + inFlight) / Double(job.totalBytes))
            if fraction > (self.progress[info.jobID] ?? 0) {
                self.progress[info.jobID] = fraction
            }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            Self.backgroundCompletionHandler?()
            Self.backgroundCompletionHandler = nil
        }
    }
}

// MARK: - Header probe (redirect-refusing)

/// Captures response headers and cancels before the body streams;
/// refuses automatic redirect following so the engine can walk
/// hops manually and segment on the final URL.
final class HeaderProbe: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    var continuation: CheckedContinuation<HTTPURLResponse?, Never>?
    var task: URLSessionDataTask?
    private var resumed = false
    private let lock = NSLock()

    private func finish(_ response: HTTPURLResponse?) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation?.resume(returning: response)
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        finish(response)
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        finish(response as? HTTPURLResponse)
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(nil)
    }
}
