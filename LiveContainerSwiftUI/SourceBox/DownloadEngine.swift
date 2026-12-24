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


/// The built-in box's download queue (2.0.0.102):
/// jobs, queueing, pause/resume/cancel, progress and
/// install dispatch live here, but every byte moves
/// through zContainer's one global download core,
/// ZCDownloadEngine (DownCore) — the box's own
/// segmented engine, session pool, probe and
/// background session are gone, one core for the
/// whole host. The core resumes its chunks across
/// pause and relaunch, ramps its connections, and
/// hands off to its background session when the app
/// backgrounds; GitHub mirror candidates remain as
/// sequential fallbacks when a route fails. The
/// standalone SourceBox app keeps its own engine;
/// this file is the embedded path only.
///
/// @MainActor (.113): every caller already lives
/// on the main actor (views, DispatchCoordinator,
/// ZCSourceBoxState), but the class itself was
/// not isolated, so start()/finalize()/fail()
/// ran on the cooperative pool and mutated the
/// @Published jobs/progress arrays off-main
/// while SwiftUI read them on-main — dropped/
/// coalesced view updates and a data race on
/// the jobs array, which read as the embedded
/// box being slow and progress sitting at 0%.
/// SourceStore and DispatchCoordinator were
/// already @MainActor; this was the odd one out.
@MainActor
final class DownloadEngine: NSObject, ObservableObject {
    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var progress: [UUID: Double] = [:]
    @Published private(set) var speeds: [UUID: Double] = [:]
    /// Jobs still connecting before the core's first
    /// progress lands. Set synchronously at enqueue so
    /// the tapped capsule flips to 连接中… in the same
    /// turn, never lingering on 更新/安装.
    @Published private(set) var preparingJobIDs: Set<UUID> = []
    /// Transient in-progress status shown on the
    /// download card (mirror fallback), so a
    /// stuck-looking 0% always explains itself.
    @Published private(set) var statusNotes: [UUID: String] = [:]

    var onJobCompleted: ((DownloadJob) -> Void)?

    /// Simultaneous downloads (1.0.69: 2 → 5, Jonny 20:38 CST).
    private let maxConcurrentJobs = 5
    private var activeJobIDs: Set<UUID> = []
    /// The core transfer task per running job; pause
    /// and cancel cancel it, and the core keeps its
    /// chunks on disk for the resume.
    private var transferTasks: [UUID: Task<Void, Never>] = [:]
    /// Which start a job's transfer belongs to, so a
    /// cancelled start's cleanup never clears the
    /// resume that replaced it.
    private var transferTokens: [UUID: UUID] = [:]
    /// Last byte count the core reported per job, for
    /// the download card's written/total readout.
    private var lastBytes: [UUID: Int64] = [:]
    /// Jobs whose first core progress already landed
    /// in ZCSS.log (.113), so a stuck-at-0% report
    /// can be told apart from a moving download
    /// without logging every report.
    private var loggedFirstProgress: Set<UUID> = []

    override init() {
        super.init()
        loadJobs()
        // A job that was downloading when the process
        // went away resumes through the core's chunks
        // (2.0.0.102); a background-finished one
        // returns at once from the core. Queued jobs
        // pump as slots allow.
        var requeued = false
        for index in jobs.indices where jobs[index].state == .downloading {
            jobs[index].state = .queued
            requeued = true
        }
        if requeued { saveJobs() }
        if jobs.contains(where: { $0.state == .queued }) {
            pumpQueue()
        }
        log(nil, "embedded queue ready jobs=\(jobs.count) core=ZCDownloadEngine")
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

    private var jobsFile: URL {
        downloadsRoot.appending(path: "jobs.json", directoryHint: .notDirectory)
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
        LCUtils.zcLog("[ZC] sourcebox download pause app=\(job.appName)")
        // Cancelling the transfer leaves the core's
        // chunks on disk; resume asks the core for the
        // same URL and destination and continues them.
        // The core now stops its workers on cancel
        // (.113) instead of retrying behind the pause.
        transferTasks[job.id]?.cancel()
        transferTasks[job.id] = nil
        transferTokens[job.id] = nil
        activeJobIDs.remove(job.id)
        preparingJobIDs.remove(job.id)
        speeds[job.id] = nil
        statusNotes[job.id] = nil
        update(job.id) { $0.state = .paused }
        saveJobs()
        pumpQueue()
    }

    func resume(_ job: DownloadJob) {
        preparingJobIDs.insert(job.id)
        update(job.id) { $0.state = .queued; $0.errorMessage = nil }
        saveJobs()
        pumpQueue()
    }

    /// Forgets a job completely: the transfer dies,
    /// the core forgets its chunks for the destination
    /// (discard, not just folder deletion — a zombie
    /// core job would fail the next download of the
    /// same destination), and the job folder goes.
    private func discardJob(_ job: DownloadJob) {
        // Cancel the transfer first so the core
        // marks its job cancelled and stops its
        // workers (.113), then discard its chunks:
        // no zombie download, no late progress, no
        // merge recreating this folder afterwards.
        transferTasks[job.id]?.cancel()
        transferTasks[job.id] = nil
        transferTokens[job.id] = nil
        ZCDownloadEngine.shared.discard(destination: finalFileURL(job))
        activeJobIDs.remove(job.id)
        try? FileManager.default.removeItem(at: jobDirectory(job.id))
        jobs.removeAll { $0.id == job.id }
        progress[job.id] = nil
        speeds[job.id] = nil
        lastBytes[job.id] = nil
        preparingJobIDs.remove(job.id)
        statusNotes[job.id] = nil
        loggedFirstProgress.remove(job.id)
        saveJobs()
    }

    func cancel(_ job: DownloadJob) {
        LCUtils.zcLog("[ZC] sourcebox download cancel app=\(job.appName) state=\(job.state.rawValue)")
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
            transferTasks[sibling.id]?.cancel()
            transferTasks[sibling.id] = nil
            transferTokens[sibling.id] = nil
            ZCDownloadEngine.shared.discard(destination: finalFileURL(sibling))
            activeJobIDs.remove(sibling.id)
            try? FileManager.default.removeItem(at: jobDirectory(sibling.id))
            progress[sibling.id] = nil
            speeds[sibling.id] = nil
            lastBytes[sibling.id] = nil
            preparingJobIDs.remove(sibling.id)
            statusNotes[sibling.id] = nil
            loggedFirstProgress.remove(sibling.id)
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
        if let bytes = lastBytes[job.id] { return bytes }
        if job.totalBytes > 0, let fraction = progress[job.id] {
            return Int64(fraction * Double(job.totalBytes))
        }
        return 0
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

    private func pumpQueue() {
        for job in jobs.reversed() where job.state == .queued {
            guard activeJobIDs.count < maxConcurrentJobs else { return }
            activeJobIDs.insert(job.id)
            update(job.id) { $0.state = .downloading }
            transferTasks[job.id] = Task { await start(jobID: job.id) }
        }
    }


    // MARK: Transfer through the global core

    /// Runs one job through ZCDownloadEngine: the
    /// recorded candidate first (its chunks resume),
    /// then the direct route and GitHub mirrors in
    /// order when a route fails. Pause and cancel
    /// cancel the task; the core keeps its chunks.
    private func start(jobID: UUID) async {
        let token = UUID()
        transferTokens[jobID] = token
        defer {
            if transferTokens[jobID] == token {
                transferTokens[jobID] = nil
                transferTasks[jobID] = nil
            }
        }
        guard let job = jobs.first(where: { $0.id == jobID }), let url = job.url else {
            fail(jobID, message: "下载地址无效")
            return
        }
        try? FileManager.default.createDirectory(
            at: jobDirectory(jobID), withIntermediateDirectories: true)
        cleanLegacyTransferFiles(jobID: jobID)
        let destination = finalFileURL(job)
        let candidates = candidateURLs(for: url)
        var order: [Int] = []
        if let recorded = job.candidateIndex, candidates.indices.contains(recorded) {
            order.append(recorded)
        }
        for index in candidates.indices where !order.contains(index) {
            order.append(index)
        }
        var lastError: Error?
        for (attempt, index) in order.enumerated() {
            if Task.isCancelled { return }
            guard jobs.first(where: { $0.id == jobID })?.state == .downloading else {
                return
            }
            if attempt > 0 {
                statusNotes[jobID] = "直连失败，正在切换镜像线路…"
                log(jobID, "core route failed, trying candidate \(index)")
            }
            LCUtils.zcLog("[ZC] sourcebox download start app=\(job.appName) candidate=\(index)/\(candidates.count) url=\(candidates[index].absoluteString)")
            update(jobID) { $0.candidateIndex = index }
            do {
                try await ZCDownloadEngine.shared.download(
                    from: candidates[index], to: destination
                ) { [weak self] report in
                    guard let self,
                          let job = self.jobs.first(where: { $0.id == jobID }),
                          job.state == .downloading else {
                        // Cancelled/paused/deleted job
                        // (.113): a late report must not
                        // re-populate its progress entry
                        // and invalidate every box page
                        // four times a second — that
                        // churn is what froze the 更新
                        // page with a ghost frame after
                        // cancelling on the 下载 page.
                        return
                    }
                    if self.preparingJobIDs.contains(jobID) {
                        self.preparingJobIDs.remove(jobID)
                    }
                    self.lastBytes[jobID] = report.bytesWritten
                    if !self.loggedFirstProgress.contains(jobID), report.bytesWritten > 0 {
                        self.loggedFirstProgress.insert(jobID)
                        LCUtils.zcLog("[ZC] sourcebox download first progress app=\(job.appName) bytes=\(report.bytesWritten) total=\(report.totalBytes) candidate=\(index)")
                    }
                    // Fraction from the core total, or
                    // from the catalog size while the
                    // core total is still unknown
                    // (.113): the capsule used to sit
                    // at a bare 0% for the whole probe.
                    let fraction: Double?
                    if report.totalBytes > 0 {
                        fraction = report.fraction
                        if job.totalBytes != report.totalBytes {
                            self.update(jobID) { $0.totalBytes = report.totalBytes }
                        }
                    } else if job.totalBytes > 0, report.bytesWritten > 0 {
                        fraction = min(1, Double(report.bytesWritten) / Double(job.totalBytes))
                    } else {
                        fraction = nil
                    }
                    // Publish only real movement
                    // (.113): every @Published write
                    // invalidates all four always-
                    // alive pages, so identical
                    // progress/speed writes were pure
                    // main-thread churn.
                    if let fraction,
                       abs((self.progress[jobID] ?? -1) - fraction) >= 0.001 {
                        self.progress[jobID] = fraction
                    }
                    let speed: Double? = report.speed > 0 ? report.speed : nil
                    if self.speeds[jobID] != speed {
                        self.speeds[jobID] = speed
                    }
                }
                guard jobs.first(where: { $0.id == jobID })?.state == .downloading else {
                    return
                }
                log(jobID, "core download finished candidate=\(index)")
                finalize(jobID: jobID)
                return
            } catch is CancellationError {
                log(jobID, "core download cancelled, chunks kept for resume")
                return
            } catch {
                lastError = error
                log(jobID, "core candidate \(index) failed: \(error.localizedDescription)")
            }
        }
        fail(jobID, message: Self.failureMessage(lastError))
    }

    /// The user-facing failure for a core error: HTTP
    /// statuses keep the box's wording, the rest the
    /// error's own description.
    private static func failureMessage(_ error: Error?) -> String {
        if let downloadError = error as? ZCDownloadError,
           case .http(let status) = downloadError {
            return httpErrorMessage(status)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotConnectToHost, .dnsLookupFailed:
                return "无法连接下载服务器，请检查网络后重试"
            default:
                break
            }
        }
        return error?.localizedDescription ?? "下载失败"
    }

    /// One-time cleanup of the box engine's own
    /// transfer files (2.0.0.102): a part file and
    /// segment map from before the global core cannot
    /// resume into it, so they go and the core starts
    /// its chunks; every later pause resumes through
    /// the core. A finished final file is untouched.
    private func cleanLegacyTransferFiles(jobID: UUID) {
        let fm = FileManager.default
        var removed = false
        for name in ["app.ipa.part", "segments.json"] {
            let file = jobDirectory(jobID).appending(path: name, directoryHint: .notDirectory)
            if fm.fileExists(atPath: file.path) {
                try? fm.removeItem(at: file)
                removed = true
            }
        }
        if removed {
            log(jobID, "legacy box-engine transfer files removed, global core starts fresh")
        }
    }

    /// The core landed the file: settle the job,
    /// learn a link job's identity from the IPA, and
    /// dispatch the install exactly as before.
    private func finalize(jobID: UUID) {
        // Only a still-downloading job settles
        // (.113): a pause/cancel that landed while
        // the core was finishing must not flip
        // back to completed and dispatch.
        guard let job = jobs.first(where: { $0.id == jobID }),
              job.state == .downloading else { return }
        let final = finalFileURL(job)
        let size = (try? FileManager.default.attributesOfItem(atPath: final.path))?[.size] as? NSNumber
        guard let size, size.int64Value > 0 else {
            fail(jobID, message: "文件完整性校验失败")
            return
        }
        activeJobIDs.remove(jobID)
        update(jobID) {
            $0.state = .completed
            $0.totalBytes = size.int64Value
            $0.finishedAt = Date()
            $0.errorMessage = nil
        }
        progress[jobID] = 1
        speeds[jobID] = nil
        lastBytes[jobID] = size.int64Value
        preparingJobIDs.remove(jobID)
        statusNotes[jobID] = nil
        loggedFirstProgress.remove(jobID)
        applyIPAIdentity(jobID: jobID)
        saveJobs()
        if let done = jobs.first(where: { $0.id == jobID }), done.dispatchState != .succeeded {
            onJobCompleted?(done)
        }
        pumpQueue()
    }

    private func fail(_ jobID: UUID, message: String) {
        // A paused/cancelled job keeps its state
        // (.113): a late core error must not
        // overwrite the pause the user just made.
        guard let job = jobs.first(where: { $0.id == jobID }),
              job.state == .downloading || job.state == .queued else { return }
        log(jobID, "job failed: \(message)")
        LCUtils.zcLog("[ZC] sourcebox download failed app=\(job.appName): \(message)")
        statusNotes[jobID] = nil
        preparingJobIDs.remove(jobID)
        activeJobIDs.remove(jobID)
        speeds[jobID] = nil
        loggedFirstProgress.remove(jobID)
        update(jobID) { $0.state = .failed; $0.errorMessage = message }
        saveJobs()
        pumpQueue()
    }

    // MARK: Background handoff

    /// The global core hands its own chunks to its
    /// background session when the app backgrounds
    /// (2.0.0.102); the box has no handoff of its
    /// own left to run. Kept as the entry's call
    /// site, logging the route for diagnosis.
    func handleAppBackground() {
        log(nil, "background: global core owns the handoff")
    }

    /// Foreground return: queued jobs pump again; a
    /// downloading job's core transfer either kept
    /// running in the background or resumes its
    /// chunks on the next start.
    func resumeAfterForeground() {
        for job in jobs where job.state == .downloading && transferTasks[job.id] == nil {
            update(job.id) { $0.state = .queued }
            activeJobIDs.remove(job.id)
        }
        pumpQueue()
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
        // Downloading/queued jobs keep their state: init
        // requeues them and the global core resumes its chunks.
        jobs = decoded.filter { keptIDs.contains($0.id) }
        for job in jobs where job.state == .completed {
            progress[job.id] = 1
        }
        for job in jobs where job.state == .downloading || job.state == .queued {
            preparingJobIDs.insert(job.id)
        }
        if jobs.count != decoded.count { saveJobs() }
    }

}
