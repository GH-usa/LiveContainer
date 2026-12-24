import Compression
import Foundation
import Security

// MARK: - GitHub update checking
//
// Optional second update channel (Jonny 2026-12-20): when enabled,
// the box scans the container-installed apps, matches each one to a
// GitHub repository, and surfaces newer releases on the 更新 page
// next to source updates. A match is only trusted after the release
// IPA's own CFBundleIdentifier has been read (remote ZIP range
// inspection, no full download) and equals the installed bundle ID —
// name similarity alone never produces an update row. Confirmed
// BID → repo matches are cached, so later rounds go straight to the
// releases endpoint. Everything is unauthenticated-safe: ETag
// conditional requests, per-app search throttling, negative-match
// caching, and a hard stop at the rate-limit reset time. Disabled
// means zero GitHub traffic.
//
// Rate-limit discipline (Jonny 08:15 CST, first scan hit the
// unauthenticated limits): api.github.com is used ONLY for
// repository search, and only for apps with no confirmed match and
// no catalog hint. Confirmed matches (and hint candidates) check
// releases through github.com web endpoints — releases.atom for
// tags/dates/notes, releases/expanded_assets for asset lists —
// which do not consume the API budget. Search runs under a strict
// per-round budget with multi-second spacing, unmatched apps are
// spread across launches (a few per round, oldest attempt first),
// and negative results cache for 14 days. The REST releases
// endpoint remains as a rare fallback when the web path fails.

struct GitHubRepoRef: Codable, Sendable, Hashable {
    var owner: String
    var name: String
    var fullName: String { owner + "/" + name }
}

struct GitHubFoundUpdate: Codable, Sendable {
    var repo: GitHubRepoRef
    var version: String
    var build: String?
    var downloadURL: String
    var size: Int64?
    var date: String?
    var notes: String?
    var iconURL: String?
    /// Release tag the confirmed asset came from; lets the web
    /// check short-circuit when releases.atom still shows the
    /// same newest tag (no asset fetch, no inspection).
    var tag: String?
}

struct GitHubIPAInfo: Codable, Sendable {
    var bundleIdentifier: String?
    var name: String?
    var version: String?
    var build: String?
    /// Total IPA bytes from the inspection HEAD request.
    var size: Int64?
}

struct GitHubReleaseCache: Codable, Sendable {
    var checkedAt: Date
    var etag: String?
    /// Confirmed release for this repo+BID (nil = repo checked, no
    /// matching IPA, or matching IPA not newer — `found` still
    /// carries the confirmed release so version comparison can be
    /// redone against a changed installed version without network).
    var found: GitHubFoundUpdate?
}

struct GitHubCache: Codable, Sendable {
    var matches: [String: GitHubRepoRef] = [:]
    var negatives: [String: Date] = [:]
    var releases: [String: GitHubReleaseCache] = [:]
    var inspections: [String: GitHubIPAInfo] = [:]
    var rateLimitedUntil: Date?
    /// Last repository-search attempt per bundle ID; spreads
    /// first-scan matching across launches (oldest attempt first,
    /// a few apps per round).
    var searchAttempts: [String: Date] = [:]
    /// ETag per repo for releases.atom conditional requests.
    var atomETags: [String: String] = [:]
}

extension GitHubCache {
    private enum CodingKeys: String, CodingKey {
        case matches, negatives, releases, inspections, rateLimitedUntil
        case searchAttempts, atomETags
    }

    /// Tolerant decoding: caches written before searchAttempts /
    /// atomETags existed must still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        matches = try c.decodeIfPresent([String: GitHubRepoRef].self, forKey: .matches) ?? [:]
        negatives = try c.decodeIfPresent([String: Date].self, forKey: .negatives) ?? [:]
        releases = try c.decodeIfPresent([String: GitHubReleaseCache].self, forKey: .releases) ?? [:]
        inspections = try c.decodeIfPresent([String: GitHubIPAInfo].self, forKey: .inspections) ?? [:]
        rateLimitedUntil = try c.decodeIfPresent(Date.self, forKey: .rateLimitedUntil)
        searchAttempts = try c.decodeIfPresent([String: Date].self, forKey: .searchAttempts) ?? [:]
        atomETags = try c.decodeIfPresent([String: String].self, forKey: .atomETags) ?? [:]
    }
}

enum GitHubAPIError: Error {
    case rateLimited(until: Date?)
    case unauthorized
    case http(Int)
    case transport
    case cancelled
}

/// Optional personal access token for api.github.com (Jonny
/// 08:17 CST). Stored only in this device's Keychain, sent only
/// as an Authorization header to api.github.com, never logged.
/// Empty = the token-free throttled path. With a token the API
/// limits rise to 5000/hr (core) and 30/min (search), so the
/// search spacing/budgets relax accordingly.
enum GitHubTokenStore {
    private static let service = "com.jonny.sourcebox.github-token"
    private static let account = "github"

    static var hasToken: Bool { load() != nil }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    static func save(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        clear()
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Minimal GitHub REST client: conditional requests, rate-limit
/// accounting from response headers, no authentication.
struct GitHubClient: Sendable {
    struct Response: Sendable {
        var data: Data
        var status: Int
        var etag: String?
        var remaining: Int?
        var reset: Date?
    }

    func get(_ url: URL, etag: String? = nil) async throws -> Response {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("SourceBox", forHTTPHeaderField: "User-Agent")
        if let token = GitHubTokenStore.load() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        request.timeoutInterval = 12
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch is CancellationError {
            throw GitHubAPIError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw GitHubAPIError.cancelled
        } catch {
            throw GitHubAPIError.transport
        }
        guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.transport }
        let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init)
        let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset")
            .flatMap(Double.init)
            .map { Date(timeIntervalSince1970: $0) }
        if http.statusCode == 401 {
            throw GitHubAPIError.unauthorized
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            if remaining == 0 || http.value(forHTTPHeaderField: "Retry-After") != nil {
                throw GitHubAPIError.rateLimited(until: reset)
            }
        }
        return Response(
            data: data,
            status: http.statusCode,
            etag: http.value(forHTTPHeaderField: "ETag"),
            remaining: remaining,
            reset: reset
        )
    }
}

// MARK: - GitHub web release checks (no API budget)

/// One releases.atom entry: newest-first release tag + metadata.
struct GitHubAtomEntry: Sendable {
    var tag: String
    var updated: String?
    var notes: String?
}

/// github.com web endpoints for release checking. These do not
/// consume the api.github.com rate budget (60/hr core, 10/min
/// search unauthenticated), which the first scan exhausted.
struct GitHubWebClient: Sendable {
    struct AtomResult: Sendable {
        var entries: [GitHubAtomEntry]
        var etag: String?
        var notModified: Bool
    }

    /// Fetches releases.atom with an ETag conditional request.
    /// Returns nil on transport/HTTP failure (caller may fall back
    /// to the REST endpoint within its fallback budget).
    func fetchAtom(repo: GitHubRepoRef, etag: String?) async -> AtomResult? {
        guard let url = URL(string: "https://github.com/\(repo.owner)/\(repo.name)/releases.atom") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        request.setValue("SourceBox", forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            return nil
        }
        if http.statusCode == 304 {
            return AtomResult(entries: [], etag: etag, notModified: true)
        }
        guard http.statusCode == 200, let text = String(data: data, encoding: .utf8) else { return nil }
        return AtomResult(
            entries: Self.parseAtom(text),
            etag: http.value(forHTTPHeaderField: "ETag"),
            notModified: false
        )
    }

    /// Parses releases.atom entries (newest first). Tag comes from
    /// the entry's release link (.../releases/tag/<tag>); notes
    /// from the HTML content, tags stripped.
    static func parseAtom(_ text: String) -> [GitHubAtomEntry] {
        var entries: [GitHubAtomEntry] = []
        for chunk in text.components(separatedBy: "<entry>") {
            guard let tagRange = chunk.range(of: "/releases/tag/") else { continue }
            let after = chunk[tagRange.upperBound...]
            let tagEnd = after.firstIndex(where: { $0 == "\"" || $0 == "<" || $0 == "?" }) ?? after.endIndex
            let rawTag = String(after[..<tagEnd])
            let tag = rawTag.removingPercentEncoding ?? rawTag
            guard !tag.isEmpty else { continue }
            var updated: String?
            if let start = chunk.range(of: "<updated>"), let end = chunk.range(of: "</updated>", range: start.upperBound..<chunk.endIndex) {
                updated = String(chunk[start.upperBound..<end.lowerBound])
            }
            var notes: String?
            if let start = chunk.range(of: "<content type=\"html\">"),
               let end = chunk.range(of: "</content>", range: start.upperBound..<chunk.endIndex) {
                let html = String(chunk[start.upperBound..<end.lowerBound])
                let plain = stripHTML(html).trimmingCharacters(in: .whitespacesAndNewlines)
                if !plain.isEmpty { notes = String(plain.prefix(500)) }
            }
            entries.append(GitHubAtomEntry(tag: tag, updated: updated, notes: notes))
        }
        return entries
    }

    private static func stripHTML(_ html: String) -> String {
        var text = html
        for entity in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity.0, with: entity.1)
        }
        var out = ""
        var inTag = false
        for ch in text {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; out.append(" "); continue }
            if !inTag { out.append(ch) }
        }
        return out
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Lists a release's downloadable assets via the web UI's
    /// expanded_assets fragment. Returns asset download URLs, or
    /// nil when the fragment cannot be fetched/parsed.
    func fetchAssetURLs(repo: GitHubRepoRef, tag: String) async -> [URL]? {
        let encodedTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag
        guard let url = URL(string: "https://github.com/\(repo.owner)/\(repo.name)/releases/expanded_assets/\(encodedTag)") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue("SourceBox", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        var urls: [URL] = []
        var searchFrom = text.startIndex
        while let marker = text.range(of: "/releases/download/", range: searchFrom..<text.endIndex) {
            let after = text[marker.lowerBound...]
            let end = after.firstIndex(where: { $0 == "\"" || $0 == "'" || $0 == "<" }) ?? after.endIndex
            let path = String(after[..<end])
            if let assetURL = URL(string: "https://github.com" + path), !urls.contains(assetURL) {
                urls.append(assetURL)
            }
            searchFrom = marker.upperBound
        }
        return urls
    }
}

// MARK: - GitHub API payloads

private struct GitHubSearchResponse: Decodable {
    struct Item: Decodable {
        struct Owner: Decodable { var login: String; var avatarURL: String? }
        var fullName: String
        var name: String
        var owner: Owner
        var description: String?
        var stargazersCount: Int?
        var archived: Bool?
        var fork: Bool?

        private enum CodingKeys: String, CodingKey {
            case fullName = "full_name"
            case name, owner, description
            case stargazersCount = "stargazers_count"
            case archived, fork
        }

        private enum OwnerKeys: String, CodingKey {
            case login
            case avatarURL = "avatar_url"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            fullName = try c.decode(String.self, forKey: .fullName)
            name = try c.decode(String.self, forKey: .name)
            let ownerContainer = try c.nestedContainer(keyedBy: OwnerKeys.self, forKey: .owner)
            owner = Owner(
                login: try ownerContainer.decode(String.self, forKey: .login),
                avatarURL: try ownerContainer.decodeIfPresent(String.self, forKey: .avatarURL)
            )
            description = try c.decodeIfPresent(String.self, forKey: .description)
            stargazersCount = try c.decodeIfPresent(Int.self, forKey: .stargazersCount)
            archived = try c.decodeIfPresent(Bool.self, forKey: .archived)
            fork = try c.decodeIfPresent(Bool.self, forKey: .fork)
        }
    }
    var items: [Item]
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        var id: Int64
        var name: String
        var size: Int64?
        var downloadURL: String
        var updatedAt: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, size
            case downloadURL = "browser_download_url"
            case updatedAt = "updated_at"
        }
    }
    var id: Int64
    var tagName: String
    var name: String?
    var draft: Bool?
    var prerelease: Bool?
    var publishedAt: String?
    var body: String?
    var assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case id, name, draft, prerelease, body, assets
        case tagName = "tag_name"
        case publishedAt = "published_at"
    }
}

// MARK: - Remote IPA inspection (HTTP range ZIP read)

/// Reads Payload/<App>.app/Info.plist from a remote IPA using HTTP
/// range requests only: tail (EOCD) → central directory → the one
/// entry's compressed bytes. Fail-closed on any structural surprise
/// (including ZIP64), so an uninspectable asset never confirms a
/// match.
enum RemoteIPAInspector {
    static func inspect(_ url: URL) async -> GitHubIPAInfo? {
        guard let size = await contentLength(url), size > 22 else { return nil }
        let tailCount = Int(min(size, 65_557))
        guard let tail = await rangeData(url, start: size - Int64(tailCount), end: size - 1) else { return nil }
        let tailBytes = [UInt8](tail)
        var eocd: Int?
        var i = tailBytes.count - 22
        while i >= 0 {
            if u32(tailBytes, i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard let eocd,
              let entryCount = u16(tailBytes, eocd + 10),
              let cdSize = u32(tailBytes, eocd + 12),
              let cdOffset = u32(tailBytes, eocd + 16),
              cdOffset != 0xFFFF_FFFF, cdSize > 0, cdSize <= 64 * 1024 * 1024,
              cdOffset + cdSize <= size,
              let directoryData = await rangeData(url, start: cdOffset, end: cdOffset + cdSize - 1) else {
            return nil
        }
        let directory = [UInt8](directoryData)
        var cursor = 0
        var scanned = 0
        var infoEntry: (method: Int, compressed: Int64, uncompressed: Int64, localOffset: Int64)?
        while cursor + 46 <= directory.count, scanned < entryCount {
            guard u32(directory, cursor) == 0x0201_4b50,
                  let method = u16(directory, cursor + 10),
                  let compressed = u32(directory, cursor + 20),
                  let uncompressed = u32(directory, cursor + 24),
                  let nameLen = u16(directory, cursor + 28),
                  let extraLen = u16(directory, cursor + 30),
                  let commentLen = u16(directory, cursor + 32),
                  let localOffset = u32(directory, cursor + 42) else {
                return nil
            }
            let nameStart = cursor + 46
            guard nameStart + nameLen <= directory.count else { return nil }
            let name = String(decoding: directory[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            let parts = name.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload", parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                infoEntry = (method, compressed, uncompressed, localOffset)
                break
            }
            cursor = nameStart + nameLen + extraLen + commentLen
            scanned += 1
        }
        guard let entry = infoEntry,
              entry.uncompressed > 0, entry.uncompressed <= 16 * 1024 * 1024,
              entry.compressed > 0, entry.compressed <= 16 * 1024 * 1024,
              let headerData = await rangeData(url, start: entry.localOffset, end: entry.localOffset + 29) else {
            return nil
        }
        let header = [UInt8](headerData)
        guard u32(header, 0) == 0x0403_4b50,
              let nameLen = u16(header, 26),
              let extraLen = u16(header, 28) else {
            return nil
        }
        let dataOffset = entry.localOffset + 30 + Int64(nameLen) + Int64(extraLen)
        guard let compressedData = await rangeData(url, start: dataOffset, end: dataOffset + entry.compressed - 1),
              compressedData.count == Int(entry.compressed) else {
            return nil
        }
        let plistData: Data?
        switch entry.method {
        case 0:
            plistData = compressedData
        case 8:
            var output = Data(count: Int(entry.uncompressed))
            let written = output.withUnsafeMutableBytes { dst -> Int in
                compressedData.withUnsafeBytes { src -> Int in
                    compression_decode_buffer(
                        dst.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        Int(entry.uncompressed),
                        src.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        compressedData.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            plistData = written == Int(entry.uncompressed) ? output : nil
        default:
            plistData = nil
        }
        guard let plistData,
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            return nil
        }
        let info = GitHubIPAInfo(
            bundleIdentifier: plist["CFBundleIdentifier"] as? String,
            name: (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String),
            version: plist["CFBundleShortVersionString"] as? String,
            build: plist["CFBundleVersion"] as? String,
            size: size
        )
        return info.bundleIdentifier == nil ? nil : info
    }

    private static func contentLength(_ url: URL) async -> Int64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("SourceBox", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            return nil
        }
        let length = http.expectedContentLength
        return length > 0 ? length : nil
    }

    private static func rangeData(_ url: URL, start: Int64, end: Int64) async -> Data? {
        guard start >= 0, end >= start else { return nil }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("SourceBox", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              data.count == Int(end - start + 1) else {
            return nil
        }
        return data
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> Int64? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return Int64(bytes[offset])
            | (Int64(bytes[offset + 1]) << 8)
            | (Int64(bytes[offset + 2]) << 16)
            | (Int64(bytes[offset + 3]) << 24)
    }
}

// MARK: - SourceStore GitHub channel

extension SourceStore {
    static let githubSourceID = UUID(uuidString: "47495448-5542-5550-4441-544553000001")!
    static let githubEnabledKey = "sourcebox.githubUpdatesEnabled.v1"

    var githubEnabled: Bool { githubUpdatesEnabled }

    func loadGitHubState() {
        githubUpdatesEnabled = UserDefaults.standard.bool(forKey: Self.githubEnabledKey)
        let lastChecked = UserDefaults.standard.double(forKey: "sourcebox.githubLastCheckedAt.v1")
        if lastChecked > 0 {
            githubLastCheckedAt = Date(timeIntervalSince1970: lastChecked)
        }
        let validate: (Data) -> Bool = { data in
            (try? JSONDecoder().decode(GitHubCache.self, from: data)) != nil
        }
        if let data = StateFiles.load("github-updates.json", validate: validate),
           let decoded = try? JSONDecoder().decode(GitHubCache.self, from: data) {
            githubCache = decoded
        }
    }

    private func saveGitHubCache() {
        guard let data = try? JSONEncoder().encode(githubCache) else { return }
        StateFiles.write(data, to: "github-updates.json")
    }

    func isGitHubEntry(_ entry: CatalogApp) -> Bool {
        entry.sourceID == Self.githubSourceID
    }

    /// The 更新 page's merged list: source updates plus GitHub
    /// updates, deduplicated by installed bundle ID (highest
    /// version wins, ties keep the source entry).
    var visibleUpdates: [CatalogApp] {
        var byKey: [String: CatalogApp] = [:]
        var order: [String] = []
        func key(for entry: CatalogApp) -> String {
            installedApp(for: entry)?.bundleIdentifier ?? realBID(forSourceBID: entry.bestEntry.app.bundleIdentifier)
        }
        func offer(_ entry: CatalogApp) {
            let k = key(for: entry)
            guard let existing = byKey[k] else {
                byKey[k] = entry
                order.append(k)
                return
            }
            let newVersion = entry.bestDownloadableVersion?.version ?? ""
            let oldVersion = existing.bestDownloadableVersion?.version ?? ""
            if VersionCompare.compare(newVersion, oldVersion) == .orderedDescending {
                byKey[k] = entry
            }
        }
        // Live-filter both channels against the current
        // installed set: cached lists (the rebuild's updates,
        // the GitHub check's snapshot) can lag an install that
        // just landed, and the badge/list must clear in the
        // same beat the installed version flips.
        for entry in updates where isStillUpdate(entry) { offer(entry) }
        if githubUpdatesEnabled {
            for entry in githubUpdates where isStillUpdate(entry) { offer(entry) }
        }
        return order.compactMap { byKey[$0] }
    }

    /// Cache-first GitHub list (Jonny 2026-12-22): confirmed
    /// releases from the last round already sit in
    /// githubCache.releases, but githubUpdates started empty
    /// every process, so opening the box after a host badge
    /// check showed 已是最新 until a fresh serial round
    /// finished. Seed the list from cache the moment the
    /// installed set is known; the background round then
    /// confirms/updates it incrementally.
    func seedGitHubUpdatesFromCache() {
        guard githubUpdatesEnabled, !githubCache.releases.isEmpty else { return }
        var seeded: [CatalogApp] = []
        for (key, cache) in githubCache.releases {
            guard let found = cache.found,
                  let bid = key.split(separator: "|").last.map(String.init),
                  let app = installed[bid],
                  let entry = catalogEntry(from: found, app: app) else { continue }
            let groupKey = "bid:" + bid
            if ignoredAppKeys.contains(groupKey) { continue }
            if skippedVersions[groupKey] == entry.bestDownloadableVersion?.version { continue }
            seeded.append(entry)
        }
        guard !seeded.isEmpty else { return }
        publishGitHubFound(seeded)
    }

    /// Merges newly confirmed entries into the visible GitHub
    /// list right away (one row per bundle ID, highest version
    /// wins), so updates surface as each check lands instead
    /// of all at once when the round ends.
    func publishGitHubFound(_ entries: [CatalogApp]) {
        guard !entries.isEmpty else { return }
        var byKey: [String: CatalogApp] = [:]
        for entry in githubUpdates + entries where isStillUpdate(entry) {
            if let existing = byKey[entry.groupKey] {
                let newVersion = entry.bestDownloadableVersion?.version ?? ""
                let oldVersion = existing.bestDownloadableVersion?.version ?? ""
                if VersionCompare.compare(newVersion, oldVersion) != .orderedDescending {
                    continue
                }
            }
            byKey[entry.groupKey] = entry
        }
        let merged = byKey.values.sorted {
            $0.app.name.localizedCompare($1.app.name) == .orderedAscending
        }
        let signature = merged.map { $0.groupKey + "@" + ($0.bestDownloadableVersion?.version ?? "") }
        let current = githubUpdates.map { $0.groupKey + "@" + ($0.bestDownloadableVersion?.version ?? "") }
        guard signature != current else { return }
        githubUpdates = merged
        syncBadge()
    }

    func githubAutoCheckIfNeeded() {
        guard githubUpdatesEnabled, githubTask == nil else { return }
        if let last = githubLastCheckedAt, Date().timeIntervalSince(last) < 30 * 60 { return }
        startGitHubCheck(force: false)
    }

    func startGitHubCheck(force: Bool) {
        guard githubUpdatesEnabled else { return }
        githubTask?.cancel()
        githubChecking = true
        githubStatusText = "正在检查 GitHub…"
        githubTask = Task { @MainActor in
            await performGitHubCheck(force: force)
            githubChecking = false
            githubTask = nil
        }
    }

    /// Host-triggered check (ZC cold start): runs the GitHub
    /// round now instead of waiting out the 30-minute auto
    /// throttle, and awaits it so the caller can publish the
    /// settled count. Rate-limit respect stays on (force:
    /// false): the quota-light web phase always runs, the API
    /// search fallback still honors a rate-limit window. An
    /// in-flight check is awaited, not restarted.
    func hostGitHubCheck() async {
        guard githubUpdatesEnabled else { return }
        if let existing = githubTask {
            await existing.value
            return
        }
        githubChecking = true
        githubStatusText = "正在检查 GitHub…"
        let task = Task { @MainActor in
            await performGitHubCheck(force: false)
            githubChecking = false
            githubTask = nil
        }
        githubTask = task
        await task.value
    }

    func stopGitHubCheck() {
        githubTask?.cancel()
        githubTask = nil
        githubChecking = false
        githubUpdates = []
        githubStatusText = ""
        syncBadge()
    }

    /// Shared API-fallback budget for the parallel phase A:
    /// a reference box so concurrent checks draw from one pool
    /// (the old inout Int forced the whole phase serial).
    final class FallbackBudget {
        var left: Int
        init(_ left: Int) { self.left = left }
    }

    private func performGitHubCheck(force: Bool) async {
        // Make sure the installed scan has landed before judging
        // the set (an early check would see only the seeded own
        // entry and report nothing to check).
        seedGitHubUpdatesFromCache()
        refreshInstalled()
        try? await Task.sleep(for: .milliseconds(300))
        seedGitHubUpdatesFromCache()
        if Task.isCancelled { return }
        // Installed set: unique real bundle IDs with a version.
        var byBID: [String: InstalledApp] = [:]
        for app in installed.values {
            guard app.bundleIdentifier != Self.ownBundleID, app.version != nil else { continue }
            if byBID[app.bundleIdentifier] == nil { byBID[app.bundleIdentifier] = app }
        }
        let apps = byBID.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        guard !apps.isEmpty else {
            githubUpdates = []
            githubStatusText = "没有可检查的已安装应用"
            githubLastCheckedAt = Date()
            return
        }
        let searchBlocked = !force && (githubCache.rateLimitedUntil.map { $0 > Date() } ?? false)
        let hints = catalogGitHubHints()
        var found: [CatalogApp] = []
        let apiFallbacksLeft = FallbackBudget(2)
        var tokenInvalid = false
        var unmatched: [InstalledApp] = []

        // Phase A — no API budget: confirmed matches and catalog
        // hints check releases through github.com web endpoints.
        // Parallel (6 at a time, Jonny 2026-12-22): the serial
        // loop made the whole round wait on every app's atom +
        // asset + inspection chain in turn, so a known update
        // surfaced 5-8s after opening. Each landing publishes
        // incrementally. Cache mutations stay on the main actor
        // between awaits, so concurrent checks cannot race them.
        var checkedBIDs: Set<String> = []
        let phaseAApps = apps.filter { !ignoredAppKeys.contains("bid:" + $0.bundleIdentifier) }
        await withTaskGroup(of: (InstalledApp, CatalogApp?, String, Date?).self) { group in
            var iterator = phaseAApps.makeIterator()
            func enqueueNext() {
                guard let app = iterator.next() else { return }
                let hint = hints[app.bundleIdentifier] ?? hints["name:" + CatalogApp.normalizedName(app.name)]
                group.addTask {
                    do {
                        let entry = try await self.githubUpdateFromKnownRepos(
                            for: app, hint: hint, force: force, apiFallbacksLeft: apiFallbacksLeft
                        )
                        return (app, entry, "ok", nil)
                    } catch GitHubAPIError.rateLimited(let until) {
                        return (app, nil, "rate", until)
                    } catch GitHubAPIError.unauthorized {
                        return (app, nil, "unauth", nil)
                    } catch GitHubAPIError.cancelled {
                        return (app, nil, "cancel", nil)
                    } catch {
                        return (app, nil, "error", nil)
                    }
                }
            }
            for _ in 0..<min(6, phaseAApps.count) { enqueueNext() }
            for await (app, entry, code, until) in group {
                enqueueNext()
                if code == "cancel" { continue }
                checkedBIDs.insert(app.bundleIdentifier)
                switch code {
                case "rate":
                    // Only the rare API fallback can raise this in
                    // phase A; stop spending fallbacks, web checks
                    // for other apps still proceed.
                    githubCache.rateLimitedUntil = until ?? Date().addingTimeInterval(3600)
                    apiFallbacksLeft.left = 0
                case "unauth":
                    tokenInvalid = true
                    apiFallbacksLeft.left = 0
                default:
                    break
                }
                if let entry {
                    let groupKey = "bid:" + app.bundleIdentifier
                    if skippedVersions[groupKey] != entry.bestDownloadableVersion?.version {
                        found.append(entry)
                        publishGitHubFound([entry])
                    }
                } else if code == "ok", githubCache.matches[app.bundleIdentifier] == nil {
                    unmatched.append(app)
                }
            }
        }
        if Task.isCancelled { return }

        // Phase B — repository search, the only API consumer.
        // Strict budget + spacing; unmatched apps spread across
        // launches (oldest search attempt first, few per round).
        var rateLimited = false
        var deferred = 0
        if !unmatched.isEmpty {
            if searchBlocked {
                deferred = unmatched.count
            } else {
                let now = Date()
                let eligible = unmatched.filter { app in
                    if !force, let negative = githubCache.negatives[app.bundleIdentifier],
                       now.timeIntervalSince(negative) < 14 * 24 * 3600 {
                        return false
                    }
                    if let attempt = githubCache.searchAttempts[app.bundleIdentifier] {
                        let spacing: TimeInterval = force ? 3600 : 6 * 3600
                        if now.timeIntervalSince(attempt) < spacing { return false }
                    }
                    return true
                }.sorted {
                    let a = githubCache.searchAttempts[$0.bundleIdentifier] ?? .distantPast
                    let b = githubCache.searchAttempts[$1.bundleIdentifier] ?? .distantPast
                    if a != b { return a < b }
                    return $0.name.localizedCompare($1.name) == .orderedAscending
                }
                deferred = unmatched.count - eligible.count
                let hasToken = GitHubTokenStore.hasToken
                var searchBudget = hasToken ? (force ? 30 : 20) : (force ? 10 : 6)
                var appsLeft = hasToken ? 10 : (force ? 5 : 3)
                var lastSearchAt: Date?
                for app in eligible {
                    if Task.isCancelled { return }
                    if appsLeft <= 0 || searchBudget <= 0 {
                        deferred += 1
                        continue
                    }
                    appsLeft -= 1
                    githubCache.searchAttempts[app.bundleIdentifier] = Date()
                    do {
                        if let entry = try await githubUpdateFromSearch(
                            for: app, hints: hints, force: force,
                            searchBudget: &searchBudget, lastSearchAt: &lastSearchAt,
                            apiFallbacksLeft: apiFallbacksLeft
                        ) {
                            let groupKey = "bid:" + app.bundleIdentifier
                            if skippedVersions[groupKey] != entry.bestDownloadableVersion?.version {
                                found.append(entry)
                                publishGitHubFound([entry])
                            }
                        }
                        checkedBIDs.insert(app.bundleIdentifier)
                    } catch GitHubAPIError.rateLimited(let until) {
                        githubCache.rateLimitedUntil = until ?? Date().addingTimeInterval(3600)
                        rateLimited = true
                        deferred += 1
                        break
                    } catch GitHubAPIError.unauthorized {
                        tokenInvalid = true
                        deferred += 1
                        break
                    } catch GitHubAPIError.cancelled {
                        return
                    } catch {
                        continue
                    }
                }
            }
        }

        if !rateLimited, !searchBlocked {
            githubCache.rateLimitedUntil = nil
        }
        saveGitHubCache()
        // Revalidate against the installed set as it stands
        // NOW: an update may have landed while the check ran.
        // Seeded cache rows for apps this round never reached
        // (deferred search, rate limit) stay visible instead of
        // vanishing at the end of the round.
        let keptSeeded = githubUpdates.filter { entry in
            let bid = String(entry.groupKey.dropFirst("bid:".count))
            return !checkedBIDs.contains(bid)
        }
        var finalByKey: [String: CatalogApp] = [:]
        for entry in found + keptSeeded where isStillUpdate(entry) {
            if let existing = finalByKey[entry.groupKey] {
                let newVersion = entry.bestDownloadableVersion?.version ?? ""
                let oldVersion = existing.bestDownloadableVersion?.version ?? ""
                if VersionCompare.compare(newVersion, oldVersion) != .orderedDescending {
                    continue
                }
            }
            finalByKey[entry.groupKey] = entry
        }
        githubUpdates = finalByKey.values
            .sorted { $0.app.name.localizedCompare($1.app.name) == .orderedAscending }
        githubLastCheckedAt = Date()
        if tokenInvalid {
            githubStatusText = "GitHub Token 无效，请检查或清除"
        } else if rateLimited || searchBlocked {
            githubStatusText = "GitHub 请求受限，已检查部分应用"
        } else if deferred > 0 {
            githubStatusText = githubUpdates.isEmpty
                ? "GitHub 已检查部分应用，下次继续"
                : "发现 \(githubUpdates.count) 个 GitHub 更新，其余下次继续检查"
        } else if githubUpdates.isEmpty {
            githubStatusText = "GitHub 已是最新"
        } else {
            githubStatusText = "发现 \(githubUpdates.count) 个 GitHub 更新"
        }
        syncBadge()
    }

    /// Repos + icons the existing catalog already points at, keyed
    /// by real bundle ID (and normalized name as a fallback key).
    private func catalogGitHubHints() -> [String: (repos: [GitHubRepoRef], iconURL: String?)] {
        var hints: [String: (repos: [GitHubRepoRef], iconURL: String?)] = [:]
        for entry in catalog {
            for member in entry.groupMembers {
                let real = realBID(forSourceBID: member.app.bundleIdentifier)
                var repos: [GitHubRepoRef] = []
                for version in member.app.versions {
                    if let repo = Self.repoRef(fromDownloadURL: version.downloadURL), !repos.contains(repo) {
                        repos.append(repo)
                    }
                }
                guard !repos.isEmpty else { continue }
                for key in [real, "name:" + member.nameKey] {
                    var existing = hints[key] ?? (repos: [], iconURL: nil)
                    for repo in repos where !existing.repos.contains(repo) { existing.repos.append(repo) }
                    if existing.iconURL == nil { existing.iconURL = member.app.iconURL }
                    hints[key] = existing
                }
            }
        }
        return hints
    }

    static func repoRef(fromDownloadURL raw: String) -> GitHubRepoRef? {
        guard let url = URL(string: raw), let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        if host == "github.com", parts.count >= 2 {
            return GitHubRepoRef(owner: parts[0], name: parts[1])
        }
        if host == "raw.githubusercontent.com", parts.count >= 2 {
            return GitHubRepoRef(owner: parts[0], name: parts[1])
        }
        return nil
    }

    /// Phase A: confirmed match or catalog hint repos, checked
    /// through web endpoints (no API budget). Returns an update
    /// entry, or nil when nothing newer is confirmed. A confirmed
    /// match whose repo no longer yields a matching IPA is
    /// dropped so phase B can search afresh.
    private func githubUpdateFromKnownRepos(
        for app: InstalledApp,
        hint: (repos: [GitHubRepoRef], iconURL: String?)?,
        force: Bool,
        apiFallbacksLeft: FallbackBudget
    ) async throws -> CatalogApp? {
        let bid = app.bundleIdentifier
        let iconURL = hint?.iconURL

        if let repo = githubCache.matches[bid] {
            if let found = try await confirmedRelease(
                repo: repo, app: app, iconURL: iconURL, force: force,
                apiFallbacksLeft: apiFallbacksLeft
            ) {
                return catalogEntry(from: found, app: app)
            }
            // Match went stale (repo emptied/renamed): drop it and
            // let phase B search afresh.
            githubCache.matches[bid] = nil
            saveGitHubCache()
            return nil
        }

        for repo in (hint?.repos ?? []).prefix(3) {
            if Task.isCancelled { throw GitHubAPIError.cancelled }
            if let found = try await confirmedRelease(
                repo: repo, app: app, iconURL: iconURL, force: force,
                apiFallbacksLeft: apiFallbacksLeft
            ) {
                githubCache.matches[bid] = repo
                githubCache.negatives[bid] = nil
                saveGitHubCache()
                return catalogEntry(from: found, app: app)
            }
        }
        return nil
    }

    /// Phase B: repository search for one unmatched app, under
    /// the round's search budget and request spacing. Candidate
    /// confirmation itself uses web endpoints.
    private func githubUpdateFromSearch(
        for app: InstalledApp,
        hints: [String: (repos: [GitHubRepoRef], iconURL: String?)],
        force: Bool,
        searchBudget: inout Int,
        lastSearchAt: inout Date?,
        apiFallbacksLeft: FallbackBudget
    ) async throws -> CatalogApp? {
        let bid = app.bundleIdentifier
        let hint = hints[bid] ?? hints["name:" + CatalogApp.normalizedName(app.name)]
        let candidates = try await searchCandidates(
            for: app, searchBudget: &searchBudget, lastSearchAt: &lastSearchAt
        )
        for candidate in candidates.prefix(3) {
            if Task.isCancelled { throw GitHubAPIError.cancelled }
            if let found = try await confirmedRelease(
                repo: candidate.repo, app: app, iconURL: hint?.iconURL, force: force,
                apiFallbacksLeft: apiFallbacksLeft
            ) {
                githubCache.matches[bid] = candidate.repo
                githubCache.negatives[bid] = nil
                saveGitHubCache()
                return catalogEntry(from: found, app: app)
            }
        }
        githubCache.negatives[bid] = Date()
        saveGitHubCache()
        return nil
    }

    private func catalogEntry(from found: GitHubFoundUpdate, app: InstalledApp) -> CatalogApp? {
        guard let installedVersion = app.version,
              VersionCompare.isNewer(version: found.version, build: found.build, than: installedVersion, installedBuild: app.build) else {
            return nil
        }
        let altApp = AltApp(
            name: app.name,
            bundleIdentifier: app.bundleIdentifier,
            developerName: found.repo.owner,
            subtitle: "GitHub · \(found.repo.fullName)",
            iconURL: found.iconURL,
            tintColor: "#24292F",
            versions: [AltVersion(
                version: found.version,
                buildVersion: found.build,
                date: found.date,
                downloadURL: found.downloadURL,
                size: found.size,
                localizedDescription: found.notes,
                minOSVersion: nil
            )]
        )
        var entry = CatalogApp(
            app: altApp,
            sourceID: Self.githubSourceID,
            sourceName: "GitHub · \(found.repo.fullName)",
            sourceTint: "#24292F"
        )
        entry.groupKey = "bid:" + app.bundleIdentifier
        return entry
    }

    private enum WebReleaseOutcome {
        case found(GitHubFoundUpdate)
        /// Assets were listed and none confirmed the bundle ID.
        case noMatch
        /// Web endpoints failed; caller may spend an API fallback.
        case unavailable
    }

    /// Returns the newest release whose IPA's real bundle ID
    /// equals the installed app's. Web endpoints first (atom +
    /// expanded_assets, no API budget); the REST releases
    /// endpoint is a rare fallback, capped per round. Returns
    /// nil when no inspected asset confirms the match.
    private func confirmedRelease(
        repo: GitHubRepoRef,
        app: InstalledApp,
        iconURL: String?,
        force: Bool,
        apiFallbacksLeft: FallbackBudget
    ) async throws -> GitHubFoundUpdate? {
        let cacheKey = repo.fullName + "|" + app.bundleIdentifier
        if !force, let cached = githubCache.releases[cacheKey],
           Date().timeIntervalSince(cached.checkedAt) < 6 * 3600 {
            return cached.found
        }
        switch await confirmedReleaseViaWeb(repo: repo, app: app, iconURL: iconURL, cacheKey: cacheKey) {
        case .found(let found):
            githubCache.releases[cacheKey] = GitHubReleaseCache(checkedAt: Date(), etag: githubCache.releases[cacheKey]?.etag, found: found)
            saveGitHubCache()
            return found
        case .noMatch:
            githubCache.releases[cacheKey] = GitHubReleaseCache(checkedAt: Date(), etag: githubCache.releases[cacheKey]?.etag, found: nil)
            saveGitHubCache()
            return nil
        case .unavailable:
            break
        }
        if Task.isCancelled { throw GitHubAPIError.cancelled }
        guard apiFallbacksLeft.left > 0 else {
            // Keep the last confirmed release rather than dropping
            // a match over a transient web failure.
            return githubCache.releases[cacheKey]?.found
        }
        apiFallbacksLeft.left -= 1
        return try await confirmedReleaseViaAPI(repo: repo, app: app, iconURL: iconURL, cacheKey: cacheKey)
    }

    /// Web path: releases.atom (ETag-conditional) for tags, then
    /// expanded_assets + remote IPA inspection per new tag. When
    /// the atom's newest tag equals the cached confirmed tag, the
    /// cached release stands without any asset fetch.
    private func confirmedReleaseViaWeb(
        repo: GitHubRepoRef,
        app: InstalledApp,
        iconURL: String?,
        cacheKey: String
    ) async -> WebReleaseOutcome {
        let web = GitHubWebClient()
        let cachedFound = githubCache.releases[cacheKey]?.found
        guard let atom = await web.fetchAtom(repo: repo, etag: githubCache.atomETags[repo.fullName]) else {
            return .unavailable
        }
        if let etag = atom.etag { githubCache.atomETags[repo.fullName] = etag }
        if atom.notModified {
            return cachedFound.map(WebReleaseOutcome.found) ?? .unavailable
        }
        guard !atom.entries.isEmpty else { return .unavailable }
        var listedAnyAssets = false
        for entry in atom.entries.prefix(3) {
            if Task.isCancelled { return .unavailable }
            if let cachedFound, cachedFound.tag == entry.tag {
                return .found(cachedFound)
            }
            guard let assetURLs = await web.fetchAssetURLs(repo: repo, tag: entry.tag) else {
                return .unavailable
            }
            let ipaURLs = assetURLs
                .filter { $0.lastPathComponent.lowercased().hasSuffix(".ipa") }
                .sorted { webAssetScore($0, app: app, repo: repo) > webAssetScore($1, app: app, repo: repo) }
            if !ipaURLs.isEmpty { listedAnyAssets = true }
            for assetURL in ipaURLs.prefix(4) {
                if Task.isCancelled { return .unavailable }
                let inspectionKey = "web|\(assetURL.absoluteString)"
                let info: GitHubIPAInfo?
                if let cached = githubCache.inspections[inspectionKey] {
                    info = cached
                } else {
                    info = await RemoteIPAInspector.inspect(assetURL)
                    if let info { githubCache.inspections[inspectionKey] = info }
                }
                guard let info, info.bundleIdentifier == app.bundleIdentifier else { continue }
                let version = info.version ?? Self.versionFromTag(entry.tag) ?? entry.tag
                return .found(GitHubFoundUpdate(
                    repo: repo,
                    version: version,
                    build: info.build,
                    downloadURL: assetURL.absoluteString,
                    size: info.size,
                    date: entry.updated,
                    notes: entry.notes,
                    iconURL: iconURL,
                    tag: entry.tag
                ))
            }
        }
        return listedAnyAssets ? .noMatch : .unavailable
    }

    private func webAssetScore(_ url: URL, app: InstalledApp, repo: GitHubRepoRef) -> Int {
        let name = CatalogApp.normalizedName(url.lastPathComponent)
        var score = 0
        if name.contains(CatalogApp.normalizedName(app.name)) { score += 10 }
        if name.contains(CatalogApp.normalizedName(repo.name)) { score += 5 }
        if let last = app.bundleIdentifier.split(separator: ".").last,
           name.contains(CatalogApp.normalizedName(String(last))) { score += 5 }
        return score
    }

    /// REST fallback (api.github.com), used only when the web
    /// path is unavailable and the round's fallback budget lasts.
    private func confirmedReleaseViaAPI(
        repo: GitHubRepoRef,
        app: InstalledApp,
        iconURL: String?,
        cacheKey: String
    ) async throws -> GitHubFoundUpdate? {
        let client = GitHubClient()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(repo.owner)/\(repo.name)/releases"
        components.queryItems = [URLQueryItem(name: "per_page", value: "10")]
        guard let url = components.url else { return nil }
        let response = try await client.get(url, etag: githubCache.releases[cacheKey]?.etag)
        if response.status == 304, let cached = githubCache.releases[cacheKey] {
            githubCache.releases[cacheKey] = GitHubReleaseCache(checkedAt: Date(), etag: cached.etag, found: cached.found)
            saveGitHubCache()
            return cached.found
        }
        guard response.status == 200,
              let releases = try? JSONDecoder().decode([GitHubRelease].self, from: response.data) else {
            return nil
        }
        var confirmed: GitHubFoundUpdate?
        outer: for release in releases.prefix(5) where release.draft != true {
            let ipaAssets = release.assets
                .filter { $0.name.lowercased().hasSuffix(".ipa") }
                .sorted { assetScore($0, app: app, repo: repo) > assetScore($1, app: app, repo: repo) }
            for asset in ipaAssets.prefix(4) {
                if Task.isCancelled { throw GitHubAPIError.cancelled }
                guard let assetURL = URL(string: asset.downloadURL) else { continue }
                let inspectionKey = "\(asset.id)|\(asset.updatedAt ?? "")"
                let info: GitHubIPAInfo?
                if let cached = githubCache.inspections[inspectionKey] {
                    info = cached
                } else {
                    info = await RemoteIPAInspector.inspect(assetURL)
                    if let info {
                        githubCache.inspections[inspectionKey] = info
                    }
                }
                guard let info, info.bundleIdentifier == app.bundleIdentifier else { continue }
                let version = info.version ?? Self.versionFromTag(release.tagName) ?? release.tagName
                confirmed = GitHubFoundUpdate(
                    repo: repo,
                    version: version,
                    build: info.build,
                    downloadURL: asset.downloadURL,
                    size: asset.size,
                    date: release.publishedAt,
                    notes: release.body.map { String($0.prefix(500)) },
                    iconURL: iconURL,
                    tag: release.tagName
                )
                break outer
            }
        }
        githubCache.releases[cacheKey] = GitHubReleaseCache(checkedAt: Date(), etag: response.etag, found: confirmed)
        saveGitHubCache()
        return confirmed
    }

    private func assetScore(_ asset: GitHubRelease.Asset, app: InstalledApp, repo: GitHubRepoRef) -> Int {
        let name = CatalogApp.normalizedName(asset.name)
        var score = 0
        if name.contains(CatalogApp.normalizedName(app.name)) { score += 10 }
        if name.contains(CatalogApp.normalizedName(repo.name)) { score += 5 }
        if let last = app.bundleIdentifier.split(separator: ".").last,
           name.contains(CatalogApp.normalizedName(String(last))) { score += 5 }
        return score
    }

    /// Repository search under the round budget: at most
    /// `searchBudget` requests total across the round, spaced at
    /// least 7s apart (unauthenticated search allows 10/min).
    /// The bundle-ID query runs only when the name query found no
    /// plausible candidate, halving the common cost.
    private func searchCandidates(
        for app: InstalledApp,
        searchBudget: inout Int,
        lastSearchAt: inout Date?
    ) async throws -> [(repo: GitHubRepoRef, score: Int)] {
        let client = GitHubClient()
        var queries: [String] = []
        let name = app.name.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { queries.append("\(name) in:name") }
        queries.append(app.bundleIdentifier)
        var scored: [String: (repo: GitHubRepoRef, score: Int)] = [:]
        for (index, query) in queries.enumerated() {
            if index > 0, !scored.isEmpty { break }
            guard searchBudget > 0 else { break }
            if let lastSearchAt {
                let spacing: TimeInterval = GitHubTokenStore.hasToken ? 2 : 7
                let wait = spacing - Date().timeIntervalSince(lastSearchAt)
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                }
            }
            if Task.isCancelled { throw GitHubAPIError.cancelled }
            searchBudget -= 1
            lastSearchAt = Date()
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.github.com"
            components.path = "/search/repositories"
            components.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "sort", value: "stars"),
                URLQueryItem(name: "order", value: "desc"),
                URLQueryItem(name: "per_page", value: "10"),
            ]
            guard let url = components.url else { continue }
            let response = try await client.get(url)
            guard response.status == 200,
                  let decoded = try? JSONDecoder().decode(GitHubSearchResponse.self, from: response.data) else {
                continue
            }
            for item in decoded.items {
                if item.archived == true { continue }
                let repo = GitHubRepoRef(owner: item.owner.login, name: item.name)
                let score = candidateScore(item: item, app: app)
                if score >= 20 {
                    if let existing = scored[repo.fullName] {
                        scored[repo.fullName] = (repo, max(existing.score, score))
                    } else {
                        scored[repo.fullName] = (repo, score)
                    }
                }
            }
        }
        return scored.values.sorted { $0.score > $1.score }
    }

    private func candidateScore(item: GitHubSearchResponse.Item, app: InstalledApp) -> Int {
        var score = 0
        let repoName = CatalogApp.normalizedName(item.name)
        let appName = CatalogApp.normalizedName(app.name)
        let lastComponent = app.bundleIdentifier.split(separator: ".").last.map(String.init) ?? ""
        let bidToken = CatalogApp.normalizedName(lastComponent)
        if repoName == appName || repoName == bidToken { score += 50 }
        if !appName.isEmpty, repoName.contains(appName) { score += 20 }
        if !bidToken.isEmpty, repoName.contains(bidToken) { score += 15 }
        let description = (item.description ?? "").lowercased()
        if description.contains(app.bundleIdentifier.lowercased()) { score += 40 }
        if !appName.isEmpty, description.contains(app.name.lowercased()) { score += 10 }
        if item.fork == true { score -= 10 }
        if let stars = item.stargazersCount, stars > 0 {
            score += min(10, Int(log10(Double(stars + 1)) * 3))
        }
        return score
    }

    static func versionFromTag(_ tag: String) -> String? {
        let pattern = #"[0-9]+(?:\.[0-9]+){0,3}"#
        guard let range = tag.range(of: pattern, options: .regularExpression) else { return nil }
        return String(tag[range])
    }
}
