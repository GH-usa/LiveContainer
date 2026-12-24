import Foundation

/// Download-task wrapper reporting progress; used for source fetches so
/// multi-MB store payloads transfer in bulk with a visible progress value.
/// Each download owns its session (delegate = self) so completion handling
/// is exact: a 304 or other body-less success finishes through
/// didCompleteWithError(nil) without didFinishDownloadingTo on some iOS
/// versions, and must still resume — with an empty file — instead of
/// hanging until the refresh deadline.
private final class SourceDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var onProgress: ((Double) -> Void)?
    private var lastPublished = -1.0
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private let lock = NSLock()

    func download(request: URLRequest, onProgress: @escaping (Double) -> Void) async throws -> (URL, URLResponse) {
        self.onProgress = onProgress
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = session
        // Cancellation must reach the URLSession task, otherwise a refresh
        // timeout cannot actually stop a stalled transfer.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let task = session.downloadTask(with: request)
                self.task = task
                task.resume()
            }
        } onCancel: {
            task?.cancel()
        }
    }

    /// Resumes exactly once and tears the session down.
    private func finish(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return }
        session?.finishTasksAndInvalidate()
        session = nil
        task = nil
        pending.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        if fraction - lastPublished >= 0.05 {
            lastPublished = fraction
            onProgress?(fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temp file dies when this callback returns; move it out first.
        let moved = FileManager.default.temporaryDirectory.appending(path: "sourcebox-fetch-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: location, to: moved)
            if let response = downloadTask.response {
                finish(.success((moved, response)))
            } else {
                finish(.failure(URLError(.badServerResponse)))
            }
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        // Body-less success (304 Not Modified, 204): no file was delivered.
        // Hand back an empty file with the response so the caller can act
        // on the status code instead of hanging.
        guard let response = task.response else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        let empty = FileManager.default.temporaryDirectory.appending(path: "sourcebox-fetch-\(UUID().uuidString).json")
        do {
            try Data().write(to: empty)
            finish(.success((empty, response)))
        } catch {
            finish(.failure(error))
        }
    }
}

/// Display metadata for one source, persisted separately from the catalog
/// payload: cards show the real name/icon/count immediately on relaunch,
/// and a damaged payload cache never degrades the list to raw domains.
struct SourceMetadata: Codable, Sendable {
    var name: String
    var iconURL: String?
    var tintColor: String?
    var appCount: Int
    var lockedCount: Int
    var isStore: Bool
    var updatedAt: Date

    init(source: AltSource) {
        name = source.name
        iconURL = source.iconURL
        tintColor = source.tintColor
        appCount = source.apps.count
        lockedCount = source.lockedCount
        isStore = source.isStore
        updatedAt = Date()
    }
}

/// Outcome of adding one source link (bulk import reports these per link).
enum SourceImportOutcome: Equatable {
    case added
    case existing
    case invalid(String)

    var label: String {
        switch self {
        case .added: return "已添加"
        case .existing: return "已存在，已跳过"
        case .invalid(let reason): return "无效：\(reason)"
        }
    }
}

struct SourceImportResult: Identifiable {
    var id = UUID()
    var link: String
    var outcome: SourceImportOutcome
}

/// Extracts every http(s) link from free-form pasted text: one-per-line
/// lists, markdown, or links embedded in prose with CJK punctuation.
/// Results are normalized (GitHub blob → raw) and deduped.
enum SourceLinkExtractor {
    static func extract(_ text: String) -> [String] {
        let pattern = #"https?://[^\s<>"'`，。；：！？、【】「」『』《》]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsText = text as NSString
        var seen: Set<String> = []
        var links: [String] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            var candidate = nsText.substring(with: match.range)
            // Trim trailing punctuation that prose/markdown glues on.
            let trailing = CharacterSet(charactersIn: ".,;:!?)]}>")
            while let last = candidate.unicodeScalars.last, trailing.contains(last) {
                candidate.removeLast()
            }
            let normalized = SourceStore.normalizedSourceURLString(candidate)
            guard let url = URL(string: normalized),
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  url.host != nil else { continue }
            if seen.insert(normalized).inserted {
                links.append(normalized)
            }
        }
        return links
    }
}

/// Crash-safe JSON file persistence: write to a temp file in the same
/// directory, rotate the previous good file to a .bak sibling, then
/// rename over the main file. Loads validate and fall back to the .bak
/// (last-good) copy, so a crash mid-write can never corrupt state.
enum StateFiles {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let root = base.appending(path: "SourceBoxState", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func file(_ name: String) -> URL {
        root.appending(path: name, directoryHint: .notDirectory)
    }

    private static func backup(_ name: String) -> URL {
        root.appending(path: name + ".bak", directoryHint: .notDirectory)
    }

    static func write(_ data: Data, to name: String) {
        let fm = FileManager.default
        let main = file(name)
        let temp = root.appending(path: name + ".tmp-" + UUID().uuidString, directoryHint: .notDirectory)
        do {
            try data.write(to: temp, options: [])
            if let handle = try? FileHandle(forWritingTo: temp) {
                try? handle.synchronize()
                try? handle.close()
            }
            if fm.fileExists(atPath: main.path) {
                let bak = backup(name)
                try? fm.removeItem(at: bak)
                try? fm.copyItem(at: main, to: bak)
                _ = try fm.replaceItemAt(main, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: main)
            }
        } catch {
            try? fm.removeItem(at: temp)
        }
    }

    /// Main file first, then last-good backup; each candidate must pass
    /// the caller's validation before it is accepted.
    static func load(_ name: String, validate: (Data) -> Bool) -> Data? {
        for candidate in [file(name), backup(name)] {
            if let data = try? Data(contentsOf: candidate), !data.isEmpty, validate(data) {
                return data
            }
        }
        return nil
    }
}

/// Cold-start timing trail: proves where first paint waits (or no
/// longer waits). Lines land in Application Support/SourceBoxState/
/// coldstart.log (overwritten per launch) and the unified log.
enum ColdStartLog {
    private static let start = Date()
    private static var lines: [String] = []
    private static let lock = NSLock()

    static func mark(_ message: String) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let line = "t+\(ms)ms \(message)"
        lock.lock()
        lines.append(line)
        lock.unlock()
        NSLog("[SourceBoxColdStart] %@", line)
    }

    static func flush() {
        lock.lock()
        let snapshot = lines
        lock.unlock()
        try? snapshot.joined(separator: "\n").write(
            to: StateFiles.file("coldstart.log"), atomically: true, encoding: .utf8
        )
    }
}

/// Owns source records, fetched source payloads (disk cache with TTL),
/// installed-app state, and dispatch records.
@MainActor
final class SourceStore: ObservableObject {
    /// Records mutations alone don't dirty the catalog: refresh bookkeeping
    /// (lastError/lastFetchedAt/etag writes during a refresh storm) used to
    /// trigger back-to-back full rebuilds. Structural changes (add, delete,
    /// enable, reorder, edit) call markCatalogDirty() explicitly; payload
    /// changes dirty via payloads.didSet.
    @Published private(set) var records: [SourceRecord] = []
    @Published private(set) var payloads: [UUID: AltSource] = [:] {
        didSet { catalogDirty = true; scheduleRebuildIfNeeded() }
    }
    @Published private(set) var refreshing: Set<UUID> = []
    /// Download progress (0...1) per refreshing source; nil when unknown.
    @Published private(set) var refreshProgress: [UUID: Double] = [:]
    /// Persisted per-source display metadata (name/icon/count), kept apart
    /// from catalog payloads so cards render correctly on relaunch even
    /// before payloads finish loading or if a payload cache is damaged.
    @Published private(set) var metadata: [UUID: SourceMetadata] = [:]
    private var refreshStartedAt: [UUID: Date] = [:]
    /// Last sign of life per refreshing source (attempt start or
    /// download progress). Deadlines are progress-aware: a slow but
    /// moving refresh is never cancelled by the clock alone.
    private var refreshProgressAt: [UUID: Date] = [:]
    private var watchdogTask: Task<Void, Never>?
    private var cacheLoadTask: Task<Void, Never>?
    /// In-flight refresh per source. refreshSource joins the existing
    /// task instead of returning instantly, so pull-to-refresh waits for
    /// the real refresh (and its visible completion) even when an
    /// automatic refresh is already running. The task is unstructured:
    /// a view disappearing cancels the waiter, never the refresh.
    private var refreshTasks: [UUID: Task<Void, Never>] = [:]
    /// When each source last finished a successful refresh (drives the
    /// card's transient 已更新 state).
    @Published private(set) var refreshFinishedAt: [UUID: Date] = [:]
    /// True once the initial disk-cache load has landed; detail pages
    /// show a loading state (not "no data") until then.
    @Published private(set) var cacheLoaded = false
    /// True once 软件 has painted real catalog data this launch
    /// (snapshot or first incremental rebuild). While cache exists
    /// on disk the page shows a loading indicator — never the
    /// "没有软件" empty state — until this flips.
    @Published private(set) var firstPaintReady = false
    /// True while the initial disk-cache load is still running.
    @Published private(set) var initialLoadInFlight = true
    /// Whether any catalog cache existed on disk at launch
    /// (snapshot or per-source payloads).
    private(set) var hasCacheOnDisk = false
    /// The software page is still waiting for its first paint.
    var awaitingFirstPaint: Bool { !firstPaintReady && initialLoadInFlight }
    @Published private(set) var installed: [String: InstalledApp] = [:] {
        didSet {
            if installed != oldValue {
                catalogDirty = true
                scheduleRebuildIfNeeded()
                // An install/update just landed (optimistic flip
                // or scan): drop GitHub entries the new installed
                // versions already satisfy and sync every badge
                // now — the 更新 badge used to keep showing the
                // finished update until a manual refresh, because
                // the GitHub list was a check-time snapshot that
                // nothing revalidated (Jonny, 2026-12-20).
                pruneStaleGitHubUpdates()
                // Before first paint the rebuild publish syncs
                // the badge; syncing the seeded empty state
                // here would zero a legit badge for a beat.
                if firstPaintReady {
                    syncBadge()
                }
                // Snapshot painted before the installed scan
                // landed classified updates against a near-empty
                // installed set; provisional rebuilds are absorbed
                // (not published) until the initial load completes,
                // so without this the 更新 page sat on a stale
                // empty list for seconds (Jonny 2026-12-22).
                if snapshotPainted && !initialLoadComplete {
                    reclassifyPaintedCatalog()
                }
            }
        }
    }
    @Published var globalError: String?
    /// Device UDID used for UDID self-sign stores (persisted).
    @Published var deviceUDID: String = "" {
        didSet { UserDefaults.standard.set(deviceUDID, forKey: udidKey) }
    }

    private(set) var dispatchRecords: [String: DispatchRecord] = [:]

    /// Source-declared bundle ID -> the IPA's real
    /// CFBundleIdentifier, learned at dispatch time. Some
    /// sources declare placeholder IDs (91Sign's sb.store.*)
    /// that never match the installed bundle; the source ID
    /// stays the catalog key, the real ID is the install
    /// identity, and this map joins the two.
    private(set) var bidAliases: [String: String] = [:]

    // GitHub update channel (GitHubUpdates.swift). The toggle is
    // persisted; disabled means zero GitHub traffic and no GitHub
    // rows on the 更新 page.
    @Published var githubUpdatesEnabled: Bool = false {
        didSet {
            guard githubUpdatesEnabled != oldValue else { return }
            UserDefaults.standard.set(githubUpdatesEnabled, forKey: Self.githubEnabledKey)
            if githubUpdatesEnabled {
                startGitHubCheck(force: false)
            } else {
                stopGitHubCheck()
            }
        }
    }
    @Published var githubUpdates: [CatalogApp] = []
    @Published var githubChecking = false
    @Published var githubStatusText = ""
    @Published var githubLastCheckedAt: Date? {
        didSet {
            if let githubLastCheckedAt {
                UserDefaults.standard.set(githubLastCheckedAt.timeIntervalSince1970,
                                          forKey: "sourcebox.githubLastCheckedAt.v1")
            }
        }
    }
    /// Last settled update count (host badge truth from the
    /// previous check round, persisted across process death).
    /// While a check is in flight the UI shows at least this
    /// many instead of flashing zero / 已是最新 (Jonny
    /// 2026-12-22: desktop badge said 1, opening the box
    /// showed 已是最新 for 5-8s while it rechecked).
    @Published private(set) var lastKnownUpdateCount: Int = 0
    var githubTask: Task<Void, Never>?
    var githubCache = GitHubCache()

    static let defaultSourceURL = "https://raw.githubusercontent.com/Jonny-Zhou/Source/release/apps.json"
    /// Built-in Apps source identifier (1.0.74): renamed from the
    /// archived App ID manager's com.jonny.appidmanager.source to
    /// com.jonny.apps.source (Jonny, 2026-12-23). The URL is
    /// unchanged, so the seeded record keeps its UUID/cache; a
    /// cached payload still carrying the legacy identifier is
    /// normalized in memory and force-refetched unconditionally
    /// (validators cleared) so no stale-identifier copy or
    /// duplicate Apps source can survive the rename.
    static let defaultSourceIdentifier = "com.jonny.apps.source"
    static let legacyDefaultSourceIdentifier = "com.jonny.appidmanager.source"
    private let cacheTTL: TimeInterval = 6 * 60 * 60
    private let recordsKey = "sourcebox.records.v1"
    private let dispatchKey = "sourcebox.dispatch.v1"
    private let bidAliasesKey = "sourcebox.bidaliases.v1"
    private let seededKey = "sourcebox.seeded.v1"
    private let udidKey = "sourcebox.udid.v1"

    // Catalog cache: rebuilding + sorting tens of thousands of apps on every
    // view access was the main jank source with big sources. Rebuilds run
    // off the main thread and publish precomputed indexes (default + newest
    // order, per-source lists), so sort switches are instant array swaps
    // and the first frame after resume renders the previous cache instead
    // of blocking on a rebuild.
    private var catalogDirty = true
    private var cachedCatalog: [CatalogApp] = []
    private var cachedCatalogNewest: [CatalogApp] = []
    private var cachedUpdates: [CatalogApp] = []
    private var cachedUpToDate: [CatalogApp] = []
    private var cachedIgnored: [CatalogApp] = []
    private var cachedSourceEntries: [UUID: SourceEntryPair] = [:]
    private var rebuildTask: Task<Void, Never>?
    private var rebuildGeneration = 0
    /// Bumped every time a rebuilt catalog is published; views key their
    /// filtering tasks on it.
    @Published private(set) var catalogGeneration = 0
    /// True while an off-main rebuild is in flight (subtle progress only).
    @Published private(set) var catalogUpdating = false
    /// The persisted snapshot painted the complete stale catalog.
    /// While the initial load runs, provisional rebuilds absorb
    /// their per-source caches but must not shrink the painted
    /// catalog to the subset of sources parsed so far.
    private var snapshotPainted = false
    /// All per-source cache attempts finished; rebuilds publish
    /// normally and may persist the snapshot again.
    private var initialLoadComplete = false
    /// Snapshot load runs beside the payload load; kept so its
    /// lifetime is explicit (it stands down on its own when the
    /// payload path finishes first).
    private var snapshotLoadTask: Task<Void, Never>?

    struct SourceEntryPair: Sendable, Codable {
        var defaultOrder: [CatalogApp]
        var newest: [CatalogApp]
    }

    /// One source's built (junk-judged) entries, cached across
    /// rebuilds: a refresh of one source no longer re-judges 22k
    /// entries from the other four.
    struct BuiltSource: Sendable, Codable {
        var stamp: String
        var entries: [CatalogApp]
        var hidden: Int
        var stats: UnlockStats
    }

    private var builtCache: [UUID: BuiltSource] = [:]

    /// Per-source grouped entry pairs (default + newest order),
    /// cached in memory by the same stamp as the built entries:
    /// grouping + two sorts per source used to rerun for every
    /// source on every rebuild, so a refresh burst over 25k
    /// entries kept the CPU saturated and the UI stuck.
    struct CachedPair: Sendable {
        var stamp: String
        var pair: SourceEntryPair
    }
    private var pairCache: [UUID: CachedPair] = [:]

    /// On-disk merged-catalog snapshot: 软件 renders this instantly on
    /// launch while payloads parse and the incremental rebuild runs.
    /// Per-source pairs are NOT persisted (they duplicated every
    /// entry twice more; at 25k entries the snapshot reached
    /// hundreds of MB and its encode/decode churn starved the UI).
    /// Pairs recompute in the first merge-only rebuild after load.
    /// v2 (1.0.18): entries are trimmed to first-paint fields and
    /// builtCache is dropped — v1 stored every entry twice (full
    /// app graph + alternates + builtCache), and single-threaded
    /// JSON decode of that graph was the 5-8s cold-start blank.
    /// The first rebuild re-judges sources in parallel off-main
    /// after first paint, so builtCache buys nothing at launch.
    private struct PersistedCatalog: Codable {
        var version: Int
        var catalog: [CatalogApp]
        var sourcePairs: [UUID: SourceEntryPair]?
        var filteredCounts: [UUID: Int]
        var unlockStats: [UUID: UnlockStats]
        /// v1 only; v2 writes nil.
        var builtCache: [UUID: BuiltSource]?
    }

    private var catalogSnapshotURL: URL {
        cacheRoot.appending(path: "catalog-snapshot.json", directoryHint: .notDirectory)
    }

    /// Update-ignore state: whole apps (by group key) and single versions.
    @Published private(set) var ignoredAppKeys: Set<String> = [] {
        didSet { catalogDirty = true; scheduleRebuildIfNeeded() }
    }
    @Published private(set) var skippedVersions: [String: String] = [:] {
        didSet { catalogDirty = true; scheduleRebuildIfNeeded() }
    }
    private let ignoredAppsKey = "sourcebox.ignoredApps.v1"
    private let skippedVersionsKey = "sourcebox.skippedVersions.v1"

    /// Junk-filter visibility: hidden entries stay out of every list
    /// unless the user opts to show them (persisted).
    @Published var showFilteredEntries: Bool = false {
        didSet {
            UserDefaults.standard.set(showFilteredEntries, forKey: showFilteredKey)
            catalogDirty = true
            scheduleRebuildIfNeeded()
        }
    }
    private let showFilteredKey = "sourcebox.showFiltered.v1"
    /// Per-source hidden-entry counts from the last catalog rebuild.
    private var cachedFilteredCounts: [UUID: Int] = [:]
    /// Per-source unlock accounting from the last catalog rebuild.
    private var cachedUnlockStats: [UUID: UnlockStats] = [:]
    /// Detail-page fallback entries, keyed by a payload stamp so the
    /// synchronous build runs once per payload, not per render.
    private var fallbackEntryCache: [UUID: (stamp: String, pair: SourceEntryPair)] = [:]

    /// Hidden junk entries in a source (0 before the first rebuild lands).
    func filteredCount(for record: SourceRecord) -> Int {
        scheduleRebuildIfNeeded()
        return cachedFilteredCounts[record.id] ?? 0
    }

    /// Unlock accounting for a source: rebuild-published stats when
    /// available, else a payload-direct estimate (junk-filtered basis).
    /// The estimate is memoized per payload stamp and computed
    /// off-main for large sources — the uncached version re-judged
    /// every app on the main thread on every render until the
    /// first rebuild landed.
    private var unlockEstimateCache: [UUID: (stamp: String, stats: UnlockStats)] = [:]
    private var unlockEstimatesInFlight: Set<String> = []

    func unlockStats(for record: SourceRecord) -> UnlockStats {
        scheduleRebuildIfNeeded()
        if let stats = cachedUnlockStats[record.id] { return stats }
        guard let source = payloads[record.id] else { return UnlockStats(downloadable: 0, locked: 0) }
        let stamp = "\(source.apps.count)|\(record.lastFetchedAt?.timeIntervalSince1970 ?? 0)"
        if let cached = unlockEstimateCache[record.id], cached.stamp == stamp {
            return cached.stats
        }
        if source.apps.count > 1500 {
            let key = record.id.uuidString + "|" + stamp
            if !unlockEstimatesInFlight.contains(key) {
                unlockEstimatesInFlight.insert(key)
                Task { @MainActor in
                    let stats = await Task.detached(priority: .userInitiated) {
                        Self.estimateUnlockStats(source: source)
                    }.value
                    unlockEstimatesInFlight.remove(key)
                    unlockEstimateCache[record.id] = (stamp, stats)
                    catalogGeneration += 1
                }
            }
            return unlockEstimateCache[record.id]?.stats ?? UnlockStats(downloadable: 0, locked: 0)
        }
        let stats = Self.estimateUnlockStats(source: source)
        unlockEstimateCache[record.id] = (stamp, stats)
        return stats
    }

    private nonisolated static func estimateUnlockStats(source: AltSource) -> UnlockStats {
        var downloadable = 0
        var locked = 0
        for app in source.apps where JunkFilter.reason(for: app) == nil {
            if app.latest?.isDownloadable == true { downloadable += 1 }
            if app.locked { locked += 1 }
        }
        return UnlockStats(downloadable: downloadable, locked: locked)
    }

    init() {
        ColdStartLog.mark("store init")
        lastKnownUpdateCount = UserDefaults.standard.integer(forKey: "sourcebox.lastBadgeCount.v1")
        deviceUDID = UserDefaults.standard.string(forKey: udidKey) ?? ""
        showFilteredEntries = UserDefaults.standard.bool(forKey: showFilteredKey)
        ignoredAppKeys = Set(UserDefaults.standard.stringArray(forKey: ignoredAppsKey) ?? [])
        skippedVersions = UserDefaults.standard.dictionary(forKey: skippedVersionsKey) as? [String: String] ?? [:]
        loadRecords()
        loadDispatchRecords()
        loadBIDAliases()
        loadGitHubState()
        loadMetadata()
        if !UserDefaults.standard.bool(forKey: seededKey) {
            UserDefaults.standard.set(true, forKey: seededKey)
            if records.isEmpty {
                addSource(urlString: Self.defaultSourceURL, refresh: false)
            }
        }
        // Parse cached payloads off the main actor so a 10 MB store source
        // never blocks first frame. Refreshes await this load so they
        // never race it (the race made relaunch show raw domains with
        // stuck spinners while a full refetch crawled).
        cacheLoadTask = Task { await loadCachedPayloads() }
        // The refresh watchdog runs only while a
        // refresh is in flight (2.0.0.102), not as a
        // resident 15-second wakeup for the process's
        // whole life once the box has opened.
        // Seed the box's own entry from the built-in identity
        // constants so the first catalog paint already
        // classifies it as built-in, before the first scan.
        installed[Self.ownBundleID] = Self.ownInstalledApp(existing: nil)
        refreshInstalled()
        rescanInstalledIfOwnVersionChanged()
    }

    /// The box's own bundle ID, fixed: embedded in
    /// zContainer, Bundle.main is the host. The built-in
    /// constants are the ground truth for the box's own
    /// version — a guest copy still on disk (pre-migration)
    /// or a stale manifest must never make 更新 offer a
    /// box update that would install the guest back.
    nonisolated static var ownBundleID: String {
        ZCSourceBoxIdentity.bundleID
    }

    private static var ownVersionString: String {
        "\(ZCSourceBoxIdentity.version)+\(ZCSourceBoxIdentity.build)"
    }

    /// Installed entry for the box itself: built-in, at the
    /// constant version, with no guest folder — opening it
    /// focuses the embedded box and it can never be
    /// uninstalled from the catalog. The entry exists even
    /// when no scan finds a bundle: a running box is
    /// installed by definition.
    private static func ownInstalledApp(existing: InstalledApp?) -> InstalledApp {
        InstalledApp(
            bundleIdentifier: ownBundleID,
            name: existing?.name ?? "SourceBox",
            version: ZCSourceBoxIdentity.version,
            build: ZCSourceBoxIdentity.build,
            folder: nil,
            origin: .zContainer,
            installedAt: existing?.installedAt
        )
    }

    /// First launch after the box's own version changed (a
    /// self-update just landed): force an installed-state
    /// rescan so every surface reconciles against the new
    /// bundle instead of cached pre-update metadata.
    private func rescanInstalledIfOwnVersionChanged() {
        let key = "sourcebox.lastOwnVersion"
        let current = Self.ownVersionString
        let previous = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(current, forKey: key)
        guard previous != current else { return }
        ColdStartLog.mark("own version changed \(previous ?? "none") -> \(current), forced installed rescan")
        refreshInstalled(force: true)
    }

    // MARK: Derived catalog

    var catalog: [CatalogApp] {
        scheduleRebuildIfNeeded()
        return cachedCatalog
    }

    /// Precomputed newest-first catalog (instant sort swap, no sorting in views).
    var catalogNewest: [CatalogApp] {
        scheduleRebuildIfNeeded()
        return cachedCatalogNewest
    }

    /// Precomputed per-source entries in the requested order.
    func sourceEntries(_ sourceID: UUID, sort: CatalogSort) -> [CatalogApp] {
        scheduleRebuildIfNeeded()
        guard let pair = cachedSourceEntries[sourceID] else { return [] }
        return sort == .newest ? pair.newest : pair.defaultOrder
    }

    /// Per-source entries for the detail page: the precomputed pair when
    /// the rebuild has landed, otherwise built from the cached payload
    /// so the page renders its apps immediately — a failed or pending
    /// refresh must never blank a cached source. Small sources build
    /// synchronously (sub-frame); large ones build off-main and swap
    /// in via a generation bump — a synchronous 20k-entry build inside
    /// a view body froze the UI for seconds.
    func sourceEntriesOrFallback(_ sourceID: UUID, sort: CatalogSort) -> [CatalogApp] {
        scheduleRebuildIfNeeded()
        if let pair = cachedSourceEntries[sourceID] {
            return sort == .newest ? pair.newest : pair.defaultOrder
        }
        guard let record = records.first(where: { $0.id == sourceID }),
              let source = payloads[sourceID] else { return [] }
        let stamp = "\(source.apps.count)|\(record.lastFetchedAt?.timeIntervalSince1970 ?? 0)|\(showFilteredEntries)"
        if let cached = fallbackEntryCache[sourceID], cached.stamp == stamp {
            return sort == .newest ? cached.pair.newest : cached.pair.defaultOrder
        }
        if source.apps.count > 1500 {
            buildFallbackEntriesAsync(record: record, source: source, stamp: stamp)
            return []
        }
        let built = Self.buildSourceEntries(
            record: record, source: source, showFiltered: showFilteredEntries
        )
        let grouped = Self.dedupedByID(Self.groupedWithinSource(built.entries))
        let pair = SourceEntryPair(
            defaultOrder: grouped,
            newest: Self.dedupedByID(CatalogSort.newest.sorted(grouped))
        )
        fallbackEntryCache[sourceID] = (stamp, pair)
        return sort == .newest ? pair.newest : pair.defaultOrder
    }

    private var fallbackBuildsInFlight: Set<String> = []

    /// True while a large source's detail entries build off-main.
    func isPreparingEntries(_ sourceID: UUID) -> Bool {
        fallbackBuildsInFlight.contains { $0.hasPrefix(sourceID.uuidString) }
    }

    private func buildFallbackEntriesAsync(record: SourceRecord, source: AltSource, stamp: String) {
        let key = record.id.uuidString + "|" + stamp
        guard !fallbackBuildsInFlight.contains(key) else { return }
        fallbackBuildsInFlight.insert(key)
        let showFiltered = showFilteredEntries
        Task { @MainActor in
            let pair = await Task.detached(priority: .userInitiated) {
                let built = Self.buildSourceEntries(record: record, source: source, showFiltered: showFiltered)
                let grouped = Self.dedupedByID(Self.groupedWithinSource(built.entries))
                return SourceEntryPair(
                    defaultOrder: grouped,
                    newest: Self.dedupedByID(CatalogSort.newest.sorted(grouped))
                )
            }.value
            fallbackBuildsInFlight.remove(key)
            fallbackEntryCache[record.id] = (stamp, pair)
            catalogGeneration += 1
        }
    }

    var updates: [CatalogApp] {
        scheduleRebuildIfNeeded()
        return cachedUpdates
    }

    /// Live revalidation of one update candidate against the
    /// CURRENT installed set: the physical bundle version is
    /// the authority, so the moment an update lands the entry
    /// stops counting — no waiting for the next rebuild or
    /// GitHub check. Mirrors classifyUpdates' rules (installed
    /// version must exist, best version must be newer, ignore
    /// and skip state honored).
    func isStillUpdate(_ entry: CatalogApp) -> Bool {
        // The built-in box is never an update (see
        // classifyUpdates).
        if entry.groupMembers.contains(where: { $0.app.bundleIdentifier == Self.ownBundleID }) {
            return false
        }
        guard let installedApp = installedApp(for: entry),
              let installedVersion = installedApp.version,
              let best = entry.bestDownloadableVersion else { return false }
        if ignoredAppKeys.contains(entry.groupKey) { return false }
        if skippedVersions[entry.groupKey] == best.version { return false }
        return VersionCompare.isNewer(
            version: best.version, build: best.buildVersion,
            than: installedVersion, installedBuild: installedApp.build
        )
    }

    /// Drops GitHub entries the installed set no longer needs
    /// (their update just landed, or the app was uninstalled /
    /// ignored). The GitHub list is built at check time and
    /// used to survive every later install untouched.
    func pruneStaleGitHubUpdates() {
        guard !githubUpdates.isEmpty else { return }
        let kept = githubUpdates.filter { isStillUpdate($0) }
        guard kept.count != githubUpdates.count else { return }
        githubUpdates = kept
        if !githubChecking, githubStatusText.hasPrefix("发现") {
            githubStatusText = kept.isEmpty ? "GitHub 已是最新" : "发现 \(kept.count) 个 GitHub 更新"
        }
    }

    /// The one update count every badge shows (Dock, ZC desktop icon,
    /// standalone app icon): updates only — ignored and skipped apps
    /// already sit in `ignoredUpdates`, and junk-labeled entries never
    /// count even when the user opted to show filtered entries.
    var badgeUpdateCount: Int {
        visibleUpdates.filter { $0.junkReason == nil }.count
    }

    /// Any update-check work in flight (source refresh, GitHub
    /// round, initial cache load, catalog rebuild). While true,
    /// an empty update list means "not known yet", never
    /// 已是最新.
    var updateCheckInFlight: Bool {
        githubChecking || !refreshing.isEmpty || initialLoadInFlight || catalogUpdating
    }

    /// Count the Dock badge shows: the live count, but never
    /// below the last settled count while a check is running —
    /// the desktop badge already carries that number, and the
    /// in-app badge dropping to zero mid-check read as "the
    /// update vanished" (Jonny 2026-12-22).
    var displayBadgeCount: Int {
        updateCheckInFlight ? max(badgeUpdateCount, lastKnownUpdateCount) : badgeUpdateCount
    }

    /// Single badge publish path. The settled count persists
    /// only when no check is in flight (or the live count has
    /// already reached it), so a mid-check partial list never
    /// overwrites the host badge truth with a smaller number.
    func syncBadge(force: Bool = false) {
        let count = badgeUpdateCount
        if !updateCheckInFlight || count >= lastKnownUpdateCount {
            if lastKnownUpdateCount != count {
                lastKnownUpdateCount = count
                UserDefaults.standard.set(count, forKey: "sourcebox.lastBadgeCount.v1")
            }
        }
        IconBadgeSync.sync(count: displayBadgeCount, force: force)
    }

    var upToDate: [CatalogApp] {
        scheduleRebuildIfNeeded()
        return cachedUpToDate
    }

    /// Installed apps whose updates are ignored/skipped (for restore UI).
    var ignoredUpdates: [CatalogApp] {
        scheduleRebuildIfNeeded()
        return cachedIgnored
    }

    // MARK: Update ignore

    func ignoreApp(_ entry: CatalogApp) {
        ignoredAppKeys.insert(entry.groupKey)
        UserDefaults.standard.set(Array(ignoredAppKeys), forKey: ignoredAppsKey)
    }

    func unignoreApp(_ entry: CatalogApp) {
        ignoredAppKeys.remove(entry.groupKey)
        skippedVersions[entry.groupKey] = nil
        UserDefaults.standard.set(Array(ignoredAppKeys), forKey: ignoredAppsKey)
        UserDefaults.standard.set(skippedVersions, forKey: skippedVersionsKey)
    }

    func skipVersion(_ entry: CatalogApp) {
        guard let best = entry.bestDownloadableVersion else { return }
        skippedVersions[entry.groupKey] = best.version
        UserDefaults.standard.set(skippedVersions, forKey: skippedVersionsKey)
    }

    func isIgnored(_ entry: CatalogApp) -> Bool {
        ignoredAppKeys.contains(entry.groupKey)
    }

    func skippedVersion(_ entry: CatalogApp) -> String? {
        skippedVersions[entry.groupKey]
    }

    /// Schedules an off-main catalog rebuild when inputs changed. Views
    /// keep rendering the previous cache meanwhile; the rebuilt indexes
    /// swap in atomically with a generation bump.
    private var rebuildScheduled = false

    /// Marks the catalog stale after a structural records change
    /// (add/delete/enable/reorder/edit). Refresh bookkeeping writes
    /// deliberately skip this.
    func markCatalogDirty() {
        catalogDirty = true
        scheduleRebuildIfNeeded()
    }

    private func scheduleRebuildIfNeeded() {
        // Called from view bodies via the catalog accessors: only flip a
        // plain flag synchronously; published state changes happen in the
        // deferred begin step, never during a view update. The short
        // coalescing delay collapses dirty bursts (several sources
        // landing together, installed-state flips) into one rebuild
        // instead of a chain of full 25k merges.
        guard catalogDirty, !rebuildScheduled else { return }
        rebuildScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            self.beginRebuild()
        }
    }

    private func beginRebuild() {
        guard catalogDirty else {
            rebuildScheduled = false
            return
        }
        // During the initial load with nothing landed yet, a
        // rebuild would publish an empty catalog — and in 1.0.18
        // that empty publish tripped the snapshot stand-down
        // guard, discarding the snapshot paint and leaving first
        // paint to wait for the slowest payload. Wait for the
        // first payload or the snapshot instead.
        if !initialLoadComplete && payloads.isEmpty && !snapshotPainted {
            rebuildScheduled = false
            return
        }
        catalogDirty = false
        catalogUpdating = true
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let snapshot = CatalogSnapshot(
            records: records,
            payloads: payloads,
            installed: installed,
            ignoredAppKeys: ignoredAppKeys,
            skippedVersions: skippedVersions,
            bidAliases: bidAliases,
            showFiltered: showFilteredEntries,
            builtCache: builtCache,
            pairCache: pairCache
        )
        rebuildTask = Task { @MainActor in
            let result = await Self.computeCatalog(snapshot)
            rebuildTask = nil
            rebuildScheduled = false
            catalogUpdating = false
            guard generation == rebuildGeneration else {
                scheduleRebuildIfNeeded()
                return
            }
            if result.catalog.isEmpty && payloads.isEmpty && !cachedCatalog.isEmpty {
                // No payload data at all (e.g. snapshot-only edge):
                // the painted stale catalog is the only data there
                // is; an empty rebuild must not blank it. The
                // first refresh landing dirties and rebuilds.
                ColdStartLog.mark("empty rebuild with no payloads; keeping painted catalog count=\(cachedCatalog.count)")
                return
            }
            if !initialLoadComplete && snapshotPainted {
                // The snapshot's complete stale catalog stays on
                // screen. Absorb the per-source caches so the
                // post-load rebuild is merge-only, but never
                // shrink the painted list to the sources parsed
                // so far.
                builtCache = result.builtCache
                pairCache = result.pairCache
                ColdStartLog.mark("provisional rebuild absorbed (snapshot on screen) sources=\(result.builtCache.count)")
                if catalogDirty { scheduleRebuildIfNeeded() }
                return
            }
            cachedCatalog = result.catalog
            cachedCatalogNewest = result.catalogNewest
            cachedUpdates = result.updates
            cachedUpToDate = result.upToDate
            cachedIgnored = result.ignored
            cachedSourceEntries = result.sourceEntries
            cachedFilteredCounts = result.filteredCounts
            cachedUnlockStats = result.unlockStats
            builtCache = result.builtCache
            pairCache = result.pairCache
            catalogGeneration += 1
            ColdStartLog.mark("rebuild published count=\(result.catalog.count) gen=\(catalogGeneration)")
            if !firstPaintReady && (!result.catalog.isEmpty || initialLoadComplete) {
                firstPaintReady = true
                ColdStartLog.mark("first paint via rebuild count=\(result.catalog.count)")
                ColdStartLog.flush()
            }
            // Persist only the settled post-load state: encoding
            // after every rebuild in a refresh burst kept a core
            // busy writing intermediate states nobody launches
            // from, and a provisional partial catalog must never
            // overwrite the complete snapshot the next launch
            // paints from.
            if initialLoadComplete && !catalogDirty { persistCatalogSnapshot() }
            syncBadge()
            if catalogDirty { scheduleRebuildIfNeeded() }
        }
    }

    private struct CatalogSnapshot: Sendable {
        var records: [SourceRecord]
        var payloads: [UUID: AltSource]
        var installed: [String: InstalledApp]
        var ignoredAppKeys: Set<String>
        var skippedVersions: [String: String]
        var bidAliases: [String: String]
        var showFiltered: Bool
        var builtCache: [UUID: BuiltSource]
        var pairCache: [UUID: CachedPair]
    }

    /// Fingerprint of everything one source's built entries depend
    /// on. Payloads only change via refresh (which stamps
    /// lastFetchedAt), so an unchanged stamp means the cached build
    /// is still exact.
    private nonisolated static func builtStamp(record: SourceRecord, source: AltSource, showFiltered: Bool) -> String {
        "\(record.lastFetchedAt?.timeIntervalSince1970 ?? 0)|\(source.apps.count)|\(showFiltered)|\(source.name)|\(source.apps.first?.name ?? "")|\(source.apps.last?.name ?? "")"
    }

    /// Trims an entry to what first paint needs (row text, capsule
    /// state, search, update classification): latest version only,
    /// no long descriptions or screenshots. The full entry swaps
    /// in with the first rebuild; a detail page opened in the
    /// first seconds shows the trimmed version list until then.
    private nonisolated static func firstPaintEntry(_ entry: CatalogApp) -> CatalogApp {
        var copy = entry
        copy.app = firstPaintApp(entry.app)
        copy.alternates = entry.alternates.map { alt in
            var trimmed = alt
            trimmed.app = firstPaintApp(alt.app)
            trimmed.alternates = []
            return trimmed
        }
        return copy
    }

    private nonisolated static func firstPaintApp(_ app: AltApp) -> AltApp {
        var copy = app
        copy.localizedDescription = nil
        copy.screenshotURLs = []
        if let latest = app.latest {
            var trimmed = latest
            trimmed.localizedDescription = nil
            copy.versions = [trimmed]
        } else {
            copy.versions = []
        }
        return copy
    }

    /// Persists the merged catalog off-main so the next launch
    /// renders 软件 from disk in well under a second.
    private func persistCatalogSnapshot() {
        let snapshot = PersistedCatalog(
            version: 2,
            catalog: cachedCatalog.map(Self.firstPaintEntry),
            sourcePairs: nil,
            filteredCounts: cachedFilteredCounts,
            unlockStats: cachedUnlockStats,
            builtCache: nil
        )
        let url = catalogSnapshotURL
        Task.detached(priority: .background) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// Cheap snapshot header probe: reads only the first bytes to
    /// learn the schema version and file size, so a legacy v1
    /// snapshot (hundreds of MB at 25k entries) is never decoded
    /// on the first-paint path when per-source caches can paint
    /// sooner. JSONEncoder writes struct keys in declaration
    /// order, so "version" sits in the first bytes; an unreadable
    /// header falls back to a size heuristic.
    private nonisolated static func probeSnapshot(url: URL) -> (version: Int, size: Int)? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else { return nil }
        var version: Int?
        if let handle = try? FileHandle(forReadingFrom: url) {
            let head = (try? handle.read(upToCount: 512)) ?? Data()
            try? handle.close()
            let text = String(decoding: head, as: UTF8.self)
            if let range = text.range(of: #""version"\s*:\s*(\d+)"#, options: .regularExpression) {
                let matched = text[range]
                if let digits = matched.split(separator: ":").last,
                   let parsed = Int(digits.trimmingCharacters(in: .whitespaces)) {
                    version = parsed
                }
            }
        }
        return (version ?? (size > 40_000_000 ? 1 : 2), size)
    }

    private var reclassifyGeneration = 0

    /// Re-runs update classification over the painted snapshot
    /// catalog against the current installed set, off-main, and
    /// publishes only the classification (the catalog itself
    /// stays the complete snapshot). Cache-first truth for the
    /// 更新 page within the first second, while per-source
    /// payloads are still parsing.
    private func reclassifyPaintedCatalog() {
        guard snapshotPainted, !cachedCatalog.isEmpty else { return }
        reclassifyGeneration += 1
        let generation = reclassifyGeneration
        let catalog = cachedCatalog
        let installedSnapshot = installed
        let ignoredSnapshot = ignoredAppKeys
        let skippedSnapshot = skippedVersions
        let aliasSnapshot = bidAliases
        Task { @MainActor in
            let classified = await Task.detached(priority: .userInitiated) {
                Self.classifyUpdates(
                    catalog: catalog, installed: installedSnapshot,
                    ignoredAppKeys: ignoredSnapshot, skippedVersions: skippedSnapshot,
                    bidAliases: aliasSnapshot
                )
            }.value
            guard generation == reclassifyGeneration,
                  snapshotPainted, !initialLoadComplete else { return }
            cachedUpdates = classified.updates
            cachedUpToDate = classified.upToDate
            cachedIgnored = classified.ignored
            catalogGeneration += 1
            ColdStartLog.mark("painted catalog reclassified updates=\(classified.updates.count)")
            syncBadge()
        }
    }

    /// Loads the persisted catalog beside the per-source payload
    /// load. A v2 snapshot paints the complete stale catalog as
    /// soon as it decodes; a legacy v1 snapshot is skipped
    /// entirely when per-source caches exist (its decode was the
    /// multi-second first-paint block, and the first settled
    /// rebuild overwrites it with v2). Incremental payload
    /// publishes paint progressively either way, and the final
    /// post-load rebuild settles the truth.
    private func loadPersistedCatalog(perSourceCacheExists: Bool) async {
        let url = catalogSnapshotURL
        let installedSnapshot = installed
        let ignoredSnapshot = ignoredAppKeys
        let skippedSnapshot = skippedVersions
        let aliasSnapshot = bidAliases
        let probe = await Task.detached(priority: .userInitiated) {
            Self.probeSnapshot(url: url)
        }.value
        guard let probe else {
            ColdStartLog.mark("snapshot absent")
            return
        }
        ColdStartLog.mark("snapshot probe version=\(probe.version) bytes=\(probe.size)")
        if probe.version == 1 && perSourceCacheExists {
            ColdStartLog.mark("snapshot v1 skipped (per-source caches paint first)")
            return
        }
        // Decode, newest sort, and update classification all run
        // off-main: at 25k entries the sort+classify alone used
        // to block the first frame for hundreds of milliseconds.
        // A v1 decode (only reached with no per-source caches)
        // runs at utility priority so it never starves payloads.
        let decodeStart = Date()
        let loaded = await Task.detached(priority: probe.version == 1 ? .utility : .userInitiated) { () -> (PersistedCatalog, [CatalogApp], (updates: [CatalogApp], upToDate: [CatalogApp], ignored: [CatalogApp]))? in
            guard let data = try? Data(contentsOf: url),
                  let persisted = try? JSONDecoder().decode(PersistedCatalog.self, from: data),
                  persisted.version == 1 || persisted.version == 2, !persisted.catalog.isEmpty else { return nil }
            let newest = CatalogSort.newest.sorted(persisted.catalog)
            let classified = Self.classifyUpdates(
                catalog: persisted.catalog, installed: installedSnapshot,
                ignoredAppKeys: ignoredSnapshot, skippedVersions: skippedSnapshot,
                bidAliases: aliasSnapshot
            )
            return (persisted, newest, classified)
        }.value
        let decodeMs = Int(Date().timeIntervalSince(decodeStart) * 1000)
        guard let (loaded, newest, classified) = loaded else {
            ColdStartLog.mark("snapshot decode empty/failed ms=\(decodeMs)")
            return
        }
        // The payload path finished first AND painted: its
        // rebuild publishes fresher full data, so the snapshot
        // stands down. If nothing painted yet (snapshot is the
        // only usable cache), paint it even after load completes.
        guard !initialLoadComplete || !firstPaintReady else {
            ColdStartLog.mark("snapshot decoded ms=\(decodeMs) but load complete and painted; standing down")
            return
        }
        // A provisional incremental paint with more entries than
        // the snapshot (stale-small snapshot) also wins.
        guard loaded.catalog.count >= cachedCatalog.count else {
            ColdStartLog.mark("snapshot decoded ms=\(decodeMs) count=\(loaded.catalog.count) < painted=\(cachedCatalog.count); standing down")
            return
        }
        snapshotPainted = true
        cachedCatalog = loaded.catalog
        cachedCatalogNewest = newest
        cachedSourceEntries = loaded.sourcePairs ?? [:]
        cachedFilteredCounts = loaded.filteredCounts
        cachedUnlockStats = loaded.unlockStats
        builtCache = loaded.builtCache ?? [:]
        cachedUpdates = classified.updates
        cachedUpToDate = classified.upToDate
        cachedIgnored = classified.ignored
        catalogGeneration += 1
        if !firstPaintReady {
            firstPaintReady = true
            ColdStartLog.mark("first paint via snapshot count=\(loaded.catalog.count) decodeMs=\(decodeMs)")
            ColdStartLog.flush()
        } else {
            ColdStartLog.mark("snapshot paint count=\(loaded.catalog.count) decodeMs=\(decodeMs)")
        }
        // The snapshot's classified count is the badge truth
        // until the first rebuild lands; publish it now so a
        // cold start (or a host wake that only paints the
        // snapshot) shows the right badge immediately instead
        // of waiting for the rebuild chain.
        syncBadge()
        // The installed scan may have landed while the snapshot
        // decoded; its classification used the older set.
        if installed.count > installedSnapshot.count {
            reclassifyPaintedCatalog()
        }
        catalogDirty = true
        scheduleRebuildIfNeeded()
    }

    private nonisolated static func classifyUpdates(
        catalog: [CatalogApp], installed: [String: InstalledApp],
        ignoredAppKeys: Set<String>, skippedVersions: [String: String],
        bidAliases: [String: String] = [:]
    ) -> (updates: [CatalogApp], upToDate: [CatalogApp], ignored: [CatalogApp]) {
        var upd: [CatalogApp] = []
        var fresh: [(entry: CatalogApp, installedAt: Date?)] = []
        var ignored: [CatalogApp] = []
        for entry in catalog {
            // Resolve source placeholder IDs to the real
            // installed ID (the published installed set is
            // alias-expanded too; this keeps classification
            // correct for snapshots taken before expansion).
            guard let installedApp = entry.groupMembers.compactMap({ member -> InstalledApp? in
                let source = member.app.bundleIdentifier
                return installed[bidAliases[source] ?? source] ?? installed[source]
            }).first,
                  let installedVersion = installedApp.version else { continue }
            // The built-in box never counts as an update,
            // however new the source's box entry is: it
            // updates with zContainer.
            if installedApp.bundleIdentifier == ownBundleID {
                fresh.append((entry, installedApp.installedAt))
                continue
            }
            if ignoredAppKeys.contains(entry.groupKey) {
                ignored.append(entry)
                continue
            }
            guard let best = entry.bestDownloadableVersion else {
                fresh.append((entry, installedApp.installedAt))
                continue
            }
            if VersionCompare.isNewer(version: best.version, build: best.buildVersion, than: installedVersion, installedBuild: installedApp.build) {
                if skippedVersions[entry.groupKey] == best.version {
                    ignored.append(entry)
                } else {
                    upd.append(entry)
                }
            } else {
                fresh.append((entry, installedApp.installedAt))
            }
        }
        // 已是最新按用户实际更新/安装的时间倒序（Jonny
        // 2026-12-24「按我更新的排序排」），刚更新完的在最前；
        // 不是源版本发布时间（1.0.78 理解错了）。无安装时间
        // 垫底，name/id 稳定次序。更新/已忽略列表排序不动。
        let sortedFresh = fresh
            .map { (date: $0.installedAt ?? .distantPast, name: $0.entry.nameKey, id: $0.entry.id, entry: $0.entry) }
            .sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                if $0.name != $1.name { return $0.name < $1.name }
                return $0.id < $1.id
            }
            .map(\.entry)
        return (upd, sortedFresh, ignored)
    }

    /// Per-source unlock accounting on the same basis as the card count
    /// (raw apps minus junk-filtered): downloadable + locked + filtered
    /// reconciles with the source total everywhere it is shown.
    struct UnlockStats: Sendable, Codable {
        var downloadable: Int
        var locked: Int
    }

    private struct CatalogResult: Sendable {
        var catalog: [CatalogApp]
        var catalogNewest: [CatalogApp]
        var updates: [CatalogApp]
        var upToDate: [CatalogApp]
        var ignored: [CatalogApp]
        var sourceEntries: [UUID: SourceEntryPair]
        var filteredCounts: [UUID: Int]
        var unlockStats: [UUID: UnlockStats]
        var builtCache: [UUID: BuiltSource]
        var pairCache: [UUID: CachedPair]
    }

    /// Catalog computation (off the main thread): per-source builds
    /// run in parallel and only for sources whose payload stamp
    /// changed; the merge/group/sort pass then runs over precomputed
    /// keys. All outputs are deduped by row ID so SwiftUI lists never
    /// see duplicate identities.
    private nonisolated static func computeCatalog(_ snapshot: CatalogSnapshot) async -> CatalogResult {
        // Resolve each enabled source's built entries: cache hit when
        // the stamp matches, parallel rebuild otherwise.
        var builtBySource: [UUID: BuiltSource] = [:]
        var misses: [(record: SourceRecord, source: AltSource, stamp: String)] = []
        for record in snapshot.records where record.enabled {
            guard let source = snapshot.payloads[record.id] else { continue }
            let stamp = builtStamp(record: record, source: source, showFiltered: snapshot.showFiltered)
            if let cached = snapshot.builtCache[record.id], cached.stamp == stamp {
                builtBySource[record.id] = cached
            } else {
                misses.append((record, source, stamp))
            }
        }
        if !misses.isEmpty {
            let showFiltered = snapshot.showFiltered
            let rebuilt = await withTaskGroup(of: (UUID, BuiltSource).self) { group in
                for miss in misses {
                    group.addTask {
                        let built = buildSourceEntries(record: miss.record, source: miss.source, showFiltered: showFiltered)
                        return (miss.record.id, BuiltSource(stamp: miss.stamp, entries: built.entries, hidden: built.hidden, stats: built.stats))
                    }
                }
                var out: [(UUID, BuiltSource)] = []
                for await pair in group { out.append(pair) }
                return out
            }
            for (id, built) in rebuilt { builtBySource[id] = built }
        }
        // Per-source grouped pairs: cached by stamp, so an unchanged
        // source never re-groups or re-sorts across rebuilds. Pairs
        // build from the unstamped entries (local flatIndex orders
        // identically within one source).
        var pairCache = snapshot.pairCache
        var sourcePairs: [UUID: SourceEntryPair] = [:]
        var pairMisses: [(id: UUID, stamp: String, entries: [CatalogApp])] = []
        for record in snapshot.records where record.enabled {
            guard let built = builtBySource[record.id] else { continue }
            if let cached = pairCache[record.id], cached.stamp == built.stamp {
                sourcePairs[record.id] = cached.pair
            } else {
                pairMisses.append((record.id, built.stamp, built.entries))
            }
        }
        if !pairMisses.isEmpty {
            let builtPairs = await withTaskGroup(of: (UUID, CachedPair).self) { group in
                for miss in pairMisses {
                    group.addTask {
                        let grouped = dedupedByID(groupedWithinSource(miss.entries))
                        let pair = SourceEntryPair(
                            defaultOrder: grouped,
                            newest: dedupedByID(CatalogSort.newest.sorted(grouped))
                        )
                        return (miss.id, CachedPair(stamp: miss.stamp, pair: pair))
                    }
                }
                var out: [(UUID, CachedPair)] = []
                for await pair in group { out.append(pair) }
                return out
            }
            for (id, cached) in builtPairs {
                pairCache[id] = cached
                sourcePairs[id] = cached.pair
            }
        }
        // Flatten in the user's source order, stamping rank + global
        // flat index onto copies (cached builds stay rank-free).
        var entries: [CatalogApp] = []
        entries.reserveCapacity(builtBySource.values.reduce(0) { $0 + $1.entries.count })
        var filteredCounts: [UUID: Int] = [:]
        var unlockStats: [UUID: UnlockStats] = [:]
        var rank = 0
        for record in snapshot.records where record.enabled {
            defer { rank += 1 }
            guard let built = builtBySource[record.id] else { continue }
            let base = entries.count
            let stamped = built.entries.map { entry -> CatalogApp in
                var copy = entry
                copy.sourceRank = rank
                copy.flatIndex = base + entry.flatIndex
                return copy
            }
            entries.append(contentsOf: stamped)
            filteredCounts[record.id] = built.hidden
            unlockStats[record.id] = built.stats
        }
        var groups: [String: [CatalogApp]] = [:]
        var bidGroupByName: [String: String] = [:]
        for entry in entries where !entry.app.isStoreApp {
            let key = "bid:" + entry.app.bundleIdentifier
            groups[key, default: []].append(entry)
            bidGroupByName[entry.nameKey] = key
        }
        for entry in entries where entry.app.isStoreApp {
            if let bidKey = bidGroupByName[entry.nameKey],
               let representative = groups[bidKey]?.first,
               CatalogApp.versionsSimilar(entry.latest?.version, representative.latest?.version) {
                groups[bidKey, default: []].append(entry)
            } else {
                let key = "name:" + entry.nameKey + "|" + CatalogApp.majorVersion(entry.latest?.version)
                groups[key, default: []].append(entry)
            }
        }
        var primaries: [CatalogApp] = []
        primaries.reserveCapacity(groups.count)
        for (key, members) in groups {
            guard var primary = primaryEntry(members) else { continue }
            primary.groupKey = key
            // Alternates follow the user's source order, newest first
            // within one source.
            primary.alternates = members
                .filter { $0.id != primary.id }
                .sorted {
                    if $0.sourceRank != $1.sourceRank { return $0.sourceRank < $1.sourceRank }
                    let byVersion = VersionCompare.compareKeys($0, $1)
                    if byVersion != .orderedSame { return byVersion == .orderedDescending }
                    return $0.flatIndex < $1.flatIndex
                }
            primaries.append(primary)
        }
        // Default aggregation order follows the user's source order:
        // primary's source first, then its place inside that source.
        let catalog = dedupedByID(primaries.sorted {
            if $0.sourceRank != $1.sourceRank { return $0.sourceRank < $1.sourceRank }
            if $0.flatIndex != $1.flatIndex { return $0.flatIndex < $1.flatIndex }
            if $0.nameKey != $1.nameKey { return $0.nameKey < $1.nameKey }
            return $0.id < $1.id
        })
        let catalogNewest = dedupedByID(CatalogSort.newest.sorted(catalog))
        let classified = classifyUpdates(
            catalog: catalog, installed: snapshot.installed,
            ignoredAppKeys: snapshot.ignoredAppKeys, skippedVersions: snapshot.skippedVersions,
            bidAliases: snapshot.bidAliases
        )
        return CatalogResult(
            catalog: catalog,
            catalogNewest: catalogNewest,
            updates: classified.updates,
            upToDate: classified.upToDate,
            ignored: classified.ignored,
            sourceEntries: sourcePairs,
            filteredCounts: filteredCounts,
            unlockStats: unlockStats,
            builtCache: builtBySource,
            pairCache: pairCache
        )
    }

    /// Builds one source's catalog entries (junk judging incl. duplicate
    /// spam, unlock accounting on the non-junk basis). Shared by the full
    /// catalog compute and the detail page's immediate fallback render.
    private nonisolated static func buildSourceEntries(
        record: SourceRecord, source: AltSource, showFiltered: Bool
    ) -> (entries: [CatalogApp], hidden: Int, stats: UnlockStats) {
        var built: [CatalogApp] = []
        built.reserveCapacity(source.apps.count)
        var hidden = 0
        var downloadable = 0
        var locked = 0
        var exactSeen: Set<String> = []
        var nameVersionCounts: [String: Int] = [:]
        for app in source.apps {
            var reason = JunkFilter.reason(for: app)
            let nameKey = CatalogApp.normalizedName(app.name)
            if reason == nil, let latest = app.latest {
                // Duplicate spam: identical listings repeated, or the
                // same name+version flooded past three copies.
                let exactKey = nameKey + "|" + latest.version
                    + "|" + String(latest.size ?? -1) + "|" + (app.iconURL ?? "")
                let floodKey = nameKey + "|" + latest.version
                nameVersionCounts[floodKey, default: 0] += 1
                if !exactSeen.insert(exactKey).inserted || (nameVersionCounts[floodKey] ?? 0) > 3 {
                    reason = .duplicateSpam
                }
            }
            if reason != nil {
                hidden += 1
            } else {
                if app.latest?.isDownloadable == true { downloadable += 1 }
                if app.locked { locked += 1 }
            }
            guard app.latest != nil else { continue }
            var entry = CatalogApp(app: app, sourceID: record.id, sourceName: source.name, sourceTint: source.tintColor, precomputedNameKey: nameKey)
            // Local index within this source; the merge pass stamps
            // rank + global flat index onto copies.
            entry.flatIndex = built.count
            entry.junkReason = reason?.label
            if reason == nil || showFiltered {
                built.append(entry)
            }
        }
        return (built, hidden, UnlockStats(downloadable: downloadable, locked: locked))
    }

    private nonisolated static func primaryEntry(_ members: [CatalogApp]) -> CatalogApp? {
        members.max { a, b in
            let sa = CatalogApp.entryScore(a), sb = CatalogApp.entryScore(b)
            if sa.0 != sb.0 { return sa.0 < sb.0 }
            if sa.1 != sb.1 { return sa.1 < sb.1 }
            let byVersion = VersionCompare.compareKeys(a, b)
            if byVersion != .orderedSame { return byVersion == .orderedAscending }
            // Equal scores: the earlier source in the user's order wins.
            if a.sourceRank != b.sourceRank { return a.sourceRank > b.sourceRank }
            return a.flatIndex > b.flatIndex
        }
    }

    /// Merges same-app duplicates inside one source into a single row,
    /// preserving first-appearance (source) order.
    private nonisolated static func groupedWithinSource(_ entries: [CatalogApp]) -> [CatalogApp] {
        var groups: [String: [CatalogApp]] = [:]
        var order: [String] = []
        for entry in entries {
            let key = entry.app.isStoreApp
                ? "name:" + entry.nameKey + "|" + CatalogApp.majorVersion(entry.latest?.version)
                : "bid:" + entry.app.bundleIdentifier
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(entry)
        }
        return order.compactMap { key in
            guard let members = groups[key], var primary = primaryEntry(members) else { return nil }
            primary.groupKey = key
            primary.alternates = members.filter { $0.id != primary.id }
            return primary
        }
    }

    /// Drops later rows whose SwiftUI identity repeats an earlier one.
    private nonisolated static func dedupedByID(_ entries: [CatalogApp]) -> [CatalogApp] {
        var seen: Set<String> = []
        seen.reserveCapacity(entries.count)
        return entries.filter { seen.insert($0.id).inserted }
    }

    func installState(for entry: CatalogApp, downloads: DownloadEngine) -> AppInstallState {
        let members = entry.groupMembers
        // The box itself is built into zContainer: 已内置,
        // whatever a stale download job or a newer source
        // version says.
        if members.contains(where: { $0.app.bundleIdentifier == Self.ownBundleID }) {
            return .builtIn
        }
        for member in members {
            // Match the active transfer by bundle ID (exact version
            // preferred): a version-string drift between catalog and
            // job must never leave the capsule on 更新 while bytes
            // are already moving.
            if let job = downloads.activeJob(forBundleID: member.app.bundleIdentifier, version: member.latest?.version) {
                switch job.state {
                case .downloading:
                    if downloads.preparingJobIDs.contains(job.id) {
                        return .preparing(progress: downloads.progress[job.id] ?? 0)
                    }
                    return .downloading(progress: downloads.progress[job.id] ?? 0)
                case .paused: return .paused(progress: downloads.progress[job.id] ?? 0)
                case .queued: return .queued
                default: break
                }
            }
        }
        // APK entries are download-only (1.0.70): no
        // container installs them, so the capsule offers
        // 下载, then 已下载 once the file is kept on the
        // downloads page. Download failures still surface
        // for a tap-to-retry.
        if entry.isAPKEntry {
            for member in members {
                guard let latest = member.latest else { continue }
                if let job = downloads.failedDownloadJob(forBundleID: member.app.bundleIdentifier, version: latest.version),
                   job.version == latest.version {
                    return .downloadFailed(message: job.errorMessage ?? "下载失败，可点按重试")
                }
                if downloads.completedJob(forBundleID: member.app.bundleIdentifier, version: latest.version) != nil {
                    return .downloadedFile
                }
            }
            return .downloadOnly
        }
        // Install phase: download done, host still installing. The
        // capsule stays up as 安装中… (elapsed) until the host
        // result lands — it used to fall through to 安装/更新 here.
        for member in members {
            if let job = downloads.installingJob(forBundleID: member.app.bundleIdentifier, version: member.latest?.version) {
                return .installing(since: job.dispatchStartedAt ?? job.finishedAt ?? job.createdAt)
            }
        }
        if entry.groupLocked { return .locked }
        // An installed copy at the catalog version wins over any
        // stale failure record for that same version (success flip).
        let installedAtLatest = members.contains { member in
            guard let record = installedApp(forSourceBID: member.app.bundleIdentifier), let latest = member.latest else { return false }
            return record.version == latest.version
        }
        if !installedAtLatest {
            // Download failures surface everywhere, not just on the
            // 下载 page: the capsule must not silently revert to
            // 安装/更新 after e.g. an HTTP 404.
            for member in members {
                guard let latest = member.latest,
                      let job = downloads.failedDownloadJob(forBundleID: member.app.bundleIdentifier, version: latest.version),
                      job.version == latest.version else { continue }
                return .downloadFailed(message: job.errorMessage ?? "下载失败，可点按重试")
            }
            for member in members {
                guard let latest = member.latest,
                      let job = downloads.failedInstallJob(forBundleID: member.app.bundleIdentifier, version: latest.version),
                      job.version == latest.version else { continue }
                return .installFailed(message: job.dispatchMessage ?? "安装失败，可点按重试")
            }
        }
        guard let installedApp = members.compactMap({ installedApp(forSourceBID: $0.app.bundleIdentifier) }).first else {
            return .notInstalled
        }
        guard let installedVersion = installedApp.version, let best = entry.bestDownloadableVersion else {
            return .installed
        }
        if VersionCompare.isNewer(version: best.version, build: best.buildVersion, than: installedVersion, installedBuild: installedApp.build) {
            return .updateAvailable(installedVersion: installedVersion)
        }
        return .installed
    }

    /// Installed record for any member of the entry's group.
    func installedApp(for entry: CatalogApp) -> InstalledApp? {
        entry.groupMembers.compactMap { installedApp(forSourceBID: $0.app.bundleIdentifier) }.first
    }

    // MARK: Source management

    /// Normalizes pasted source links: unwraps altstore:// / sidestore://
    /// deep links and converts GitHub blob/raw page URLs to raw file URLs.
    nonisolated static func normalizedSourceURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return trimmed }
        if let scheme = url.scheme?.lowercased(), scheme == "altstore" || scheme == "sidestore" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let inner = components.queryItems?.first(where: { $0.name == "url" })?.value,
               !inner.isEmpty {
                return normalizedSourceURLString(inner)
            }
            return trimmed
        }
        if url.host?.lowercased() == "github.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 5, parts[2] == "blob" || parts[2] == "raw" {
                let rest = parts.dropFirst(3).joined(separator: "/")
                return "https://raw.githubusercontent.com/\(parts[0])/\(parts[1])/\(rest)"
            }
        }
        return trimmed
    }

    @discardableResult
    func addSource(urlString: String, refresh: Bool = true, reportError: Bool = true) -> SourceImportOutcome {
        let trimmed = Self.normalizedSourceURLString(urlString)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil else {
            if reportError { globalError = "源地址无效，请输入 http(s) 链接" }
            return .invalid("不是有效的 http(s) 链接")
        }
        if records.contains(where: { Self.normalizedSourceURLString($0.urlString) == trimmed }) {
            if reportError { globalError = "这个源已经添加过了" }
            return .existing
        }
        let record = SourceRecord(
            id: UUID(),
            urlString: trimmed,
            isLocalFile: false,
            enabled: true,
            addedAt: Date(),
            lastFetchedAt: nil,
            lastError: nil
        )
        records.append(record)
        saveRecords()
        markCatalogDirty()
        if refresh {
            Task { await refreshSource(record.id, force: true) }
        }
        return .added
    }

    /// Bulk import: extracts every http(s) link from pasted text (links
    /// may be one-per-line or embedded in prose), dedupes, skips sources
    /// already present, adds the rest in one go, and returns a per-link
    /// result summary. Refresh runs once for the whole batch.
    func addSources(fromText text: String) -> [SourceImportResult] {
        let links = SourceLinkExtractor.extract(text)
        var results: [SourceImportResult] = []
        var addedAny = false
        for link in links {
            let outcome = addSource(urlString: link, refresh: false, reportError: false)
            if outcome == .added { addedAny = true }
            results.append(SourceImportResult(link: link, outcome: outcome))
        }
        if addedAny {
            Task { await refreshAll(force: false) }
        }
        return results
    }

    /// Outcome of importing the host container's source list.
    struct HostImportReport {
        /// A host source list was found (even if every entry
        /// turned out to be a duplicate or invalid).
        var foundHostList: Bool
        var hostCount: Int
        var added: Int
        var skippedExisting: Int
        var invalid: Int
        /// LiveProcess guest whose sandbox cannot reach the
        /// host's source store at all (host Library is outside
        /// the appex bookmarks): the fix is classic mode.
        var liveProcessBlocked: Bool = false
        /// The host has AltStoreSourceCache payloads, i.e. LC
        /// really has sources added — distinguishes "LC has
        /// none" from "cannot read".
        var hostHasSourceCache: Bool = false
        /// The list came from the last successful live read's
        /// cache rather than a fresh host read.
        var fromCache: Bool = false
    }

    /// Result of probing the host LC's source store.
    struct HostImportProbe {
        /// Stored source URLs; nil = no store reachable,
        /// empty = store located but holds no sources.
        var urls: [String]?
        var liveProcessBlocked: Bool
        var hostHasSourceCache: Bool
        var fromCache: Bool
    }

    /// Imports sources the user already added in the host
    /// LiveContainer. LC persists its source list as a string
    /// array under `LCAltStoreSourceURLs` in its standard
    /// UserDefaults. Read channels, strongest first
    /// (LCUpdateChecker's proven order):
    ///   1. classic mode: the runtime `lcUserDefaults`
    ///      category LC injects — a live cfprefsd read of the
    ///      host domain, immune to plist flush lag;
    ///   2. CFPreferencesCopyAppValue on the host bundle ID;
    ///   3. plist files in the host home and app-group
    ///      containers.
    /// In LiveProcess mode the host defaults domain is
    /// redirected by LC's hooks and the host Library sits
    /// outside the appex bookmarks, so live reads are
    /// unreliable: the last successful read is cached in the
    /// box's own storage and serves as the LiveProcess
    /// fallback. Read-only: the host's list is never
    /// modified. New sources land enabled and the batch
    /// refreshes once.
    func importHostSources() -> HostImportReport {
        applyHostImport(Self.hostImportProbe())
    }

    /// Applies a host source list read off-main: dedupes via
    /// the normal add path (normalized, enabled), counts the
    /// outcomes, and refreshes once when anything was added.
    func applyHostImport(_ probe: HostImportProbe) -> HostImportReport {
        guard let hostURLs = probe.urls else {
            return HostImportReport(foundHostList: false, hostCount: 0, added: 0, skippedExisting: 0, invalid: 0,
                                    liveProcessBlocked: probe.liveProcessBlocked,
                                    hostHasSourceCache: probe.hostHasSourceCache,
                                    fromCache: probe.fromCache)
        }
        var report = HostImportReport(foundHostList: true, hostCount: hostURLs.count, added: 0, skippedExisting: 0, invalid: 0,
                                      hostHasSourceCache: probe.hostHasSourceCache,
                                      fromCache: probe.fromCache)
        for raw in hostURLs {
            switch addSource(urlString: raw, refresh: false, reportError: false) {
            case .added: report.added += 1
            case .existing: report.skippedExisting += 1
            case .invalid: report.invalid += 1
            }
        }
        if report.added > 0 {
            Task { await refreshAll(force: false) }
        }
        return report
    }

    /// Host source import is disabled in the embedded
    /// box: there is no LiveContainer host to import
    /// from, and the old probe channels would read
    /// zContainer's own defaults and folders. The
    /// sources page no longer offers the import; this
    /// stub keeps any stray caller a no-op.
    nonisolated static func hostImportProbe() -> HostImportProbe {
        HostImportProbe(urls: nil, liveProcessBlocked: false,
                        hostHasSourceCache: false, fromCache: false)
    }

    func addLocalSource(data: Data, suggestedName: String) {
        // Parsing a 20k-app source takes long enough to freeze the
        // UI on the main thread; parse off-main, land on main.
        Task { @MainActor in
            do {
                let source = try await Task.detached(priority: .userInitiated) {
                    try SourceParser.parse(data, fallbackName: suggestedName)
                }.value
                let record = SourceRecord(
                    id: UUID(),
                    urlString: "local://" + suggestedName,
                    isLocalFile: true,
                    enabled: true,
                    addedAt: Date(),
                    lastFetchedAt: Date(),
                    lastError: nil
                )
                records.append(record)
                payloads[record.id] = source
                updateMetadata(for: record.id, source: source)
                writeCache(data, for: record.id)
                saveRecords()
            } catch let parseError as SourceParseError {
                globalError = "导入失败：\(parseError.userMessage)"
            } catch {
                globalError = "导入失败：不是有效的 AltSource JSON（\(error.localizedDescription)）"
            }
        }
    }

    func deleteSource(_ record: SourceRecord) {
        records.removeAll { $0.id == record.id }
        payloads[record.id] = nil
        metadata[record.id] = nil
        builtCache[record.id] = nil
        pairCache[record.id] = nil
        fallbackEntryCache[record.id] = nil
        unlockEstimateCache[record.id] = nil
        saveMetadata()
        try? FileManager.default.removeItem(at: cacheURL(for: record.id))
        try? FileManager.default.removeItem(at: cacheBackupURL(for: record.id))
        saveRecords()
    }

    func setEnabled(_ record: SourceRecord, _ enabled: Bool) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[idx].enabled = enabled
        saveRecords()
        markCatalogDirty()
        if enabled {
            Task { await refreshSource(record.id, force: false) }
        }
    }

    func moveSources(fromOffsets: IndexSet, toOffset: Int) {
        records.move(fromOffsets: fromOffsets, toOffset: toOffset)
        saveRecords()
        markCatalogDirty()
    }

    /// Commits a drag-reordered source order (edit mode saves on exit).
    /// Records missing from `ids` (added mid-edit) keep their relative
    /// order at the end. The new order persists and drives catalog
    /// aggregation ordering via the rebuild `records` triggers.
    func applySourceOrder(_ ids: [UUID]) {
        let byID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        var ordered = ids.compactMap { byID[$0] }
        let placed = Set(ordered.map { $0.id })
        ordered += records.filter { !placed.contains($0.id) }
        guard ordered.map({ $0.id }) != records.map({ $0.id }) else { return }
        records = ordered
        saveRecords()
        markCatalogDirty()
    }

    /// Applies an edit from the source edit sheet: custom display name
    /// (blank clears it) and/or a new URL. A URL change drops the
    /// conditional validators and force-refreshes; the old payload stays
    /// visible until the new fetch lands.
    func updateSource(_ record: SourceRecord, customName: String?, urlString: String) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        let trimmedName = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[idx].customName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        let newURL = Self.normalizedSourceURLString(urlString)
        let urlChanged = newURL != records[idx].urlString && !records[idx].isLocalFile
        if urlChanged {
            records[idx].urlString = newURL
            records[idx].etag = nil
            records[idx].lastModified = nil
            records[idx].lastError = nil
            records[idx].lastErrorDetail = nil
        }
        saveRecords()
        markCatalogDirty()
        if urlChanged {
            Task { await refreshSource(record.id, force: true) }
        }
    }

    func sourceName(for record: SourceRecord) -> String {
        if let custom = record.customName, !custom.isEmpty { return custom }
        return payloads[record.id]?.name ?? metadata[record.id]?.name ?? record.url?.host ?? record.urlString
    }

    /// App count for cards: live payload first, persisted metadata next,
    /// so counts never vanish while payloads reload. Hidden junk entries
    /// don't count (the card notes how many were filtered separately).
    func appCount(for record: SourceRecord) -> Int? {
        guard let total = payloads[record.id]?.apps.count ?? metadata[record.id]?.appCount else {
            return nil
        }
        return max(0, total - (cachedFilteredCounts[record.id] ?? 0))
    }

    func sourceIconURL(for record: SourceRecord) -> String? {
        payloads[record.id]?.iconURL ?? metadata[record.id]?.iconURL
    }

    func sourceTint(for record: SourceRecord) -> String? {
        payloads[record.id]?.tintColor ?? metadata[record.id]?.tintColor
    }

    func lockedCount(for record: SourceRecord) -> Int {
        if payloads[record.id] != nil {
            return unlockStats(for: record).locked
        }
        return metadata[record.id]?.lockedCount ?? 0
    }

    func isStoreSource(_ record: SourceRecord) -> Bool {
        record.isStore || (payloads[record.id]?.isStore ?? false) || (metadata[record.id]?.isStore ?? false)
    }

    /// Records display metadata from a parsed payload and persists it.
    private func updateMetadata(for id: UUID, source: AltSource) {
        metadata[id] = SourceMetadata(source: source)
        saveMetadata()
    }

    // MARK: Fetching

    func refreshAll(force: Bool = false) async {
        // Pull-to-refresh is the user's signal that installed
        // state may have changed (e.g. an uninstall on the host
        // desktop): rescan installed apps immediately, before
        // the network refresh, and again when it lands. The
        // launch-time call (force: false) skips both forced
        // scans — init and the foreground handler already scan,
        // and forced rescans only competed with first paint.
        if force { refreshInstalled(force: true) }
        let targets = records.filter { $0.enabled && !$0.isLocalFile }
        if force {
            // A manual round counts as the latest attempt, so a
            // failed source isn't auto-retried seconds later.
            let now = Date()
            for record in targets { lastAutoAttemptAt[record.id] = now }
        }
        await refreshTargets(targets, force: force)
        revalidateIcons(afterRefreshing: targets)
        if force {
            refreshInstalled(force: true)
            lastFullCheckAt = Date()
        }
    }

    /// Refreshes targets with bounded concurrency (6 at a time).
    /// Each landing payload republishes the catalog on its own
    /// (payloads.didSet), so updates surface incrementally while
    /// slower sources are still in flight.
    ///
    /// Targets run quick-first (1.0.50): small non-store payloads
    /// land in a second or two and their updates surface at
    /// once, while multi-MB store payloads — NAS generation
    /// stalls, tens of MB to download and parse — fill the
    /// remaining slots. Records order used to queue a fast
    /// source behind two slow stores, so the whole round read
    /// as slow even though most sources were already done
    /// (Jonny 18:45 CST: "进来得等着，要好一会儿才能检查出更新").
    private func refreshTargets(_ targets: [SourceRecord], force: Bool) async {
        // Sources carrying installed apps go first: their
        // payloads are the ones that can surface an update, so
        // the 更新 page settles on the first landings instead
        // of waiting for unrelated catalogs (Jonny 2026-12-22:
        // 5-8s to see the update the badge already knew).
        let installedBIDs = Set(installed.keys)
        var hasInstalled: [UUID: Bool] = [:]
        for record in targets {
            hasInstalled[record.id] = payloads[record.id]?.apps.contains {
                installedBIDs.contains($0.bundleIdentifier)
                    || installedBIDs.contains(realBID(forSourceBID: $0.bundleIdentifier))
            } ?? false
        }
        let ordered = targets.sorted { a, b in
            let aInstalled = hasInstalled[a.id] ?? false
            let bInstalled = hasInstalled[b.id] ?? false
            if aInstalled != bInstalled { return aInstalled }
            let aSlow = isStoreSource(a) || (a.lastBytes ?? 0) > 2_000_000
            let bSlow = isStoreSource(b) || (b.lastBytes ?? 0) > 2_000_000
            if aSlow != bSlow { return !aSlow }
            return (a.lastBytes ?? 0) < (b.lastBytes ?? 0)
        }
        await withTaskGroup(of: Void.self) { group in
            var iterator = ordered.makeIterator()
            func enqueueNext() {
                guard let record = iterator.next() else { return }
                group.addTask { await self.refreshSource(record.id, force: force) }
            }
            for _ in 0..<min(6, targets.count) { enqueueNext() }
            for await _ in group { enqueueNext() }
        }
    }

    // MARK: Proactive update checks

    /// How old a source's data may be before an automatic check
    /// refetches it. Conditional requests (ETag / Last-Modified)
    /// make the common no-change case a cheap 304. 1.0.77
    /// (Jonny: staying in the box, nothing refreshed without a
    /// manual pull): small sources revalidate after 60s so a
    /// new version surfaces on its own; large / UDID-store
    /// sources keep five minutes (NAS generation stalls make
    /// minute-ly revalidation expensive). The same window
    /// throttles retries of a source whose fetch keeps failing.
    private func autoRefreshFreshness(for record: SourceRecord) -> TimeInterval {
        (record.isStore || (record.lastBytes ?? 0) > 2_000_000) ? 5 * 60 : 60
    }
    /// Last automatic (or manual) refresh attempt per source.
    private var lastAutoAttemptAt: [UUID: Date] = [:]
    private var autoRefreshTask: Task<Void, Never>?

    /// Proactive update check: called on app foreground and on
    /// entering the 软件/更新 pages. Cache keeps rendering while
    /// stale sources refetch in the background; every landing
    /// payload republishes the catalog incrementally, so update
    /// badges and counts move live. Pull-to-refresh
    /// (refreshAll force) remains the manual override.
    func autoRefreshIfNeeded() {
        githubAutoCheckIfNeeded()
        guard autoRefreshTask == nil else { return }
        autoRefreshTask = Task { @MainActor in
            defer { autoRefreshTask = nil }
            await performAutoRefresh()
        }
    }

    /// The first automatic round of a process is the cold-start
    /// check: every enabled source gets a conditional request
    /// regardless of the freshness window, so a cold start (the
    /// box's own, or the host waking it) always revalidates and
    /// the badge settles promptly (Jonny 21:08 CST). Warm
    /// foreground returns keep the freshness throttle.
    private var didColdStartAutoCheck = false
    /// When the last full (every-source) check round finished;
    /// a host-triggered check arriving right after one reuses
    /// it instead of refetching the same 304s.
    private var lastFullCheckAt: Date?

    private func performAutoRefresh() async {
        // Staleness is judged against loaded payloads; never race
        // the initial cache load into a redundant full refetch.
        await cacheLoadTask?.value
        let coldStart = !didColdStartAutoCheck
        didColdStartAutoCheck = true
        let now = Date()
        let stale = records.filter { record in
            guard record.enabled, !record.isLocalFile else { return false }
            if coldStart { return true }
            let freshness = autoRefreshFreshness(for: record)
            if let attempt = lastAutoAttemptAt[record.id],
               now.timeIntervalSince(attempt) < freshness { return false }
            guard payloads[record.id] != nil, let last = record.lastFetchedAt else { return true }
            return now.timeIntervalSince(last) >= freshness
        }
        guard !stale.isEmpty else { return }
        for record in stale { lastAutoAttemptAt[record.id] = now }
        ColdStartLog.mark("auto refresh targets=\(stale.count) coldStart=\(coldStart)")
        // Installed state first, so freshly landed payloads
        // classify against current installs; again at the end
        // for anything installed/uninstalled mid-round.
        refreshInstalled()
        await refreshTargets(stale, force: true)
        revalidateIcons(afterRefreshing: stale)
        refreshInstalled()
        if coldStart { lastFullCheckAt = Date() }
    }

    // MARK: Host-triggered update check (ZC cold start)

    private var hostCheckTask: Task<Void, Never>?

    /// Silent update check the host triggers on its cold start
    /// (`sourcebox://check-updates`, Jonny 21:08 CST): the box
    /// revalidates every source (conditional requests, so the
    /// no-change case is cheap 304s), runs the GitHub check,
    /// then republishes the badge count and the check status
    /// into the Zeus group for the host's desktop icon. No tab
    /// switch, no UI: the caller wraps this in a background
    /// assertion so a background wake can finish the round.
    /// Overlapping triggers coalesce into the in-flight round.
    func hostTriggeredUpdateCheck() async {
        if let existing = hostCheckTask {
            await existing.value
            return
        }
        let task = Task { @MainActor in
            await self.performHostTriggeredCheck()
        }
        hostCheckTask = task
        await task.value
        if hostCheckTask == task { hostCheckTask = nil }
    }

    private func performHostTriggeredCheck() async {
        // A proactive round already in flight finishes first;
        // the cold-start round it may be running is a full
        // check, and the freshness guard below then reuses it.
        if let auto = autoRefreshTask { await auto.value }
        await cacheLoadTask?.value
        HostUpdateStatusSync.publish(state: "checking", count: badgeUpdateCount)
        ColdStartLog.mark("host-triggered update check")
        let recentlyChecked = lastFullCheckAt.map { Date().timeIntervalSince($0) < 120 } ?? false
        if !recentlyChecked {
            await refreshAll(force: true)
        }
        await hostGitHubCheck()
        await waitForCatalogSettle()
        let count = badgeUpdateCount
        // Force the publish even when the count is unchanged:
        // the host watches the Badges folder, and a fresh
        // write is its signal that the check landed.
        syncBadge(force: true)
        HostUpdateStatusSync.publish(state: "done", count: count)
        ColdStartLog.mark("host-triggered check done count=\(count) reused=\(recentlyChecked)")
    }

    /// Waits (bounded) for the catalog rebuild chain to settle
    /// so the published count reflects every payload that just
    /// landed, not the pre-check cache.
    private func waitForCatalogSettle() async {
        for _ in 0..<80 {
            if !catalogDirty && !rebuildScheduled && rebuildTask == nil && !catalogUpdating {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// After a refresh round lands, ask the icon cache to
    /// revalidate artwork from the refreshed sources: changed
    /// icon content at an unchanged URL (a publisher swapping
    /// the file) otherwise never reaches the catalog, because
    /// the cache is keyed by URL. Bounded and deduplicated;
    /// the cache itself throttles per icon.
    private func revalidateIcons(afterRefreshing targets: [SourceRecord]) {
        var urls: [String] = []
        var seen = Set<String>()
        for record in targets {
            guard let payload = payloads[record.id] else { continue }
            if let url = payload.iconURL, seen.insert(url).inserted { urls.append(url) }
            for app in payload.apps {
                if urls.count >= 1024 { break }
                if let url = app.iconURL, seen.insert(url).inserted { urls.append(url) }
            }
            if urls.count >= 1024 { break }
        }
        guard !urls.isEmpty else { return }
        IconCache.shared.revalidate(urls)
    }

    /// UDID that applies to a source: per-source override, else global.
    func effectiveUDID(for record: SourceRecord) -> String? {
        let raw = (record.udid?.isEmpty == false ? record.udid : nil) ?? (deviceUDID.isEmpty ? nil : deviceUDID)
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Saves a UDID for a store source and refreshes it so unlocked download
    /// URLs come back.
    func setUDID(_ udid: String, for record: SourceRecord) {
        let trimmed = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceUDID = trimmed
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx].udid = trimmed.isEmpty ? nil : trimmed
            records[idx].etag = nil
            records[idx].lastModified = nil
        }
        saveRecords()
        Task { await refreshSource(record.id, force: true) }
    }

    // MARK: UDID store unlock

    enum UnlockOutcome: Sendable {
        case bound(message: String)
        case rejected(message: String)
        case failed(String)
    }

    /// Binds a UDID to a store with an unlock code, in-app. Both 91Sign and
    /// 聚合 implement the same contract (verified live 2026-12-18):
    /// GET <sourceURL>?udid=<UDID>&code=<CODE> returns JSON whose `message`
    /// contains 成功 on success （解锁码不存在 etc. otherwise). After binding,
    /// a plain ?udid= refresh returns filled download URLs.
    func unlockStore(record: SourceRecord, udid: String, code: String) async -> UnlockOutcome {
        let cleanUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanUDID.isEmpty, !cleanCode.isEmpty else {
            return .failed("UDID 和解锁码都要填")
        }
        guard let base = record.url else { return .failed("源地址无效") }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        items.removeAll { $0.name == "udid" || $0.name == "code" }
        items.append(URLQueryItem(name: "udid", value: cleanUDID))
        items.append(URLQueryItem(name: "code", value: cleanCode))
        components?.queryItems = items
        guard let url = components?.url else { return .failed("解锁地址生成失败") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await Self.fetchSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return .failed("解锁服务器无响应")
            }
            let message = Self.unlockMessage(from: data)
            if message.contains("成功") {
                setUDID(cleanUDID, for: record)
                if let idx = records.firstIndex(where: { $0.id == record.id }) {
                    records[idx].unlockCode = cleanCode
                    saveRecords()
                }
                return .bound(message: message)
            }
            return .rejected(message: message.isEmpty ? "解锁失败" : message)
        } catch {
            return .failed("网络错误，请重试（\(error.localizedDescription)）")
        }
    }

    private static func unlockMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = object["message"] as? String { return message }
            if let msg = object["msg"] as? String { return msg }
        }
        return String(decoding: data.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Binding state for UI: bound when a UDID is saved and the latest
    /// payload actually carries downloadable store apps. Counts use the
    /// junk-filtered basis so they reconcile with the card and detail.
    func unlockState(for record: SourceRecord) -> String {
        guard effectiveUDID(for: record) != nil else { return "未绑定 UDID" }
        guard let source = payloads[record.id], source.isStore else { return "已填写 UDID" }
        let stats = unlockStats(for: record)
        if stats.downloadable > 0 {
            return stats.locked > 0
                ? "已绑定 · \(stats.downloadable) 个软件可下载 · \(stats.locked) 个待解锁"
                : "已绑定 · \(stats.downloadable) 个软件可下载"
        }
        return "已填写 UDID · 尚未解锁（需要解锁码绑定）"
    }

    /// Fetch URL for a record: UDID stores get ?udid= appended once known.
    private func fetchURL(for record: SourceRecord) -> URL? {
        guard let url = record.url else { return nil }
        guard record.isStore, let udid = effectiveUDID(for: record) else { return url }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = components?.queryItems ?? []
        items.removeAll { $0.name == "udid" }
        items.append(URLQueryItem(name: "udid", value: udid))
        components?.queryItems = items
        return components?.url ?? url
    }

    /// GitHub-hosted sources get mirror fallbacks when the direct route
    /// fails or stalls (common on CN networks): gh-proxy mirrors first
    /// (they serve the live file), then jsDelivr (CDN-cached, may lag
    /// a branch by hours — still better than a failed refresh).
    private func candidateURLs(for url: URL) -> [URL] {
        var urls = [url]
        let host = url.host?.lowercased() ?? ""
        if host == "raw.githubusercontent.com" || host == "github.com" {
            for mirror in ["https://gh-proxy.com/", "https://ghfast.top/"] {
                if let mirrored = URL(string: mirror + url.absoluteString) {
                    urls.append(mirrored)
                }
            }
            if let jsDelivr = jsDelivrURL(for: url) {
                urls.append(jsDelivr)
            }
            if let mirrored = URL(string: "https://mirror.ghproxy.com/" + url.absoluteString) {
                urls.append(mirrored)
            }
        }
        return urls
    }

    /// raw.githubusercontent.com/<owner>/<repo>/<branch>/<path> and
    /// github.com/<owner>/<repo>/raw/<branch>/<path> both map to
    /// cdn.jsdelivr.net/gh/<owner>/<repo>@<branch>/<path>.
    private func jsDelivrURL(for url: URL) -> URL? {
        let parts = url.pathComponents.filter { $0 != "/" }
        let host = url.host?.lowercased() ?? ""
        let owner: String, repo: String, branch: String, path: [String]
        if host == "raw.githubusercontent.com", parts.count >= 4 {
            owner = parts[0]; repo = parts[1]; branch = parts[2]; path = Array(parts.dropFirst(3))
        } else if host == "github.com", parts.count >= 5, parts[2] == "raw" {
            owner = parts[0]; repo = parts[1]; branch = parts[3]; path = Array(parts.dropFirst(4))
        } else {
            return nil
        }
        let suffix = path.joined(separator: "/")
        var string = "https://cdn.jsdelivr.net/gh/\(owner)/\(repo)@\(branch)/\(suffix)"
        if let query = url.query, !query.isEmpty { string += "?" + query }
        return URL(string: string)
    }

    func refreshSource(_ id: UUID, force: Bool) async {
        // Join an in-flight refresh instead of returning instantly:
        // pull-to-refresh must wait for (and show) the real completion.
        if let existing = refreshTasks[id] {
            await existing.value
            return
        }
        let task = Task { await self.performRefresh(id, force: force) }
        refreshTasks[id] = task
        await task.value
        if refreshTasks[id] == task { refreshTasks[id] = nil }
    }

    /// 1.0.77: source-detail entry revalidation. Cache paints
    /// first; unless this source landed within the last minute,
    /// refetch in the background and let the landing payload
    /// update the UI. Detail entry previously never refreshed
    /// (only pull-to-refresh / launch / tab auto-checks did), so
    /// a source opened from 软件源 could show stale versions
    /// indefinitely within a warm process.
    func refreshSourceOnDetailEntry(_ id: UUID) async {
        await cacheLoadTask?.value
        guard let record = records.first(where: { $0.id == id }),
              record.enabled, !record.isLocalFile else { return }
        if payloads[id] != nil, let last = record.lastFetchedAt,
           Date().timeIntervalSince(last) < 60 {
            return
        }
        await refreshSource(id, force: true)
    }

    private func performRefresh(_ id: UUID, force: Bool) async {
        // Never race the initial cache load: deciding "no payload, must
        // fetch" before cached payloads land caused the post-crash
        // raw-domain + stuck-spinner state.
        await cacheLoadTask?.value
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let record = records[idx]
        guard record.enabled, !record.isLocalFile, let url = fetchURL(for: record) else { return }
        if !force, let last = record.lastFetchedAt, Date().timeIntervalSince(last) < cacheTTL, payloads[id] != nil {
            return
        }
        if refreshing.contains(id) { return }
        refreshing.insert(id)
        refreshStartedAt[id] = Date()
        refreshProgressAt[id] = Date()
        startRefreshWatchdog()
        defer {
            refreshing.remove(id)
            refreshProgress[id] = nil
            refreshStartedAt[id] = nil
            refreshProgressAt[id] = nil
            if refreshing.isEmpty {
                watchdogTask?.cancel()
                watchdogTask = nil
            }
        }
        do {
            let (data, etag, lastModified, notModified, directRoute) = try await withRefreshTimeout(record: record) {
                try await self.fetchSourceData(url: url, record: record)
            }
            if notModified {
                if let i = records.firstIndex(where: { $0.id == id }) {
                    records[i].lastFetchedAt = Date()
                    records[i].lastError = nil
                    records[i].lastErrorDetail = nil
                }
                refreshFinishedAt[id] = Date()
                saveRecords()
                return
            }
            guard let data else { throw StoreError.badResponse }
            let fallback = record.url?.host
            var source = try await Task.detached(priority: .userInitiated) {
                try SourceParser.parse(data, fallbackName: fallback)
            }.value
            // 1.0.74: never surface the legacy Apps identifier;
            // if a stale mirror still serves it, display the new
            // identifier but keep validators cleared below so the
            // next refresh retries instead of pinning the old copy.
            let legacyIdentifierServed = source.identifier == Self.legacyDefaultSourceIdentifier
                && record.urlString == Self.defaultSourceURL
            if legacyIdentifierServed {
                source.identifier = Self.defaultSourceIdentifier
            }
            payloads[id] = source
            ColdStartLog.mark("refresh landed \(source.name) apps=\(source.apps.count)")
            updateMetadata(for: id, source: source)
            // Cache persistence (copy + atomic write of a payload
            // that can be tens of MB) runs off-main; the in-memory
            // payload is already live.
            let cacheData = data
            let cacheID = id
            Task.detached(priority: .background) { [cacheRoot] in
                let fm = FileManager.default
                let main = cacheRoot.appending(path: cacheID.uuidString + ".json", directoryHint: .notDirectory)
                let backup = cacheRoot.appending(path: cacheID.uuidString + ".json.bak", directoryHint: .notDirectory)
                if fm.fileExists(atPath: main.path) {
                    try? fm.removeItem(at: backup)
                    try? fm.copyItem(at: main, to: backup)
                }
                try? cacheData.write(to: main, options: [.atomic])
            }
            if let i = records.firstIndex(where: { $0.id == id }) {
                records[i].lastFetchedAt = legacyIdentifierServed ? nil : Date()
                records[i].lastError = nil
                records[i].lastErrorDetail = nil
                // 1.0.77: validators only ever come from the
                // direct route. A mirror's ETag stored here made
                // the next direct conditional request meaningless
                // and let a lagging CDN copy pin the catalog;
                // mirror wins clear validators so the next round
                // revalidates unconditionally against the origin.
                records[i].etag = (legacyIdentifierServed || !directRoute) ? nil : etag
                records[i].lastModified = (legacyIdentifierServed || !directRoute) ? nil : lastModified
                records[i].isStore = source.isStore
                records[i].lastBytes = Int64(data.count)
            }
            refreshFinishedAt[id] = Date()
            saveRecords()
        } catch {
            // Cancellation is not a failure: a superseded or abandoned
            // refresh keeps the previous state instead of landing as
            // 刷新失败（未能完成操作…）on every card at once.
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            if let i = records.firstIndex(where: { $0.id == id }) {
                let described = describeError(error, record: record)
                records[i].lastError = described.short
                records[i].lastErrorDetail = described.detail
            }
            saveRecords()
        }
    }

    /// Base refresh budget before stall rules apply: mirror retries
    /// against a stalling server used to keep the spinner alive for
    /// many minutes. The budget alone never cancels a refresh —
    /// only a stall (no attempt start, no download progress) past
    /// it does, so slow-but-moving refreshes finish.
    private func refreshDeadline(for record: SourceRecord) -> TimeInterval {
        (record.isStore || (record.lastBytes ?? 0) > 2_000_000) ? 180 : 60
    }

    /// How long a refresh may show no sign of life before it counts
    /// as stalled. NAS-hosted stores stall while generating, so
    /// large sources get the longer leash.
    private func refreshStallLimit(for record: SourceRecord) -> TimeInterval {
        (record.isStore || (record.lastBytes ?? 0) > 2_000_000) ? 90 : 45
    }

    /// Absolute cap whatever the progress: a refresh still running
    /// after this is wedged, not slow.
    private let refreshHardCap: TimeInterval = 600

    private func markRefreshProgress(_ id: UUID) {
        refreshProgressAt[id] = Date()
    }

    /// Lock-protected one-way flag shared between the timeout watcher
    /// and the operation it may cancel.
    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private func withRefreshTimeout<T: Sendable>(
        record: SourceRecord,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let started = Date()
        let base = refreshDeadline(for: record)
        let stallLimit = refreshStallLimit(for: record)
        let hardCap = refreshHardCap
        let id = record.id
        // When the deadline fires, cancelling the operation makes it
        // throw CancellationError, and the task group may surface that
        // instead of the timeout — the old build recorded exactly that
        // as 刷新失败（未能完成操作…）on every card. Track the timeout
        // explicitly and report it as what it is.
        let timedOut = TimeoutFlag()
        do {
            return try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try await operation() }
                group.addTask { @MainActor in
                    while true {
                        try await Task.sleep(for: .seconds(5))
                        let now = Date()
                        let elapsed = now.timeIntervalSince(started)
                        if elapsed > hardCap { timedOut.set(); throw StoreError.timeout }
                        let lastProgress = self.refreshProgressAt[id] ?? started
                        if elapsed > base, now.timeIntervalSince(lastProgress) > stallLimit {
                            timedOut.set()
                            throw StoreError.timeout
                        }
                    }
                }
                guard let result = try await group.next() else { throw StoreError.badResponse }
                group.cancelAll()
                return result
            }
        } catch {
            if timedOut.isSet { throw StoreError.timeout }
            throw error
        }
    }

    /// Backstop for any refresh that somehow outlives its deadline
    /// (leaked continuation, wedged parse): force-clear the spinner
    /// state and surface a timeout error instead of spinning
    /// forever. Progress-aware like the deadline itself: a refresh
    /// still moving is left alone.
    private func startRefreshWatchdog() {
        guard watchdogTask == nil else { return }
        watchdogTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                let now = Date()
                let expired = refreshStartedAt.filter { id, started in
                    guard let record = records.first(where: { $0.id == id }) else { return false }
                    let elapsed = now.timeIntervalSince(started)
                    if elapsed > refreshHardCap + 60 { return true }
                    let lastProgress = refreshProgressAt[id] ?? started
                    return elapsed > refreshDeadline(for: record) + 120
                        && now.timeIntervalSince(lastProgress) > refreshStallLimit(for: record) + 60
                }.map { $0.key }
                for id in expired {
                    refreshing.remove(id)
                    refreshProgress[id] = nil
                    refreshStartedAt[id] = nil
                    refreshProgressAt[id] = nil
                    if let i = records.firstIndex(where: { $0.id == id }) {
                        records[i].lastError = StoreError.timeout.message
                        records[i].lastErrorDetail = "刷新长时间无进展，已被看门狗终止。\n地址：\(records[i].urlString)"
                    }
                }
                if !expired.isEmpty { saveRecords() }
            }
        }
    }

    /// Session tuned for slow store servers (e.g. NAS-hosted sources on
    /// nonstandard ports): long resource budget, keep-alive, gzip handled
    /// by URLSession automatically.
    private static let fetchSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 4
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// One fetch with conditional validators + mirror fallback chain +
    /// retry with backoff. The body streams in with progress so multi-MB
    /// store sources never sit on a single opaque wait.
    /// Returns (data, etag, lastModified, notModified, directRoute).
    private func fetchSourceData(url: URL, record: SourceRecord) async throws -> (Data?, String?, String?, Bool, Bool) {
        var attemptLog: [String] = []
        // Large sources (known from the last fetch, or any UDID store) get a
        // longer inactivity budget: NAS-hosted stores stall while generating.
        let isLarge = record.isStore || (record.lastBytes ?? 0) > 2_000_000
        let candidates = candidateURLs(for: url)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt == 1 ? 1 : 3))
            }
            do {
                let (data, http, winner) = try await raceCandidates(candidates, direct: url, record: record, isLarge: isLarge)
                if http.statusCode == 304 {
                    return (nil, record.etag, record.lastModified, true, winner == url)
                }
                return (data, http.value(forHTTPHeaderField: "ETag"), http.value(forHTTPHeaderField: "Last-Modified"), false, winner == url)
            } catch let raceError as CandidateRaceError {
                attemptLog += raceError.attempts
                // A 4xx means the address itself is wrong;
                // retrying the same routes cannot fix it (the
                // sequential chain failed fast on 4xx too).
                if raceError.hasClientError || attempt == 2 {
                    throw StoreError.fetchFailed(underlying: raceError.lastError, attempts: attemptLog)
                }
            }
        }
        throw StoreError.fetchFailed(underlying: StoreError.badResponse, attempts: attemptLog)
    }

    /// Carries every route's failure out of a candidate race so
    /// the attempt log and the 4xx fast-fail rule survive it.
    private struct CandidateRaceError: Error {
        var lastError: Error
        var attempts: [String]
        var hasClientError: Bool
    }

    /// Fetches one source through every candidate route at once
    /// (direct + mirrors, 1.0.50) and takes the first success.
    /// The old sequential chain tried the direct route first:
    /// on CN networks raw.githubusercontent.com often stalls
    /// until its 30s timeout before a mirror even starts, so
    /// the quick sources in a refresh round landed half a
    /// minute late and update checks read as slow (Jonny
    /// 18:45 CST). Racing turns that stall into a lost race
    /// instead of a serial wait; losers are cancelled the
    /// moment a route succeeds. A 304 from the direct route
    /// (the only one carrying validators) wins like any 2xx.
    private func raceCandidates(_ candidates: [URL], direct: URL, record: SourceRecord, isLarge: Bool) async throws -> (Data, HTTPURLResponse, URL) {
        // 1.0.77: jsDelivr is a last resort, never a race winner.
        // Its branch cache lags the origin by hours, and as the
        // fastest route it kept winning the race and overwriting
        // fresher data with a stale catalog (Jonny's screenshot:
        // 茶余饭后 stuck on 美人图 1.0.12 / 秀人岛 1.0.36).
        // Direct + live gh-proxy mirrors race first; jsDelivr
        // only runs when every live route failed.
        let live = candidates.filter { $0.host?.lowercased() != "cdn.jsdelivr.net" }
        let cached = candidates.filter { $0.host?.lowercased() == "cdn.jsdelivr.net" }
        if !cached.isEmpty, !live.isEmpty {
            do {
                return try await raceGroup(live, direct: direct, record: record, isLarge: isLarge)
            } catch let liveError as CandidateRaceError {
                do {
                    return try await raceGroup(cached, direct: direct, record: record, isLarge: isLarge)
                } catch let cachedError as CandidateRaceError {
                    throw CandidateRaceError(
                        lastError: cachedError.lastError,
                        attempts: liveError.attempts + cachedError.attempts,
                        hasClientError: liveError.hasClientError || cachedError.hasClientError
                    )
                }
            }
        }
        return try await raceGroup(candidates, direct: direct, record: record, isLarge: isLarge)
    }

    private func raceGroup(_ candidates: [URL], direct: URL, record: SourceRecord, isLarge: Bool) async throws -> (Data, HTTPURLResponse, URL) {
        if candidates.count == 1 {
            do {
                let (data, http) = try await fetchCandidate(candidates[0], direct: direct, record: record, isLarge: isLarge)
                return (data, http, candidates[0])
            } catch {
                if Self.isCancellation(error) { throw CancellationError() }
                throw CandidateRaceError(
                    lastError: error,
                    attempts: [Self.attemptLine(candidates[0], error)],
                    hasClientError: Self.isClientError(error)
                )
            }
        }
        return try await withThrowingTaskGroup(of: (URL, Result<(Data, HTTPURLResponse), Error>).self) { group in
            for candidate in candidates {
                group.addTask {
                    do {
                        return (candidate, .success(try await self.fetchCandidate(candidate, direct: direct, record: record, isLarge: isLarge)))
                    } catch {
                        return (candidate, .failure(error))
                    }
                }
            }
            var attempts: [String] = []
            var lastError: Error = StoreError.badResponse
            var hasClientError = false
            while let (candidate, result) = try await group.next() {
                switch result {
                case .success(let value):
                    group.cancelAll()
                    return (value.0, value.1, candidate)
                case .failure(let error):
                    if Self.isCancellation(error), Task.isCancelled {
                        group.cancelAll()
                        throw CancellationError()
                    }
                    lastError = error
                    if Self.isClientError(error) { hasClientError = true }
                    attempts.append(Self.attemptLine(candidate, error))
                }
            }
            throw CandidateRaceError(lastError: lastError, attempts: attempts, hasClientError: hasClientError)
        }
    }

    /// One candidate route: conditional validators ride only
    /// the direct route (and only when a payload is on hand to
    /// fall back on — a 304 with no cached payload would
    /// otherwise "succeed" into an empty catalog). 304 and 2xx
    /// return; anything else throws for the race to log.
    private func fetchCandidate(_ candidate: URL, direct: URL, record: SourceRecord, isLarge: Bool) async throws -> (Data, HTTPURLResponse) {
        markRefreshProgress(record.id)
        var request = URLRequest(url: candidate)
        request.timeoutInterval = candidate == direct ? (isLarge ? 45 : 15) : 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        if candidate == direct, payloads[record.id] != nil {
            if let etag = record.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let modified = record.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        }
        let (data, http) = try await streamData(request: request, sourceID: record.id)
        if http.statusCode == 304 { return (data, http) }
        guard (200...299).contains(http.statusCode) else {
            throw StoreError.http(http.statusCode)
        }
        return (data, http)
    }

    private static func attemptLine(_ candidate: URL, _ error: Error) -> String {
        let detail = (error as? StoreError)?.message ?? briefError(error)
        return "\(candidate.host ?? candidate.absoluteString)：\(detail)"
    }

    private static func isClientError(_ error: Error) -> Bool {
        if let storeError = error as? StoreError,
           case .http(let code) = storeError,
           (400...499).contains(code) { return true }
        return false
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// One-line error identity for attempt logs: domain + code for
    /// URL errors, so a truncated card label never hides the cause.
    private static func briefError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            return "NSURLErrorDomain \(urlError.code.rawValue)"
        }
        if let storeError = error as? StoreError {
            return storeError.message
        }
        return error.localizedDescription
    }

    /// Downloads a response body via a download task (bulk transfer, not
    /// per-byte), publishing progress for the source card.
    private func streamData(request: URLRequest, sourceID: UUID) async throws -> (Data, HTTPURLResponse) {
        let downloader = SourceDownloader()
        let (fileURL, response) = try await downloader.download(request: request) { [weak self] fraction in
            Task { @MainActor in
                self?.refreshProgress[sourceID] = fraction
                self?.markRefreshProgress(sourceID)
            }
        }
        guard let http = response as? HTTPURLResponse else { throw StoreError.badResponse }
        let data = try Data(contentsOf: fileURL)
        try? FileManager.default.removeItem(at: fileURL)
        return (data, http)
    }

    /// Short card label + full detail for a refresh failure. The
    /// detail carries the error code, the reason, the source
    /// address and every route tried, so a failure is diagnosable
    /// from the phone instead of hiding behind a truncated label.
    private func describeError(_ error: Error, record: SourceRecord) -> (short: String, detail: String) {
        var attempts: [String] = []
        var underlying = error
        if let storeError = error as? StoreError, case .fetchFailed(let inner, let log) = storeError {
            underlying = inner
            attempts = log
        }
        let short: String
        var lines: [String] = []
        if let urlError = underlying as? URLError {
            short = "网络错误 \(urlError.code.rawValue)"
            lines.append("错误：NSURLErrorDomain \(urlError.code.rawValue)")
            lines.append("原因：\(urlError.localizedDescription)")
            if let failing = urlError.failingURL?.absoluteString {
                lines.append("失败地址：\(failing)")
            }
        } else if let storeError = underlying as? StoreError {
            short = storeError.message
            lines.append("错误：\(storeError.message)")
            if case .timeout = storeError {
                lines.append("原因：刷新长时间无进展（已下载数据不完整或服务器未响应）")
            }
        } else if let parseError = underlying as? SourceParseError {
            short = parseError.userMessage
            lines.append("错误：\(parseError.userMessage)")
        } else if underlying is DecodingError {
            short = "源数据解析失败（格式不正确）"
            lines.append("错误：源数据解析失败（格式不正确）")
        } else {
            short = underlying.localizedDescription
            lines.append("错误：\(underlying.localizedDescription)")
        }
        lines.append("源地址：\(record.urlString)")
        if !attempts.isEmpty {
            lines.append("尝试记录：")
            lines += attempts.map { "· \($0)" }
        }
        lines.append("时间：\(ISO8601DateFormatter().string(from: .now))")
        return (short, lines.joined(separator: "\n"))
    }

    enum StoreError: Error {
        case badResponse
        case http(Int)
        case timeout
        /// Every route failed; carries the last error plus the
        /// per-route attempt log for the detail view.
        case fetchFailed(underlying: Error, attempts: [String])

        var message: String {
            switch self {
            case .badResponse: return "源服务器无响应"
            case .http(let code): return "源服务器返回 \(code)"
            case .timeout: return "刷新超时，请稍后重试"
            case .fetchFailed(let underlying, _):
                if let storeError = underlying as? StoreError { return storeError.message }
                if let urlError = underlying as? URLError { return "网络错误 \(urlError.code.rawValue)" }
                return underlying.localizedDescription
            }
        }
    }

    // MARK: Installed state

    private var installedScanInFlight = false
    /// A rescan was requested while one was already running.
    /// The in-flight scan read the host state as of its start,
    /// so a request landing mid-scan (exactly when an install
    /// completes) must not be dropped: it queues one follow-up
    /// scan instead.
    private var installedScanQueued = false
    private var lastInstalledScanAt: Date?

    /// Rescans the host installed set. The scan itself (app-group
    /// container lookups, manifest decode, guest Applications
    /// enumeration + per-bundle Info.plist reads) runs off the main
    /// actor: it used to run synchronously on every tab switch,
    /// foreground return, and refresh, and at 20k+ catalog size the
    /// publish + rebuild churn around it read as a hang. Results
    /// publish only when the installed set actually changed, and
    /// unforced scans throttle to one per 1.5s.
    func refreshInstalled(force: Bool = false) {
        let now = Date()
        if !force, let last = lastInstalledScanAt, now.timeIntervalSince(last) < 1.5 { return }
        guard !installedScanInFlight else {
            installedScanQueued = true
            return
        }
        installedScanInFlight = true
        lastInstalledScanAt = now
        let records = dispatchRecords
        Task.detached(priority: .utility) {
            let scan = ContainerBridge.shared.scanInstalledApps(records: records)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.installedScanInFlight = false
                // The box's own entry always versions from
                // the built-in constants: the host manifest
                // or a leftover guest bundle can name another
                // build, which must never reappear as an
                // available box update.
                var apps = scan.apps
                apps[Self.ownBundleID] = Self.ownInstalledApp(existing: apps[Self.ownBundleID])
                // Alias expansion: catalog lookups key on the
                // source-declared ID, scans key on the real
                // one. Mirror each installed app under its
                // source IDs so every lookup (state, updates,
                // uninstall) resolves; the InstalledApp still
                // carries the real ID. A source ID that is
                // itself a real installed ID is never shadowed.
                for (sourceBID, realBID) in self.bidAliases where apps[sourceBID] == nil {
                    if let app = apps[realBID] { apps[sourceBID] = app }
                }
                if self.installed != apps {
                    self.installed = apps
                }
                // Cache-first GitHub list: confirmed releases from
                // the last round render immediately instead of
                // waiting for a fresh serial check (Jonny
                // 2026-12-22).
                self.seedGitHubUpdatesFromCache()
                // Records an authoritative scan contradicts are deleted
                // for good: left in place, a later scan whose sources
                // transiently fail would resurrect the uninstalled app.
                if scan.hasAuthoritativeSource, !scan.contradictedRecordBIDs.isEmpty {
                    for bid in scan.contradictedRecordBIDs {
                        self.dispatchRecords.removeValue(forKey: bid)
                    }
                    self.saveDispatchRecords()
                }
                // A rescan requested mid-scan runs now, against
                // the host state as it stands after this scan.
                if self.installedScanQueued {
                    self.installedScanQueued = false
                    self.refreshInstalled(force: true)
                }
            }
        }
    }

    // MARK: Bundle-ID aliases (source placeholder IDs)

    /// Records that a catalog entry's source-declared ID
    /// installs under a different real bundle ID. No-op when
    /// they match or the real ID is unknown.
    func recordBIDAlias(source: String, real: String?) {
        guard let real, !real.isEmpty, real != source else { return }
        guard bidAliases[source] != real else { return }
        bidAliases[source] = real
        saveBIDAliases()
        // Make the alias visible to catalog lookups at once
        // when the app is already installed.
        if installed[source] == nil, let app = installed[real] {
            installed[source] = app
        }
    }

    /// The install identity for a catalog (source) ID.
    func realBID(forSourceBID source: String) -> String {
        bidAliases[source] ?? source
    }

    /// Installed record for a catalog (source) ID, resolved
    /// through the alias map.
    func installedApp(forSourceBID source: String) -> InstalledApp? {
        installed[realBID(forSourceBID: source)] ?? installed[source]
    }

    private func saveBIDAliases() {
        guard let data = try? JSONEncoder().encode(bidAliases) else { return }
        StateFiles.write(data, to: "bid-aliases.json")
        UserDefaults.standard.set(data, forKey: bidAliasesKey)
    }

    private func loadBIDAliases() {
        let validate: (Data) -> Bool = { data in
            (try? JSONDecoder().decode([String: String].self, from: data)) != nil
        }
        if let data = StateFiles.load("bid-aliases.json", validate: validate),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            bidAliases = decoded
            return
        }
        if let legacy = UserDefaults.standard.data(forKey: bidAliasesKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: legacy) {
            bidAliases = decoded
        }
    }

    func recordDispatch(bundleID: String, version: String, build: String?, container: String, succeeded: Bool) {
        dispatchRecords[bundleID] = DispatchRecord(
            bundleIdentifier: bundleID,
            version: version,
            build: build,
            container: container,
            succeeded: succeeded,
            finishedAt: Date()
        )
        saveDispatchRecords()
        if succeeded {
            // Flip to 已安装 immediately (host confirmation already arrived);
            // the host manifest may lag a few seconds behind.
            let optimistic = InstalledApp(
                bundleIdentifier: bundleID,
                name: installed[bundleID]?.name ?? bundleID,
                version: version,
                build: build,
                folder: installed[bundleID]?.folder,
                origin: installed[bundleID]?.origin ?? .record,
                installedAt: Date()
            )
            installed[bundleID] = optimistic
            // Mirror under source IDs aliased to this real ID
            // so the catalog row flips in the same beat.
            for (sourceBID, realBID) in bidAliases where realBID == bundleID {
                installed[sourceBID] = optimistic
            }
            verifyInstalledInBackground(bundleID: bundleID)
        }
        refreshInstalled(force: true)
    }

    /// Polls the host installed list after an install so the
    /// optimistic entry reconciles with the host's own record
    /// (version, build, folder) as soon as the host publishes
    /// it. Scans are forced (a throttled or dropped scan once
    /// left the finished update on the badge until a manual
    /// refresh) and the loop runs until a physical scan
    /// confirms the dispatched version — or a newer one —
    /// is installed, up to ~2 minutes of host lag.
    private func verifyInstalledInBackground(bundleID: String) {
        Task { @MainActor in
            for delay in [1.0, 2.0, 4.0, 8.0, 15.0, 30.0, 60.0] {
                try? await Task.sleep(for: .seconds(delay))
                refreshInstalled(force: true)
                // Give the forced scan a beat to publish before
                // judging; the next iteration rescans anyway.
                try? await Task.sleep(for: .milliseconds(800))
                guard let current = installed[bundleID],
                      current.origin == .zContainer || current.origin == .liveContainer,
                      let currentVersion = current.version else { continue }
                guard let expected = dispatchRecords[bundleID]?.version else { return }
                let expectedBuild = dispatchRecords[bundleID]?.build
                if !VersionCompare.isNewer(
                    version: expected, build: expectedBuild,
                    than: currentVersion, installedBuild: current.build
                ) {
                    return
                }
            }
        }
    }

    // MARK: Persistence

    private var cacheRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let root = base.appending(path: "SourceCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cacheURL(for id: UUID) -> URL {
        cacheRoot.appending(path: id.uuidString + ".json", directoryHint: .notDirectory)
    }

    private func cacheBackupURL(for id: UUID) -> URL {
        cacheRoot.appending(path: id.uuidString + ".json.bak", directoryHint: .notDirectory)
    }

    /// Rotates the previous cache to .bak, then atomically replaces it.
    /// Only called with data that already parsed successfully.
    private func writeCache(_ data: Data, for id: UUID) {
        let fm = FileManager.default
        let main = cacheURL(for: id)
        if fm.fileExists(atPath: main.path) {
            try? fm.removeItem(at: cacheBackupURL(for: id))
            try? fm.copyItem(at: main, to: cacheBackupURL(for: id))
        }
        try? data.write(to: main, options: [.atomic])
    }

    private func loadCachedPayloads() async {
        // Stale-while-revalidate cold start: paint from per-source
        // caches the moment each one parses, then let refreshes
        // update the page source by source. The 1.0.18 batched
        // publish made first paint wait for the slowest payload
        // (and, via an empty-rebuild race, could discard the
        // snapshot paint entirely).
        ColdStartLog.mark("cache load start")
        let snapshot = records
        let root = cacheRoot
        let fm = FileManager.default
        var cacheExists: [UUID: Bool] = [:]
        for record in snapshot {
            let main = root.appending(path: record.id.uuidString + ".json", directoryHint: .notDirectory)
            let backup = root.appending(path: record.id.uuidString + ".json.bak", directoryHint: .notDirectory)
            cacheExists[record.id] = fm.fileExists(atPath: main.path) || fm.fileExists(atPath: backup.path)
        }
        let perSourceCacheExists = cacheExists.values.contains(true)
        let snapshotExists = fm.fileExists(atPath: catalogSnapshotURL.path)
        hasCacheOnDisk = perSourceCacheExists || snapshotExists
        ColdStartLog.mark("cache inventory perSource=\(perSourceCacheExists) snapshot=\(snapshotExists) sources=\(snapshot.count)")
        // Snapshot load runs beside the payload load and is not
        // awaited here: its paint/stand-down guards handle either
        // finish order, and cacheLoaded must not wait on it.
        snapshotLoadTask = Task { await loadPersistedCatalog(perSourceCacheExists: perSourceCacheExists) }
        await withTaskGroup(of: (UUID, AltSource, Int)?.self) { group in
            for record in snapshot where cacheExists[record.id] == true {
                group.addTask {
                    let parseStart = Date()
                    let main = root.appending(path: record.id.uuidString + ".json", directoryHint: .notDirectory)
                    let backup = root.appending(path: record.id.uuidString + ".json.bak", directoryHint: .notDirectory)
                    var source: AltSource?
                    if let data = try? Data(contentsOf: main) {
                        source = try? SourceParser.parse(data, fallbackName: record.url?.host)
                    }
                    if source == nil, let data = try? Data(contentsOf: backup),
                       let recovered = try? SourceParser.parse(data, fallbackName: record.url?.host) {
                        // Main cache damaged (e.g. crash mid-write in an older
                        // build): restore the last-good copy.
                        source = recovered
                        try? data.write(to: main, options: [.atomic])
                    }
                    let parseMs = Int(Date().timeIntervalSince(parseStart) * 1000)
                    return source.map { (record.id, $0, parseMs) }
                }
            }
            // Incremental publish: each landed source paints right
            // away (payloads.didSet schedules the rebuild; the
            // rebuild publishes progressively unless the snapshot
            // already painted the complete stale catalog).
            for await item in group {
                guard let (id, source, parseMs) = item else { continue }
                await MainActor.run {
                    var source = source
                    // 1.0.74 identifier rename: a cached Apps
                    // payload under the legacy identifier is
                    // normalized to the new one for display, and
                    // its validators/freshness are cleared so the
                    // next refresh refetches unconditionally (a
                    // 304/TTL skip must never pin the old copy).
                    if source.identifier == Self.legacyDefaultSourceIdentifier,
                       self.records.first(where: { $0.id == id })?.urlString == Self.defaultSourceURL {
                        source.identifier = Self.defaultSourceIdentifier
                        if let i = self.records.firstIndex(where: { $0.id == id }) {
                            self.records[i].etag = nil
                            self.records[i].lastModified = nil
                            self.records[i].lastFetchedAt = nil
                            self.saveRecords()
                        }
                        ColdStartLog.mark("default source identifier migrated legacy->new, forced refetch")
                    }
                    if self.payloads[id] == nil {
                        self.payloads[id] = source
                    }
                    // Migration/repair: rebuild display metadata
                    // from cached payloads when missing or stale.
                    if self.metadata[id] == nil || self.metadata[id]?.appCount != source.apps.count {
                        self.metadata[id] = SourceMetadata(source: source)
                        self.saveMetadata()
                    }
                    ColdStartLog.mark("payload landed \(source.name) apps=\(source.apps.count) parseMs=\(parseMs)")
                }
            }
        }
        initialLoadComplete = true
        initialLoadInFlight = false
        ColdStartLog.mark("initial load complete payloads=\(payloads.count)")
        // Final rebuild: publishes the complete fresh catalog
        // (also the zero-cache case, where an empty catalog is
        // the truthful paint).
        catalogDirty = true
        scheduleRebuildIfNeeded()
        cacheLoaded = true
        ColdStartLog.mark("cacheLoaded")
        ColdStartLog.flush()
    }

    // MARK: Records / dispatch / metadata persistence
    //
    // File-backed with temp+rename writes and last-good backups
    // (StateFiles). Legacy UserDefaults copies are read once as a
    // migration fallback and kept updated as a secondary mirror.

    private func saveRecords() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        StateFiles.write(data, to: "records.json")
        UserDefaults.standard.set(data, forKey: recordsKey)
    }

    private func loadRecords() {
        let validate: (Data) -> Bool = { data in
            (try? JSONDecoder().decode([SourceRecord].self, from: data)) != nil
        }
        var decoded: [SourceRecord]?
        if let data = StateFiles.load("records.json", validate: validate) {
            decoded = try? JSONDecoder().decode([SourceRecord].self, from: data)
        }
        if decoded == nil, let legacy = UserDefaults.standard.data(forKey: recordsKey) {
            decoded = try? JSONDecoder().decode([SourceRecord].self, from: legacy)
        }
        guard let decoded else { return }
        // Repair pass: drop unusable entries, dedupe IDs and
        // normalized URLs (1.0.74 identifier rename: the seeded
        // Apps source and a manually re-added copy of the same
        // URL — plain or altstore://-wrapped — must collapse to
        // one record, first occurrence wins; fail closed, never
        // keep two records for one source URL).
        var seen: Set<UUID> = []
        var seenURLs: Set<String> = []
        records = decoded.compactMap { record in
            guard seen.insert(record.id).inserted else { return nil }
            if record.isLocalFile { return record }
            var record = record
            record.urlString = Self.normalizedSourceURLString(record.urlString)
            guard let url = record.url, url.scheme == "https" || url.scheme == "http" else { return nil }
            guard seenURLs.insert(record.urlString).inserted else { return nil }
            return record
        }
        // Persist the repaired/migrated state in the new format.
        saveRecords()
    }

    private func saveDispatchRecords() {
        guard let data = try? JSONEncoder().encode(dispatchRecords) else { return }
        StateFiles.write(data, to: "dispatch.json")
        UserDefaults.standard.set(data, forKey: dispatchKey)
    }

    private func loadDispatchRecords() {
        let validate: (Data) -> Bool = { data in
            (try? JSONDecoder().decode([String: DispatchRecord].self, from: data)) != nil
        }
        if let data = StateFiles.load("dispatch.json", validate: validate),
           let decoded = try? JSONDecoder().decode([String: DispatchRecord].self, from: data) {
            dispatchRecords = decoded
            return
        }
        if let legacy = UserDefaults.standard.data(forKey: dispatchKey),
           let decoded = try? JSONDecoder().decode([String: DispatchRecord].self, from: legacy) {
            dispatchRecords = decoded
            saveDispatchRecords()
        }
    }

    private func saveMetadata() {
        let encodable = Dictionary(uniqueKeysWithValues: metadata.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(encodable) else { return }
        StateFiles.write(data, to: "metadata.json")
    }

    private func loadMetadata() {
        let validate: (Data) -> Bool = { data in
            (try? JSONDecoder().decode([String: SourceMetadata].self, from: data)) != nil
        }
        guard let data = StateFiles.load("metadata.json", validate: validate),
              let decoded = try? JSONDecoder().decode([String: SourceMetadata].self, from: data) else { return }
        metadata = Dictionary(decoded.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        }, uniquingKeysWith: { _, new in new })
    }
}

/// Keeps the app-icon badge in step with the Dock 更新 badge
/// (Jonny 22:54): the same count, ignores and skips already
/// deducted. As a zContainer guest the count is published into the
/// Zeus group (`Zeus/Badges/com.jonny.sourcebox.json`) for the host
/// to draw on the desktop icon; standalone, the system app-icon
/// badge carries it. The two never fight: with a Zeus group the
/// host owns the badge, without one the system does.
@MainActor
enum IconBadgeSync {
    private static let lock = NSLock()
    private static var lastSynced: Int?

    static func sync(count: Int, force: Bool = false) {
        lock.lock()
        let changed = force || count != lastSynced
        if changed { lastSynced = count }
        lock.unlock()
        guard changed else { return }
        // Embedded: the badge always goes to the Zeus
        // Badges file the host desktop reads. The system
        // icon badge belongs to zContainer itself and
        // must never carry the box's update count.
        publishGuestBadge(count: count)
    }

    /// Guest badge protocol with the zContainer host: one file per
    /// guest under `Zeus/Badges/`, named by bundle ID, written
    /// atomically. The host validates and draws it on the icon
    /// (iOS badge spec: #FF383D, 26.4pt, font 16.3, overhang
    /// 11.3/11.6); count 0 clears it.
    private static func publishGuestBadge(count: Int) {
        guard let root = ContainerBridge.shared.zeusGroupRoot() else { return }
        let directory = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "Badges", directoryHint: .isDirectory)
        let file = directory.appending(path: "com.jonny.sourcebox.json", directoryHint: .notDirectory)
        let payload: [String: Any] = [
            "format": 1,
            "bundleIdentifier": "com.jonny.sourcebox",
            "count": count,
            "updatedAt": ISO8601DateFormatter().string(from: .now),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
    }

}

/// Publishes the host-triggered check's progress into the Zeus
/// group (`Zeus/UpdateChecks/com.jonny.sourcebox.json`) so the
/// host can tell a running check from a finished one and read
/// the settled count without waiting on the badge file alone.
/// Standalone (no Zeus group) this is a no-op: the system
/// badge already carries the count.
@MainActor
enum HostUpdateStatusSync {
    static func publish(state: String, count: Int) {
        guard let root = ContainerBridge.shared.zeusGroupRoot() else { return }
        let directory = root
            .appending(path: "Zeus", directoryHint: .isDirectory)
            .appending(path: "UpdateChecks", directoryHint: .isDirectory)
        let file = directory.appending(path: "com.jonny.sourcebox.json", directoryHint: .notDirectory)
        let payload: [String: Any] = [
            "format": 1,
            "bundleIdentifier": "com.jonny.sourcebox",
            "state": state,
            "count": count,
            "updatedAt": ISO8601DateFormatter().string(from: .now),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
    }
}
