//
//  ZCDownloadEngine.swift
//  LiveContainerSwiftUI
//
//  The one download engine for every zContainer download
//  (2.0.0.30): core updates, IPA link installs, app
//  updates, module updates, the translator table, DDI and
//  update checks all come through here. Per-feature
//  downloaders are gone; callers ask for a file or for
//  data and report progress through one callback shape.
//
//  How it downloads:
//  - Starts immediately. The first request asks for the
//    first chunk with a Range header, so bytes flow on
//    the first response — there is no speed-test wait.
//    A 206 answer names the total (Content-Range) and
//    the download continues chunked; a 200 answer means
//    the server ignores ranges, and that same response
//    streams to disk as a single connection.
//  - Ramps while downloading. Workers start at four and
//    grow toward sixteen as long as chunks remain and
//    no connection just stalled. Workers pull chunks
//    from a shared queue (work stealing): a fast
//    connection takes the next chunk, a slow one holds
//    only its own.
//  - Never restarts. Chunks land in per-chunk files;
//    a failed or stalled chunk retries from the byte
//    it stopped at. A cancelled or interrupted job
//    keeps its chunks on disk, and asking for the same
//    URL and destination again resumes them.
//  - Stall watchdog. A connection with no byte for
//    15 seconds is cut and its chunk remainder retried
//    (the 2.0.0.28 core-download fix, now global).
//  - Background handoff. When the app backgrounds,
//    unfinished chunk remainders hand off to a
//    background URLSession (the SourceBox 1.0.33
//    pattern) under a background-task assertion, so
//    downloads keep full speed while suspended and
//    can finish entirely in the background. On
//    foreground return, foreground workers resume the
//    chunks the background session is not carrying.
//
//  Job state lives in Documents/Downloads/ZCEngine/
//  <job-id>/ (job.json + chunk files) so a relaunch
//  can reconcile: chunks a background session finished
//  while the process was gone merge into the
//  destination, and a repeated request for a finished
//  download returns at once.
//

import Foundation
import UIKit

/// One progress report from the engine.
public struct ZCDownloadProgress: Sendable {
    public var bytesWritten: Int64
    /// -1 while the total is still unknown.
    public var totalBytes: Int64
    /// Bytes per second over a rolling two-second window.
    public var speed: Double
    public var fraction: Double {
        totalBytes > 0 ? min(1, Double(bytesWritten) / Double(totalBytes)) : 0
    }
}

public enum ZCDownloadError: Error, LocalizedError {
    case http(Int)
    case stalledOut
    case badResponse
    case chunkMissing(Int)

    public var errorDescription: String? {
        switch self {
        case .http(let code):
            return "HTTP \(code)"
        case .stalledOut:
            return "download stalled"
        case .badResponse:
            return "bad response"
        case .chunkMissing(let index):
            return "chunk \(index) missing on disk"
        }
    }
}

public final class ZCDownloadEngine: NSObject, @unchecked Sendable {
    public static let shared = ZCDownloadEngine()

    /// Background-session identifier. Keeps the host
    /// download prefix BackgroundSessionRouter routes on,
    /// so the app delegate's wake-up reaches the engine.
    static let sessionIdentifier = "com.livecontainer.download.engine"

    private static let chunkSize: Int64 = 4 * 1024 * 1024
    private static let initialWorkers = 4
    private static let maxWorkers = 16
    private static let stallSeconds: TimeInterval = 15
    private static let chunkAttempts = 5

    // MARK: Persisted job state

    private struct JobRecord: Codable {
        var id: String
        var url: String
        var finalURL: String?
        var destination: String
        var total: Int64
        var chunkSize: Int64
        /// Bytes safely on disk per chunk index.
        var chunkBytes: [Int64]
        var finished: Bool
        /// The server ignored ranges (2.0.0.53): the
        /// whole file is chunk 0, whose range is the
        /// file itself, not one 4 MB slice. Optional
        /// so records written before it still decode.
        var singleStream: Bool? = nil
    }

    private final class Job: @unchecked Sendable {
        let record: JobRecord
        let directory: URL
        let lock = NSLock()
        var chunkBytes: [Int64]
        var total: Int64
        /// Range-ignoring server (2.0.0.53): chunk 0
        /// holds the whole file and its range is the
        /// file's, so byte accounting, the disk
        /// reconcile and the merge all treat it as
        /// one piece instead of trimming it to the
        /// first 4 MB slice.
        var singleStream = false
        var finalURL: URL?
        var finished = false
        /// Set by cancel()/discard(), cleared by the
        /// next download() for this job. Workers,
        /// retries, appends and the merge all check
        /// it (.113): before, nothing read it, so a
        /// cancelled/paused/discarded download's
        /// detached workers treated the cut
        /// connection as a stall, retried, and kept
        /// downloading (and reporting progress)
        /// behind the caller's back.
        var cancelled = false
        /// Bytes of chunk 0 written while probing
        /// (chunkBytes is still empty then), so
        /// progress reports move from the first
        /// byte instead of sitting at 0% until the
        /// whole first 4 MB chunk lands (.113).
        var probeBytes: Int64 = 0
        var failure: Error?
        var continuations: [CheckedContinuation<Void, Error>] = []
        var running = false
        /// Bumped on every worker start (2.0.0.48): a
        /// run that finishes after a newer one began
        /// must not clear the newer run's flag.
        var runGeneration = 0
        /// Version manifests must never come from a cache:
        /// a stale copy hides a new release for minutes
        /// (2.0.0.43). Held in memory only; a resumed bulk
        /// download keeps the default.
        var bypassCache = false
        /// Foreground stream tasks by chunk, so a
        /// background handoff can cut them.
        var foregroundTasks: [Int: URLSessionDataTask] = [:]
        var onProgress: (@MainActor (ZCDownloadProgress) -> Void)?
        /// Chunk indices a background task is carrying.
        var backgroundChunks: Set<Int> = []
        /// Bytes each background task has reported, by task id.
        var backgroundTaskBytes: [Int: Int64] = [:]
        var meter = Meter()

        init(record: JobRecord, directory: URL) {
            self.record = record
            self.directory = directory
            self.chunkBytes = record.chunkBytes
            self.total = record.total
            // A record from before the flag existed
            // whose one chunk already holds more than
            // a slice was a range-ignoring download;
            // heal it instead of trimming its tail.
            self.singleStream = record.singleStream
                ?? (record.chunkBytes.count == 1
                    && record.total > record.chunkSize
                    && (record.chunkBytes.first ?? 0) > record.chunkSize)
            self.finalURL = record.finalURL.flatMap(URL.init(string:))
            self.finished = record.finished
        }

        var destination: URL { URL(fileURLWithPath: record.destination) }
        var chunkCount: Int { chunkBytes.count }

        func chunkRange(_ index: Int) -> (start: Int64, end: Int64) {
            // A range-ignoring download is one chunk
            // spanning the file (2.0.0.53); slicing it
            // at 4 MB made the disk reconcile trim
            // every loopback-served package past 4 MB
            // to a headless prefix the installer then
            // rejected as not an IPA.
            if singleStream, index == 0, total > 0 {
                return (0, total - 1)
            }
            let start = Int64(index) * record.chunkSize
            return (start, min(start + record.chunkSize, total) - 1)
        }

        func chunkFile(_ index: Int) -> URL {
            directory.appending(path: "chunk-\(index).part", directoryHint: .notDirectory)
        }

        var downloadedBytes: Int64 {
            lock.lock()
            defer { lock.unlock() }
            // Probing: no chunk table yet, the probe
            // bytes are all there is (.113).
            if chunkBytes.isEmpty { return probeBytes }
            return chunkBytes.reduce(0, +)
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        var isComplete: Bool {
            lock.lock()
            defer { lock.unlock() }
            guard total > 0 else { return false }
            return chunkBytes.enumerated().allSatisfy { index, bytes in
                bytes >= chunkRange(index).end - chunkRange(index).start + 1
            }
        }
    }

    /// Rolling two-second speed meter (2.0.0.28).
    private struct Meter {
        private var samples: [(Date, Int64)] = []
        private var lastReport = Date.distantPast

        mutating func report(bytes: Int64, total: Int64) -> ZCDownloadProgress? {
            let now = Date()
            samples.append((now, bytes))
            while samples.count > 2, let first = samples.first, now.timeIntervalSince(first.0) > 2 {
                samples.removeFirst()
            }
            var speed = 0.0
            if let first = samples.first, samples.count > 1, now.timeIntervalSince(first.0) > 0.2 {
                speed = Double(bytes - first.1) / now.timeIntervalSince(first.0)
            }
            guard now.timeIntervalSince(lastReport) >= 0.25 else { return nil }
            lastReport = now
            return ZCDownloadProgress(bytesWritten: bytes, totalBytes: total, speed: speed)
        }
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var backgroundCompletion: (() -> Void)?
    /// Whether the background session was ever
    /// created. cancel()/discard() must not touch
    /// the lazy session just to look for tasks
    /// (.113): creating a background URLSession
    /// on the caller's thread (the box's cancel
    /// tap) is exactly the kind of hitch that
    /// read as the embedded box freezing.
    private var backgroundSessionCreated = false
    private lazy var backgroundSession: URLSession = {
        backgroundSessionCreated = true
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    private let foregroundSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    private var engineRoot: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appending(path: "Downloads/ZCEngine", directoryHint: .isDirectory)
    }

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handOffToBackground()
        }
        center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handOffToBackground()
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resumeForeground()
        }
        reconcile()
    }

    // MARK: Public API

    /// Downloads `url` to `destination`, replacing it.
    /// Resumes an interrupted job for the same pair.
    /// Throws CancellationError when the calling task is
    /// cancelled (chunks stay on disk for a later resume).
    public func download(
        from url: URL,
        to destination: URL,
        bypassCache: Bool = false,
        onProgress: (@MainActor (ZCDownloadProgress) -> Void)? = nil
    ) async throws {
        let job = try jobFor(url: url, destination: destination)
        job.bypassCache = bypassCache
        job.onProgress = onProgress
        // A fresh request revives a job an earlier
        // cancel/pause stopped (.113); its chunks
        // resume, and workers still winding down
        // from the cancelled run simply carry on
        // for this request (runJob's exit re-checks
        // for waiters, so a resume that lands
        // mid-wind-down can never strand the job
        // with nobody downloading).
        job.lock.lock()
        job.cancelled = false
        job.failure = nil
        job.lock.unlock()
        if job.finished {
            if FileManager.default.fileExists(atPath: destination.path) {
                reportProgress(job, force: true)
                return
            }
            // The finished file was consumed and deleted
            // (the core installer does this): start over.
            job.lock.lock()
            job.finished = false
            job.chunkBytes = [Int64](repeating: 0, count: job.chunkBytes.count)
            job.lock.unlock()
            persist(job)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                job.lock.lock()
                job.continuations.append(continuation)
                job.lock.unlock()
                startWorkers(job)
            }
        } onCancel: {
            cancel(job)
        }
    }

    /// Downloads `url` and returns its bytes. Small
    /// payloads still ride the engine (one chunk covers
    /// them), so checks and tables get the same watchdog
    /// and retry as bulk downloads.
    public func data(
        from url: URL,
        bypassCache: Bool = false,
        onProgress: (@MainActor (ZCDownloadProgress) -> Void)? = nil
    ) async throws -> Data {
        let temp = FileManager.default.temporaryDirectory
            .appending(path: "ZCEngine-\(UUID().uuidString).bin", directoryHint: .notDirectory)
        defer {
            try? FileManager.default.removeItem(at: temp)
            discardJobs(forDestination: temp)
        }
        try await download(from: url, to: temp, bypassCache: bypassCache, onProgress: onProgress)
        return try Data(contentsOf: temp)
    }

    /// Applies the job's cache choice to a request: a
    /// bypassed request reads neither the local nor a
    /// shared cache, so a manifest check always sees the
    /// newest copy the server has.
    private func applyCachePolicy(_ request: inout URLRequest, job: Job) {
        guard job.bypassCache else { return }
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    }

    /// The app delegate's background-session wake-up for
    /// the engine's identifier. Returns false when the
    /// identifier is not the engine's.
    public func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        guard identifier == Self.sessionIdentifier else { return false }
        lock.lock()
        backgroundCompletion = completionHandler
        lock.unlock()
        _ = backgroundSession
        reconcile()
        return true
    }

    // MARK: Job bookkeeping

    /// Drops job records for a destination (one-shot
    /// data() downloads), so their folders do not pile up.
    private func discardJobs(forDestination destination: URL) {
        discard(destination: destination)
    }

    /// Forgets every job for a destination: in-memory
    /// state, foreground/background tasks and the job
    /// folder (2.0.0.48, FluxGo 1.4.17). Hosts must
    /// call this (not just delete the folder) when a
    /// download is deleted or its partial cache
    /// cleared — a folder deleted behind the engine's
    /// back leaves a zombie Job whose chunk writes
    /// silently fail and whose merge throws
    /// "chunk-0.part does not exist" on the next
    /// download of the same destination.
    public func discard(destination: URL) {
        lock.lock()
        let doomed = jobs.values.filter { $0.record.destination == destination.path }
        for job in doomed {
            jobs[job.record.id] = nil
        }
        lock.unlock()
        for job in doomed {
            // Stop the job for real (.113): mark it
            // cancelled under its lock first so no
            // worker append can resurrect the folder
            // after removal, drop the progress
            // callback so nothing reports for a
            // forgotten job, and resume any waiter
            // (a discarded download used to leak its
            // continuation forever).
            job.lock.lock()
            job.cancelled = true
            job.onProgress = nil
            let continuations = job.continuations
            job.continuations = []
            let foreground = Array(job.foregroundTasks.values)
            job.foregroundTasks = [:]
            job.backgroundChunks = []
            job.backgroundTaskBytes = [:]
            job.lock.unlock()
            foreground.forEach { $0.cancel() }
            continuations.forEach { $0.resume(throwing: CancellationError()) }
            if backgroundSessionCreated {
                backgroundSession.getAllTasks { tasks in
                    for task in tasks where task.taskDescription?.hasPrefix(job.record.id) == true {
                        task.cancel()
                    }
                }
            }
            try? FileManager.default.removeItem(at: job.directory)
        }
        // Orphan folders from a previous process.
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: engineRoot.path) {
            for entry in entries {
                let dir = engineRoot.appending(path: entry, directoryHint: .isDirectory)
                if let record = loadRecord(in: dir), record.destination == destination.path {
                    try? fm.removeItem(at: dir)
                }
            }
        }
    }

    /// Recreates the job folder and any missing chunk
    /// files. Safe to call anytime: existing chunk
    /// bytes are never touched.
    private func ensureStorage(_ job: Job) {
        let fm = FileManager.default
        try? fm.createDirectory(at: job.directory, withIntermediateDirectories: true)
        job.lock.lock()
        let count = job.chunkBytes.count
        job.lock.unlock()
        for index in 0..<count {
            let file = job.chunkFile(index)
            if !fm.fileExists(atPath: file.path) {
                fm.createFile(atPath: file.path, contents: nil)
            }
        }
    }

    /// The files are truth: set every chunk's byte
    /// count from its file size (capped at the chunk
    /// size), trimming any stale tail. A chunk whose
    /// file vanished drops to 0 and is re-downloaded
    /// instead of failing the merge.
    private func reconcileChunkBytesFromDisk(_ job: Job) {
        let fm = FileManager.default
        job.lock.lock()
        var changed = false
        for index in job.chunkBytes.indices {
            let file = job.chunkFile(index)
            let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? 0
            var actual = size
            if job.total > 0 {
                let range = job.chunkRange(index)
                actual = min(size, range.end - range.start + 1)
            }
            if size > actual, let handle = try? FileHandle(forWritingTo: file) {
                try? handle.truncate(atOffset: UInt64(actual))
                try? handle.close()
            }
            if actual != job.chunkBytes[index] {
                LCUtils.zcLog("[ZC] download engine chunk \(index) record=\(job.chunkBytes[index]) disk=\(size), disk wins url=\(job.record.url)")
                job.chunkBytes[index] = actual
                changed = true
            }
        }
        job.lock.unlock()
        if changed { persist(job) }
    }

    private func jobFor(url: URL, destination: URL) throws -> Job {
        let key = "\(url.absoluteString)|\(destination.path)"
        let id = String(key.hashValue.magnitude, radix: 16) + "-" + UUID().uuidString.prefix(8)
        lock.lock()
        defer { lock.unlock() }
        // Resume: an unfinished job for this pair wins.
        for job in jobs.values where job.record.url == url.absoluteString && job.record.destination == destination.path {
            // A finished job whose file is still there
            // needs no folder (2.0.0.53): its folder
            // was removed at finish, and recreating
            // empty chunk files would resurrect it.
            job.lock.lock()
            let done = job.finished
            job.lock.unlock()
            if done, FileManager.default.fileExists(atPath: destination.path) {
                return job
            }
            // The folder may have been deleted while
            // this Job lived in memory (host delete /
            // cache clear): recreate it and let the
            // files on disk correct the byte table.
            ensureStorage(job)
            reconcileChunkBytesFromDisk(job)
            return job
        }
        let fm = FileManager.default
        // Look for a persisted job for this pair.
        if let entries = try? fm.contentsOfDirectory(atPath: engineRoot.path) {
            for entry in entries {
                let dir = engineRoot.appending(path: entry, directoryHint: .isDirectory)
                if let record = loadRecord(in: dir),
                   record.url == url.absoluteString, record.destination == destination.path {
                    let job = Job(record: record, directory: dir)
                    jobs[record.id] = job
                    ensureStorage(job)
                    reconcileChunkBytesFromDisk(job)
                    return job
                }
            }
        }
        let directory = engineRoot.appending(path: id, directoryHint: .isDirectory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = JobRecord(
            id: id, url: url.absoluteString, finalURL: nil,
            destination: destination.path, total: -1,
            chunkSize: Self.chunkSize, chunkBytes: [], finished: false
        )
        let job = Job(record: record, directory: directory)
        jobs[id] = job
        persist(job)
        return job
    }

    private func loadRecord(in directory: URL) -> JobRecord? {
        let file = directory.appending(path: "job.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(JobRecord.self, from: data)
    }

    private func persist(_ job: Job) {
        job.lock.lock()
        var record = job.record
        record.total = job.total
        record.finalURL = job.finalURL?.absoluteString
        record.chunkBytes = job.chunkBytes
        record.finished = job.finished
        record.singleStream = job.singleStream
        job.lock.unlock()
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: job.directory.appending(path: "job.json", directoryHint: .notDirectory), options: .atomic)
    }

    /// Merges jobs whose chunks all landed (background
    /// completions from a previous process) and drops
    /// stale finished records whose file is gone.
    /// Expiry (2.0.0.53): a finished job's folder is
    /// removed here — the merged file is the result,
    /// the record only ever saved a re-probe — and
    /// an unfinished job untouched for a week, or a
    /// folder with no readable record a day old,
    /// goes too, so ZCEngine stops collecting a hash
    /// folder per download forever.
    private func reconcile() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: engineRoot.path) else { return }
        var removed = 0
        for entry in entries {
            let dir = engineRoot.appending(path: entry, directoryHint: .isDirectory)
            let modified = (try? fm.attributesOfItem(atPath: dir.path))?[.modificationDate] as? Date
            guard let record = loadRecord(in: dir) else {
                if let modified, Date().timeIntervalSince(modified) > 86_400 {
                    try? fm.removeItem(at: dir)
                    removed += 1
                }
                continue
            }
            if record.finished {
                try? fm.removeItem(at: dir)
                removed += 1
                continue
            }
            if let modified, Date().timeIntervalSince(modified) > 7 * 86_400 {
                try? fm.removeItem(at: dir)
                removed += 1
                continue
            }
            lock.lock()
            let known = jobs[record.id]
            lock.unlock()
            let job = known ?? Job(record: record, directory: dir)
            if known == nil {
                // A crash mid-append can leave the record
                // ahead of the files; the files are truth.
                job.lock.lock()
                for index in job.chunkBytes.indices {
                    let size = (try? fm.attributesOfItem(atPath: job.chunkFile(index).path))?[.size] as? Int64 ?? 0
                    job.chunkBytes[index] = min(job.chunkBytes[index], size)
                }
                job.lock.unlock()
                lock.lock()
                jobs[record.id] = job
                lock.unlock()
            }
            if job.isComplete, !job.finished {
                finishJob(job)
            }
        }
        if removed > 0 {
            LCUtils.zcLog("[ZC] download engine expiry removed \(removed) stale job folders")
        }
    }

    private func reportProgress(_ job: Job, force: Bool = false) {
        let bytes = job.downloadedBytes
        job.lock.lock()
        // A cancelled/discarded job reports nothing
        // (.113): zombie reports for a deleted box
        // job re-populated its progress entry and
        // invalidated every box page four times a
        // second until the zombie finished.
        if job.cancelled {
            job.lock.unlock()
            return
        }
        let progress = job.meter.report(bytes: bytes, total: job.total)
        let callback = job.onProgress
        job.lock.unlock()
        guard let callback else { return }
        if let progress {
            Task { @MainActor in callback(progress) }
        } else if force {
            let snapshot = ZCDownloadProgress(bytesWritten: bytes, totalBytes: job.total, speed: 0)
            Task { @MainActor in callback(snapshot) }
        }
    }

    // MARK: Foreground workers

    private func startWorkers(_ job: Job) {
        job.lock.lock()
        if job.cancelled || job.finished {
            job.lock.unlock()
            return
        }
        let alreadyRunning = job.running
        if !alreadyRunning {
            job.running = true
            job.runGeneration += 1
        }
        let generation = job.runGeneration
        job.lock.unlock()
        guard !alreadyRunning else { return }
        ensureStorage(job)
        LCUtils.zcLog("[ZC] download engine start url=\(job.record.url) resumeBytes=\(job.downloadedBytes)")
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runJob(job, generation: generation)
        }
    }

    private func runJob(_ job: Job, generation: Int) async {
        var endedByCancel = false
        defer {
            job.lock.lock()
            if job.runGeneration == generation {
                job.running = false
            }
            // A resume that landed while this run
            // was winding down from a cancel found
            // running==true and started nothing
            // (.113); if a waiter is still here and
            // the job is live again, restart now
            // instead of stranding it at 0%. Only a
            // cancel-ended run restarts: the normal
            // background-owned drain return must
            // stay parked until the background
            // session calls back.
            let restart = endedByCancel
                && job.runGeneration == generation
                && !job.cancelled && !job.finished
                && !job.continuations.isEmpty
            job.lock.unlock()
            if restart {
                LCUtils.zcLog("[ZC] download engine restart after cancel wind-down url=\(job.record.url)")
                startWorkers(job)
            }
        }
        // A chunk file can vanish under a complete-
        // looking byte table (deleted cache, zombie
        // job reuse). finishJob re-checks the disk;
        // when it reports incomplete, loop and
        // re-download the missing bytes instead of
        // failing the task on a missing chunk file.
        var redownloadRounds = 0
        while true {
            do {
                if job.total < 0 {
                    try await probeFirstChunk(job)
                }
                if job.isComplete {
                    if finishJob(job) { return }
                    redownloadRounds += 1
                    if redownloadRounds > 3 { throw ZCDownloadError.chunkMissing(0) }
                    continue
                }
                if job.singleStream {
                    // A resumed range-ignoring download
                    // finishes as one stream again
                    // (2.0.0.53); chunk workers would
                    // ask for ranges the server refuses.
                    guard let url = job.finalURL ?? URL(string: job.record.url) else {
                        throw ZCDownloadError.badResponse
                    }
                    try await streamRemainder(job: job, url: url)
                    if job.isComplete {
                        if finishJob(job) { return }
                        redownloadRounds += 1
                        if redownloadRounds > 3 { throw ZCDownloadError.chunkMissing(0) }
                        continue
                    }
                    throw ZCDownloadError.stalledOut
                }
                try await runWorkers(job)
                if job.isComplete {
                    if finishJob(job) { return }
                    redownloadRounds += 1
                    if redownloadRounds > 3 { throw ZCDownloadError.chunkMissing(0) }
                    continue
                }
                // Workers drained with chunks still
                // owned by the background session; its
                // delegate finishes or resumes us.
                return
            } catch is CancellationError {
                // cancel() already resumed the continuation.
                endedByCancel = true
                return
            } catch {
                if job.isCancelled {
                    endedByCancel = true
                    return
                }
                failJob(job, error: error)
                return
            }
        }
    }

    /// The first request doubles as the probe: bytes flow
    /// at once, and the answer decides chunked vs single
    /// stream. No HEAD, no speed test, no wait.
    private func probeFirstChunk(_ job: Job) async throws {
        guard let url = URL(string: job.record.url) else { throw ZCDownloadError.badResponse }
        var attempt = 0
        var status = 0
        var finalURL = url
        var total: Int64 = -1
        var firstChunk: Int64 = 0
        var stallAttempts = 0
        while true {
            if job.isCancelled { throw CancellationError() }
            attempt += 1
            do {
                ensureStorage(job)
                (status, finalURL, total, firstChunk) = try await streamChunk(
                    job: job, url: url, chunk: 0, from: 0, to: Self.chunkSize - 1, probing: true
                )
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if job.isCancelled { throw CancellationError() }
                // A stalled probe already waited out
                // the 15s watchdog with no byte
                // (.113); burning all five attempts
                // on the same route kept the box at
                // 0% for over a minute before its
                // mirror fallback ever got a turn.
                // Two stalls fail the route over.
                if case ZCDownloadError.stalledOut = error {
                    stallAttempts += 1
                    if stallAttempts >= 2 { throw error }
                }
                guard attempt < Self.chunkAttempts else { throw error }
                LCUtils.zcLog("[ZC] download engine probe retry \(attempt + 1): \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(Double(min(attempt, 5))))
            }
        }
        // Bytes counted in flight can overstate the
        // file after a write hiccup; the file wins.
        let onDisk = (try? FileManager.default.attributesOfItem(atPath: job.chunkFile(0).path))?[.size] as? Int64 ?? 0
        firstChunk = min(firstChunk, onDisk)
        job.lock.lock()
        job.finalURL = finalURL
        job.lock.unlock()
        if status == 200 {
            // Server ignores ranges: the probe stream is
            // the whole file, already written as chunk 0
            // of a one-chunk job. The job is marked
            // single-stream (2.0.0.53) so chunk 0's
            // range spans the file; without the mark
            // the 4 MB slice accounting trimmed the
            // tail off at merge time.
            job.lock.lock()
            job.singleStream = true
            job.total = total >= 0 ? total : firstChunk
            job.chunkBytes = [firstChunk]
            job.probeBytes = 0
            job.lock.unlock()
            persist(job)
            if total >= 0, firstChunk < total {
                // Body ended early; retry the remainder as
                // a fresh single stream from the offset.
                try await streamRemainder(job: job, url: finalURL)
            }
            return
        }
        guard status == 206, total > 0 else { throw ZCDownloadError.badResponse }
        let count = Int((total + Self.chunkSize - 1) / Self.chunkSize)
        job.lock.lock()
        job.total = total
        job.probeBytes = 0
        if job.chunkBytes.count != count {
            var bytes = [Int64](repeating: 0, count: count)
            bytes[0] = firstChunk
            job.chunkBytes = bytes
        } else {
            job.chunkBytes[0] = firstChunk
        }
        job.lock.unlock()
        persist(job)
        LCUtils.zcLog("[ZC] download engine chunked total=\(total) chunks=\(count)")
    }

    /// Single-stream remainder for range-ignoring servers:
    /// a plain GET whose body appends after the bytes
    /// already written, skipping them client-side when
    /// the server will not seek. Only used when a 200
    /// body ended early; the common 200 path completes
    /// in the probe.
    private func streamRemainder(job: Job, url: URL) async throws {
        var attempt = 0
        while !job.isComplete {
            if job.isCancelled { throw CancellationError() }
            attempt += 1
            guard attempt <= Self.chunkAttempts else { throw ZCDownloadError.stalledOut }
            let have = job.downloadedBytes
            do {
                try await streamPlain(job: job, url: url, skip: have)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if job.isCancelled { throw CancellationError() }
                if attempt == Self.chunkAttempts { throw error }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func runWorkers(_ job: Job) async throws {
        // Work-stealing queue: workers pull the next
        // incomplete chunk. Ramp: start at initialWorkers,
        // add one every 1.5s up to maxWorkers while work
        // remains and no stall just happened.
        let queue = ChunkQueue(job: job)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var workers = 0
            var lastStall = Date.distantPast
            func spawn() {
                workers += 1
                group.addTask { [weak self] in
                    guard let self else { return }
                    while let chunk = await queue.next() {
                        try Task.checkCancellation()
                        do {
                            try await self.downloadChunk(job: job, chunk: chunk)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            await queue.markStalled()
                            throw error
                        }
                    }
                }
            }
            for _ in 0..<Self.initialWorkers { spawn() }
            while workers < Self.maxWorkers {
                if job.isCancelled { break }
                try await Task.sleep(for: .seconds(1.5))
                if await queue.isDrained { break }
                if await queue.stalledRecently {
                    lastStall = Date()
                }
                if Date().timeIntervalSince(lastStall) > 3 {
                    spawn()
                    LCUtils.zcLog("[ZC] download engine ramp workers=\(workers)")
                }
            }
            try await group.waitForAll()
        }
    }

    /// Downloads one chunk with stall watchdog + resume
    /// retries. Bytes append to the chunk file; a retry
    /// asks only for the remainder.
    private func downloadChunk(job: Job, chunk: Int) async throws {
        guard let url = job.finalURL ?? URL(string: job.record.url) else { throw ZCDownloadError.badResponse }
        var attempt = 0
        while true {
            if job.isCancelled { throw CancellationError() }
            job.lock.lock()
            let have = job.chunkBytes[chunk]
            let range = job.chunkRange(chunk)
            let inBackground = job.backgroundChunks.contains(chunk)
            job.lock.unlock()
            if have >= range.end - range.start + 1 { return }
            if inBackground { return } // background session owns it now
            ensureStorage(job)
            attempt += 1
            do {
                _ = try await streamChunk(
                    job: job, url: url, chunk: chunk,
                    from: range.start + have, to: range.end, probing: false
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The cut connection cancel() made
                // is not a stall to retry (.113).
                if job.isCancelled { throw CancellationError() }
                guard attempt < Self.chunkAttempts else { throw error }
                LCUtils.zcLog("[ZC] download engine chunk \(chunk) retry \(attempt + 1): \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(Double(min(attempt, 5))))
            }
        }
    }

    /// Streams one Range response into a chunk file.
    /// Returns (status, finalURL, total, bytesWrittenThisCall).
    /// A stall (no byte for stallSeconds) cancels the
    /// stream and throws, leaving written bytes in place.
    private func streamChunk(
        job: Job, url: URL, chunk: Int, from: Int64, to: Int64, probing: Bool
    ) async throws -> (Int, URL, Int64, Int64) {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 60
        applyCachePolicy(&request, job: job)

        let state = StreamState()
        let delegate = StreamDelegate(state: state, onResponse: { [weak self] status, total, finalURL in
            // The response head already names the
            // total (Content-Range / length): publish
            // it now so probe progress is a real
            // percentage from the first byte, not 0%
            // until the first chunk completes (.113).
            guard self != nil, probing, total > 0,
                  status == 200 || status == 206 else { return }
            job.lock.lock()
            if job.total < 0 { job.total = total }
            if job.finalURL == nil { job.finalURL = finalURL }
            job.lock.unlock()
        }) { [weak self] data in
            guard let self else { return }
            self.appendChunkData(job: job, chunk: chunk, data: data, state: state)
        }
        if probing {
            // A probe interrupted last time may have left
            // a partial chunk 0; the probe starts at 0.
            truncateChunk(job: job, chunk: 0, to: 0)
        }
        let session = URLSession(configuration: foregroundSession.configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        state.task = task
        job.lock.lock()
        job.foregroundTasks[chunk] = task
        job.lock.unlock()
        defer {
            job.lock.lock()
            if job.foregroundTasks[chunk] === task {
                job.foregroundTasks[chunk] = nil
            }
            job.lock.unlock()
        }

        let watchdog = Task {
            while !state.isDone {
                try? await Task.sleep(for: .seconds(2))
                if state.secondsSinceByte > Self.stallSeconds {
                    LCUtils.zcLog("[ZC] download engine chunk \(chunk) stalled, cutting connection")
                    task.cancel()
                    return
                }
            }
        }
        defer {
            watchdog.cancel()
            session.finishTasksAndInvalidate()
        }

        task.resume()
        try await withTaskCancellationHandler {
            try await state.wait()
        } onCancel: {
            task.cancel()
        }

        // cancel()/discard() cut this connection:
        // that is a cancellation, never a stall
        // retry (.113). The detached worker task
        // itself is not cancelled, so check the
        // job flag, not Task cancellation.
        if job.isCancelled { throw CancellationError() }
        if let error = state.error {
            if (error as NSError).code == NSURLErrorCancelled {
                try Task.checkCancellation()
                throw ZCDownloadError.stalledOut
            }
            throw error
        }
        if let writeError = state.writeError {
            throw writeError
        }
        let status = state.status
        if (400...599).contains(status) {
            throw ZCDownloadError.http(status)
        }
        if !probing, status != 206 {
            // A chunk retry answered 200 means the server
            // stopped honoring ranges mid-download; the
            // bytes just written are the file's head, not
            // this chunk's range. Discard them.
            truncateChunk(job: job, chunk: chunk, to: from - job.chunkRange(chunk).start)
            throw ZCDownloadError.badResponse
        }
        return (status, state.finalURL ?? url, state.total, state.written)
    }

    /// Plain GET streaming for range-ignoring servers,
    /// skipping `skip` bytes already on disk.
    private func streamPlain(job: Job, url: URL, skip: Int64) async throws {
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 60
        applyCachePolicy(&request, job: job)
        let state = StreamState()
        var skipped: Int64 = 0
        let delegate = StreamDelegate(state: state) { [weak self] data in
            guard let self else { return }
            var slice = data
            if skipped < skip {
                let drop = min(Int64(slice.count), skip - skipped)
                skipped += drop
                slice = slice.dropFirst(Int(drop))
            }
            if !slice.isEmpty {
                self.appendChunkData(job: job, chunk: 0, data: slice, state: state)
            }
        }
        let session = URLSession(configuration: foregroundSession.configuration, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        state.task = task
        let watchdog = Task {
            while !state.isDone {
                try? await Task.sleep(for: .seconds(2))
                if state.secondsSinceByte > Self.stallSeconds {
                    task.cancel()
                    return
                }
            }
        }
        defer {
            watchdog.cancel()
            session.finishTasksAndInvalidate()
        }
        task.resume()
        try await withTaskCancellationHandler {
            try await state.wait()
        } onCancel: {
            task.cancel()
        }
        if job.isCancelled { throw CancellationError() }
        if let error = state.error {
            if (error as NSError).code == NSURLErrorCancelled {
                try Task.checkCancellation()
                throw ZCDownloadError.stalledOut
            }
            throw error
        }
        if let writeError = state.writeError {
            throw writeError
        }
        if (400...599).contains(state.status) {
            throw ZCDownloadError.http(state.status)
        }
    }

    private func appendChunkData(job: Job, chunk: Int, data: Data, state: StreamState) {
        // Cap the write at the chunk's remaining size
        // (chunked mode): a background task and a
        // foreground stream can overlap for a beat at
        // handoff, and neither may write past the
        // chunk's end. The lock makes write+count one
        // step per chunk. Bytes are counted only
        // after they are on disk: a swallowed write
        // failure used to advance the byte table
        // anyway, so the merge later died on a
        // missing chunk-0.part (FluxGo 1.4.17).
        job.lock.lock()
        // Cancelled/discarded (.113): drop the
        // bytes. Writing them would resurrect a
        // discarded job's folder (createDirectory
        // below) and keep a zombie download alive;
        // a pause resume simply re-asks for this
        // remainder, since the byte table never
        // advanced past it.
        if job.cancelled {
            job.lock.unlock()
            return
        }
        var slice = data
        if job.total > 0, chunk < job.chunkBytes.count {
            let range = job.chunkRange(chunk)
            let remaining = (range.end - range.start + 1) - job.chunkBytes[chunk]
            if remaining <= 0 {
                job.lock.unlock()
                return
            }
            if Int64(slice.count) > remaining {
                slice = slice.prefix(Int(remaining))
            }
        }
        let file = job.chunkFile(chunk)
        let offset: Int64
        if chunk < job.chunkBytes.count {
            offset = job.chunkBytes[chunk]
        } else {
            // Probe phase (no byte table yet): append
            // at the file's current end.
            offset = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? 0
        }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: job.directory, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: file.path) {
                fm.createFile(atPath: file.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: slice)
            try handle.truncate(atOffset: UInt64(offset + Int64(slice.count)))
        } catch {
            job.lock.unlock()
            LCUtils.zcLog("[ZC] download engine chunk \(chunk) write failed: \(error.localizedDescription) url=\(job.record.url)")
            state.noteWriteError(error)
            return
        }
        if chunk < job.chunkBytes.count {
            job.chunkBytes[chunk] = offset + Int64(slice.count)
        } else {
            // Probe phase (.113): count the bytes
            // so progress moves before the chunk
            // table exists.
            job.probeBytes = offset + Int64(slice.count)
        }
        job.lock.unlock()
        reportProgress(job)
    }

    private func truncateChunk(job: Job, chunk: Int, to bytes: Int64) {
        ensureStorage(job)
        let file = job.chunkFile(chunk)
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            try? handle.truncate(atOffset: UInt64(max(0, bytes)))
            try? handle.close()
        }
        job.lock.lock()
        if chunk < job.chunkBytes.count {
            job.chunkBytes[chunk] = max(0, bytes)
        } else if chunk == 0 {
            job.probeBytes = max(0, bytes)
        }
        job.lock.unlock()
        persist(job)
    }

    // MARK: Completion

    /// Merges and completes the job when every chunk
    /// is verifiably on disk. Returns false when the
    /// disk disagrees with the byte table (missing
    /// or short chunk file): the table has been
    /// corrected from the files and the caller
    /// re-downloads the gap instead of failing.
    @discardableResult
    private func finishJob(_ job: Job) -> Bool {
        // Cancelled/discarded (.113): never merge
        // into a destination the caller already
        // deleted (the merge recreates its folder)
        // and never report success for it. Chunks
        // stay on disk; a later download() clears
        // the flag and finishes from them.
        if job.isCancelled {
            persist(job)
            return true
        }
        ensureStorage(job)
        reconcileChunkBytesFromDisk(job)
        guard job.isComplete else {
            persist(job)
            LCUtils.zcLog("[ZC] download engine finish check: chunks incomplete on disk, redownloading url=\(job.record.url) bytes=\(job.downloadedBytes)/\(job.total)")
            job.lock.lock()
            let waiting = !job.continuations.isEmpty
            let runningNow = job.running
            job.lock.unlock()
            if waiting && !runningNow {
                startWorkers(job)
            }
            return false
        }
        job.lock.lock()
        if job.finished {
            job.lock.unlock()
            return true
        }
        job.finished = true
        let continuations = job.continuations
        job.continuations = []
        job.lock.unlock()

        do {
            try merge(job)
            persist(job)
            reportProgress(job, force: true)
            job.lock.lock()
            job.onProgress = nil
            job.lock.unlock()
            LCUtils.zcLog("[ZC] download engine finished url=\(job.record.url) bytes=\(job.total)")
            continuations.forEach { $0.resume() }
            // The folder goes with the chunks
            // (2.0.0.53): the in-memory job stays
            // finished so a repeated request this
            // process returns at once, and the merged
            // file is the durable result. Keeping the
            // record on disk only piled up hash
            // folders in ZCEngine.
            try? FileManager.default.removeItem(at: job.directory)
            return true
        } catch {
            job.lock.lock()
            job.finished = false
            job.lock.unlock()
            if case ZCDownloadError.chunkMissing = error {
                // A chunk vanished between the disk
                // check and the merge: correct the
                // table and let the caller retry.
                job.lock.lock()
                job.continuations = continuations
                job.lock.unlock()
                reconcileChunkBytesFromDisk(job)
                persist(job)
                LCUtils.zcLog("[ZC] download engine merge hit missing chunk, redownloading url=\(job.record.url)")
                return false
            }
            continuations.forEach { $0.resume(throwing: error) }
            return true
        }
    }

    private func merge(_ job: Job) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: job.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = job.destination.appendingPathExtension("zcengine-tmp")
        try? fm.removeItem(at: temp)
        fm.createFile(atPath: temp.path, contents: nil)
        let out = try FileHandle(forWritingTo: temp)
        defer { try? out.close() }
        for index in 0..<job.chunkCount {
            let file = job.chunkFile(index)
            let size = (try? fm.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? -1
            let range = job.chunkRange(index)
            guard size >= range.end - range.start + 1 else {
                throw ZCDownloadError.chunkMissing(index)
            }
            let data = try Data(contentsOf: file)
            // Only the chunk's own bytes merge
            // (2.0.0.53): a file longer than its
            // range is a stale tail, never payload.
            try out.write(contentsOf: data.prefix(Int(range.end - range.start + 1)))
        }
        try out.close()
        if fm.fileExists(atPath: job.destination.path) {
            _ = try fm.replaceItemAt(job.destination, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: job.destination)
        }
    }

    private func failJob(_ job: Job, error: Error) {
        persist(job)
        job.lock.lock()
        let continuations = job.continuations
        job.continuations = []
        job.onProgress = nil
        let cancelled = job.cancelled
        job.lock.unlock()
        if cancelled {
            continuations.forEach { $0.resume(throwing: CancellationError()) }
            return
        }
        LCUtils.zcLog("[ZC] download engine failed url=\(job.record.url): \(error.localizedDescription)")
        continuations.forEach { $0.resume(throwing: error) }
    }

    private func cancel(_ job: Job) {
        job.lock.lock()
        job.cancelled = true
        job.onProgress = nil
        let continuations = job.continuations
        job.continuations = []
        let foreground = Array(job.foregroundTasks.values)
        job.foregroundTasks = [:]
        job.backgroundChunks = []
        job.backgroundTaskBytes = [:]
        job.lock.unlock()
        foreground.forEach { $0.cancel() }
        persist(job)
        if backgroundSessionCreated {
            backgroundSession.getAllTasks { tasks in
                for task in tasks where task.taskDescription?.hasPrefix(job.record.id) == true {
                    task.cancel()
                }
            }
        }
        LCUtils.zcLog("[ZC] download engine cancelled url=\(job.record.url) resumeBytes=\(job.downloadedBytes)")
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    // MARK: Background handoff

    /// Every backgrounding signal lands here (scene and
    /// app level; the second call is a no-op). Runs under
    /// a background-task assertion so suspension cannot
    /// cut the handoff midway (SourceBox 1.0.33).
    private func handOffToBackground() {
        var assertion = UIBackgroundTaskIdentifier.invalid
        assertion = UIApplication.shared.beginBackgroundTask(withName: "zc-download-handoff") {
            if assertion != .invalid {
                UIApplication.shared.endBackgroundTask(assertion)
                assertion = .invalid
            }
        }
        defer {
            if assertion != .invalid {
                UIApplication.shared.endBackgroundTask(assertion)
            }
        }

        lock.lock()
        let active = jobs.values.filter { !$0.finished && !$0.isCancelled }
        lock.unlock()
        for job in active {
            job.lock.lock()
            let hasContinuation = !job.continuations.isEmpty
            job.lock.unlock()
            // A range-ignoring job can't ride the
            // background session's ranged tasks
            // (2.0.0.53); it resumes as one stream
            // when the app returns.
            guard hasContinuation, job.total > 0, !job.singleStream else { continue }
            persist(job)
            var handed = 0
            for index in 0..<job.chunkCount {
                job.lock.lock()
                let have = job.chunkBytes[index]
                let range = job.chunkRange(index)
                let already = job.backgroundChunks.contains(index)
                job.lock.unlock()
                guard have < range.end - range.start + 1, !already else { continue }
                makeBackgroundTask(job: job, chunk: index, from: range.start + have, to: range.end)
                handed += 1
            }
            if handed > 0 {
                // Cut the foreground streams for the
                // chunks just handed off, so a chunk is
                // never written by two connections.
                job.lock.lock()
                let cut = job.foregroundTasks.filter { job.backgroundChunks.contains($0.key) }
                for key in cut.keys { job.foregroundTasks[key] = nil }
                job.lock.unlock()
                cut.values.forEach { $0.cancel() }
                LCUtils.zcLog("[ZC] download engine bg handoff chunks=\(handed) url=\(job.record.url)")
            }
        }
    }

    private func makeBackgroundTask(job: Job, chunk: Int, from: Int64, to: Int64) {
        guard let url = job.finalURL ?? URL(string: job.record.url) else { return }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        applyCachePolicy(&request, job: job)
        let task = backgroundSession.downloadTask(with: request)
        task.taskDescription = "\(job.record.id)|\(chunk)"
        job.lock.lock()
        job.backgroundChunks.insert(chunk)
        job.backgroundTaskBytes[task.taskIdentifier] = 0
        job.lock.unlock()
        task.resume()
    }

    /// Foreground return: chunks the background session
    /// is not carrying go back to foreground workers.
    private func resumeForeground() {
        lock.lock()
        let active = jobs.values.filter { !$0.finished && !$0.isCancelled }
        lock.unlock()
        for job in active {
            job.lock.lock()
            let waiting = !job.continuations.isEmpty
            job.lock.unlock()
            if waiting {
                startWorkers(job)
            }
        }
        reconcile()
    }

    // MARK: Stream plumbing

    private final class StreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var _written: Int64 = 0
        private var _lastByteAt = Date()
        private var _done = false
        private var _status = 0
        private var _total: Int64 = -1
        private var _finalURL: URL?
        private var _error: Error?
        private var _writeError: Error?
        private var continuation: CheckedContinuation<Void, Error>?
        var task: URLSessionDataTask?

        var written: Int64 { lock.lock(); defer { lock.unlock() }; return _written }
        var status: Int { lock.lock(); defer { lock.unlock() }; return _status }
        var total: Int64 { lock.lock(); defer { lock.unlock() }; return _total }
        var finalURL: URL? { lock.lock(); defer { lock.unlock() }; return _finalURL }
        var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
        var writeError: Error? { lock.lock(); defer { lock.unlock() }; return _writeError }

        func noteWriteError(_ error: Error) {
            lock.lock()
            if _writeError == nil { _writeError = error }
            lock.unlock()
        }
        var isDone: Bool { lock.lock(); defer { lock.unlock() }; return _done }
        var secondsSinceByte: TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            return Date().timeIntervalSince(_lastByteAt)
        }

        func note(bytes: Int64) {
            lock.lock()
            _written += bytes
            _lastByteAt = Date()
            lock.unlock()
        }

        func noteResponse(status: Int, total: Int64, finalURL: URL?) {
            lock.lock()
            _status = status
            _total = total
            _finalURL = finalURL
            _lastByteAt = Date()
            lock.unlock()
        }

        func wait() async throws {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if _done {
                    lock.unlock()
                    continuation.resume()
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func finish(error: Error?) {
            lock.lock()
            _done = true
            _error = error
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume()
        }
    }

    private final class StreamDelegate: NSObject, URLSessionDataDelegate {
        private let state: StreamState
        private let onResponse: ((Int, Int64, URL?) -> Void)?
        private let onData: (Data) -> Void

        init(state: StreamState,
             onResponse: ((Int, Int64, URL?) -> Void)? = nil,
             onData: @escaping (Data) -> Void) {
            self.state = state
            self.onResponse = onResponse
            self.onData = onData
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            var total: Int64 = -1
            if let range = http?.value(forHTTPHeaderField: "Content-Range"),
               let slash = range.lastIndex(of: "/") {
                total = Int64(range[range.index(after: slash)...]) ?? -1
            } else if response.expectedContentLength > 0 {
                total = response.expectedContentLength
            }
            state.noteResponse(status: http?.statusCode ?? 0, total: total, finalURL: response.url)
            onResponse?(http?.statusCode ?? 0, total, response.url)
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            state.note(bytes: Int64(data.count))
            onData(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            state.finish(error: error)
        }
    }

    private actor ChunkQueue {
        private let job: Job
        private var nextIndex = 0
        private var lastStall = Date.distantPast

        init(job: Job) {
            self.job = job
        }

        func next() -> Int? {
            if job.isCancelled { return nil }
            while nextIndex < job.chunkCount {
                let index = nextIndex
                nextIndex += 1
                job.lock.lock()
                let have = job.chunkBytes[index]
                let range = job.chunkRange(index)
                let inBackground = job.backgroundChunks.contains(index)
                job.lock.unlock()
                if have < range.end - range.start + 1, !inBackground {
                    return index
                }
            }
            return nil
        }

        var isDrained: Bool {
            nextIndex >= job.chunkCount
        }

        func markStalled() {
            lastStall = Date()
        }

        var stalledRecently: Bool {
            Date().timeIntervalSince(lastStall) < 3
        }
    }
}

// MARK: - Background session delegate

extension ZCDownloadEngine: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let (job, chunk) = jobAndChunk(for: downloadTask), !job.isCancelled else { return }
        job.lock.lock()
        let previous = job.backgroundTaskBytes[downloadTask.taskIdentifier] ?? 0
        job.backgroundTaskBytes[downloadTask.taskIdentifier] = totalBytesWritten
        job.lock.unlock()
        if totalBytesWritten > previous {
            // Background bytes count toward progress but
            // land in the chunk file only on finish.
            job.lock.lock()
            let inFlight = job.backgroundTaskBytes.values.reduce(0, +)
            job.lock.unlock()
            let bytes = job.downloadedBytes + inFlight
            job.lock.lock()
            let progress = job.meter.report(bytes: bytes, total: job.total)
            let callback = job.onProgress
            job.lock.unlock()
            if let progress, let callback {
                Task { @MainActor in callback(progress) }
            }
        }
        _ = chunk
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (job, chunk) = jobAndChunk(for: downloadTask), !job.isCancelled else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        job.lock.lock()
        job.backgroundChunks.remove(chunk)
        job.backgroundTaskBytes[downloadTask.taskIdentifier] = nil
        let have = job.chunkBytes[chunk]
        let range = job.chunkRange(chunk)
        job.lock.unlock()

        guard status == 206 else {
            // Range refused in the background: leave the
            // chunk to foreground workers.
            LCUtils.zcLog("[ZC] download engine bg chunk \(chunk) status=\(status), foreground will retry")
            resumeForeground()
            return
        }
        // The downloaded file is the chunk remainder:
        // append it to the chunk file.
        if let data = try? Data(contentsOf: location) {
            let expected = (range.end - range.start + 1) - have
            if Int64(data.count) == expected {
                appendChunkData(job: job, chunk: chunk, data: data, state: StreamState())
                persist(job)
                LCUtils.zcLog("[ZC] download engine bg chunk \(chunk) landed")
            } else {
                LCUtils.zcLog("[ZC] download engine bg chunk \(chunk) size \(data.count) != \(expected), foreground will retry")
            }
        }
        reconcileChunkBytesFromDisk(job)
        if job.isComplete {
            if !finishJob(job) {
                resumeForeground()
            }
        } else {
            resumeForeground()
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let downloadTask = task as? URLSessionDownloadTask,
              let (job, chunk) = jobAndChunk(for: downloadTask) else { return }
        if let error {
            job.lock.lock()
            job.backgroundChunks.remove(chunk)
            job.backgroundTaskBytes[task.taskIdentifier] = nil
            job.lock.unlock()
            LCUtils.zcLog("[ZC] download engine bg chunk \(chunk) failed: \(error.localizedDescription)")
            resumeForeground()
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let completion = backgroundCompletion
        backgroundCompletion = nil
        lock.unlock()
        DispatchQueue.main.async {
            completion?()
        }
    }

    private func jobAndChunk(for task: URLSessionDownloadTask) -> (Job, Int)? {
        guard let description = task.taskDescription else { return nil }
        let parts = description.split(separator: "|")
        guard parts.count == 2, let chunk = Int(parts[1]) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let job = jobs[String(parts[0])] else { return nil }
        return (job, chunk)
    }
}
