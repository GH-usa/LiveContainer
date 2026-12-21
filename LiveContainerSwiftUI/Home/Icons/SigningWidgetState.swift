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

/// One app SideStore signed, as the widget shows it.
struct SignedApp: Identifiable, Equatable {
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

    /// The store's stamp at the last read, so an
    /// activation with no SideStore write since
    /// skips the copy.
    private var lastStoreStamp: Date?

    private func reloadIfStoreChanged() {
        // Any candidate store's stamp moving counts
        // (2.0.0.57): SideStore may write a different
        // store than the one last read.
        let stamp = Self.storeCandidates()
            .compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
            .max()
        guard stamp != lastStoreStamp else {
            return
        }
        lastStoreStamp = stamp
        reload()
    }

    /// Called when a refresh finishes, for the widget
    /// app's channel to answer its request.
    var onRefreshFinished: ((String?) -> Void)?

    /// Reads the signed apps again, and writes them
    /// where the Widget app reads them (2.0.0.51):
    /// the host serves the data read-only, the app
    /// never opens SideStore's store itself.
    func reload() {
        let loaded = Self.readSignedApps()
        apps = loaded
        hasLoaded = true
        Self.writeAppsFile(loaded)
        LCUtils.zcLog("[ZC] signing widget read \(loaded.count) signed apps")
    }

    /// The signed apps as the Widget app reads them:
    /// `<group>/zContainer/SigningWidget/apps.json`.
    private static func writeAppsFile(_ apps: [SignedApp]) {
        guard let root = ZeusGroup.root else {
            return
        }
        let directory = root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "SigningWidget", directoryHint: .isDirectory)
        let payload: [String: Any] = [
            "updatedAt": Date().timeIntervalSince1970,
            "apps": apps.map { app in
                [
                    "name": app.name,
                    "bundleId": app.id,
                    "daysRemaining": app.daysRemaining,
                    // The countdown's span (2.0.0.72), so
                    // the Widget app can draw SideStore's
                    // ring fraction instead of days over 7.
                    "refreshedAt": app.refreshedDate.timeIntervalSince1970,
                    "expiresAt": app.expirationDate.timeIntervalSince1970,
                    "iconURL": app.iconURL?.absoluteString ?? NSNull(),
                ] as [String: Any]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appending(path: "apps.json", directoryHint: .notDirectory), options: [.atomic])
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
        reload()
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
    private static func readSignedApps() -> [SignedApp] {
        let stores = storeCandidates()
        LCUtils.zcLog("[ZC] signing widget stores \(stores.map(\.path))")
        var merged: [String: SignedApp] = [:]
        var refreshed: [String: Date] = [:]
        for store in stores {
            for (app, stamp) in readStore(store) {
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
        LCUtils.zcLog("[ZC] signing widget merged apps=\(apps.count) from \(stores.count) stores")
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
    /// which folders were actually looked in.
    private static func storeCandidates() -> [URL] {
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
    private static func readStore(_ store: URL) -> [(SignedApp, Date)] {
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
            let size = (try? FileManager.default.attributesOfItem(atPath: store.path))?[.size] as? Int ?? 0
            LCUtils.zcLog("[ZC] signing widget store \(store.path) size=\(size)")
            return query(copy, source: store.path)
        } catch {
            LCUtils.zcLog("[ZC] signing widget store copy failed \(store.path): \(error.localizedDescription)")
            return []
        }
    }

    /// The installed-apps table in a store: the
    /// CoreData table holding name and bundle ID
    /// columns, found by shape rather than by name
    /// so a SideStore model rename still answers.
    private static func installedAppsTable(_ db: OpaquePointer) -> (table: String, columns: Set<String>)? {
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

    private static func query(_ url: URL, source: String) -> [(SignedApp, Date)] {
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
        LCUtils.zcLog("[ZC] signing widget store \(source) table=\(table) columns \(columns.sorted())")
        func column(_ name: String) -> String {
            columns.contains(name) ? name : "NULL"
        }
        let sql = """
            SELECT \(column("ZNAME")), \(column("ZBUNDLEIDENTIFIER")), \
            \(column("ZEXPIRATIONDATE")), \(column("ZREFRESHEDDATE")), \
            \(column("ZICONURL")), \(column("ZISACTIVE")) \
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
            apps.append((SignedApp(
                id: bundleID,
                name: name,
                refreshedDate: refreshedDate,
                expirationDate: expiration,
                iconURL: text(4).flatMap(URL.init(string:))
            ), refreshed ?? expiration))
        }
        LCUtils.zcLog("[ZC] signing widget store \(source) rows=\(rows) kept=\(apps.count) skippedNoName=\(skippedNoName) skippedNoDates=\(skippedNoDates)")
        return apps
    }

    private static func tableColumns(_ db: OpaquePointer, table: String) -> Set<String> {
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
