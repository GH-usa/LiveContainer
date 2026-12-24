//
//  SourceBoxColdCheck.swift
//  LiveContainerSwiftUI
//
//  The SourceBox badge, computed by the host (2.0.0.50):
//  zContainer's cold start reads the box's own source
//  list from its container, revalidates each source,
//  and counts the installed apps with a newer version
//  on offer — the box's own counting rules (best
//  downloadable version per bundle ID, ignores and
//  skipped versions deducted, the box's persisted
//  GitHub findings folded in) — then publishes the
//  count into Zeus/Badges/com.jonny.sourcebox.json
//  for the desktop icon. The box guest is never woken
//  for this: no window, no flash, the desktop stays
//  put. Opening the box still runs its own full
//  check and republishes, so the two counts converge
//  whenever the box runs.
//

import Foundation
import UIKit

@MainActor
enum SourceBoxColdCheck {
    private static let bundleID = "com.jonny.sourcebox"

    /// Computes and publishes the box's badge once per
    /// cold start, lazily (2.0.0.102): the box's state
    /// is never created for this, a box already opened
    /// runs its own check, and a badge landed in the
    /// last thirty minutes is fresh enough — fetching
    /// every source on every cold start was resident
    /// heat for a number that moves slowly. Reads the
    /// built-in box's own data when it exists, else a
    /// not-yet-migrated guest box's container.
    static func runIfNeeded() async {
        if ZCSourceBoxState.created != nil {
            LCUtils.zcLog("[ZC] sourcebox lazy: cold badge check skipped, box already opened")
            return
        }
        let support: URL
        let prefs: BoxPreferences
        let hostSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let hostRecords = hostSupport
            .appending(path: "SourceBoxState/records.json", directoryHint: .notDirectory)
        if FileManager.default.fileExists(atPath: hostRecords.path) {
            support = hostSupport
            prefs = BoxPreferences(
                ignored: Set(UserDefaults.standard.stringArray(
                    forKey: "sourcebox.ignoredApps.v1") ?? []),
                skipped: UserDefaults.standard.dictionary(
                    forKey: "sourcebox.skippedVersions.v1") as? [String: String] ?? [:])
        } else {
            let model = DataManager.shared.model
            guard let box = (model.apps + model.hiddenApps).first(where: {
                $0.bundleIdentifier == bundleID
            }), let container = box.uiSelectedContainer?.folderName
                    ?? box.uiContainers.first?.folderName else {
                LCUtils.zcLog("[ZC] sourcebox lazy: cold badge check skipped, no box data")
                return
            }
            let boxHome = LCPath.dataPath.appending(path: container, directoryHint: .isDirectory)
            support = boxHome
                .appending(path: "Library", directoryHint: .isDirectory)
                .appending(path: "Application Support", directoryHint: .isDirectory)
            prefs = loadPreferences(boxHome: boxHome)
        }
        if let modified = modificationDate(of: badgeFileURL()),
           Date().timeIntervalSince(modified) < 1800 {
            LCUtils.zcLog("[ZC] sourcebox lazy: cold badge check skipped, badge fresh (<30m)")
            return
        }
        publishState("checking", count: HomeBadgeCenter.shared.badge(for: bundleID))
        let count = await computeUpdateCount(support: support, prefs: prefs)
        publishBadge(count: count)
        publishState("done", count: count)
        HomeBadgeCenter.shared.refresh()
        LCUtils.zcLog("[ZC] sourcebox lazy: cold badge check done count=\(count)")
    }

    // MARK: Counting

    /// One installed app's version pair.
    private struct InstalledVersion {
        var version: String
        var build: String?
    }

    /// One source's offer for an app: its latest
    /// version, when downloadable.
    private struct Offer {
        var version: String
        var build: String?
    }

    private static func computeUpdateCount(support: URL, prefs: BoxPreferences) async -> Int {
        let stateRoot = support.appending(path: "SourceBoxState", directoryHint: .isDirectory)
        let cacheRoot = support.appending(path: "SourceCache", directoryHint: .isDirectory)

        let records = loadRecords(stateRoot: stateRoot)
        guard !records.isEmpty else {
            LCUtils.zcLog("[ZC] sourcebox badge check: no source records")
            return HomeBadgeCenter.shared.badge(for: bundleID)
        }
        let aliases = loadAliases(stateRoot: stateRoot)
        let installed = installedVersions()

        // The best downloadable offer per bundle ID,
        // gathered across every enabled source.
        var offers: [String: Offer] = [:]
        await withTaskGroup(of: [String: Offer].self) { group in
            for record in records where record.enabled && !record.isLocalFile {
                group.addTask {
                    await fetchOffers(record: record, cacheRoot: cacheRoot)
                }
            }
            for await found in group {
                for (bid, offer) in found {
                    if let current = offers[bid] {
                        if compare(offer.version, current.version) == .orderedDescending {
                            offers[bid] = offer
                        }
                    } else {
                        offers[bid] = offer
                    }
                }
            }
        }

        var counted: Set<String> = []
        var count = 0
        for (bid, offer) in offers {
            guard let app = installed[aliases[bid] ?? bid] ?? installed[bid] else {
                continue
            }
            let groupKey = "bid:" + bid
            if prefs.ignored.contains(groupKey) {
                continue
            }
            guard isNewer(version: offer.version, build: offer.build, than: app.version, installedBuild: app.build) else {
                continue
            }
            if prefs.skipped[groupKey] == offer.version {
                continue
            }
            counted.insert(bid)
            count += 1
        }

        // The box's persisted GitHub findings fold in
        // for apps no source already counted.
        count += gitHubUpdateCount(stateRoot: stateRoot, installed: installed, aliases: aliases, prefs: prefs, excluding: counted)
        return count
    }

    /// Installed iOS apps by bundle ID, the box itself
    /// included, as the box counts them.
    private static func installedVersions() -> [String: InstalledVersion] {
        let model = DataManager.shared.model
        var installed: [String: InstalledVersion] = [:]
        for app in model.apps + model.hiddenApps {
            let version = app.appInfo.version() ?? ""
            guard !version.isEmpty, version != "?" else {
                continue
            }
            var build: String?
            if let bundlePath = app.appInfo.bundlePath() {
                let plist = URL(fileURLWithPath: bundlePath).appending(path: "Info.plist")
                if let data = try? Data(contentsOf: plist),
                   let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    build = dict["CFBundleVersion"] as? String
                }
            }
            installed[app.bundleIdentifier] = InstalledVersion(version: version, build: build)
        }
        return installed
    }

    // MARK: Sources

    private struct SourceRecordLite {
        var id: String
        var urlString: String
        var isLocalFile: Bool
        var enabled: Bool
        var etag: String?
        var lastModified: String?
    }

    /// The box's source records, read tolerantly from
    /// its state file (main copy, then last-good
    /// backup, as the box itself loads them).
    private static func loadRecords(stateRoot: URL) -> [SourceRecordLite] {
        for name in ["records.json", "records.json.bak"] {
            let file = stateRoot.appending(path: name, directoryHint: .notDirectory)
            guard let data = try? Data(contentsOf: file),
                  let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                continue
            }
            let records = rows.compactMap { row -> SourceRecordLite? in
                guard let id = row["id"] as? String,
                      let urlString = row["urlString"] as? String else {
                    return nil
                }
                return SourceRecordLite(
                    id: id,
                    urlString: urlString,
                    isLocalFile: row["isLocalFile"] as? Bool ?? false,
                    enabled: row["enabled"] as? Bool ?? true,
                    etag: row["etag"] as? String,
                    lastModified: row["lastModified"] as? String
                )
            }
            if !records.isEmpty {
                return records
            }
        }
        return []
    }

    /// One source's offers: revalidated with the box's
    /// own validators, falling back to the box's
    /// cached payload when the source is unchanged or
    /// unreachable.
    private static func fetchOffers(record: SourceRecordLite, cacheRoot: URL) async -> [String: Offer] {
        var data: Data?
        if let url = URL(string: record.urlString), url.scheme == "https" || url.scheme == "http" {
            var request = URLRequest(url: url, timeoutInterval: 20)
            if let etag = record.etag {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified = record.lastModified {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
            if let (body, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode == 200 {
                data = body
            }
        }
        if data == nil {
            for name in ["\(record.id).json", "\(record.id).json.bak"] {
                if let cached = try? Data(contentsOf: cacheRoot.appending(path: name, directoryHint: .notDirectory)) {
                    data = cached
                    break
                }
            }
        }
        guard let data else {
            return [:]
        }
        return parseOffers(data)
    }

    /// Parses one source payload the way the box does:
    /// each app's latest (first) version counts when
    /// downloadable; store placeholders and
    /// bundle-ID-less entries never count here.
    private static func parseOffers(_ data: Data) -> [String: Offer] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let apps = root["apps"] as? [[String: Any]] else {
            return [:]
        }
        var offers: [String: Offer] = [:]
        for app in apps {
            guard let bid = flexibleString(app["bundleIdentifier"]) ?? flexibleString(app["bundleID"]) ?? flexibleString(app["bundleId"]),
                  !bid.hasPrefix("sb.store.") else {
                continue
            }
            let lockValue = flexibleString(app["lock"])
            let appLocked = lockValue == "1" || lockValue?.lowercased() == "true"
            guard let latest = latestVersion(of: app, appLocked: appLocked) else {
                continue
            }
            if let current = offers[bid] {
                if compare(latest.version, current.version) == .orderedDescending {
                    offers[bid] = latest
                }
            } else {
                offers[bid] = latest
            }
        }
        return offers
    }

    /// An app's latest downloadable version, or nil:
    /// the versions array's first parseable entry, or
    /// the legacy flat fields, mirroring the box's
    /// decoding.
    private static func latestVersion(of app: [String: Any], appLocked: Bool) -> Offer? {
        if let versions = app["versions"] as? [[String: Any]] {
            for entry in versions {
                guard let version = flexibleString(entry["version"]) else {
                    continue
                }
                let url = flexibleString(entry["downloadURL"]) ?? flexibleString(entry["downloadUrl"]) ?? ""
                let locked = (entry["locked"] as? Bool ?? false) || (appLocked && !isValidDownloadURL(url))
                guard !locked, isValidDownloadURL(url) else {
                    return nil
                }
                return Offer(version: version, build: flexibleString(entry["buildVersion"]))
            }
            return nil
        }
        guard let version = flexibleString(app["version"]) else {
            return nil
        }
        let url = flexibleString(app["downloadURL"]) ?? flexibleString(app["downloadUrl"]) ?? ""
        guard !appLocked, isValidDownloadURL(url) else {
            return nil
        }
        return Offer(version: version, build: flexibleString(app["buildVersion"]))
    }

    private static func isValidDownloadURL(_ string: String) -> Bool {
        guard let url = URL(string: string) else {
            return false
        }
        return url.scheme == "https" || url.scheme == "http"
    }

    private static func flexibleString(_ value: Any?) -> String? {
        if let string = value as? String {
            return string.isEmpty ? nil : string
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    // MARK: Box state

    private struct BoxPreferences {
        var ignored: Set<String> = []
        var skipped: [String: String] = [:]
    }

    /// The box's ignored apps and skipped versions,
    /// from its preferences in its container.
    private static func loadPreferences(boxHome: URL) -> BoxPreferences {
        let plist = boxHome
            .appending(path: "Library", directoryHint: .isDirectory)
            .appending(path: "Preferences", directoryHint: .isDirectory)
            .appending(path: "\(bundleID).plist", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: plist),
              let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return BoxPreferences()
        }
        return BoxPreferences(
            ignored: Set(dict["sourcebox.ignoredApps.v1"] as? [String] ?? []),
            skipped: dict["sourcebox.skippedVersions.v1"] as? [String: String] ?? [:]
        )
    }

    /// Placeholder-to-real bundle ID aliases the box
    /// learned, so store placeholders resolve to the
    /// installed apps they name.
    private static func loadAliases(stateRoot: URL) -> [String: String] {
        for name in ["bid-aliases.json", "bid-aliases.json.bak"] {
            let file = stateRoot.appending(path: name, directoryHint: .notDirectory)
            if let data = try? Data(contentsOf: file),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
                return dict
            }
        }
        return [:]
    }

    /// GitHub updates from the box's persisted cache:
    /// confirmed releases newer than the installed
    /// build, for apps the sources didn't already
    /// count, ignores and skips applied as the box
    /// applies them.
    private static func gitHubUpdateCount(stateRoot: URL, installed: [String: InstalledVersion], aliases: [String: String], prefs: BoxPreferences, excluding counted: Set<String>) -> Int {
        var cache: [String: Any]?
        for name in ["github-updates.json", "github-updates.json.bak"] {
            let file = stateRoot.appending(path: name, directoryHint: .notDirectory)
            if let data = try? Data(contentsOf: file),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                cache = dict
                break
            }
        }
        guard let releases = cache?["releases"] as? [String: Any] else {
            return 0
        }
        var count = 0
        var seen: Set<String> = []
        for (key, value) in releases {
            // Keys are "repo|bundleIdentifier".
            guard let bid = key.split(separator: "|").last.map(String.init),
                  !counted.contains(bid), !seen.contains(bid),
                  let entry = value as? [String: Any],
                  let found = entry["found"] as? [String: Any],
                  let version = found["version"] as? String,
                  let app = installed[aliases[bid] ?? bid] ?? installed[bid] else {
                continue
            }
            let groupKey = "bid:" + bid
            if prefs.ignored.contains(groupKey) {
                continue
            }
            guard isNewer(version: version, build: found["build"] as? String, than: app.version, installedBuild: app.build) else {
                continue
            }
            if prefs.skipped[groupKey] == version {
                continue
            }
            seen.insert(bid)
            count += 1
        }
        return count
    }

    // MARK: Version comparison (the box's rules)

    private static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = components(lhs)
        let b = components(rhs)
        let count = max(a.numbers.count, b.numbers.count)
        for i in 0..<count {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        if a.suffix == b.suffix { return .orderedSame }
        if a.suffix.isEmpty { return .orderedDescending }
        if b.suffix.isEmpty { return .orderedAscending }
        return a.suffix < b.suffix ? .orderedAscending : .orderedDescending
    }

    private static func isNewer(version: String, build: String?, than installedVersion: String, installedBuild: String?) -> Bool {
        switch compare(version, installedVersion) {
        case .orderedDescending: return true
        case .orderedAscending: return false
        case .orderedSame:
            guard let build, let installedBuild,
                  let b = Int(build), let ib = Int(installedBuild) else { return false }
            return b > ib
        }
    }

    private static func components(_ version: String) -> (numbers: [Int], suffix: String) {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        var numbers: [Int] = []
        var suffix = ""
        for part in trimmed.split(separator: ".", omittingEmptySubsequences: false) {
            let digits = part.prefix { $0.isNumber }
            if digits.count == part.count, let n = Int(digits) {
                numbers.append(n)
            } else {
                if let n = Int(digits) { numbers.append(n) }
                suffix = String(part.dropFirst(digits.count))
                break
            }
        }
        return (numbers, suffix.lowercased())
    }

    // MARK: Publishing (the box's formats)

    private static func publishBadge(count: Int) {
        guard let root = ZeusGroup.root else { return }
        let directory = ZeusGroup.badgesFolder(in: root)
        let payload: [String: Any] = [
            "format": 1,
            "bundleIdentifier": bundleID,
            "count": count,
            "updatedAt": ISO8601DateFormatter().string(from: .now),
        ]
        write(payload, to: directory.appending(path: "\(bundleID).json", directoryHint: .notDirectory), directory: directory)
    }

    private static func publishState(_ state: String, count: Int) {
        guard let root = ZeusGroup.root else { return }
        let directory = ZeusGroup.zeusFolder(in: root)
            .appending(path: "UpdateChecks", directoryHint: .isDirectory)
        let payload: [String: Any] = [
            "format": 1,
            "bundleIdentifier": bundleID,
            "state": state,
            "count": count,
            "updatedAt": ISO8601DateFormatter().string(from: .now),
        ]
        write(payload, to: directory.appending(path: "\(bundleID).json", directoryHint: .notDirectory), directory: directory)
    }

    private static func write(_ payload: [String: Any], to file: URL, directory: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
    }

    private static func badgeFileURL() -> URL? {
        guard let root = ZeusGroup.root else { return nil }
        return ZeusGroup.badgesFolder(in: root)
            .appending(path: "\(bundleID).json", directoryHint: .notDirectory)
    }

    private static func modificationDate(of url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
