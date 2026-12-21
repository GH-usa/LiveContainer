//
//  SigningWidgetState.swift
//  LiveContainerSwiftUI
//
//  The signing widget's data (2.0.0.51): the apps
//  SideStore signed, read from its own database in
//  the Zeus app group, and the refresh the widget's
//  button asks for. The refresh itself is SideStore's
//  existing background channel — the one the Refresh
//  All Apps shortcut uses — reached by notification,
//  since the SideStoreSupport module builds after
//  this one and can't be imported here. Nothing here
//  touches signing; it reads dates and asks.
//

import Foundation
import Observation
import SQLite3
import UIKit

/// One app SideStore signed, as the widget shows it.
struct SignedApp: Identifiable, Equatable, Sendable {
    /// Its bundle ID.
    let id: String
    /// Its name.
    let name: String
    /// When SideStore last refreshed it, and when the
    /// signature runs out: the countdown ring's span,
    /// as SideStore's own widget takes it (2.0.0.72).
    let refreshedDate: Date
    let expirationDate: Date
    /// Its icon at SideStore, for apps zContainer
    /// doesn't hold a copy of.
    let iconURL: URL?

    /// Calendar days until the signature expires,
    /// counted SideStore's way (start of day to start
    /// of day); negative once the day has passed.
    var daysRemaining: Int {
        expirationDate.numberOfCalendarDays(since: Date())
    }

    /// Whether the signature's moment has passed, the
    /// wide widget's expired test in SideStore's
    /// source (2.0.0.72).
    var isExpired: Bool {
        Date() > expirationDate
    }
}

extension Date {
    /// Calendar days from another date's start of day
    /// to this one's: SideStore's numberOfCalendarDays
    /// (AltStoreCore Date+RelativeDate, Riley Testut),
    /// the count its widget's countdown runs on.
    func numberOfCalendarDays(since date: Date) -> Int {
        let today = Calendar.current.startOfDay(for: self)
        let previousDay = Calendar.current.startOfDay(for: date)
        let components = Calendar.current.dateComponents([.day], from: previousDay, to: today)
        return components.day ?? 0
    }
}

@MainActor
@Observable
final class SigningWidgetState {
    static let shared = SigningWidgetState()

    /// The signed apps, most urgent first.
    private(set) var apps: [SignedApp] = []
    /// Whether the database has been read at least once.
    private(set) var hasLoaded = false
    /// Whether a refresh is running.
    private(set) var isRefreshing = false
    /// The last refresh's error, in SideStore's words.
    private(set) var refreshError: String?

    private var finishObserver: NSObjectProtocol?
    private var timeoutTask: Task<Void, Never>?

    private init() {
        finishObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("ZCRefreshFinished"), object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.refreshFinished(error: note.userInfo?["error"] as? String)
            }
        }
        // SideStore refreshes in its own process and
        // the store changes under us: re-read when
        // the scene activates again (2.0.0.55), so
        // coming back from SideStore shows fresh days
        // instead of the last read's.
        NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadIfStoreChanged()
            }
        }
    }

    /// Store reads actually run this process, and
    /// reloads the stamp turned away (2.0.0.73
    /// heat sampler counters).
    private(set) var readCount = 0
    private(set) var skippedCount = 0

    /// The candidate stores the last discovery
    /// found; rediscovered only when none of them
    /// exists any more (2.0.0.73). Discovery walks
    /// the guest container a few levels deep, and
    /// the .72 device log showed it — with the
    /// half-megabyte store copy and SQLite read
    /// behind it — running three times inside one
    /// second, on the main thread, at every
    /// activation: the widget cell's task, the
    /// channel's start, and the activation observer
    /// each re-read the same unchanged store.
    private var discoveredStores: [URL] = []
    private var hasDiscoveredStores = false
    private var lastEmptyDiscoveryAt: Date = .distantPast
    /// The stores the last completed read used,
    /// for the diagnostics diet below.
    private var lastReadStores: [URL] = []
    /// The stores' stamp at the last completed
    /// read: path, size and modification time of
    /// each store and its WAL sidecars, so a
    /// SideStore write that lands only in the WAL
    /// still moves it (2.0.0.73; the stamp before
    /// read only the .sqlite file's date).
    private var lastStamp: String?
    private var isReading = false
    private var pendingReloadForce: Bool?

    private func reloadIfStoreChanged() {
        // The stamp dedup lives in reload now
        // (2.0.0.73); an activation with no
        // SideStore write since the last read
        // costs a few file stats, not a re-read.
        reload()
    }

    /// Called when a refresh finishes, for the widget
    /// app's channel to answer its request.
    var onRefreshFinished: ((String?) -> Void)?

    /// Resolves a signed app's real icon for the
    /// Widget app's snapshot (2.0.0.73), set by the
    /// channel from the desktop's models: the state
    /// holds no model of its own, and the Widget app
    /// can't reach the icons zContainer holds.
    var iconImageProvider: (@MainActor (String) -> UIImage?)?

    /// Reads the signed apps again, and writes them
    /// where the Widget app reads them (2.0.0.51):
    /// the host serves the data read-only, the app
    /// never opens SideStore's store itself. An
    /// unchanged store skips the read (2.0.0.73),
    /// and a read past the first runs off the main
    /// thread: copying the store aside and opening
    /// it with SQLite is main-thread hitch work
    /// the desktop used to pay at every activation.
    func reload() {
        reload(force: false)
    }

    private func reload(force: Bool) {
        if isReading {
            pendingReloadForce = (pendingReloadForce ?? false) || force
            return
        }
        let stores = currentStores()
        let stamp = Self.stamp(of: stores)
        if hasLoaded, !force, stamp == lastStamp {
            skippedCount += 1
            // The Widget app's copy could have been
            // cleared under us; an unchanged store
            // still owes it the file.
            if !Self.appsFileExists() {
                writeAppsFile(apps)
            }
            return
        }
        if !hasLoaded {
            // The first read stays synchronous
            // (2.0.0.73): the launch cover is up,
            // the widget's first frame gets its
            // data at once, and the read's cost
            // lands where no frame is watched.
            publish(Self.readSignedApps(stores: stores, verbose: true), stores: stores, stamp: stamp)
            return
        }
        isReading = true
        let verbose = stores != lastReadStores
        Task { @MainActor in
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.readSignedApps(stores: stores, verbose: verbose)
            }.value
            publish(loaded, stores: stores, stamp: stamp)
            isReading = false
            if let pending = pendingReloadForce {
                pendingReloadForce = nil
                reload(force: pending)
            }
        }
    }

    /// Lands a finished read: the stamp and stores
    /// it read from, the apps when they moved, and
    /// the Widget app's file when its contents
    /// would change.
    private func publish(_ loaded: [SignedApp], stores: [URL], stamp: String) {
        readCount += 1
        lastStamp = stamp
        lastReadStores = stores
        let changed = loaded != apps
        if changed {
            apps = loaded
        }
        hasLoaded = true
        // The icons folder's absence also writes
        // (2.0.0.73): the first read after the
        // update that added snapshot icons must
        // land them even when the apps didn't move.
        if changed || !Self.appsFileExists() || !Self.iconsDirectoryExists() {
            writeAppsFile(loaded)
        }
        LCUtils.zcLog("[ZC] signing widget read \(loaded.count) signed apps")
    }

    /// The stores to read: the discovered ones
    /// that still exist, rediscovered when none
    /// does. An empty discovery (SideStore hasn't
    /// run yet) retries at most every 30 seconds
    /// instead of walking the container at every
    /// activation.
    private func currentStores() -> [URL] {
        let existing = discoveredStores.filter { FileManager.default.fileExists(atPath: $0.path) }
        if hasDiscoveredStores, !existing.isEmpty {
            return existing
        }
        if hasDiscoveredStores, discoveredStores.isEmpty,
           Date.now.timeIntervalSince(lastEmptyDiscoveryAt) < 30 {
            return []
        }
        let found = Self.discoverStores()
        discoveredStores = found
        hasDiscoveredStores = true
        if found.isEmpty {
            lastEmptyDiscoveryAt = .now
        }
        return found
    }

    /// The stores' stamp: each store's path with
    /// the size and modification time of the store
    /// file and its WAL sidecars.
    private static func stamp(of stores: [URL]) -> String {
        stores.map { store in
            [store.path, store.path + "-wal", store.path + "-shm"].map { path in
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                let size = attributes?[.size] as? Int ?? -1
                let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
                return "\(size)@\(modified)"
            }.joined(separator: ",")
        }.joined(separator: ";")
    }

    /// Whether the Widget app's data file is
    /// where it reads it.
    private static func appsFileExists() -> Bool {
        guard let root = ZeusGroup.root else {
            return false
        }
        let file = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "SigningWidget", directoryHint: .isDirectory)
            .appending(path: "apps.json", directoryHint: .notDirectory)
        return FileManager.default.fileExists(atPath: file.path)
    }

    private static func iconsDirectoryExists() -> Bool {
        guard let root = ZeusGroup.root else {
            return true
        }
        let directory = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "SigningWidget", directoryHint: .isDirectory)
            .appending(path: "icons", directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The signed apps as the Widget app reads them:
    /// `<group>/zContainer/SigningWidget/apps.json`,
    /// with each app's real icon written beside it
    /// under `icons/` (2.0.0.73): the Widget app
    /// shows the PNG the snapshot names instead of
    /// a placeholder, since SideStore's installed
    /// table carries no icon link of its own.
    private func writeAppsFile(_ apps: [SignedApp]) {
        guard let root = ZeusGroup.root else {
            return
        }
        let directory = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "SigningWidget", directoryHint: .isDirectory)
        let iconsDirectory = directory.appending(path: "icons", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: iconsDirectory, withIntermediateDirectories: true)
        var writtenIcons: Set<String> = []
        let payload: [String: Any] = [
            "updatedAt": Date().timeIntervalSince1970,
            "apps": apps.map { app in
                var entry: [String: Any] = [
                    "name": app.name,
                    "bundleId": app.id,
                    "daysRemaining": app.daysRemaining,
                    // The countdown's span (2.0.0.72), so
                    // the Widget app can draw SideStore's
                    // ring fraction instead of days over 7.
                    "refreshedAt": app.refreshedDate.timeIntervalSince1970,
                    "expiresAt": app.expirationDate.timeIntervalSince1970,
                    "iconURL": app.iconURL?.absoluteString ?? NSNull(),
                ]
                if let iconFile = writeIcon(for: app, in: iconsDirectory) {
                    entry["iconFile"] = "icons/\(iconFile)"
                    writtenIcons.insert(iconFile)
                } else {
                    entry["iconFile"] = NSNull()
                }
                return entry
            },
        ]
        // Icons of apps no longer signed leave with them.
        if let files = try? FileManager.default.contentsOfDirectory(atPath: iconsDirectory.path) {
            for file in files where file.hasSuffix(".png") && !writtenIcons.contains(file) {
                try? FileManager.default.removeItem(at: iconsDirectory.appending(path: file))
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appending(path: "apps.json", directoryHint: .notDirectory), options: [.atomic])
    }

    /// One app's icon as a PNG in the snapshot's
    /// icons folder, named for its bundle ID: the
    /// desktop's own drawing where zContainer holds
    /// the app, zContainer's own icon for itself,
    /// nothing otherwise (the Widget app falls back
    /// to the snapshot's icon link).
    private func writeIcon(for app: SignedApp, in directory: URL) -> String? {
        let image = iconImageProvider?(app.id)
            ?? (app.id == Bundle.main.bundleIdentifier ? Self.hostIconImage() : nil)
        guard let image, let data = Self.iconPNG(image) else {
            return nil
        }
        let safe = app.id.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_"
                ? Character(scalar) : "_"
        }
        let fileName = "\(String(safe)).png"
        do {
            try data.write(to: directory.appending(path: fileName), options: [.atomic])
            return fileName
        } catch {
            LCUtils.zcLog("[ZC] signing widget icon write failed \(app.id): \(error.localizedDescription)")
            return nil
        }
    }

    /// zContainer's own icon from its bundle's icon
    /// files, the largest loose PNG it carries.
    private static func hostIconImage() -> UIImage? {
        let bundle = Bundle.main
        let icons = (bundle.infoDictionary?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = icons?["CFBundleIconFiles"] as? [String] ?? []
        var best: (image: UIImage, pixels: CGFloat)?
        for file in files {
            for scale in ["@3x", "@2x", ""] {
                guard let url = bundle.url(forResource: file + scale, withExtension: "png"),
                      let image = UIImage(contentsOfFile: url.path) else {
                    continue
                }
                let pixels = image.size.width * image.scale
                if best == nil || pixels > best!.pixels {
                    best = (image, pixels)
                }
            }
        }
        return best?.image
    }

    /// An icon at snapshot size: 144 pixels across
    /// is three times the Widget app's 48-point row.
    private static func iconPNG(_ image: UIImage) -> Data? {
        let target: CGFloat = 144
        let size = image.size
        guard size.width > 0, size.height > 0 else {
            return image.pngData()
        }
        let scale = target / max(size.width, size.height)
        guard scale < 1 else {
            return image.pngData()
        }
        let targetSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }.pngData()
    }

    /// Asks SideStore to refresh every app, in the
    /// background, through its existing channel.
    func refreshAll() {
        guard !isRefreshing else {
            return
        }
        isRefreshing = true
        refreshError = nil
        NotificationCenter.default.post(name: Notification.Name("ZCRefreshAllRequested"), object: nil)
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled, let self, isRefreshing else {
                return
            }
            refreshFinished(error: "zc.home.signingRefreshTimeout".loc)
        }
        LCUtils.zcLog("[ZC] signing widget refresh requested")
    }

    private func refreshFinished(error: String?) {
        guard isRefreshing else {
            return
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        isRefreshing = false
        refreshError = error
        // The refresh just rewrote the store; read
        // it even if the stamp somehow stands
        // still (2.0.0.73).
        reload(force: true)
        onRefreshFinished?(error)
        LCUtils.zcLog("[ZC] signing widget refresh finished error=\(error ?? "none")")
    }

    // MARK: Reading SideStore's database

    /// The signed apps from every SideStore CoreData
    /// store this install can hold (2.0.0.57). Which
    /// folder SideStore's store lands in depends on
    /// how the install was signed: the app group's
    /// Database folder when the group hooks answer,
    /// the guest's own Application Support when they
    /// don't, and an install that changed signing
    /// route (AltStore-signed after a Zeus-group one,
    /// or the reverse) can hold both — one of them
    /// empty or stale. Reading only the first store
    /// that exists read the empty one on device while
    /// SideStore showed the apps signed, so every
    /// candidate is read and the rows merge by bundle
    /// ID, the freshest refresh winning. Each store
    /// is copied aside first so SideStore's own
    /// process is never locked out. A store that
    /// can't be read contributes nothing; the widget
    /// points at SideStore instead of inventing days.
    /// The per-store diagnostics (paths, sizes,
    /// tables) log only when the store set moved
    /// or a read comes back empty (2.0.0.73): an
    /// empty read still says where it looked,
    /// which is what the lines were for, and a
    /// steady read costs one summary line.
    private nonisolated static func readSignedApps(stores: [URL], verbose: Bool) -> [SignedApp] {
        if verbose {
            LCUtils.zcLog("[ZC] signing widget stores \(stores.map(\.path))")
        }
        var merged: [String: SignedApp] = [:]
        var refreshed: [String: Date] = [:]
        for store in stores {
            for (app, stamp) in readStore(store, verbose: verbose) {
                if let known = refreshed[app.id], known >= stamp {
                    continue
                }
                merged[app.id] = app
                refreshed[app.id] = stamp
            }
        }
        let apps = merged.values.sorted {
            $0.daysRemaining != $1.daysRemaining
                ? $0.daysRemaining < $1.daysRemaining
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if verbose || apps.isEmpty {
            LCUtils.zcLog("[ZC] signing widget merged apps=\(apps.count) from \(stores.count) stores")
        }
        return apps
    }

    /// The store file names SideStore uses: its
    /// database is named SideStore (SideStore.sqlite),
    /// AltStore.sqlite is the legacy name an older
    /// SideStore migrated from (2.0.0.67). Reading
    /// only the legacy name found no store at all on
    /// device — the widget read zero apps while
    /// SideStore showed them signed.
    private static let storeFileNames = ["SideStore.sqlite", "AltStore.sqlite"]

    /// Every SideStore store this install may hold,
    /// existing ones only, each path once. Every
    /// path checked is logged with whether it
    /// exists, so an empty read on device says
    /// which folders were actually looked in. Run
    /// at discovery only (2.0.0.73): the walk is
    /// the read's priciest fixed cost, and where
    /// SideStore keeps its store doesn't move
    /// under a running process.
    private static func discoverStores() -> [URL] {
        var candidates: [URL] = []
        func add(_ url: URL) {
            if !candidates.contains(url) {
                candidates.append(url)
            }
        }
        func addStores(in directory: URL) {
            for name in storeFileNames {
                add(directory.appending(path: name))
            }
        }
        // The app group's Database folder, the store's
        // main path; the host's own group whether or
        // not Zeus shares it (2.0.0.55).
        if let group = LCSharedUtils.appGroupPath() {
            addStores(in: group.appending(path: "Database", directoryHint: .isDirectory))
            // A store an older layout left at the group
            // root or one folder down.
            for found in findStores(under: group, depth: 2) {
                add(found)
            }
        } else {
            LCUtils.zcLog("[ZC] signing widget app group path unavailable")
        }
        if let root = ZeusGroup.root {
            addStores(in: root.appending(path: "Database", directoryHint: .isDirectory))
        }
        // The guest's own container: Application
        // Support is where CoreData lands when the
        // group hooks don't answer, Database mirrors
        // the group layout, and the scan catches any
        // other folder a SideStore version chose.
        let container = ZCSideStoreSupport.containerURL
        addStores(in: container.appending(path: "Library/Application Support", directoryHint: .isDirectory))
        addStores(in: container.appending(path: "Database", directoryHint: .isDirectory))
        for found in findStores(under: container, depth: 3) {
            add(found)
        }
        let existing = candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        let checked = candidates.map { url in
            "\(url.path)=\(FileManager.default.fileExists(atPath: url.path) ? "yes" : "no")"
        }
        LCUtils.zcLog("[ZC] signing widget store candidates checked \(checked)")
        return existing
    }

    /// SideStore store files under a folder, a few
    /// levels down, newest first.
    private static func findStores(under root: URL, depth: Int) -> [URL] {
        guard depth > 0,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]
              ) else {
            return []
        }
        var found: [URL] = []
        for entry in entries {
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDirectory {
                found += findStores(under: entry, depth: depth - 1)
            } else if storeFileNames.contains(entry.lastPathComponent) {
                found.append(entry)
            }
        }
        return found.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return a > b
        }
    }

    /// One store's signed apps with each app's last
    /// refresh stamp, for the merge. The store is
    /// copied aside (with its WAL sidecars) and the
    /// copy opened read-write (2.0.0.55): a read-only
    /// open cannot recover a WAL whose copied -shm
    /// no longer matches, and the rows SideStore just
    /// wrote live in that WAL. The copy is ours.
    private nonisolated static func readStore(_ store: URL, verbose: Bool) -> [(SignedApp, Date)] {
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "zc-signing-widget-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.removeItem(at: scratch)
        }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let copy = scratch.appending(path: store.lastPathComponent)
            try FileManager.default.copyItem(at: store, to: copy)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: store.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    try? FileManager.default.copyItem(at: sidecar, to: URL(fileURLWithPath: copy.path + suffix))
                }
            }
            if verbose {
                let size = (try? FileManager.default.attributesOfItem(atPath: store.path))?[.size] as? Int ?? 0
                LCUtils.zcLog("[ZC] signing widget store \(store.path) size=\(size)")
            }
            return query(copy, source: store.path, verbose: verbose)
        } catch {
            LCUtils.zcLog("[ZC] signing widget store copy failed \(store.path): \(error.localizedDescription)")
            return []
        }
    }

    /// The installed-apps table in a store: the
    /// CoreData table holding name and bundle ID
    /// columns, found by shape rather than by name
    /// so a SideStore model rename still answers.
    private nonisolated static func installedAppsTable(_ db: OpaquePointer) -> (table: String, columns: Set<String>)? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            return nil
        }
        defer {
            sqlite3_finalize(statement)
        }
        var tables: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let bytes = sqlite3_column_text(statement, 0) {
                tables.append(String(cString: bytes))
            }
        }
        // The known name first, then any table shaped
        // like it.
        let ordered = tables.sorted { $0 == "ZINSTALLEDAPP" && $1 != "ZINSTALLEDAPP" }
        for table in ordered {
            let columns = tableColumns(db, table: table)
            if columns.contains("ZNAME") && columns.contains("ZBUNDLEIDENTIFIER") {
                return (table, columns)
            }
        }
        LCUtils.zcLog("[ZC] signing widget store tables \(tables)")
        return nil
    }

    private nonisolated static func query(_ url: URL, source: String, verbose: Bool) -> [(SignedApp, Date)] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown"
            LCUtils.zcLog("[ZC] signing widget store open failed \(source): \(message)")
            if let db {
                sqlite3_close(db)
            }
            return []
        }
        defer {
            sqlite3_close(db)
        }
        guard let (table, columns) = installedAppsTable(db) else {
            LCUtils.zcLog("[ZC] signing widget store no installed-apps table \(source)")
            return []
        }
        if verbose {
            LCUtils.zcLog("[ZC] signing widget store \(source) table=\(table) columns \(columns.sorted())")
        }
        func column(_ name: String) -> String {
            columns.contains(name) ? name : "NULL"
        }
        // The icon link lives on the store app row the
        // installed row points at, not on the installed
        // row itself (2.0.0.73): the installed table
        // has no ZICONURL column, so reading it there
        // always came back empty and the Widget app
        // showed placeholders.
        let storeIcons = storeIconURLs(db)
        let sql = """
            SELECT \(column("ZNAME")), \(column("ZBUNDLEIDENTIFIER")), \
            \(column("ZEXPIRATIONDATE")), \(column("ZREFRESHEDDATE")), \
            \(column("ZICONURL")), \(column("ZISACTIVE")), \(column("ZSTOREAPP")) \
            FROM \(table)
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            let message = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            LCUtils.zcLog("[ZC] signing widget store query failed \(source): \(message)")
            return []
        }
        defer {
            sqlite3_finalize(statement)
        }
        var apps: [(SignedApp, Date)] = []
        var rows = 0
        var skippedNoName = 0
        var skippedNoDates = 0
        while sqlite3_step(statement) == SQLITE_ROW {
            rows += 1
            func text(_ index: Int32) -> String? {
                guard let bytes = sqlite3_column_text(statement, index) else {
                    return nil
                }
                return String(cString: bytes)
            }
            func date(_ index: Int32) -> Date? {
                guard sqlite3_column_type(statement, index) != SQLITE_NULL else {
                    return nil
                }
                // CoreData stores dates as seconds since 2001.
                return Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, index))
            }
            // Every signed app counts (2.0.0.55): the
            // active flag only says which apps hold
            // SideStore's three activation slots — an
            // app SideStore signed and keeps refreshing
            // without a slot still expires, and filtering
            // on the flag emptied the widget on device
            // while SideStore showed the apps signed.
            guard let name = text(0), !name.isEmpty else {
                skippedNoName += 1
                continue
            }
            let bundleID = text(1) ?? name
            // A missing expiration falls back to seven
            // days after the last refresh, a free
            // signature's span.
            let refreshed = date(3)
            let expiration = date(2) ?? refreshed?.addingTimeInterval(7 * 24 * 3600)
            guard let expiration else {
                skippedNoDates += 1
                continue
            }
            // The ring's span runs from the last refresh
            // to the expiry (2.0.0.72); a store row with
            // no refresh stamp counts seven days back,
            // a free signature's span.
            let refreshedDate = refreshed ?? expiration.addingTimeInterval(-7 * 24 * 3600)
            let storeKey = sqlite3_column_type(statement, 6) == SQLITE_NULL
                ? nil : sqlite3_column_int64(statement, 6)
            let iconText = text(4)
                ?? storeKey.flatMap { storeIcons.byKey[$0] }
                ?? storeIcons.byBundleID[bundleID]
            apps.append((SignedApp(
                id: bundleID,
                name: name,
                refreshedDate: refreshedDate,
                expirationDate: expiration,
                iconURL: iconText.flatMap(URL.init(string:))
            ), refreshed ?? expiration))
        }
        if verbose || apps.isEmpty {
            LCUtils.zcLog("[ZC] signing widget store \(source) rows=\(rows) kept=\(apps.count) skippedNoName=\(skippedNoName) skippedNoDates=\(skippedNoDates)")
        }
        return apps
    }

    /// Icon links from the store app table (the one
    /// carrying ZICONURL), keyed by its row key and
    /// by bundle ID where it has one.
    private nonisolated static func storeIconURLs(_ db: OpaquePointer) -> (byKey: [Int64: String], byBundleID: [String: String]) {
        var byKey: [Int64: String] = [:]
        var byBundleID: [String: String] = [:]
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            return (byKey, byBundleID)
        }
        var tables: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let bytes = sqlite3_column_text(statement, 0) {
                tables.append(String(cString: bytes))
            }
        }
        sqlite3_finalize(statement)
        for table in tables {
            let columns = tableColumns(db, table: table)
            guard columns.contains("ZICONURL") else {
                continue
            }
            let bundleColumn = columns.contains("ZBUNDLEIDENTIFIER") ? "ZBUNDLEIDENTIFIER" : "NULL"
            let keyColumn = columns.contains("Z_PK") ? "Z_PK" : "NULL"
            var rowStatement: OpaquePointer?
            guard sqlite3_prepare_v2(
                db, "SELECT \(keyColumn), \(bundleColumn), ZICONURL FROM \(table)", -1, &rowStatement, nil
            ) == SQLITE_OK, let rowStatement else {
                continue
            }
            while sqlite3_step(rowStatement) == SQLITE_ROW {
                guard let iconBytes = sqlite3_column_text(rowStatement, 2) else {
                    continue
                }
                let icon = String(cString: iconBytes)
                if sqlite3_column_type(rowStatement, 0) != SQLITE_NULL {
                    byKey[sqlite3_column_int64(rowStatement, 0)] = icon
                }
                if let bundleBytes = sqlite3_column_text(rowStatement, 1) {
                    byBundleID[String(cString: bundleBytes)] = icon
                }
            }
            sqlite3_finalize(rowStatement)
        }
        LCUtils.zcLog("[ZC] signing widget store icons byKey=\(byKey.count) byBundleID=\(byBundleID.count)")
        return (byKey, byBundleID)
    }

    private nonisolated static func tableColumns(_ db: OpaquePointer, table: String) -> Set<String> {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK,
              let statement else {
            return []
        }
        defer {
            sqlite3_finalize(statement)
        }
        var columns: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let bytes = sqlite3_column_text(statement, 1) {
                columns.insert(String(cString: bytes))
            }
        }
        return columns
    }
}
