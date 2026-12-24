import Foundation
import SwiftUI

// MARK: - AltSource models (tolerant decoding)
//
// Real-world AltSources vary a lot: legacy flat app format (version fields on
// the app instead of a versions array), numbers encoded as strings or vice
// versa, alias keys (bundleID, downloadUrl), entries missing optional fields.
// Decoding must never let one malformed app or version kill the whole source:
// scalar fields coerce, arrays decode lossily, and only an entry without a
// bundle identifier (app) or without version+downloadURL (version) is skipped.

/// Thrown inside tolerant decoding to skip a single unusable entry.
private enum SkipEntry: Error { case unusable }

/// Decodes String / Int / Double / Bool into a String; anything else → nil.
private struct FlexibleString: Decodable {
    var value: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil; return }
        if let s = try? c.decode(String.self) { value = s; return }
        if let i = try? c.decode(Int64.self) { value = String(i); return }
        if let d = try? c.decode(Double.self) {
            value = d == d.rounded() && abs(d) < 9.0e15 ? String(Int64(d)) : String(d)
            return
        }
        if let b = try? c.decode(Bool.self) { value = b ? "true" : "false"; return }
        value = nil
    }
}

/// Decodes Int / Double / numeric String into Int64; anything else → nil.
private struct FlexibleInt64: Decodable {
    var value: Int64?

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil; return }
        if let i = try? c.decode(Int64.self) { value = i; return }
        if let d = try? c.decode(Double.self) { value = Int64(d); return }
        if let s = try? c.decode(String.self) {
            let t = s.trimmingCharacters(in: .whitespaces)
            value = Int64(t) ?? Double(t).map { Int64($0) }
            return
        }
        value = nil
    }
}

/// Consumes one arbitrary JSON value; used to advance past a skipped element.
private struct DiscardedValue: Decodable {
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { return }
        if (try? c.decode(Bool.self)) != nil { return }
        if (try? c.decode(Double.self)) != nil { return }
        if (try? c.decode(String.self)) != nil { return }
        if (try? c.decode([DiscardedValue].self)) != nil { return }
        if (try? c.decode([String: DiscardedValue].self)) != nil { return }
    }
}

/// Array that skips elements which fail to decode instead of failing entirely.
private struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element] = []
    var skipped: Int = 0

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                skipped += 1
                _ = try? container.decode(DiscardedValue.self)
            }
        }
    }
}

private extension String {
    var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

private extension KeyedDecodingContainer {
    /// Flexible string for a key; missing/null/wrong-type all yield nil.
    func flexibleString(forKey key: Key) -> String? {
        guard contains(key) else { return nil }
        return (try? decodeIfPresent(FlexibleString.self, forKey: key))??.value?.nonEmpty
    }

    func flexibleInt64(forKey key: Key) -> Int64? {
        guard contains(key) else { return nil }
        return (try? decodeIfPresent(FlexibleInt64.self, forKey: key))??.value
    }
}

/// Normalizes a tint value: numeric colors become "#RRGGBB".
private func normalizedTint(_ raw: String?) -> String? {
    guard let raw else { return nil }
    if raw.allSatisfy({ $0.isNumber }), let value = Int64(raw) {
        return String(format: "#%06X", value & 0xFFFFFF)
    }
    return raw
}

/// Normalizes a date string: epoch seconds/milliseconds become ISO8601.
private func normalizedDate(_ raw: String?) -> String? {
    guard let raw else { return nil }
    if raw.allSatisfy({ $0.isNumber }), let value = Double(raw), value > 0 {
        let seconds = value > 1.0e11 ? value / 1000 : value
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date(timeIntervalSince1970: seconds))
    }
    return raw
}

// MARK: - Store name cleaning (91Sign / 聚合 style UDID stores)
//
// UDID self-sign stores decorate names: source names carry marketing tails
// ("91Sign官方源-解锁更多好玩的app", "聚合自签源") and app names carry
// version/date tails ("红果短剧｜🆕7.4.9", "我想成为影之强者｜🆕5.2.0（日本版）").
// The version and date already live in their own fields, so the tails only
// clutter lists. Cleaning is store-only and conservative: only trailing
// 丨/｜/|-separated version or date segments are stripped, and a region
// parenthesis （日本版） is kept because it distinguishes variants.

enum StoreNameCleaner {
    /// Marketing tokens that mark a name segment as an ad tail.
    private static let marketingTokens = [
        "解锁", "广告", "推广", "卡密", "客服", "更多好玩", "福利",
        "加群", "微信", "公众号", "联系", "下载更多", "免费下载",
    ]

    /// "91Sign官方源-解锁更多好玩的app" → "91Sign官方源"; "聚合自签源" stays.
    /// Only marketing tails after a separator are stripped; the base name
    /// (including 源-type suffixes like 官方源/自签源/软件源） is kept whole.
    static func sourceName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return raw }
        var segments = trimmed
            .split(whereSeparator: { "-—–|｜丨·•".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard segments.count > 1 else { return trimmed }
        let originalCount = segments.count
        // Drop trailing marketing segments; stop at the first real one.
        while segments.count > 1, let last = segments.last,
              marketingTokens.contains(where: { last.contains($0) }) {
            segments.removeLast()
        }
        // A marketing segment in the middle taints everything after it.
        if let cut = segments.firstIndex(where: { segment in
            segment != segments.first && marketingTokens.contains(where: { segment.contains($0) })
        }) {
            segments = Array(segments[..<cut])
        }
        guard segments.count != originalCount else { return trimmed }
        let joined = segments.joined(separator: "-")
        return joined.isEmpty ? trimmed : joined
    }

    /// Strips trailing version/date segments from a store app name, returning
    /// the display name plus any version/date recovered from the tail (used
    /// only to fill fields the source left empty).
    static func appName(_ raw: String) -> (name: String, version: String?, date: String?) {
        var head = raw.trimmingCharacters(in: .whitespaces)
        var version: String?
        var date: String?
        var keptParen = ""
        while let sep = head.lastIndex(where: { $0 == "｜" || $0 == "丨" || $0 == "|" }) {
            let tail = String(head[head.index(after: sep)...])
            let newHead = String(head[..<sep]).trimmingCharacters(in: .whitespaces)
            guard !newHead.isEmpty else { break }
            switch classify(tail) {
            case .version(let v):
                if version == nil { version = v }
                head = newHead
            case .date(let d):
                if date == nil { date = d }
                head = newHead
            case .versionRegion(let v, let paren):
                if version == nil { version = v }
                keptParen = paren + keptParen
                head = newHead
            case .none:
                return (head + keptParen, version, date)
            }
        }
        return (head + keptParen, version, date)
    }

    private enum Segment {
        case version(String)
        case date(String)
        case versionRegion(String, String)
        case none
    }

    private static func classify(_ segment: String) -> Segment {
        var s = segment.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("🆕") {
            s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !s.isEmpty else { return .none }
        // Region parenthesis: "5.2.0（日本版）" → version + kept parenthesis.
        if (s.hasSuffix("）") || s.hasSuffix(")")),
           let open = s.lastIndex(where: { $0 == "（" || $0 == "(" }) {
            let core = String(s[..<open]).trimmingCharacters(in: .whitespaces)
            let paren = String(s[open...])
            if let v = versionValue(core) { return .versionRegion(v, paren) }
            return .none
        }
        if let d = dateValue(s) { return .date(d) }
        if let v = versionValue(s) { return .version(v) }
        return .none
    }

    /// "2026-12-01" / "2026/12/1" / "2026.12.01" / "20261201" → "2026-12-01".
    /// Month/day ranges are validated so version-like tails ("2026.5.0")
    /// are not mistaken for dates.
    private static func dateValue(_ s: String) -> String? {
        func valid(_ y: Int, _ m: Int, _ d: Int) -> String? {
            guard (2000...2099).contains(y), (1...12).contains(m), (1...31).contains(d) else { return nil }
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        if s.count == 8, s.allSatisfy({ $0.isNumber }) {
            let y = Int(s.prefix(4)) ?? 0
            let m = Int(s.dropFirst(4).prefix(2)) ?? 0
            let d = Int(s.suffix(2)) ?? 0
            return valid(y, m, d)
        }
        let parts = s.split(whereSeparator: { $0 == "-" || $0 == "/" || $0 == "." })
        guard parts.count == 3, parts[0].count == 4,
              parts.allSatisfy({ $0.allSatisfy({ $0.isNumber }) }),
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else {
            return nil
        }
        return valid(y, m, d)
    }

    /// "7.4.9" / "v1.2" / "459" / "1.2.3-beta" / "1.0.1." → version string.
    private static func versionValue(_ s: String) -> String? {
        var t = s
        if (t.hasPrefix("v") || t.hasPrefix("V")), t.dropFirst().first?.isNumber == true {
            t = String(t.dropFirst())
        }
        if t.hasSuffix(".") { t = String(t.dropLast()) }
        guard let first = t.first, first.isNumber, t.count <= 32 else { return nil }
        var sawLetter = false
        for ch in t {
            if ch.isNumber || ch == "." || ch == "_" || ch == "-" || ch == "+" { continue }
            if ch.isLetter, ch.isASCII { sawLetter = true; continue }
            return nil
        }
        // Letters only make sense after a separator ("1.2.3-beta"); a tail
        // like "1209Push" is a variant note, not a version.
        if sawLetter {
            guard let sepIdx = t.firstIndex(where: { $0 == "." || $0 == "_" || $0 == "-" || $0 == "+" }),
                  let letterIdx = t.firstIndex(where: { $0.isLetter }),
                  letterIdx > sepIdx else { return nil }
        }
        return t
    }
}

struct AltSource: Decodable, Sendable {
    var name: String
    var identifier: String?
    var subtitle: String?
    var description: String?
    var iconURL: String?
    var tintColor: String?
    var apps: [AltApp]
    /// App entries skipped because they were unusable.
    var skippedApps: Int = 0
    /// UDID self-sign store fields (91Sign / 聚合 style sources).
    var message: String?
    var unlockURL: String?
    var payURL: String?

    /// True for UDID self-sign stores: apps carry a `lock` flag and download
    /// URLs only appear after the device UDID is unlocked on the store site.
    var isStore: Bool {
        unlockURL != nil || payURL != nil || apps.contains { $0.isStoreApp }
    }

    var lockedCount: Int { apps.filter { $0.locked }.count }

    init(name: String, identifier: String? = nil, subtitle: String? = nil, description: String? = nil,
         iconURL: String? = nil, tintColor: String? = nil, apps: [AltApp], skippedApps: Int = 0,
         message: String? = nil, unlockURL: String? = nil, payURL: String? = nil) {
        self.name = name
        self.identifier = identifier
        self.subtitle = subtitle
        self.description = description
        self.iconURL = iconURL
        self.tintColor = tintColor
        self.apps = apps
        self.skippedApps = skippedApps
        self.message = message
        self.unlockURL = unlockURL
        self.payURL = payURL
    }

    private enum CodingKeys: String, CodingKey {
        case name, identifier, subtitle, description, iconURL, iconUrl, sourceicon, tintColor, apps
        case message, unlockURL, payURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identifier = c.flexibleString(forKey: .identifier)
        name = c.flexibleString(forKey: .name) ?? identifier ?? "未命名源"
        subtitle = c.flexibleString(forKey: .subtitle)
        description = c.flexibleString(forKey: .description)
        iconURL = c.flexibleString(forKey: .iconURL) ?? c.flexibleString(forKey: .iconUrl)
            ?? c.flexibleString(forKey: .sourceicon)
        tintColor = normalizedTint(c.flexibleString(forKey: .tintColor))
        message = c.flexibleString(forKey: .message)
        unlockURL = c.flexibleString(forKey: .unlockURL)
        payURL = c.flexibleString(forKey: .payURL)
        if let lossy = try? c.decodeIfPresent(LossyArray<AltApp>.self, forKey: .apps) {
            apps = Self.deduplicated(lossy.elements)
            skippedApps = lossy.skipped
        } else {
            apps = []
            skippedApps = 0
        }
        if isStore {
            name = StoreNameCleaner.sourceName(name)
        }
    }

    /// Guarantees unique app IDs within a source (SwiftUI lists key on them;
    /// store sources can carry true duplicate entries). First occurrence
    /// keeps the ID, later ones get a numeric suffix.
    static func deduplicated(_ apps: [AltApp]) -> [AltApp] {
        var seen: [String: Int] = [:]
        var out: [AltApp] = []
        out.reserveCapacity(apps.count)
        for var app in apps {
            let count = seen[app.bundleIdentifier, default: 0]
            seen[app.bundleIdentifier] = count + 1
            if count > 0 {
                app.bundleIdentifier += ".\(count + 1)"
            }
            out.append(app)
        }
        return out
    }
}

struct AltApp: Codable, Sendable, Identifiable {
    var name: String
    var bundleIdentifier: String
    var developerName: String?
    var subtitle: String?
    var localizedDescription: String?
    var iconURL: String?
    var tintColor: String?
    var category: String?
    var versions: [AltVersion]
    var screenshotURLs: [String]
    /// UDID-store app whose download URL is withheld until unlock.
    var locked: Bool = false
    /// True when the source carried no bundle identifier (UDID store format);
    /// bundleIdentifier is then a stable synthesized ID.
    var isStoreApp: Bool = false

    var id: String { bundleIdentifier }
    var latest: AltVersion? { versions.first }

    /// Direct construction for synthesized entries (GitHub update
    /// checks build catalog rows without a source payload).
    init(name: String, bundleIdentifier: String, developerName: String? = nil,
         subtitle: String? = nil, localizedDescription: String? = nil,
         iconURL: String? = nil, tintColor: String? = nil, category: String? = nil,
         versions: [AltVersion], screenshotURLs: [String] = [],
         locked: Bool = false, isStoreApp: Bool = false) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.developerName = developerName
        self.subtitle = subtitle
        self.localizedDescription = localizedDescription
        self.iconURL = iconURL
        self.tintColor = tintColor
        self.category = category
        self.versions = versions
        self.screenshotURLs = screenshotURLs
        self.locked = locked
        self.isStoreApp = isStoreApp
    }

    /// Stable synthesized bundle ID for store apps without one. Derived from
    /// name + icon + version + size so same-name variants in one store keep
    /// distinct IDs, while the same entry keeps its ID across refreshes.
    static func synthesizedID(name: String, iconURL: String?, version: String?, size: Int64?) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let seed = name + "|" + (iconURL ?? "") + "|" + (version ?? "") + "|" + String(size ?? 0)
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return "sb.store." + String(hash, radix: 16)
    }

    private enum CodingKeys: String, CodingKey {
        case name, bundleIdentifier, bundleID, bundleId
        case developerName, subtitle, localizedDescription, versionDescription
        case iconURL, iconUrl, tintColor, category, categories
        case versions, screenshotURLs, screenshots
        // Legacy flat-format fields (pre-versions-array AltSources).
        case version, buildVersion, versionDate, date, downloadURL, downloadUrl, size, minOSVersion
        // UDID self-sign store fields.
        case lock
        // Persisted-catalog round-trip only (absent in real sources).
        case locked, isStoreApp
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try c.encodeIfPresent(developerName, forKey: .developerName)
        try c.encodeIfPresent(subtitle, forKey: .subtitle)
        try c.encodeIfPresent(localizedDescription, forKey: .localizedDescription)
        try c.encodeIfPresent(iconURL, forKey: .iconURL)
        try c.encodeIfPresent(tintColor, forKey: .tintColor)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encode(versions, forKey: .versions)
        try c.encode(screenshotURLs, forKey: .screenshotURLs)
        try c.encode(locked, forKey: .locked)
        try c.encode(isStoreApp, forKey: .isStoreApp)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawBundleID = c.flexibleString(forKey: .bundleIdentifier)
            ?? c.flexibleString(forKey: .bundleID)
            ?? c.flexibleString(forKey: .bundleId)
        let appName = c.flexibleString(forKey: .name)
        let appIcon = c.flexibleString(forKey: .iconURL) ?? c.flexibleString(forKey: .iconUrl)
        let lockValue = c.flexibleString(forKey: .lock)
        let isLocked = lockValue == "1" || lockValue?.lowercased() == "true"
        if let rawBundleID {
            bundleIdentifier = rawBundleID
            isStoreApp = lockValue != nil
        } else if let appName {
            // UDID store format: no bundle identifier at all. Synthesize a
            // stable ID instead of dropping the whole source.
            bundleIdentifier = Self.synthesizedID(
                name: appName,
                iconURL: appIcon,
                version: c.flexibleString(forKey: .version),
                size: c.flexibleInt64(forKey: .size)
            )
            isStoreApp = true
        } else {
            throw SkipEntry.unusable
        }
        locked = isLocked
        name = appName ?? bundleIdentifier
        developerName = c.flexibleString(forKey: .developerName)
        subtitle = c.flexibleString(forKey: .subtitle)
        localizedDescription = c.flexibleString(forKey: .localizedDescription)
            ?? c.flexibleString(forKey: .versionDescription)
        iconURL = c.flexibleString(forKey: .iconURL) ?? c.flexibleString(forKey: .iconUrl)
        tintColor = normalizedTint(c.flexibleString(forKey: .tintColor))
        category = c.flexibleString(forKey: .category)
            ?? (try? c.decodeIfPresent(LossyArray<FlexibleString>.self, forKey: .categories))??.elements.first?.value?.nonEmpty

        var decodedVersions: [AltVersion] = []
        if let lossy = try? c.decodeIfPresent(LossyArray<AltVersion>.self, forKey: .versions) {
            decodedVersions = lossy.elements
        } else if let single = try? c.decodeIfPresent(AltVersion.self, forKey: .versions) {
            decodedVersions = [single]
        }
        if decodedVersions.isEmpty,
           let legacyVersion = c.flexibleString(forKey: .version) {
            let legacyURL = c.flexibleString(forKey: .downloadURL) ?? c.flexibleString(forKey: .downloadUrl)
            if let legacyURL {
                decodedVersions = [AltVersion(
                    version: legacyVersion,
                    buildVersion: c.flexibleString(forKey: .buildVersion),
                    date: normalizedDate(c.flexibleString(forKey: .versionDate) ?? c.flexibleString(forKey: .date)),
                    downloadURL: legacyURL,
                    size: c.flexibleInt64(forKey: .size),
                    localizedDescription: c.flexibleString(forKey: .versionDescription),
                    minOSVersion: c.flexibleString(forKey: .minOSVersion)
                )]
            } else if isLocked || lockValue != nil {
                // UDID store: version known, download URL withheld until the
                // device UDID is unlocked. Keep a locked placeholder version
                // so the app still lists with a 需解锁 state.
                decodedVersions = [AltVersion(
                    version: legacyVersion,
                    buildVersion: c.flexibleString(forKey: .buildVersion),
                    date: normalizedDate(c.flexibleString(forKey: .versionDate) ?? c.flexibleString(forKey: .date)),
                    downloadURL: "",
                    size: c.flexibleInt64(forKey: .size),
                    localizedDescription: c.flexibleString(forKey: .versionDescription),
                    minOSVersion: c.flexibleString(forKey: .minOSVersion),
                    locked: true
                )]
                locked = true
            }
        }
        versions = decodedVersions
        // Stores keep lock=1 on every app even after the UDID is bound;
        // what changes on binding is the download URL appearing. An app
        // whose latest version carries a usable URL is unlocked, whatever
        // the lock flag says — otherwise bound stores still read 需解锁.
        if let latest = decodedVersions.first, JunkFilter.isValidDownloadURL(latest.downloadURL) {
            locked = false
        }

        if isStoreApp, let appName {
            // Display name without the store's version/date tail. The
            // synthesized ID above intentionally keeps the raw name so IDs
            // stay stable across the cleaning change.
            let cleaned = StoreNameCleaner.appName(appName)
            name = cleaned.name
            if !versions.isEmpty {
                if versions[0].date == nil, let recovered = cleaned.date {
                    versions[0].date = recovered
                }
            } else if locked, let recovered = cleaned.version {
                versions = [AltVersion(
                    version: recovered,
                    buildVersion: nil,
                    date: cleaned.date,
                    downloadURL: "",
                    size: c.flexibleInt64(forKey: .size),
                    localizedDescription: nil,
                    minOSVersion: nil,
                    locked: true
                )]
            }
        }

        screenshotURLs = Self.decodeScreenshots(c, key: .screenshotURLs)
            ?? Self.decodeScreenshots(c, key: .screenshots)
            ?? []

        // Persisted-catalog round-trip: stored flags win over the
        // source-shape heuristics above (absent in real sources).
        if let stored = (try? c.decodeIfPresent(Bool.self, forKey: .locked)) ?? nil {
            locked = stored
        }
        if let stored = (try? c.decodeIfPresent(Bool.self, forKey: .isStoreApp)) ?? nil {
            isStoreApp = stored
        }
    }

    private struct ScreenshotObject: Decodable {
        var imageURL: String?
        var url: String?

        private enum CodingKeys: String, CodingKey { case imageURL, url }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            imageURL = c.flexibleString(forKey: .imageURL)
            url = c.flexibleString(forKey: .url)
        }
    }

    private static func decodeScreenshots(_ c: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) -> [String]? {
        guard c.contains(key) else { return nil }
        if let strings = try? c.decodeIfPresent(LossyArray<FlexibleString>.self, forKey: key) {
            let urls = strings.elements.compactMap { $0.value?.nonEmpty }
            if !urls.isEmpty { return urls }
        }
        if let objects = try? c.decodeIfPresent(LossyArray<ScreenshotObject>.self, forKey: key) {
            let urls = objects.elements.compactMap { $0.imageURL ?? $0.url }
            if !urls.isEmpty { return urls }
        }
        if let single = c.flexibleString(forKey: key) {
            return [single]
        }
        return nil
    }
}

struct AltVersion: Codable, Sendable, Identifiable {
    var version: String
    var buildVersion: String?
    var date: String?
    var downloadURL: String
    var size: Int64?
    var localizedDescription: String?
    var minOSVersion: String?
    /// UDID-store placeholder: download URL withheld until unlock.
    var locked: Bool = false

    var id: String { version + "|" + (buildVersion ?? "") + "|" + downloadURL }
    var isDownloadable: Bool { !locked && !downloadURL.isEmpty }

    /// True when the download URL names an Android package.
    /// Since 1.0.70 APK entries are download-only: zContainer
    /// dropped its Android layer (2.0.0.71), so no container
    /// can install them; the box downloads and keeps the file
    /// for sharing instead of dispatching an install.
    var isAPKPackage: Bool {
        URL(string: downloadURL)?.pathExtension.lowercased() == "apk"
    }

    var parsedDate: Date? {
        guard let date else { return nil }
        return SourceBoxDate.parse(date)
    }

    init(version: String, buildVersion: String?, date: String?, downloadURL: String,
         size: Int64?, localizedDescription: String?, minOSVersion: String?, locked: Bool = false) {
        self.version = version
        self.buildVersion = buildVersion
        self.date = date
        self.downloadURL = downloadURL
        self.size = size
        self.localizedDescription = localizedDescription
        self.minOSVersion = minOSVersion
        self.locked = locked
    }

    private enum CodingKeys: String, CodingKey {
        case version, buildVersion, date, downloadURL, downloadUrl, size
        case localizedDescription, versionDescription, minOSVersion
        case locked
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(buildVersion, forKey: .buildVersion)
        try c.encodeIfPresent(date, forKey: .date)
        try c.encode(downloadURL, forKey: .downloadURL)
        try c.encodeIfPresent(size, forKey: .size)
        try c.encodeIfPresent(localizedDescription, forKey: .localizedDescription)
        try c.encodeIfPresent(minOSVersion, forKey: .minOSVersion)
        try c.encode(locked, forKey: .locked)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let versionValue = c.flexibleString(forKey: .version),
              let urlValue = c.flexibleString(forKey: .downloadURL) ?? c.flexibleString(forKey: .downloadUrl) else {
            throw SkipEntry.unusable
        }
        version = versionValue
        downloadURL = urlValue
        buildVersion = c.flexibleString(forKey: .buildVersion)
        date = normalizedDate(c.flexibleString(forKey: .date))
        size = c.flexibleInt64(forKey: .size)
        localizedDescription = c.flexibleString(forKey: .localizedDescription)
            ?? c.flexibleString(forKey: .versionDescription)
        minOSVersion = c.flexibleString(forKey: .minOSVersion)
        // Persisted-catalog round-trip (absent in real sources).
        if let stored = (try? c.decodeIfPresent(Bool.self, forKey: .locked)) ?? nil {
            locked = stored
        }
    }
}

// MARK: - Source parsing (format classification + tolerant decode)

enum SourceParseError: Error {
    case empty
    case webpage
    case aptRepo
    case notAltSource
    case noApps

    var userMessage: String {
        switch self {
        case .empty:
            return "源返回了空内容"
        case .webpage:
            return "该地址返回的是网页，不是源数据。请填写 AltSource 的 JSON 地址（通常以 .json 结尾）"
        case .aptRepo:
            return "这是 Cydia/Sileo 源格式，SourceBox 只支持 AltStore/SideStore 的 JSON 源"
        case .notAltSource:
            return "该地址不是 AltSource 源格式"
        case .noApps:
            return "源里没有可识别的软件条目"
        }
    }
}

enum SourceParser {
    private struct WrappedSource: Decodable {
        var source: AltSource?
    }

    /// Parses source data of any AltSource flavour. Classifies non-AltSource
    /// payloads (web pages, Cydia/Sileo apt repos) into specific errors.
    /// Decodes directly with JSONDecoder (one pass); the JSONSerialization
    /// classification pass only runs on failure paths, which roughly halves
    /// parse time on 20k-app store sources.
    static func parse(_ data: Data, fallbackName: String? = nil) throws -> AltSource {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes = Data(bytes.dropFirst(3))
        }
        guard !bytes.isEmpty else { throw SourceParseError.empty }

        let head = String(decoding: bytes.prefix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("<") {
            throw SourceParseError.webpage
        }

        let decoder = JSONDecoder()
        if head.hasPrefix("[") {
            guard let lossy = try? decoder.decode(LossyArray<AltApp>.self, from: bytes),
                  !lossy.elements.isEmpty else {
                throw SourceParseError.noApps
            }
            return AltSource(name: fallbackName ?? "未命名源", apps: AltSource.deduplicated(lossy.elements), skippedApps: lossy.skipped)
        }

        if head.hasPrefix("{") {
            if let source = try? decoder.decode(AltSource.self, from: bytes) {
                if !source.apps.isEmpty { return source }
                // Decoded but no usable apps: maybe a wrapped source.
                if let wrapped = try? decoder.decode(WrappedSource.self, from: bytes),
                   let inner = wrapped.source, !inner.apps.isEmpty {
                    return inner
                }
                throw SourceParseError.noApps
            }
            if let wrapped = try? decoder.decode(WrappedSource.self, from: bytes),
               let inner = wrapped.source, !inner.apps.isEmpty {
                return inner
            }
            throw SourceParseError.notAltSource
        }

        let full = String(decoding: bytes, as: UTF8.self)
        if full.contains("Package:") && full.contains("Filename:") {
            throw SourceParseError.aptRepo
        }
        throw SourceParseError.notAltSource
    }
}

enum SourceBoxDate {
    static func parse(_ string: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: string) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: string) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: string) { return d }
        }
        return nil
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "尚未更新" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "更新于 今天" }
        if cal.isDateInYesterday(date) { return "更新于 昨天" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "yyyy/M/d"
        return "更新于 " + f.string(from: date)
    }
}

// MARK: - Version comparison

enum VersionCompare {
    /// Returns .orderedAscending when lhs < rhs.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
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

    static func isNewer(version: String, build: String?, than installedVersion: String, installedBuild: String?) -> Bool {
        switch compare(version, installedVersion) {
        case .orderedDescending: return true
        case .orderedAscending: return false
        case .orderedSame:
            guard let build, let installedBuild,
                  let b = Int(build), let ib = Int(installedBuild) else { return false }
            return b > ib
        }
    }

    /// Compares precomputed version keys (no re-parsing in sorts).
    static func compareKeys(_ a: CatalogApp, _ b: CatalogApp) -> ComparisonResult {
        let count = max(a.versionNumbers.count, b.versionNumbers.count)
        for i in 0..<count {
            let x = i < a.versionNumbers.count ? a.versionNumbers[i] : 0
            let y = i < b.versionNumbers.count ? b.versionNumbers[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        if a.versionSuffix == b.versionSuffix { return .orderedSame }
        if a.versionSuffix.isEmpty { return .orderedDescending }
        if b.versionSuffix.isEmpty { return .orderedAscending }
        return a.versionSuffix < b.versionSuffix ? .orderedAscending : .orderedDescending
    }

    static func components(_ version: String) -> (numbers: [Int], suffix: String) {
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
}

// MARK: - Local records

struct SourceRecord: Codable, Identifiable, Sendable {
    var id: UUID
    var urlString: String
    var isLocalFile: Bool
    var enabled: Bool
    var addedAt: Date
    var lastFetchedAt: Date?
    var lastError: String?
    /// Full refresh-failure detail (error code, reason, hosts tried),
    /// shown untruncated from the card's long-press menu and the
    /// source detail page. `lastError` stays the short card label.
    var lastErrorDetail: String?
    /// Per-source UDID override for UDID self-sign stores (nil → global UDID).
    var udid: String?
    /// Conditional-request validators for cheap refreshes.
    var etag: String?
    var lastModified: String?
    /// Set after first parse when the source is a UDID self-sign store.
    var isStore: Bool = false
    /// Last unlock code used for this store (for one-tap re-unlock).
    var unlockCode: String?
    /// Size of the last fetched payload; large sources get longer timeouts.
    var lastBytes: Int64?
    /// User-chosen display name (nil → the source's own cleaned name).
    var customName: String?

    var url: URL? { URL(string: urlString) }

    // Tolerant decoding so records saved by older builds (without the
    // udid/etag/isStore fields) still load instead of wiping the list.
    private enum CodingKeys: String, CodingKey {
        case id, urlString, isLocalFile, enabled, addedAt, lastFetchedAt, lastError
        case udid, etag, lastModified, isStore, unlockCode, lastBytes, lastErrorDetail, customName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        urlString = try c.decode(String.self, forKey: .urlString)
        isLocalFile = try c.decodeIfPresent(Bool.self, forKey: .isLocalFile) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        lastFetchedAt = try c.decodeIfPresent(Date.self, forKey: .lastFetchedAt)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        udid = try c.decodeIfPresent(String.self, forKey: .udid)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        isStore = try c.decodeIfPresent(Bool.self, forKey: .isStore) ?? false
        unlockCode = try c.decodeIfPresent(String.self, forKey: .unlockCode)
        lastBytes = try c.decodeIfPresent(Int64.self, forKey: .lastBytes)
        lastErrorDetail = try c.decodeIfPresent(String.self, forKey: .lastErrorDetail)
        customName = try c.decodeIfPresent(String.self, forKey: .customName)
    }

    init(id: UUID, urlString: String, isLocalFile: Bool, enabled: Bool, addedAt: Date,
         lastFetchedAt: Date?, lastError: String?, udid: String? = nil, etag: String? = nil,
         lastModified: String? = nil, isStore: Bool = false) {
        self.id = id
        self.urlString = urlString
        self.isLocalFile = isLocalFile
        self.enabled = enabled
        self.addedAt = addedAt
        self.lastFetchedAt = lastFetchedAt
        self.lastError = lastError
        self.udid = udid
        self.etag = etag
        self.lastModified = lastModified
        self.isStore = isStore
    }
}

struct InstalledApp: Sendable, Identifiable, Equatable {
    var bundleIdentifier: String
    var name: String
    var version: String?
    var build: String?
    var folder: String?
    var origin: Origin
    /// When the user installed/updated this app in the container
    /// (host installationDate; Jonny 2026-12-24: 已是最新按他
    /// 实际更新的时间排）. Nil when no source knows — sorts last.
    var installedAt: Date? = nil

    var id: String { bundleIdentifier }

    enum Origin: String, Sendable, Equatable {
        case zContainer
        case liveContainer
        case record

        var label: String {
            switch self {
            case .zContainer: return "zContainer"
            case .liveContainer: return "LiveContainer"
            case .record: return "本机记录"
            }
        }
    }
}

struct DispatchRecord: Codable, Sendable {
    var bundleIdentifier: String
    var version: String
    var build: String?
    var container: String
    var succeeded: Bool
    var finishedAt: Date
}

/// One app flattened across sources, ready for lists. The same app offered
/// by several sources is grouped: the primary entry carries the others in
/// `alternates`, lists show one row, and the detail page offers a source
/// picker. Grouping matches by bundle ID when present; UDID-store apps
/// (no bundle ID) match by cleaned name + major version.
struct CatalogApp: Identifiable, Sendable, Codable {
    var app: AltApp
    var sourceID: UUID
    var sourceName: String
    var sourceTint: String?
    /// Precomputed lowercase search haystack (name + bundle + developer +
    /// subtitle), built once per catalog rebuild instead of per keystroke.
    var searchText: String
    /// Other sources' entries for the same app (empty when unique).
    var alternates: [CatalogApp] = []
    /// Stable group identity ("bid:…" or "name:…|major"); ignore rules key on it.
    var groupKey: String = ""
    /// Position of this entry's source in the user's source order
    /// (0 = first source). Aggregation ordering follows it.
    var sourceRank: Int = 0
    /// Position in the flattened cross-source entry list (source order,
    /// then the source's own order). Tie-breaks ordering deterministically.
    var flatIndex: Int = 0
    /// Why JunkFilter hid this entry (nil = clean). Hidden entries only
    /// reach the catalog when the user opts to show filtered entries.
    var junkReason: String? = nil
    /// Latest version date, parsed once at construction. Sorting must never
    /// parse dates inside the comparator: with 22k entries the old
    /// parse-per-comparison sort froze (and watchdog-killed) the app.
    var latestDate: Date?
    /// Precomputed grouping/sort keys: normalized name and parsed
    /// version components, so merges and sorts never re-derive them
    /// per comparison.
    var nameKey: String
    var versionNumbers: [Int]
    var versionSuffix: String

    init(app: AltApp, sourceID: UUID, sourceName: String, sourceTint: String?, precomputedNameKey: String? = nil) {
        self.app = app
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.sourceTint = sourceTint
        self.searchText = [app.name, app.bundleIdentifier, app.developerName ?? "", app.subtitle ?? ""]
            .joined(separator: " ")
            .lowercased()
        self.latestDate = app.latest?.parsedDate
        self.nameKey = precomputedNameKey ?? Self.normalizedName(app.name)
        let parsed = VersionCompare.components(app.latest?.version ?? "")
        self.versionNumbers = parsed.numbers
        self.versionSuffix = parsed.suffix
    }

    var id: String { app.bundleIdentifier + "|" + sourceID.uuidString }
    var latest: AltVersion? { app.latest }
    var locked: Bool { app.locked || (app.latest?.locked ?? false) }

    var groupMembers: [CatalogApp] { [self] + alternates }
    var groupLocked: Bool { groupMembers.allSatisfy { $0.locked } }

    /// Card-facing source label: the best entry's source name, plus
    /// the distinct source count when several sources carry the app
    /// ("91Sign官方源 · 3 个源"). A bare "N 个源" hid which source
    /// would actually serve the download.
    var sourceSummary: String {
        let distinct = Set(groupMembers.map { $0.sourceID }).count
        let primary = bestEntry.sourceName
        return distinct > 1 ? "\(primary) · \(distinct) 个源" : primary
    }

    /// Member to download from: downloadable first, then newest version,
    /// then real bundle-ID sources over UDID stores. Equal scores go to
    /// the earlier source in the user's source order.
    var bestEntry: CatalogApp {
        groupMembers.max { a, b in
            let sa = Self.entryScore(a), sb = Self.entryScore(b)
            if sa.0 != sb.0 { return sa.0 < sb.0 }
            if sa.1 != sb.1 { return sa.1 < sb.1 }
            let byVersion = VersionCompare.compareKeys(a, b)
            if byVersion != .orderedSame { return byVersion == .orderedAscending }
            if a.sourceRank != b.sourceRank { return a.sourceRank > b.sourceRank }
            return a.flatIndex > b.flatIndex
        } ?? self
    }

    var bestDownloadableVersion: AltVersion? {
        groupMembers.compactMap { $0.latest }
            .filter { $0.isDownloadable }
            .max { VersionCompare.compare($0.version, $1.version) == .orderedAscending }
    }

    /// True when the member that would serve the download
    /// carries an APK: the entry offers 下载 only, never an
    /// install dispatch (1.0.70).
    var isAPKEntry: Bool { bestEntry.latest?.isAPKPackage == true }

    static func entryScore(_ entry: CatalogApp) -> (Int, Int, String) {
        let downloadable = entry.latest?.isDownloadable == true ? 2 : 0
        let realBID = entry.app.isStoreApp ? 0 : 1
        return (downloadable, realBID, entry.latest?.version ?? "")
    }

    /// Name key for store matching: lowercase letters/digits only.
    static func normalizedName(_ name: String) -> String {
        String(name.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func majorVersion(_ version: String?) -> String {
        guard let version else { return "" }
        return String(version.prefix { $0.isNumber })
    }

    /// Two versions count as the same app line when their first two numeric
    /// components agree (or one side lacks the second).
    static func versionsSimilar(_ a: String?, _ b: String?) -> Bool {
        func comps(_ v: String?) -> [Int] {
            guard let v else { return [] }
            return v.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? -1 }
        }
        let ca = comps(a), cb = comps(b)
        guard let fa = ca.first, let fb = cb.first, fa == fb else { return false }
        if ca.count > 1, cb.count > 1 { return ca[1] == cb[1] }
        return true
    }
}

/// Why an entry was hidden as junk (ads, placeholders, dead listings).
enum JunkReason: String, Sendable {
    case missingVersion
    case noDownloadURL
    case zeroSize
    case placeholder
    case advertisement
    case certSpam
    case duplicateSpam

    var label: String {
        switch self {
        case .missingVersion: return "无版本"
        case .noDownloadURL: return "无下载链接"
        case .zeroSize: return "大小为 0"
        case .placeholder: return "占位条目"
        case .advertisement: return "推广广告"
        case .certSpam: return "证书贩卖"
        case .duplicateSpam: return "重复刷屏"
        }
    }
}

/// Filters junk listings out of source catalogs (Jonny 22:29): ads,
/// placeholder/test entries, certificate-selling listings, entries
/// without a usable download URL, zero-size or version-less entries.
/// UDID-store entries waiting for unlock are NOT junk — their URLs
/// are withheld by design. Duplicate spam needs per-source context
/// and is judged in SourceStore.
enum JunkFilter {
    static func reason(for app: AltApp) -> JunkReason? {
        let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .placeholder }
        if isPlaceholderName(name) { return .placeholder }
        if isCertSpam(app) { return .certSpam }
        if isAdvertisement(app) { return .advertisement }
        guard let latest = app.latest,
              !latest.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .missingVersion
        }
        // Store spam listings carry the meme placeholder version
        // (measured on 聚合： exactly the 公告/P12/爱锋 entries).
        if app.isStoreApp, memeVersions.contains(latest.version.trimmingCharacters(in: .whitespaces)) {
            return .placeholder
        }
        let awaitingUnlock = app.locked || latest.locked
        if !awaitingUnlock {
            let hasValidURL = app.versions.contains { version in
                version.isDownloadable && isValidDownloadURL(version.downloadURL)
            }
            if !hasValidURL { return .noDownloadURL }
        }
        if latest.size == 0 { return .zeroSize }
        return nil
    }

    static func isValidDownloadURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host != nil else { return false }
        return true
    }

    private static let placeholderExactNames: Set<String> = ["test", "demo", "示例", "样本", "未命名", "unknown", "null", "暂无"]
    private static let adBlockerTokens = ["拦截", "屏蔽", "去广告", "无广告", "过滤", "净化"]
    private static let adTokens = [
        "推广", "加群", "进群", "联系客服", "客服微信", "微信客服", "加微信",
        "qq群", "扫码进群", "兼职", "刷单", "日赚", "月入", "免费领取",
        "领取红包", "博彩", "赌博", "代理加盟", "招代理", "加vx",
        "点下载", "点击下载",
    ]
    private static let certSaleTokens = [
        "p12", "个人证书", "企业证书", "证书购买", "购买证书", "出售证书",
        "证书出售", "卖证书", "证书批发", "批发证书", "证书零售", "共享证书",
        "独享证书", "证书定制", "定制证书", "证书卡密", "卡密证书",
        "二次认证", "爱锋助手",
    ]
    private static let certContextTokens = ["认证", "证书", "爱锋", "签名", "助手", "p12"]

    private static func isPlaceholderName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.contains("测试") || lower.contains("占位") || lower.contains("placeholder") {
            return true
        }
        if placeholderExactNames.contains(lower) { return true }
        // "test" as a standalone word only, so TestFlight & friends
        // survive. The substring pre-check keeps the regex off the
        // 25k-entry rebuild path for the overwhelming majority.
        guard lower.contains("test") else { return false }
        return lower.range(of: #"(?<![a-z])test(?![a-z])"#, options: .regularExpression) != nil
    }

    private static func isAdvertisement(_ app: AltApp) -> Bool {
        let haystack = app.name + " " + (app.subtitle ?? "")
        let lower = haystack.lowercased()
        // Ad blockers legitimately carry 广告 in their names.
        let blockerContext = adBlockerTokens.contains { lower.contains($0) }
        if adTokens.contains(where: { lower.contains($0) }) { return true }
        if !blockerContext, lower.contains("广告") { return true }
        // Store announcement listings (【公告】点下载联系客服…): 公告
        // counts only in announcement dress — bracketed, or paired with
        // a download/customer-service lure — so a real app mentioning
        // 公告 in passing survives.
        if lower.contains("公告"),
           lower.contains("【") || lower.contains("[") || lower.contains("下载") || lower.contains("客服") {
            return true
        }
        return false
    }

    /// Placeholder versions store spam lists under (114514 meme).
    private static let memeVersions: Set<String> = ["114514", "114.514"]

    /// Certificate-selling listings in UDID stores (Jonny 22:52):
    /// P12个人证书， 爱锋助手二次认证已破解 and kin. Judged on
    /// name + subtitle only — descriptions legitimately mention
    /// certificates as a feature. Bare 证书 never matches: store
    /// catalogs mark real apps （证书）/（证书版） (Surge, Shadowrocket,
    /// WQFiles…) and signing tools （签名工具） are real software.
    /// AltSource entries carrying a real bundle ID and a real size
    /// are exempt: a published tool is not store spam.
    private static func isCertSpam(_ app: AltApp) -> Bool {
        if hasRealIdentity(app) { return false }
        let lower = (app.name + " " + (app.subtitle ?? "")).lowercased()
        if certSaleTokens.contains(where: { lower.contains($0) }) { return true }
        // 已破解 alone is a claim real cracked apps also make in other
        // words （破解版）; it reads as cert spam only next to the
        // certificate/verification vocabulary.
        if lower.contains("已破解"),
           certContextTokens.contains(where: { lower.contains($0) }) {
            return true
        }
        return false
    }

    /// A real published identity: a source-provided bundle ID (not a
    /// synthesized store ID) and a nonzero latest size.
    private static func hasRealIdentity(_ app: AltApp) -> Bool {
        guard !app.isStoreApp, !app.bundleIdentifier.hasPrefix("sb.store.") else { return false }
        return (app.latest?.size ?? 0) > 0
    }
}

enum AppInstallState: Equatable {
    case notInstalled
    case installed
    /// The box itself, built into zContainer: tapping
    /// focuses the embedded box, never installs a guest.
    case builtIn
    case updateAvailable(installedVersion: String)
    /// Tapped and probing/speed-testing: the capsule must leave
    /// 更新/安装 immediately, before the first byte lands.
    case preparing(progress: Double)
    case downloading(progress: Double)
    case paused(progress: Double)
    case queued
    /// Download finished; the host is installing. The capsule must
    /// stay up through this phase (large apps take a while) instead
    /// of vanishing back to 安装/更新. `since` drives the elapsed
    /// readout; the host reports no install %, so the capsule is
    /// indeterminate.
    case installing(since: Date)
    /// Install finished with an error: stays visible with the reason
    /// until the user retries (tap re-sends the install).
    case installFailed(message: String)
    /// Download itself failed (e.g. HTTP 404): must surface on every
    /// page, not just 下载 — the capsule used to fall back to
    /// 安装/更新 silently. Tap resumes the failed job.
    case downloadFailed(message: String)
    case locked
    /// APK entry not yet downloaded (1.0.70): the capsule
    /// offers 下载 only — no container installs APKs anymore.
    case downloadOnly
    /// APK entry whose file is already downloaded and kept
    /// on the downloads page for sharing.
    case downloadedFile

    var buttonTitle: String {
        switch self {
        case .notInstalled: return "安装"
        case .installed: return "打开"
        case .builtIn: return "已内置"
        case .updateAvailable: return "更新"
        case .preparing: return "连接中…"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .queued: return "等待中"
        case .installing: return "安装中…"
        case .installFailed: return "安装失败"
        case .downloadFailed: return "失败 · 重试"
        case .locked: return "需解锁"
        case .downloadOnly: return "下载"
        case .downloadedFile: return "已下载"
        }
    }

    var isActionable: Bool {
        switch self {
        case .notInstalled, .installed, .builtIn, .updateAvailable, .locked, .preparing, .downloading, .paused, .queued, .installFailed, .downloadFailed, .downloadOnly: return true
        default: return false
        }
    }

    /// Visible failure reason for rows/cells/detail, whichever phase
    /// failed (download or install).
    var failureMessage: String? {
        switch self {
        case .installFailed(let message), .downloadFailed(let message): return message
        default: return nil
        }
    }
}

/// Shared layout mode for 软件 / 更新 / 下载 (persisted via @AppStorage).
enum CatalogLayout: String {
    case banner
    case grid

    var symbol: String {
        switch self {
        case .banner: return "rectangle.grid.2x2"
        case .grid: return "list.bullet"
        }
    }

    var toggled: CatalogLayout { self == .banner ? .grid : .banner }
}

/// Sort order for 软件 + source detail lists (persisted via @AppStorage).
enum CatalogSort: String {
    /// Default order follows the user's source order （软件： source order,
    /// then the source's own order; source detail: the source's own order).
    case defaultOrder
    /// Newest version date first.
    case newest

    var label: String {
        switch self {
        case .defaultOrder: return "默认"
        case .newest: return "最新"
        }
    }

    /// Sorts using precomputed dates only (never parses inside the
    /// comparator) with a total order (date → name → id) so the result is
    /// a strict weak ordering on every input. Big lists should still use
    /// SourceStore's precomputed indexes instead of sorting in a view.
    func sorted(_ entries: [CatalogApp]) -> [CatalogApp] {
        switch self {
        case .defaultOrder:
            return entries
        case .newest:
            // Decorate once: `id` is a computed string (bundle ID +
            // source UUID), so building it inside the comparator
            // allocates two strings per comparison — ~800k
            // allocations on a 25k sort.
            return entries
                .map { (date: $0.latestDate ?? .distantPast, name: $0.nameKey, id: $0.id, entry: $0) }
                .sorted {
                    if $0.date != $1.date { return $0.date > $1.date }
                    if $0.name != $1.name { return $0.name < $1.name }
                    return $0.id < $1.id
                }
                .map(\.entry)
        }
    }
}

// MARK: - Formatting helpers

enum Format {
    static func bytes(_ value: Int64?) -> String {
        guard let value, value > 0 else { return "未知大小" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// Downloaded-so-far side of a progress label: 0 reads "0 KB", never
    /// 未知大小 (that stays for the unknown total side via `bytes`).
    static func downloadedBytes(_ value: Int64) -> String {
        guard value > 0 else { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// Elapsed install time: 12s under a minute, then 1m05s.
    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        return String(format: "%dm%02ds", total / 60, total % 60)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    /// Compact speed for the fixed-width state capsules
    /// (1.0.50): "54.0M/s", "850K/s". The full ByteCount
    /// form ("54 MB/s") overflowed the unified capsule width
    /// next to the percentage.
    static func speedShort(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "" }
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1fM/s", bytesPerSecond / 1_000_000)
        }
        if bytesPerSecond >= 1_000 {
            return String(format: "%.0fK/s", bytesPerSecond / 1_000)
        }
        return String(format: "%.0fB/s", bytesPerSecond)
    }
}

extension Color {
    init(hex: String?) {
        guard let hex else {
            self = Color(red: 0.05, green: 0.49, blue: 0.53)
            return
        }
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var value: UInt64 = 0
        guard s.count == 6, Scanner(string: s).scanHexInt64(&value) else {
            self = Color(red: 0.05, green: 0.49, blue: 0.53)
            return
        }
        self = Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    static func fallbackTint(for seed: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.48, green: 0.36, blue: 1.0),
            Color(red: 0.85, green: 0.30, blue: 0.52),
            Color(red: 0.04, green: 0.55, blue: 1.0),
            Color(red: 0.65, green: 0.20, blue: 0.95),
            Color(red: 0.0, green: 0.55, blue: 0.55),
            Color(red: 0.95, green: 0.55, blue: 0.10),
        ]
        var hash = 0
        for scalar in seed.unicodeScalars { hash = (hash &* 31 &+ Int(scalar.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }
}
