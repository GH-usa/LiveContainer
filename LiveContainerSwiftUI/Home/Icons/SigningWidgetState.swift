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
    /// Whole days until its signature expires, rounded
    /// up; zero or less once it has.
    let daysRemaining: Int
    /// Its icon at SideStore, for apps zContainer
    /// doesn't hold a copy of.
    let iconURL: URL?

    /// The ring's color by urgency, as AltStore's
    /// widget bands it: green with four days or more,
    /// orange at two or three, red at one or expired.
    var urgency: Urgency {
        switch daysRemaining {
        case 4...:
            .calm
        case 2...3:
            .soon
        default:
            .urgent
        }
    }

    enum Urgency {
        case calm
        case soon
        case urgent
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
        guard let store = Self.storeURL() else {
            if hasLoaded && !apps.isEmpty {
                reload()
            }
            return
        }
        let stamp = (try? FileManager.default.attributesOfItem(atPath: store.path))?[.modificationDate] as? Date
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

    /// The signed apps from SideStore's CoreData store
    /// in the Zeus group (`Database/AltStore.sqlite`),
    /// copied aside and read read-only so SideStore's
    /// own process is never locked out. An unreadable
    /// store reads as no apps; the widget then points
    /// at SideStore instead of inventing days.
    private static func readSignedApps() -> [SignedApp] {
        guard let store = storeURL() else {
            return []
        }
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "zc-signing-widget-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? FileManager.default.removeItem(at: scratch)
        }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let copy = scratch.appending(path: "AltStore.sqlite")
            try FileManager.default.copyItem(at: store, to: copy)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: store.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    try? FileManager.default.copyItem(at: sidecar, to: URL(fileURLWithPath: copy.path + suffix))
                }
            }
            return query(copy)
        } catch {
            LCUtils.zcLog("[ZC] signing widget store copy failed: \(error.localizedDescription)")
            return []
        }
    }

    private static func storeURL() -> URL? {
        // SideStore's store lives in the app group's
        // Database folder (its preflight's main path);
        // the group folder is the host's own app group
        // whether or not Zeus shares it (2.0.0.55:
        // gating on the Zeus group read an empty store
        // on installs whose group is not Zeus's). The
        // guest Application Support copy stays as the
        // fallback for stores an older layout left.
        var candidates: [URL] = []
        if let group = LCSharedUtils.appGroupPath() {
            candidates.append(group.appending(path: "Database/AltStore.sqlite"))
        }
        if let root = ZeusGroup.root {
            candidates.append(root.appending(path: "Database/AltStore.sqlite"))
        }
        candidates.append(
            ZCSideStoreSupport.containerURL
                .appending(path: "Library/Application Support/AltStore.sqlite")
        )
        let found = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        LCUtils.zcLog("[ZC] signing widget store \(found?.path ?? "none of \(candidates.map(\.path))")")
        return found
    }

    private static func query(_ url: URL) -> [SignedApp] {
        var db: OpaquePointer?
        // Read-write on the scratch copy (2.0.0.55):
        // a read-only open cannot recover a WAL whose
        // copied -shm no longer matches, and the rows
        // SideStore just wrote live in that WAL — the
        // widget read an empty store while SideStore
        // showed the apps. The copy is ours to write.
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            LCUtils.zcLog("[ZC] signing widget store open failed")
            return []
        }
        defer {
            sqlite3_close(db)
        }
        // The columns this read uses, where the store
        // has them; a SideStore that renames one still
        // answers with the rest.
        let columns = tableColumns(db, table: "ZINSTALLEDAPP")
        LCUtils.zcLog("[ZC] signing widget store columns \(columns.sorted())")
        guard columns.contains("ZNAME") else {
            return []
        }
        func column(_ name: String) -> String {
            columns.contains(name) ? name : "NULL"
        }
        let sql = """
            SELECT \(column("ZNAME")), \(column("ZBUNDLEIDENTIFIER")), \
            \(column("ZEXPIRATIONDATE")), \(column("ZREFRESHEDDATE")), \
            \(column("ZICONURL")), \(column("ZISACTIVE")) \
            FROM ZINSTALLEDAPP
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return []
        }
        defer {
            sqlite3_finalize(statement)
        }
        let now = Date()
        var apps: [SignedApp] = []
        var rows = 0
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
                continue
            }
            let bundleID = text(1) ?? name
            // A missing expiration falls back to seven
            // days after the last refresh, a free
            // signature's span.
            let expiration = date(2) ?? date(3)?.addingTimeInterval(7 * 24 * 3600)
            guard let expiration else {
                continue
            }
            let days = Int(ceil(expiration.timeIntervalSince(now) / 86400))
            apps.append(SignedApp(
                id: bundleID,
                name: name,
                daysRemaining: days,
                iconURL: text(4).flatMap(URL.init(string:))
            ))
        }
        LCUtils.zcLog("[ZC] signing widget store rows=\(rows) kept=\(apps.count)")
        return apps.sorted {
            $0.daysRemaining != $1.daysRemaining
                ? $0.daysRemaining < $1.daysRemaining
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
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
