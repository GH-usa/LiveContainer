//
//  ZCSourceBoxEntry.swift
//  LiveContainerSwiftUI
//
//  SourceBox 1.0.80 embedded in the zContainer host
//  (2.0.0.100): the box's own sources live in this
//  folder, adapted to run in the host process. This
//  file is the only entry the desktop needs —
//  `ZCSourceBoxScreen()` with no parameters — plus
//  the box's fixed identity, its process-wide state,
//  and the one-time migration that moves a
//  self-installed guest box's data in and then
//  uninstalls the guest.
//
//  Integration notes for the desktop side:
//  - Present `ZCSourceBoxScreen` inside the app's
//    environment (it reads `AppLaunchCoordinator`
//    from the environment when available; without
//    it, opening guests falls back to the
//    zcontainer:// launch link and the migration
//    cannot uninstall the guest).
//  - `Notification.Name.zcSourceBoxFocus` asks for
//    the box to come to the front (posted when the
//    box's own catalog entry is tapped open, and by
//    `ZCSourceBoxState.handleOpenURL` before the box
//    has ever been opened). userInfo may carry
//    "tab" (SourceBoxTab raw value) or "url"
//    (a sourcebox:// link to handle once ready).
//  - Route sourcebox:// links and shared IPA files
//    to `ZCSourceBoxState.handleOpenURL(_:)`; it
//    returns true when the box took the link.
//

import SwiftUI
import UIKit

/// The embedded box's fixed identity. The host's
/// Bundle.main is zContainer, so nothing in the box
/// may read its own bundle ID or version from the
/// bundle anymore: the catalog entry, the version
/// line and every self-update check key on these
/// constants. The box updates with zContainer.
enum ZCSourceBoxIdentity {
    static let bundleID = "com.jonny.sourcebox"
    static let version = "1.0.80"
    static let build = "87"
    static var versionLine: String { "SourceBox_\(version) (\(build))" }
    /// Shown wherever a self-update would have run.
    static let builtInMessage = "SourceBox 已内置在 zContainer 里，随 zContainer 一起更新，不再单独安装"
}

/// Whether the built-in box's window is on stage
/// (2.0.0.102): minimized into the shortcut bar it
/// is not, and its foreground work — the minute
/// auto-refresh, a video wallpaper — pauses instead
/// of running behind the desktop. Downloads never
/// pause. The cover presentation is always visible.
private struct SourceBoxWindowVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var sourceBoxWindowVisible: Bool {
        get { self[SourceBoxWindowVisibleKey.self] }
        set { self[SourceBoxWindowVisibleKey.self] = newValue }
    }
}

extension Notification.Name {
    /// Bring the embedded box to the front. The
    /// desktop listens to present/focus its window;
    /// the entry listens to switch tab / take a link.
    static let zcSourceBoxFocus = Notification.Name("sourcebox-embedded-focus")
}

/// Bridge to host objects the box needs outside a
/// view. `SharedModel` is reachable through
/// `DataManager.shared.model`; the coordinator only
/// exists in the SwiftUI environment, so the entry
/// captures it here (weakly) on first appearance.
@MainActor
enum ZCSourceBoxHost {
    private(set) static weak var coordinator: AppLaunchCoordinator?
    /// The desktop model, so opening a guest from the
    /// box can take the box's cover down first and
    /// bring the guest window forward (2.0.0.101).
    private(set) static weak var home: HomeScreenModel?
    /// The host router, so a zcontainer:// link that
    /// reaches the box (share queue, pending link)
    /// goes straight to the host instead of the
    /// box's download-link parser (2.0.0.101).
    private(set) static weak var router: HomeRouter?

    static func capture(_ coordinator: AppLaunchCoordinator?,
                        home: HomeScreenModel? = nil,
                        router: HomeRouter? = nil) {
        if let coordinator {
            self.coordinator = coordinator
        }
        if let home {
            self.home = home
        }
        if let router {
            self.router = router
        }
    }
}

/// Process-wide box state. Created exactly once,
/// after the migration has had its chance to move
/// the guest box's data into the host containers —
/// `SourceStore`/`DownloadEngine`/`SBWallpaperStore`
/// read their on-disk state in `init`, so creating
/// them before the migration would seed empty state
/// over the place the migrated data belongs.
/// Presenting or dismissing the box never recreates
/// them; downloads and catalog state survive the
/// window closing.
@MainActor
final class ZCSourceBoxState {
    private(set) static var created: ZCSourceBoxState?

    let store: SourceStore
    let downloads: DownloadEngine
    let wallpaper: SBWallpaperStore

    private init() {
        URLCache.shared.memoryCapacity = 16 * 1024 * 1024
        URLCache.shared.diskCapacity = 64 * 1024 * 1024
        store = SourceStore()
        downloads = DownloadEngine()
        wallpaper = SBWallpaperStore()
        let store = store
        let downloads = downloads
        downloads.onJobCompleted = { job in
            Task { @MainActor in
                await DispatchCoordinator.shared.dispatch(job: job, store: store, downloads: downloads)
            }
        }
        DispatchCoordinator.shared.checkPendingResults(store: store, downloads: downloads)
    }

    /// The shared state, creating it on first use.
    /// Only the entry (after migration) and the
    /// open-URL route for an already-opened box may
    /// call this; anything earlier must go through
    /// the focus notification so migration runs first.
    static var shared: ZCSourceBoxState {
        if let created { return created }
        // Lazy (2.0.0.102): nothing creates the box's
        // state before it is first opened — no store,
        // no download engine, no timers at cold start.
        LCUtils.zcLog("[ZC] sourcebox lazy: state created on first open")
        let state = ZCSourceBoxState()
        created = state
        return state
    }

    /// Handles sourcebox:// links and IPA files the
    /// host routes to the box. Returns true when the
    /// box took the link. Before the box has ever
    /// been opened this only asks the desktop to
    /// present it (migration runs on first open, then
    /// the entry replays the link).
    @discardableResult
    static func handleOpenURL(_ url: URL) -> Bool {
        guard let state = created else {
            NotificationCenter.default.post(
                name: .zcSourceBoxFocus, object: nil,
                userInfo: ["url": url.absoluteString]
            )
            return true
        }
        return state.handleOpenURL(url) != nil || isBoxLink(url)
    }

    private static func isBoxLink(_ url: URL) -> Bool {
        url.isFileURL || url.scheme?.lowercased() == "sourcebox"
    }

    /// The original SourceBoxApp open-URL handling:
    /// IPA files batch-import, sourcebox://share-in
    /// drains the share queue, sourcebox://check-updates
    /// runs the silent host-triggered check, anything
    /// else is a shared download/source link. Returns
    /// the tab to surface, if any.
    @discardableResult
    func handleOpenURL(_ url: URL) -> SourceBoxTab? {
        // The host's own links are not the box's
        // (2.0.0.101): zcontainer://livecontainer-launch
        // and zcontainer://zeus-request reach every
        // onOpenURL in the scene, the box's included,
        // and the download-link parser refused them
        // with a paste-an-IPA alert over the very open
        // or install they carried. The root router
        // handles them; the box only takes its own
        // links and download links.
        if let scheme = url.scheme?.lowercased(),
           !url.isFileURL,
           !["sourcebox", "http", "https", "altstore", "sidestore", "itms-services"].contains(scheme) {
            return nil
        }
        if url.isFileURL {
            if downloads.enqueueLocalFiles([url]) > 0 {
                return .downloads
            }
            store.globalError = "只支持 IPA 文件"
            return nil
        }
        if url.scheme?.lowercased() == "sourcebox",
           url.host?.lowercased() == "share-in" {
            return ShareInbox.drain(store: store, downloads: downloads)
        }
        if url.scheme?.lowercased() == "sourcebox",
           url.host?.lowercased() == "check-updates" {
            var backgroundID = UIBackgroundTaskIdentifier.invalid
            backgroundID = UIApplication.shared.beginBackgroundTask(
                withName: "sourcebox.host-update-check"
            ) {
                if backgroundID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundID)
                    backgroundID = .invalid
                }
            }
            let store = store
            Task { @MainActor in
                await store.hostTriggeredUpdateCheck()
                if backgroundID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundID)
                    backgroundID = .invalid
                }
            }
            return nil
        }
        return Self.handleSharedLink(url.absoluteString, store: store, downloads: downloads)
    }

    /// Shared link/text handling for deep links and
    /// the share queue: download links enqueue on the
    /// downloads page, source links are added as
    /// sources. Returns the landing tab, or nil when
    /// an error was surfaced instead. (Moved verbatim
    /// from SourceBoxApp.)
    @MainActor
    static func handleSharedLink(_ raw: String, store: SourceStore, downloads: DownloadEngine) -> SourceBoxTab? {
        // A host link arriving as shared text goes
        // straight to the host router, never through
        // the paste-link parser (2.0.0.101). A link
        // the person pastes into the download sheet
        // still gets the parser's refusal there.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("zcontainer://"),
           let url = URL(string: trimmed) {
            ZCSourceBoxHost.router?.dispatchURL(url)
            return nil
        }
        switch LinkDownloadParser.parse(raw) {
        case .success(let link):
            Task { @MainActor in
                var target = link
                if link.isManifest {
                    switch await LinkDownloadParser.resolveManifest(link.url) {
                    case .success(let ipaURL):
                        target = ParsedLink(url: ipaURL, isManifest: false, suggestedName: link.suggestedName, guessedVersion: link.guessedVersion)
                    case .failure(let error):
                        store.globalError = error.userMessage
                        return
                    }
                }
                downloads.enqueueLink(url: target.url, name: target.suggestedName, version: target.guessedVersion)
            }
            return .downloads
        case .failure(.looksLikeSource(let sourceURL)):
            store.addSource(urlString: sourceURL.absoluteString)
            return .sources
        case .failure(let error):
            store.globalError = error.userMessage
            return nil
        }
    }
}

/// The embedded box screen. No parameters: state is
/// the process-wide `ZCSourceBoxState`, created on
/// first open after migration. Lifecycle mirrors
/// the standalone app (scenePhase background hands
/// downloads to the background session, active
/// refreshes), plus appear/disappear for the box
/// window opening and closing inside the host —
/// minimizing the box window does not change the
/// host scene's phase.
struct ZCSourceBoxScreen: View {
    @Environment(AppLaunchCoordinator.self) private var coordinator: AppLaunchCoordinator?
    @Environment(HomeScreenModel.self) private var home: HomeScreenModel?
    @Environment(HomeRouter.self) private var router: HomeRouter?
    @Environment(\.scenePhase) private var scenePhase
    @State private var ready = false
    /// On stage or minimized into the shortcut bar
    /// (2.0.0.102); the cover is always on stage.
    @State private var windowVisible = true
    @State private var pendingTab: SourceBoxTab?
    @State private var pendingURL: URL?
    /// Mirror of scenePhase for the delayed inactive
    /// handoff check (environment reads inside a
    /// Task are unreliable).
    @State private var phaseMirror: ScenePhase = .active

    var body: some View {
        Group {
            if ready, let state = ZCSourceBoxState.created {
                // One wallpaper layer at the box root,
                // full-bleed; every page above it is
                // transparent (the standalone layout).
                ZStack {
                    WallpaperBackdrop()
                    RootView(pendingTab: $pendingTab)
                }
                .environment(\.sourceBoxWindowVisible, windowVisible)
                .environmentObject(state.store)
                .environmentObject(state.downloads)
                .environmentObject(state.wallpaper)
            } else {
                ZStack {
                    Color(uiColor: .systemGroupedBackground)
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在打开 SourceBox…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task { await prepare() }
        .onAppear {
            ZCSourceBoxHost.capture(coordinator, home: home, router: router)
            if ready { foreground() }
        }
        .onDisappear {
            // The box window closed/minimized inside
            // the host: hand downloads to the
            // background session exactly as the
            // standalone app did on backgrounding.
            // Idempotent with the scenePhase path.
            if ready {
                ZCSourceBoxState.created?.downloads.handleAppBackground()
            }
        }
        .onOpenURL { url in
            if ready, let state = ZCSourceBoxState.created {
                if let tab = state.handleOpenURL(url) {
                    pendingTab = tab
                }
            } else {
                pendingURL = url
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: MultitaskDockManager.hostWindowVisibilityNotification)) { note in
            guard note.userInfo?["uuid"] as? String
                    == MultitaskDockManager.builtinSourceBoxUUID,
                  let visible = note.userInfo?["visible"] as? Bool,
                  visible != windowVisible else { return }
            windowVisible = visible
            LCUtils.zcLog("[ZC] sourcebox lazy: window \(visible ? "visible, foreground work resumed" : "minimized, foreground refresh paused (downloads continue)")")
            if visible, ready {
                foreground()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .zcSourceBoxFocus)) { note in
            if let raw = note.userInfo?["tab"] as? Int,
               let tab = SourceBoxTab(rawValue: raw) {
                pendingTab = tab
            }
            if let link = note.userInfo?["url"] as? String,
               let url = URL(string: link) {
                if ready, let state = ZCSourceBoxState.created {
                    if let tab = state.handleOpenURL(url) {
                        pendingTab = tab
                    }
                } else {
                    pendingURL = url
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            phaseMirror = phase
            guard ready, let state = ZCSourceBoxState.created else { return }
            if phase == .background {
                state.downloads.handleAppBackground()
            } else if phase == .inactive {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    if phaseMirror != .active {
                        ZCSourceBoxState.created?.downloads.handleAppBackground()
                    }
                }
            }
            if phase == .active {
                foreground()
            }
        }
    }

    /// First open: capture the coordinator, migrate
    /// the guest box's data (once), then create the
    /// shared state so its inits read the migrated
    /// files. Later opens only retry a pending guest
    /// uninstall.
    private func prepare() async {
        ZCSourceBoxHost.capture(coordinator, home: home, router: router)
        if ZCSourceBoxState.created == nil {
            await ZCSourceBoxMigration.runIfNeeded(coordinator: coordinator)
            _ = ZCSourceBoxState.shared
            ready = true
            if let url = pendingURL {
                pendingURL = nil
                if let tab = ZCSourceBoxState.shared.handleOpenURL(url) {
                    pendingTab = tab
                }
            }
            foreground()
        } else {
            ready = true
            await ZCSourceBoxMigration.runIfNeeded(coordinator: coordinator)
        }
    }

    /// Returning to the foreground / reopening the
    /// box window: let the first frame render from
    /// cache, then reconcile installed state, resume
    /// downloads, drain the share queue, settle
    /// pending install results and check for updates
    /// (throttled inside).
    private func foreground() {
        guard windowVisible, let state = ZCSourceBoxState.created else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            state.store.refreshInstalled()
            state.downloads.resumeAfterForeground()
            if let tab = ShareInbox.drain(store: state.store, downloads: state.downloads) {
                pendingTab = tab
            }
            DispatchCoordinator.shared.checkPendingResults(store: state.store, downloads: state.downloads)
            state.store.autoRefreshIfNeeded()
        }
    }
}

// MARK: - Guest-box migration

/// One-time move of a self-installed guest box
/// (com.jonny.sourcebox) into the embedded box,
/// run on first open before the box state exists:
///
/// 1. Find the guest (SharedModel, falling back to
///    scanning Documents/Applications LCAppInfo
///    plists) and its data container home.
/// 2. Copy SourceBoxState/, SourceCache/ and
///    Downloads/ into the host's Application
///    Support, IconCache into the host's Caches —
///    staged beside the destination, verified
///    (records.json parses), then swapped in.
///    Existing built-in data is never overwritten:
///    a parseable non-empty host records.json skips
///    the copy entirely.
/// 3. Import sourcebox.* defaults from the guest's
///    preferences plist without overwriting keys
///    the host already has.
/// 4. Only after all of that, uninstall the guest
///    with its data. A running guest skips the
///    uninstall and retries on the next open; any
///    failure leaves the guest and its data
///    untouched. Everything lands in
///    Documents/Logs/SourceBox.log.
///
/// The GitHub token lives in the guest's keychain
/// and cannot be read from the host process; it is
/// not migrated and must be re-entered in the
/// embedded box.
@MainActor
enum ZCSourceBoxMigration {
    private static let markerKey = "sourcebox.embeddedMigration.v1"
    private static var lastLoggedSkip: String?

    static func runIfNeeded(coordinator: AppLaunchCoordinator?) async {
        let defaults = UserDefaults.standard
        let marker = defaults.string(forKey: markerKey)
        guard marker != "done" else { return }

        let model = DataManager.shared.model
        let guest = (model.apps + model.hiddenApps).first {
            $0.bundleIdentifier == ZCSourceBoxIdentity.bundleID
        }
        let guestHome = guest.flatMap { home(of: $0) } ?? scannedGuestHome()

        guard let guestHome else {
            // No guest box installed: nothing to move,
            // and a guest installed later on purpose
            // is left alone.
            defaults.set("done", forKey: markerKey)
            log("no guest box found, migration marked done")
            return
        }

        if marker != "copied" {
            if hostHasBuiltInData() {
                // Built-in data already exists (the box
                // was used, or an earlier copy landed
                // without its marker): never overwrite
                // it, and never uninstall the guest on
                // a guess that its data is what landed.
                logSkipOnce("built-in data already present, copy skipped, guest left installed")
                return
            }
            let copied = await copyGuestData(from: guestHome)
            guard copied else {
                log("copy failed, guest and its data left untouched")
                return
            }
            importDefaults(from: guestHome)
            defaults.set("copied", forKey: markerKey)
            log("guest data copied into host containers")
        }

        // Uninstall step (also the retry path when an
        // earlier open copied but the guest was
        // running).
        guard let guest else {
            logSkipOnce("data copied but guest model not found, uninstall deferred")
            return
        }
        guard !isRunning(guest) else {
            logSkipOnce("guest box is running, uninstall deferred to next open")
            return
        }
        guard let coordinator else {
            logSkipOnce("no coordinator in environment, uninstall deferred")
            return
        }
        await coordinator.uninstall(guest, deletingData: true)
        let stillInstalled = (model.apps + model.hiddenApps).contains { $0 === guest }
        if stillInstalled {
            // The coordinator surfaces its own alert
            // for this; a background migration must
            // not pop one over the desktop.
            coordinator.errorMessage = nil
            log("guest uninstall did not take, will retry next open")
            return
        }
        defaults.set("done", forKey: markerKey)
        log("guest box uninstalled, migration done")
    }

    // MARK: Locating the guest

    /// The guest's data home: the container holding
    /// its SourceBoxState if one does, else the
    /// selected/first container.
    private static func home(of guest: LCAppModel) -> URL? {
        let containers = guest.uiContainers
        guard !containers.isEmpty else { return nil }
        let ordered = ([guest.uiSelectedContainer].compactMap { $0 }
            + containers.filter { $0 !== guest.uiSelectedContainer })
        for container in ordered {
            let records = container.containerURL
                .appending(path: "Library/Application Support/SourceBoxState/records.json")
            if FileManager.default.fileExists(atPath: records.path) {
                return container.containerURL
            }
        }
        return ordered.first?.containerURL
    }

    /// Fallback when the model has no guest entry:
    /// scan the bundle folders' LCAppInfo.plist for
    /// the box's original bundle ID and resolve its
    /// container folder by hand.
    private static func scannedGuestHome() -> URL? {
        let fm = FileManager.default
        let roots: [(bundles: URL, data: URL)] = [
            (LCPath.bundlePath, LCPath.dataPath),
            (LCPath.lcGroupBundlePath, LCPath.lcGroupDataPath),
        ]
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root.bundles, includingPropertiesForKeys: nil) else { continue }
            for bundle in entries where bundle.pathExtension == "app" {
                let infoURL = bundle.appending(path: "LCAppInfo.plist")
                guard let data = try? Data(contentsOf: infoURL),
                      let info = try? PropertyListSerialization.propertyList(
                        from: data, format: nil) as? [String: Any],
                      info["LCOrignalBundleIdentifier"] as? String
                        == ZCSourceBoxIdentity.bundleID else { continue }
                var folders: [String] = []
                if let containers = info["LCContainers"] as? [[String: Any]] {
                    folders = containers.compactMap { $0["folderName"] as? String }
                } else if let legacy = info["LCDataUUID"] as? String {
                    folders = [legacy]
                }
                for folder in folders where isSingleFolder(folder) {
                    let home = root.data.appending(path: folder, directoryHint: .isDirectory)
                    let records = home.appending(
                        path: "Library/Application Support/SourceBoxState/records.json")
                    if fm.fileExists(atPath: records.path) {
                        return home
                    }
                }
                if let folder = folders.first(where: isSingleFolder) {
                    return root.data.appending(path: folder, directoryHint: .isDirectory)
                }
            }
        }
        return nil
    }

    private static func isSingleFolder(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }

    private static func isRunning(_ guest: LCAppModel) -> Bool {
        if guest.isAppRunning { return true }
        return guest.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || MultitaskDockManager.shared.hasWindow(container: container.folderName)
        }
    }

    // MARK: Copying

    private static var hostSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }

    private static var hostCaches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
    }

    /// Meaningful built-in data: a records.json that
    /// parses to a non-empty source list.
    private static func hostHasBuiltInData() -> Bool {
        let records = hostSupport.appending(path: "SourceBoxState/records.json")
        return parseableRecords(at: records)
    }

    private nonisolated static func parseableRecords(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [Any],
              !rows.isEmpty else { return false }
        return true
    }

    /// Copies the four data directories, staged and
    /// verified before anything is swapped in.
    /// Returns false on any failure, with the host
    /// destinations untouched (staging removed).
    private static func copyGuestData(from guestHome: URL) async -> Bool {
        let guestSupport = guestHome.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let guestCaches = guestHome.appending(path: "Library/Caches", directoryHint: .isDirectory)
        let pairs: [(source: URL, destination: URL, required: Bool)] = [
            (guestSupport.appending(path: "SourceBoxState", directoryHint: .isDirectory),
             hostSupport.appending(path: "SourceBoxState", directoryHint: .isDirectory), true),
            (guestSupport.appending(path: "SourceCache", directoryHint: .isDirectory),
             hostSupport.appending(path: "SourceCache", directoryHint: .isDirectory), false),
            (guestSupport.appending(path: "Downloads", directoryHint: .isDirectory),
             hostSupport.appending(path: "Downloads", directoryHint: .isDirectory), false),
            (guestCaches.appending(path: "IconCache", directoryHint: .isDirectory),
             hostCaches.appending(path: "IconCache", directoryHint: .isDirectory), false),
        ]
        // File work off the main actor: Downloads can
        // hold whole IPAs.
        let result = await Task.detached(priority: .userInitiated) {
            stageAndSwap(pairs)
        }.value
        for line in result.lines { log(line) }
        return result.ok
    }

    private nonisolated static func stageAndSwap(
        _ pairs: [(source: URL, destination: URL, required: Bool)]
    ) -> (ok: Bool, lines: [String]) {
        let fm = FileManager.default
        var lines: [String] = []
        var staged: [(staging: URL, destination: URL)] = []
        func cleanupStaging() {
            for entry in staged { try? fm.removeItem(at: entry.staging) }
        }

        for pair in pairs {
            let name = pair.destination.lastPathComponent
            var isDirectory: ObjCBool = false
            let sourceExists = fm.fileExists(atPath: pair.source.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
            if !sourceExists {
                if pair.required {
                    lines.append("\(name): guest directory missing, aborting")
                    cleanupStaging()
                    return (false, lines)
                }
                lines.append("\(name): guest directory missing, skipped")
                continue
            }
            // A non-empty host destination is built-in
            // data; never overwrite it. (SourceBoxState
            // reaching here means records.json was not
            // meaningful, but other state files may
            // still be the user's — same rule.)
            if let existing = try? fm.contentsOfDirectory(atPath: pair.destination.path),
               !existing.isEmpty {
                lines.append("\(name): host directory already has data, skipped")
                continue
            }
            let staging = pair.destination.deletingLastPathComponent()
                .appending(path: ".\(name).migrating-\(UUID().uuidString)", directoryHint: .isDirectory)
            do {
                try fm.createDirectory(
                    at: pair.destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try fm.copyItem(at: pair.source, to: staging)
            } catch {
                lines.append("\(name): copy failed (\(error.localizedDescription)), aborting")
                try? fm.removeItem(at: staging)
                cleanupStaging()
                return (false, lines)
            }
            staged.append((staging, pair.destination))
            lines.append("\(name): staged")
        }

        // Verify before swapping: the staged records
        // (or its last-good backup, which the store
        // itself falls back to) must parse.
        if let state = staged.first(where: { $0.destination.lastPathComponent == "SourceBoxState" }) {
            let records = state.staging.appending(path: "records.json")
            let backup = state.staging.appending(path: "records.json.bak")
            guard parseableRecords(at: records) || parseableRecords(at: backup) else {
                lines.append("records.json does not parse, aborting")
                cleanupStaging()
                return (false, lines)
            }
            lines.append("records.json verified")
        } else {
            // SourceBoxState was skipped for existing
            // host data while records were not
            // meaningful — refuse to call that a
            // migration.
            lines.append("SourceBoxState not staged, aborting")
            cleanupStaging()
            return (false, lines)
        }

        for entry in staged {
            do {
                // Destination is absent or an empty
                // directory (checked above).
                try? fm.removeItem(at: entry.destination)
                try fm.moveItem(at: entry.staging, to: entry.destination)
                lines.append("\(entry.destination.lastPathComponent): in place")
            } catch {
                lines.append("\(entry.destination.lastPathComponent): swap failed (\(error.localizedDescription))")
                cleanupStaging()
                return (false, lines)
            }
        }
        return (true, lines)
    }

    /// Imports sourcebox.* keys from the guest's
    /// preferences plist, never overwriting a key
    /// the host already has (the migration marker
    /// included). The GitHub token is in the guest
    /// keychain, unreadable here, and is not moved.
    private static func importDefaults(from guestHome: URL) {
        let plist = guestHome.appending(
            path: "Library/Preferences/\(ZCSourceBoxIdentity.bundleID).plist")
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any] else {
            log("guest preferences plist unreadable, defaults not imported")
            return
        }
        let defaults = UserDefaults.standard
        var imported = 0
        for (key, value) in dict where key.hasPrefix("sourcebox.") && key != markerKey {
            guard defaults.object(forKey: key) == nil else { continue }
            defaults.set(value, forKey: key)
            imported += 1
        }
        log("imported \(imported) sourcebox.* defaults keys (GitHub token stays in guest keychain, re-enter it)")
    }

    // MARK: Log

    private static func logSkipOnce(_ message: String) {
        guard lastLoggedSkip != message else { return }
        lastLoggedSkip = message
        log(message)
    }

    /// Documents/Logs/SourceBox.log, bounded like
    /// the box's other logs.
    private static func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [migration] \(message)\n"
        let fm = FileManager.default
        let dir = LCPath.docPath.appending(path: "Logs", directoryHint: .isDirectory)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "SourceBox.log", directoryHint: .notDirectory)
        if let attrs = try? fm.attributesOfItem(atPath: file.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size > 256 * 1024,
           let data = try? Data(contentsOf: file) {
            try? data.suffix(64 * 1024).write(to: file, options: [.atomic])
        }
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file, options: [.atomic])
        }
    }
}
