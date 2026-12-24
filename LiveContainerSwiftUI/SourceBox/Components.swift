import ImageIO
import SwiftUI
import UIKit

// MARK: - Icon pipeline (memory + disk cache, downsampled, deduplicated)

/// Shared icon loader. With 20k-app sources the icon pipeline decides
/// whether lists show artwork or letter placeholders, so it is built
/// like a real image cache:
/// - one canonical 256px entry per URL (no per-display-size re-downloads)
/// - NSCache in memory; LRU disk cache (access-touched, size-bounded)
/// - one in-flight task per URL; bounded network concurrency with
///   visible icons jumping ahead of prefetches
/// - retry with backoff across candidates (https upgrade, GitHub
///   mirrors incl. jsDelivr); failures land in a short-TTL negative
///   cache (45s, 404s 10min) instead of letter-fallback forever
/// - decode/downsample/encode off the main thread
/// - stale-while-revalidate: cached icons render instantly, but
///   entries older than a day (or cached before validators
///   existed) revalidate in the background with ETag /
///   Last-Modified conditional requests, and every source
///   refresh revalidates that source's icons — a publisher
///   swapping icon bytes at an unchanged URL used to leave the
///   old artwork on screen forever (Jonny, 2026-12-19)
final class IconCache: @unchecked Sendable {
    static let shared = IconCache()

    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// key → (failedAt, ttl). Inside the TTL the letter fallback shows
    /// without hammering the network; after it the next appearance
    /// retries for real.
    private var negative: [String: (at: Date, ttl: TimeInterval)] = [:]
    private var writesSinceTrim = 0
    /// Per-icon revalidation metadata (validators + fetch stamp),
    /// persisted as `<key>.meta` next to the disk image. The disk
    /// file's mtime is the LRU access stamp (touchIfStale bumps
    /// it), so freshness lives here, not in file dates.
    private struct IconMeta: Codable {
        var etag: String?
        var lastModified: String?
        var fetchedAt: TimeInterval
        var sourceURL: String
    }
    private var metaCache: [String: IconMeta] = [:]
    /// Last revalidation attempt per key (in-memory throttle).
    private var lastRevalidateAttempt: [String: Date] = [:]
    private var revalidating: Set<String> = []
    /// Icons older than this revalidate in the background on next
    /// use (and after every source refresh). Conditional requests
    /// keep the unchanged case at a cheap 304.
    private let revalidateTTL: TimeInterval = 24 * 60 * 60
    /// Never revalidate the same icon more than once an hour.
    private let minRevalidateInterval: TimeInterval = 60 * 60

    /// Posted (userInfo ["url": String]) when a background
    /// revalidation replaced an icon's bytes, so visible cells
    /// swap to the new artwork without a scroll.
    static let iconUpdatedNotification = Notification.Name("SourceBoxIconUpdated")
    private let session: URLSession
    private let diskLimitBytes: Int64 = 200 * 1024 * 1024
    private let canonicalPixel = 256
    private let gate = IconGate(limit: 8)

    private init() {
        memory.countLimit = 800
        memory.totalCostLimit = 96 * 1024 * 1024
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: config)
        Task.detached(priority: .background) { [weak self] in self?.trimDiskIfNeeded() }
    }

    private var diskRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let root = base.appending(path: "IconCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func cacheKey(url: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in url.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// Synchronous memory peek so a reused cell shows its icon on the
    /// first frame instead of flashing the letter fallback.
    func peek(_ urlString: String) -> UIImage? {
        memory.object(forKey: cacheKey(url: urlString) as NSString)
    }

    func image(for urlString: String, pointSize: CGFloat) async -> UIImage? {
        await image(for: urlString, priority: .visible)
    }

    func image(for urlString: String, priority: IconGate.Priority) async -> UIImage? {
        let key = cacheKey(url: urlString)
        if let hit = memory.object(forKey: key as NSString) {
            scheduleRevalidationIfStale(key: key, urlString: urlString)
            return hit
        }
        if isNegativeFresh(key) { return nil }
        let task = claimTask(key: key, urlString: urlString, priority: priority)
        let result = await task.value
        releaseTask(key: key)
        return result
    }

    /// Warms the cache for icons about to scroll into view. Low
    /// priority: never delays a visible icon, capped queue.
    func prefetch(_ urlStrings: [String]) {
        var queued = 0
        for urlString in urlStrings {
            if queued >= 240 { break }
            let key = cacheKey(url: urlString)
            if memory.object(forKey: key as NSString) != nil {
                scheduleRevalidationIfStale(key: key, urlString: urlString)
                continue
            }
            if isNegativeFresh(key) { continue }
            lock.lock()
            let busy = inFlight[key] != nil
            lock.unlock()
            if busy { continue }
            queued += 1
            Task.detached(priority: .background) { [weak self] in
                _ = await self?.image(for: urlString, priority: .prefetch)
            }
        }
    }

    private func isNegativeFresh(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = negative[key] else { return false }
        return Date().timeIntervalSince(entry.at) < entry.ttl
    }

    private func markNegative(_ key: String, ttl: TimeInterval) {
        lock.lock()
        negative[key] = (Date(), ttl)
        if negative.count > 4000 {
            negative = negative.filter { Date().timeIntervalSince($0.value.at) < $0.value.ttl }
        }
        lock.unlock()
    }

    // NSLock is unavailable from async contexts; claim/release stay sync.
    private func claimTask(key: String, urlString: String, priority: IconGate.Priority) -> Task<UIImage?, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = inFlight[key] {
            return existing
        }
        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.load(urlString: urlString, key: key, priority: priority)
        }
        inFlight[key] = task
        return task
    }

    private func releaseTask(key: String) {
        lock.lock()
        inFlight[key] = nil
        lock.unlock()
    }

    private func load(urlString: String, key: String, priority: IconGate.Priority) async -> UIImage? {
        let diskURL = diskRoot.appending(path: key + ".img", directoryHint: .notDirectory)
        let legacyURL = diskRoot.appending(path: key + ".jpg", directoryHint: .notDirectory)
        for candidate in [diskURL, legacyURL] {
            if let data = try? Data(contentsOf: candidate), let image = UIImage(data: data) {
                memory.setObject(image, forKey: key as NSString, cost: canonicalPixel * canonicalPixel * 4)
                touchIfStale(candidate)
                scheduleRevalidationIfStale(key: key, urlString: urlString)
                return image
            }
        }
        if urlString.hasPrefix("file://"), let fileURL = URL(string: urlString),
           let data = try? Data(contentsOf: fileURL),
           let image = downsample(data: data, maxPixel: canonicalPixel) {
            memory.setObject(image, forKey: key as NSString, cost: canonicalPixel * canonicalPixel * 4)
            return image
        }
        guard let url = Self.normalizedURL(urlString) else {
            markNegative(key, ttl: 600)
            return nil
        }
        await gate.acquire(priority)
        let result = await fetchWithRetry(url: url, key: key, diskURL: diskURL)
        await gate.release()
        return result
    }

    private func fetchWithRetry(url: URL, key: String, diskURL: URL) async -> UIImage? {
        let candidates = candidateURLs(for: url)
        var sawNotFound = false
        for round in 0..<3 {
            if round > 0 {
                let backoff = round == 1 ? 0.6 : 2.0
                try? await Task.sleep(for: .seconds(backoff + Double.random(in: 0...0.4)))
            }
            for candidate in candidates {
                var request = URLRequest(url: candidate)
                request.timeoutInterval = 15
                // The disk cache above is the cache; URLCache would
                // only add a second, invisible stale layer.
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                guard let (data, response) = try? await session.data(for: request),
                      let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 404 || http.statusCode == 410 {
                    sawNotFound = true
                    continue
                }
                guard (200...299).contains(http.statusCode), !data.isEmpty,
                      let image = downsample(data: data, maxPixel: canonicalPixel) else { continue }
                memory.setObject(image, forKey: key as NSString, cost: canonicalPixel * canonicalPixel * 4)
                persist(image, to: diskURL)
                saveMeta(key, etag: http.value(forHTTPHeaderField: "ETag"),
                         lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                         sourceURL: candidate.absoluteString)
                return image
            }
        }
        markNegative(key, ttl: sawNotFound ? 600 : 45)
        return nil
    }

    // MARK: Revalidation (stale-while-revalidate)

    private func metaURL(for key: String) -> URL {
        diskRoot.appending(path: key + ".meta", directoryHint: .notDirectory)
    }

    private func loadMeta(_ key: String) -> IconMeta? {
        lock.lock()
        if let cached = metaCache[key] { lock.unlock(); return cached }
        lock.unlock()
        guard let data = try? Data(contentsOf: metaURL(for: key)),
              let meta = try? JSONDecoder().decode(IconMeta.self, from: data) else { return nil }
        lock.lock()
        metaCache[key] = meta
        lock.unlock()
        return meta
    }

    private func saveMeta(_ key: String, etag: String?, lastModified: String?, sourceURL: String) {
        let meta = IconMeta(etag: etag, lastModified: lastModified,
                            fetchedAt: Date().timeIntervalSince1970, sourceURL: sourceURL)
        lock.lock()
        metaCache[key] = meta
        lock.unlock()
        if let data = try? JSONEncoder().encode(meta) {
            try? data.write(to: metaURL(for: key), options: [.atomic])
        }
    }

    private func isStale(_ key: String) -> Bool {
        // No metadata = legacy entry cached before revalidation
        // existed. Its age is unknowable (the file mtime is an
        // LRU access stamp, bumped hourly), so it revalidates
        // on first use under the new build.
        guard let meta = loadMeta(key) else { return true }
        return Date().timeIntervalSince1970 - meta.fetchedAt >= revalidateTTL
    }

    private func scheduleRevalidationIfStale(key: String, urlString: String) {
        guard isStale(key) else { return }
        lock.lock()
        let throttled = lastRevalidateAttempt[key]
            .map { Date().timeIntervalSince($0) < minRevalidateInterval } ?? false
        let busy = revalidating.contains(key)
        lock.unlock()
        guard !throttled, !busy else { return }
        Task.detached(priority: .background) { [weak self] in
            await self?.revalidate(key: key, urlString: urlString)
        }
    }

    /// Revalidates already-cached icons (called after a source
    /// refresh lands): stale or legacy entries get a conditional
    /// background check, fresh ones are left alone, and icons
    /// never cached are skipped — the normal load path owns
    /// those.
    func revalidate(_ urlStrings: [String]) {
        var seen = Set<String>()
        var queued = 0
        for urlString in urlStrings {
            if queued >= 1024 { break }
            let key = cacheKey(url: urlString)
            guard seen.insert(key).inserted else { continue }
            let fm = FileManager.default
            let cached = memory.object(forKey: key as NSString) != nil
                || fm.fileExists(atPath: diskRoot.appending(path: key + ".img", directoryHint: .notDirectory).path)
                || fm.fileExists(atPath: diskRoot.appending(path: key + ".jpg", directoryHint: .notDirectory).path)
            guard cached else { continue }
            queued += 1
            scheduleRevalidationIfStale(key: key, urlString: urlString)
        }
    }

    private func revalidate(key: String, urlString: String) async {
        lock.lock()
        guard !revalidating.contains(key) else { lock.unlock(); return }
        revalidating.insert(key)
        lastRevalidateAttempt[key] = Date()
        lock.unlock()
        let meta = loadMeta(key)
        // Validators belong to the URL that served the bytes
        // (possibly a mirror); revalidate against that URL.
        guard let url = Self.normalizedURL(meta?.sourceURL ?? urlString) else {
            lock.lock()
            revalidating.remove(key)
            lock.unlock()
            return
        }
        await gate.acquire(.prefetch)
        await performRevalidation(key: key, url: url, meta: meta, urlString: urlString)
        await gate.release()
        lock.lock()
        revalidating.remove(key)
        lock.unlock()
    }

    private func performRevalidation(key: String, url: URL, meta: IconMeta?, urlString: String) async {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let etag = meta?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let modified = meta?.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 304 {
            // Unchanged: refresh the freshness stamp only.
            saveMeta(key, etag: meta?.etag, lastModified: meta?.lastModified,
                     sourceURL: url.absoluteString)
            return
        }
        guard (200...299).contains(http.statusCode), !data.isEmpty,
              let image = downsample(data: data, maxPixel: canonicalPixel) else { return }
        memory.setObject(image, forKey: key as NSString, cost: canonicalPixel * canonicalPixel * 4)
        persist(image, to: diskRoot.appending(path: key + ".img", directoryHint: .notDirectory))
        saveMeta(key, etag: http.value(forHTTPHeaderField: "ETag"),
                 lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                 sourceURL: url.absoluteString)
        NotificationCenter.default.post(name: Self.iconUpdatedNotification, object: nil,
                                        userInfo: ["url": urlString])
    }

    private func persist(_ image: UIImage, to diskURL: URL) {
        let hasAlpha = image.cgImage?.alphaInfo == .premultipliedLast
            || image.cgImage?.alphaInfo == .premultipliedFirst
            || image.cgImage?.alphaInfo == .last
            || image.cgImage?.alphaInfo == .first
        let data = hasAlpha ? image.pngData() : image.jpegData(compressionQuality: 0.85)
        guard let data else { return }
        try? data.write(to: diskURL, options: [.atomic])
        // A refreshed .img supersedes any legacy .jpg copy.
        let legacy = diskURL.deletingPathExtension().appendingPathExtension("jpg")
        if legacy != diskURL { try? FileManager.default.removeItem(at: legacy) }
        lock.lock()
        writesSinceTrim += 1
        let shouldTrim = writesSinceTrim >= 200
        if shouldTrim { writesSinceTrim = 0 }
        lock.unlock()
        if shouldTrim {
            Task.detached(priority: .background) { [weak self] in self?.trimDiskIfNeeded() }
        }
    }

    /// LRU touch: refresh the access stamp at most hourly so trim
    /// evicts genuinely cold icons, not merely old ones.
    private func touchIfStale(_ url: URL) {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        if let date = values?.contentModificationDate, Date().timeIntervalSince(date) < 3600 { return }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func normalizedURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if text.hasPrefix("//") { text = "https:" + text }
        if !text.contains("://") { text = "https://" + text }
        text = text.replacingOccurrences(of: " ", with: "%20")
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    private func candidateURLs(for url: URL) -> [URL] {
        var urls = [url]
        if url.scheme?.lowercased() == "http",
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "https"
            if let upgraded = components.url { urls.append(upgraded) }
        }
        let host = url.host?.lowercased() ?? ""
        if host == "raw.githubusercontent.com" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 4 {
                let jsDelivr = "https://cdn.jsdelivr.net/gh/\(parts[0])/\(parts[1])@\(parts[2])/\(parts.dropFirst(3).joined(separator: "/"))"
                if let mirrored = URL(string: jsDelivr) { urls.append(mirrored) }
            }
            if let mirrored = URL(string: "https://gh-proxy.com/" + url.absoluteString) {
                urls.append(mirrored)
            }
        } else if host == "github.com" {
            if let mirrored = URL(string: "https://gh-proxy.com/" + url.absoluteString) {
                urls.append(mirrored)
            }
        }
        return urls
    }

    private func downsample(data: Data, maxPixel: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    private func trimDiskIfNeeded() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: diskRoot,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append((file, size, values?.contentModificationDate ?? .distantPast))
        }
        guard total > diskLimitBytes else { return }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if total <= diskLimitBytes { break }
            try? fm.removeItem(at: entry.url)
            try? fm.removeItem(at: entry.url.deletingPathExtension().appendingPathExtension("meta"))
            total -= entry.size
        }
    }
}

/// Bounded-concurrency gate for icon network loads. Visible icons
/// jump ahead of queued prefetches so scrolling never waits behind
/// speculative work.
final class IconGate: @unchecked Sendable {
    enum Priority { case visible, prefetch }

    private let limit: Int
    private var running = 0
    private var waiters: [(priority: Priority, continuation: CheckedContinuation<Void, Never>)] = []
    private let lock = NSLock()

    init(limit: Int) { self.limit = limit }

    func acquire(_ priority: Priority) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if running < limit {
                running += 1
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append((priority, continuation))
                lock.unlock()
            }
        }
    }

    func release() async {
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.priority == .visible }) ?? waiters.indices.first {
            let next = waiters.remove(at: index)
            lock.unlock()
            next.continuation.resume()
        } else {
            running -= 1
            lock.unlock()
        }
    }
}

/// Icon backed by IconCache with a letter fallback while loading / on failure.
struct CachedIconView: View {
    var iconURL: String?
    var name: String
    var tint: String?
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 14
    var circular: Bool = false

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(circular ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
        .onReceive(NotificationCenter.default.publisher(for: IconCache.iconUpdatedNotification)) { note in
            // A background revalidation swapped this icon's bytes;
            // pick the new artwork up without waiting for reuse.
            guard let updated = note.userInfo?["url"] as? String, updated == iconURL else { return }
            image = IconCache.shared.peek(updated)
        }
        .task(id: iconURL) {
            guard let iconURL else { image = nil; return }
            // First frame from memory when possible (no letter flash on
            // cell reuse); the full load still runs to fill disk hits.
            image = IconCache.shared.peek(iconURL)
            image = await IconCache.shared.image(for: iconURL, pointSize: size)
            // A transient failure (bad network minute) must not pin the
            // letter fallback: retry in place a couple of times while
            // the cell stays on screen.
            for delay in [2.5, 6.0] {
                if image != nil || Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled { return }
                image = await IconCache.shared.image(for: iconURL, pointSize: size)
            }
        }
    }

    private var fallback: some View {
        ZStack {
            Color(hex: tint)
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

struct SBAppIconView: View {
    var iconURL: String?
    var name: String
    var tint: String?
    var size: CGFloat = 56
    var cornerRadius: CGFloat = 14

    var body: some View {
        CachedIconView(iconURL: iconURL, name: name, tint: tint, size: size, cornerRadius: cornerRadius)
    }
}

struct SourceIconView: View {
    var iconURL: String?
    var name: String
    var size: CGFloat = 56

    var body: some View {
        CachedIconView(iconURL: iconURL, name: name, tint: nil, size: size, circular: true)
    }
}

// MARK: - Capsule metrics (1.0.69)

/// Unified capsule sizes across 软件源 / 软件 / 更新 / 下载
/// (Jonny 20:35 CST: same size everywhere unless a surface is
/// a special display). Measured before unifying: the dominant
/// action capsule was 14pt semibold with 14/6 padding (≈30pt
/// tall, 11 of 37 capsules), the header actions ran 15pt with
/// 16–18/9–10 (≈38pt), and the state capsules already fixed
/// 30×104 in 1.0.50 — so the standard is the dominant one:
/// height 30, horizontal padding 14, 14pt semibold. Special
/// displays keep their own size: toolbar glass pills pair
/// with the 42pt circular header buttons (toolbarHeight),
/// progress capsules share one 24pt height, and badges
/// （源标签 / 已安装 / GitHub / Token) stay small.
enum CapsuleMetrics {
    static let actionHeight: CGFloat = 30
    static let actionHorizontalPadding: CGFloat = 14
    static let actionFontSize: CGFloat = 14
    /// Fixed width for state capsules whose label changes with
    /// progress (fits "100% · 54.0M/s" / "安装中… 1m05s").
    static let actionWidth: CGFloat = 104
    static let toolbarHeight: CGFloat = 42
    static let progressHeight: CGFloat = 24
}

extension View {
    /// The one action-capsule treatment: unified font, padding
    /// and height; only the colors differ per action.
    /// `flexible` stretches the capsule to its container (the
    /// download cards' 暂停/取消/分享 rows).
    func actionCapsule(foreground: Color, background: Color, flexible: Bool = false) -> some View {
        font(.system(size: CapsuleMetrics.actionFontSize, weight: .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.horizontal, CapsuleMetrics.actionHorizontalPadding)
            .frame(maxWidth: flexible ? .infinity : nil,
                   minHeight: CapsuleMetrics.actionHeight,
                   maxHeight: CapsuleMetrics.actionHeight)
            .background(background, in: Capsule())
    }
}

// MARK: - Buttons

struct StatePillButton: View {
    @Environment(\.wallpaperActive) private var wallpaperActive
    var state: AppInstallState
    var speed: Double = 0
    /// Kept for call-site compatibility; since 1.0.69 the
    /// grid and banner capsules share one size (the grid's
    /// ~108pt right column fits the unified 104pt width).
    var compact: Bool = false
    var action: () -> Void
    /// Long-press on a download capsule cancels (tap toggles
    /// pause/resume via `action`).
    var cancelAction: (() -> Void)? = nil

    private var capsuleHeight: CGFloat { CapsuleMetrics.actionHeight }

    /// One fixed capsule size for every state (1.0.50): idle
    /// titles used to size to their text while progress
    /// capsules ran 118–122pt wide, so tapping 安装 visibly
    /// stretched the capsule to twice its idle length (Jonny
    /// 18:45 CST). Every state now renders in the same frame;
    /// progress fills inside it and the capsule never changes
    /// size. Width fits the longest label ("100% · 54.0M/s",
    /// "安装中… 1m05s", "失败 · 重试") at the progress font.
    private var capsuleWidth: CGFloat { CapsuleMetrics.actionWidth }
    private var progressFontSize: CGFloat { 11 }

    private var isTransfer: Bool {
        switch state {
        case .preparing, .downloading, .paused, .queued: return true
        default: return false
        }
    }

    var body: some View {
        Button(action: action) {
            Group {
                if case .preparing(let progress) = state {
                    preparingCapsule(progress: progress)
                } else if case .queued = state {
                    ProgressCapsuleView(progress: 0, text: "等待中", width: capsuleWidth, height: capsuleHeight, fontSize: progressFontSize)
                } else if case .downloading(let progress) = state {
                    fillCapsule(progress: progress)
                } else if case .paused(let progress) = state {
                    pausedCapsule(progress: progress)
                } else if case .installing(let since) = state {
                    installingCapsule(since: since)
                } else if case .installFailed = state {
                    failedCapsule
                } else if case .downloadFailed = state {
                    failedCapsule
                } else if case .locked = state {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(state.buttonTitle)
                    }
                    .font(.system(size: CapsuleMetrics.actionFontSize, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .frame(width: capsuleWidth, height: capsuleHeight)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                } else {
                    Text(state.buttonTitle)
                        .font(.system(size: CapsuleMetrics.actionFontSize, weight: .semibold))
                        .foregroundStyle(foreground)
                        .frame(width: capsuleWidth, height: capsuleHeight)
                        .background(background, in: Capsule())
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(!state.isActionable)
        .contextMenu {
            if isTransfer, let cancelAction {
                Button(role: .destructive) {
                    cancelAction()
                } label: {
                    Label("取消下载", systemImage: "xmark.circle")
                }
            }
        }
    }

    /// Red failure capsule shared by download and install failures;
    /// tap retries (resume / re-send install).
    private var failedCapsule: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(state.buttonTitle)
        }
        .font(.system(size: CapsuleMetrics.actionFontSize, weight: .semibold))
        .foregroundStyle(Color.red)
        .frame(width: capsuleWidth, height: capsuleHeight)
        .background(Color.red.opacity(0.14), in: Capsule())
    }

    /// Probing capsule: shown the instant 更新/安装 is tapped, while
    /// the engine speed-tests routes before the first byte.
    private func preparingCapsule(progress: Double) -> some View {
        let clamped = min(max(progress, 0), 1)
        let text = clamped > 0 ? "\(Int(clamped * 100))% · 连接中" : "连接中…"
        return ProgressCapsuleView(progress: clamped, text: text, width: capsuleWidth, height: capsuleHeight, fontSize: progressFontSize)
    }

    /// Paused capsule: same fill, frozen, with a resume affordance.
    private func pausedCapsule(progress: Double) -> some View {
        let clamped = min(max(progress, 0), 1)
        return ProgressCapsuleView(
            progress: clamped,
            text: "\(Int(clamped * 100))%",
            symbol: "play.fill",
            fillColor: Color.primary.opacity(0.62),
            filledTextColor: Color(uiColor: .systemBackground),
            width: capsuleWidth,
            height: capsuleHeight,
            fontSize: progressFontSize
        )
    }

    /// Install-phase capsule: the host reports no install %, so the
    /// fill is an AltStore-style left→right indeterminate progress:
    /// it only ever grows (fast at first, easing toward a 92% cap)
    /// and never shrinks or oscillates. The old triangle-wave sweep
    /// (0.25→0.75→0.25) visibly ran backwards on every 1s tick.
    /// Ticks once a second via TimelineView; the fill glides
    /// linearly between ticks so motion stays continuous.
    private func installingCapsule(since: Date) -> some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(since))
            ProgressCapsuleView(
                progress: Self.installFill(elapsed: elapsed),
                text: "安装中… \(Format.elapsed(elapsed))",
                width: capsuleWidth,
                height: capsuleHeight,
                fontSize: progressFontSize,
                fillAnimation: .linear(duration: 1.0)
            )
        }
    }

    /// Monotonic indeterminate fill: 0.92·(1−e^(−t/7)). Strictly
    /// increasing for t ≥ 0, bounded by the 92% cap so it never
    /// claims completion before the host result arrives.
    static func installFill(elapsed: TimeInterval) -> Double {
        0.92 * (1 - exp(-max(0, elapsed) / 7))
    }

    /// Download capsule with a liquid fill rising left→right with progress.
    private func fillCapsule(progress: Double) -> some View {
        let clamped = min(max(progress, 0), 1)
        return ProgressCapsuleView(
            progress: clamped,
            text: capsuleText(clamped),
            width: capsuleWidth,
            height: capsuleHeight,
            fontSize: progressFontSize
        )
    }

    private func capsuleText(_ clamped: Double) -> String {
        let pct = "\(Int(clamped * 100))%"
        let speedText = Format.speedShort(speed)
        return speedText.isEmpty ? pct : "\(pct) · \(speedText)"
    }

    private var foreground: Color {
        // 打开 (installed) is green, matching the installed
        // status ring, so it reads apart from the blue
        // 安装/更新 actions at a glance (Jonny 2026-12-21).
        if case .installed = state { return Color(red: 0.10, green: 0.52, blue: 0.30) }
        if case .builtIn = state { return Color(red: 0.10, green: 0.52, blue: 0.30) }
        if state.isActionable { return Color(red: 0.0, green: 0.45, blue: 0.95) }
        return wallpaperActive ? Color.primary.opacity(0.85) : Color.secondary
    }

    private var background: Color {
        if case .installed = state { return Color(red: 0.87, green: 0.95, blue: 0.89) }
        if case .builtIn = state { return Color(red: 0.87, green: 0.95, blue: 0.89) }
        if state.isActionable { return Color(red: 0.88, green: 0.93, blue: 1.0) }
        return wallpaperActive ? Color.primary.opacity(0.20) : Color.gray.opacity(0.14)
    }
}

/// Liquid progress capsule whose label stays readable across the
/// fill boundary in both appearances: the base label uses the
/// track-contrasting primary color, and an identical label in the
/// fill-contrasting color is clipped to the filled width. A single
/// threshold-flipped color left white text on the pale track
/// (light mode) and on the dim track (dark mode) unreadable.
struct ProgressCapsuleView: View {
    var progress: Double
    var text: String
    var symbol: String? = nil
    var fillColor: Color = Color(red: 0.0, green: 0.42, blue: 0.47)
    var filledTextColor: Color = .white
    var width: CGFloat? = nil
    var height: CGFloat = 30
    /// Label size: the state capsules pass a smaller size so
    /// "100% · 54.0M/s" fits the unified fixed width (1.0.50);
    /// the full-width download rows keep the default.
    var fontSize: CGFloat = 12
    /// How the fill width animates when progress changes. The
    /// installing capsule passes a 1s linear glide matched to its
    /// 1s tick so the fill moves continuously left→right.
    var fillAnimation: Animation = .easeInOut(duration: 0.3)

    private var clamped: Double { min(max(progress, 0), 1) }

    var body: some View {
        GeometryReader { geo in
            let fillWidth = max(height, geo.size.width * clamped)
            ZStack {
                Capsule().fill(Color.primary.opacity(0.14))
                Capsule()
                    .fill(fillColor)
                    .frame(width: fillWidth)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(fillAnimation, value: clamped)
                label(color: .primary, in: geo.size)
                label(color: filledTextColor, in: geo.size)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: fillWidth, height: geo.size.height)
                    }
                    .animation(fillAnimation, value: clamped)
            }
            .clipShape(Capsule())
        }
        .frame(width: width, height: height)
    }

    private func label(color: Color, in size: CGSize) -> some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(text)
                .font(.system(size: fontSize, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(color)
        .frame(width: size.width, height: size.height)
    }
}

extension View {
    /// Liquid-glass surface on iOS 26, material + hairline
    /// stroke below (1.0.50, Jonny 18:46 CST: every
    /// self-developed app stays downward compatible, iOS 17
    /// minimum). One visual language across OS versions:
    /// the fallback reads as the same frosted button the
    /// glass replaced.
    @ViewBuilder
    func compatGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay {
                    shape.stroke(Color.primary.opacity(0.08), lineWidth: 1)
                }
        }
    }

    /// Source-detail toolbar: the sort + layout pills as two
    /// separate items. iOS 26 hides the toolbar's shared
    /// glass background so the pills don't nest inside it;
    /// below 26 there is no shared background to hide.
    func sourceDetailToolbar() -> some View {
        modifier(SourceDetailToolbarModifier())
    }
}

private struct SourceDetailToolbarModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 10) {
                        SortToggleButton()
                        LayoutToggleButton()
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 10) {
                        SortToggleButton()
                        LayoutToggleButton()
                    }
                }
            }
        }
    }
}

/// Layout switch shared by 软件 / 更新 / 下载 (one @AppStorage key = synced).
struct LayoutToggleButton: View {
    @AppStorage("sourcebox.layoutMode") private var layoutRaw: String = CatalogLayout.banner.rawValue

    var body: some View {
        let layout = CatalogLayout(rawValue: layoutRaw) ?? .banner
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                layoutRaw = layout.toggled.rawValue
            }
        } label: {
            Image(systemName: layout.symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 42, height: 42)
                .wallpaperSurface(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Sort switch for 软件 + source detail lists （默认 / 最新）, persisted.
struct SortToggleButton: View {
    @AppStorage("sourcebox.sortMode") private var sortRaw: String = CatalogSort.defaultOrder.rawValue

    var body: some View {
        let sort = CatalogSort(rawValue: sortRaw) ?? .defaultOrder
        Menu {
            ForEach([CatalogSort.defaultOrder, CatalogSort.newest], id: \.rawValue) { option in
                Button {
                    sortRaw = option.rawValue
                } label: {
                    if option == sort {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .medium))
                Text(sort.label)
                    .font(.system(size: 14, weight: .medium))
            }
            .padding(.horizontal, 12)
            .frame(height: CapsuleMetrics.toolbarHeight)
            .wallpaperSurface(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Two-row page header shared by the tab roots （软件 / 更新 / 下载）:
/// a trailing button row on the navigation-toolbar line, then the
/// 38pt title on the large-title line. The offsets are pixel-measured
/// against the source detail page (system nav bar + large title) so
/// switching pages does not stagger: button row center = safeTop+22,
/// title glyph top = safeTop+65.7 (matches the system large title),
/// first content block = safeTop+119.7. The title's top padding (4)
/// plus bottom padding (3) keeps the header's total height — and
/// therefore the first block — unchanged while the glyph sits 3pt
/// higher than the first cut. The -12 top padding cancels the
/// TabTopAnchor (1pt) + stack spacing (12) that precede the header
/// in each page's VStack.
///
/// 1.0.56: the button row is a FIXED 42pt height (was minHeight).
/// Leading/trailing content taller than the row (the Updates
/// page's GitHub capsule + Token stack) used to push that page's
/// title below the other pages'. With the row locked, every
/// page's title glyph top lands at safeTop+59 and the baseline
/// matches across all four tabs. Header content must fit 42pt;
/// anything taller goes below the title as page content.
struct PageHeader<Leading: View, Trailing: View, TitleTrailing: View>: View {
    var title: String
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var titleTrailing: () -> TitleTrailing

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                leading()
                Spacer()
                trailing()
            }
            .frame(height: 42)
            // 1.0.66: optional control on the title line itself,
            // pinned to the far right (the 软件 page's multi-select
            // toggle), bottom-aligned with the title. The 42pt
            // control stays under the 38pt title's line height,
            // so the header height — and the first content
            // block — does not move.
            HStack(alignment: .bottom, spacing: 10) {
                Text(title)
                    .font(.system(size: 38, weight: .bold))
                    .wallpaperReadableText()
                Spacer()
                titleTrailing()
            }
            .padding(.top, 4)
            .padding(.bottom, 3)
        }
        .padding(.top, -12)
    }
}

extension PageHeader where TitleTrailing == EmptyView {
    init(title: String, @ViewBuilder leading: @escaping () -> Leading, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.leading = leading
        self.trailing = trailing
        self.titleTrailing = { EmptyView() }
    }
}

extension PageHeader where Leading == EmptyView {
    init(title: String, @ViewBuilder titleTrailing: @escaping () -> TitleTrailing, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.leading = { EmptyView() }
        self.trailing = trailing
        self.titleTrailing = titleTrailing
    }
}

extension PageHeader where Leading == EmptyView, TitleTrailing == EmptyView {
    init(title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.leading = { EmptyView() }
        self.trailing = trailing
        self.titleTrailing = { EmptyView() }
    }
}

// MARK: - App card style

/// Shared app-card surface: grouped fill with a hairline rim and a
/// soft shadow, matching the liquid-glass Dock language without
/// per-card material sampling cost in long lists. Over a custom
/// wallpaper the fill becomes the shared translucent glass
/// (1.0.48, see WallpaperSurfaceModifier): a light blur under a
/// low-opacity fill in the system scheme's polarity, so the
/// wallpaper clearly shows through and the card itself carries
/// the text contrast — plain materials read too solid even at
/// ultraThin (1.0.47). With no wallpaper the card is exactly
/// the original opaque grouped fill.
struct AppCardStyle: ViewModifier {
    var cornerRadius: CGFloat = 22
    @Environment(\.wallpaperActive) private var wallpaperActive
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background {
                if wallpaperActive {
                    // 1.0.63: C tier (Jonny picked the most
                    // transparent preview) — blur 0.14,
                    // polarity fill 0.10, rim 0.12; the
                    // wallpaper shows through far more.
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .opacity(0.14)
                        .overlay {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(colorScheme == .dark
                                      ? Color.black.opacity(0.10)
                                      : Color.white.opacity(0.10))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        }
                        .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 3)
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .overlay {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
                        }
                        .shadow(color: Color.black.opacity(0.05), radius: 8, x: 0, y: 3)
                }
            }
    }
}

extension View {
    func appCardStyle(cornerRadius: CGFloat = 22) -> some View {
        modifier(AppCardStyle(cornerRadius: cornerRadius))
    }
}

/// Small source label on app cards: tint dot + source name in a
/// quiet capsule, so the serving source reads at a glance without
/// competing with the app name. The compact form drops the
/// capsule fill for the two-column grid cards, whose right
/// column stacks name → version·size → source → button inside a
/// fixed 104pt card: a bare 13pt label row keeps every card's
/// button baseline identical.
struct SourceChip: View {
    var text: String
    var tint: String?
    var compact: Bool = false

    var body: some View {
        if compact {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color(hex: tint))
                    .frame(width: 5, height: 5)
                Text(text)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .wallpaperSecondaryText()
        } else {
            HStack(spacing: 4) {
                Circle()
                    .fill(Color(hex: tint))
                    .frame(width: 6, height: 6)
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .wallpaperSecondaryText()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.06), in: Capsule())
        }
    }
}

/// Status ring under the icon on compact grid cards:
/// ↓ not installed · ↑ update available · ✓ installed ·
/// arc = transfer progress · ! failed · lock = needs unlock.
struct StatusRingView: View {
    var state: AppInstallState
    var size: CGFloat = 24

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.16), lineWidth: 2)
            arc
            glyph
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var arc: some View {
        switch state {
        case .downloading(let progress), .preparing(let progress):
            progressArc(progress, color: Color(red: 0.0, green: 0.42, blue: 0.47))
        case .paused(let progress):
            progressArc(progress, color: Color.primary.opacity(0.45))
        case .installing(let since):
            TimelineView(.periodic(from: since, by: 1)) { context in
                progressArc(StatePillButton.installFill(elapsed: context.date.timeIntervalSince(since)),
                            color: Color(red: 0.0, green: 0.42, blue: 0.47))
            }
        case .notInstalled, .downloadOnly:
            fullArc(Color.secondary.opacity(0.55))
        case .updateAvailable:
            fullArc(Color(red: 0.0, green: 0.45, blue: 0.95))
        case .downloadedFile:
            fullArc(Color(red: 0.0, green: 0.45, blue: 0.95))
        case .installed, .builtIn:
            fullArc(Color.green)
        case .installFailed, .downloadFailed:
            fullArc(Color.red)
        case .locked:
            fullArc(Color.orange)
        case .queued:
            fullArc(Color.secondary.opacity(0.35))
        }
    }

    private func fullArc(_ color: Color) -> some View {
        Circle().stroke(color, lineWidth: 2)
    }

    private func progressArc(_ progress: Double, color: Color) -> some View {
        Circle()
            .trim(from: 0, to: min(max(progress, 0.02), 1))
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }

    @ViewBuilder
    private var glyph: some View {
        switch state {
        case .notInstalled, .downloadOnly:
            Image(systemName: "arrow.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
        case .downloadedFile:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color(red: 0.0, green: 0.45, blue: 0.95))
        case .updateAvailable:
            Image(systemName: "arrow.up")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color(red: 0.0, green: 0.45, blue: 0.95))
        case .installed, .builtIn:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.green)
        case .downloading, .preparing, .installing, .queued:
            Circle()
                .fill(Color(red: 0.0, green: 0.42, blue: 0.47))
                .frame(width: 4, height: 4)
        case .paused:
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
        case .installFailed, .downloadFailed:
            Image(systemName: "exclamationmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.red)
        case .locked:
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.orange)
        }
    }
}

struct BigActionButton: View {
    var title: String
    var enabled: Bool = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(enabled ? Color(red: 0.0, green: 0.45, blue: 0.95) : Color.gray, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

struct EmptyStateView: View {
    var symbol: String
    var title: String
    var message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
        .wallpaperReadableText()
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - UDID store unlock

/// Unlock sheet for UDID self-sign stores. In-app binding: UDID + unlock
/// code are sent to the store's own endpoint (the same request its web
/// unlock page makes), the server reply is shown verbatim, and a successful
/// bind refreshes the source so download URLs come back filled. The UDID
/// can be fetched from the zContainer host automatically; manual entry and
/// the web unlock page stay as fallbacks.
struct UnlockSheet: View {
    @EnvironmentObject private var store: SourceStore
    @Environment(\.dismiss) private var dismiss
    var record: SourceRecord
    @State private var udidText: String = ""
    @State private var codeText: String = ""
    @State private var working = false
    @State private var fetchingUDID = false
    @State private var statusText: String?
    @State private var statusIsError = false

    private var source: AltSource? { store.payloads[record.id] }

    var body: some View {
        NavigationStack {
            Form {
                Section("状态") {
                    Text(store.unlockState(for: record))
                        .font(.subheadline)
                    if let statusText {
                        Text(statusText)
                            .font(.footnote)
                            .foregroundStyle(statusIsError ? Color.red : Color.green)
                    }
                }
                Section("设备 UDID") {
                    TextField("00008110-XXXXXXXXXXXXXXXX", text: $udidText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    Button {
                        fetchUDIDFromHost()
                    } label: {
                        if fetchingUDID {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在向 \(ContainerBridge.shared.hostDisplayName) 获取…")
                            }
                        } else {
                            Label("自动获取 UDID（\(ContainerBridge.shared.hostDisplayName)）", systemImage: "iphone.gen3")
                        }
                    }
                    .disabled(fetchingUDID || ContainerBridge.shared.hostInfo.kind != .zContainer)
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            udidText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                    Text(ContainerBridge.shared.hostInfo.kind == .zContainer
                        ? "自动获取需要 zContainer 已配对并支持设备信息共享；获取不到时可在 zContainer 配对信息里查看 UDID 手动填入。"
                        : "自动获取 UDID 需要 zContainer 宿主；当前宿主不支持，请手动填写 UDID。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("解锁码") {
                    TextField("FK…", text: $codeText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                    if let pay = source?.payURL, let payURL = URL(string: pay) {
                        Link(destination: payURL) {
                            Label("获取卡密", systemImage: "cart")
                        }
                    }
                }
                Section {
                    Button {
                        unlock()
                    } label: {
                        if working {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("正在解锁…")
                            }
                        } else {
                            Text("解锁并刷新源")
                        }
                    }
                    .disabled(working || udidText.trimmingCharacters(in: .whitespaces).isEmpty || codeText.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("只保存 UDID 并刷新") {
                        store.setUDID(udidText, for: record)
                        dismiss()
                    }
                    .disabled(udidText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let unlock = source?.unlockURL, let url = webUnlockURL(unlock) {
                    Section("网页解锁（备用）") {
                        Link(destination: url) {
                            Label("打开商店解锁页", systemImage: "lock.open")
                        }
                    }
                }
            }
            .wallpaperFormBackdrop()
            .navigationTitle("解锁软件源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                udidText = store.effectiveUDID(for: record) ?? ""
                codeText = record.unlockCode ?? ""
                if udidText.isEmpty {
                    fetchUDIDFromHost()
                }
            }
        }
    }

    /// Web unlock page with UDID/code prefilled (the stores' pages read
    /// these query parameters and run immediately).
    private func webUnlockURL(_ base: String) -> URL? {
        guard var components = URLComponents(string: base) else { return URL(string: base) }
        var items = components.queryItems ?? []
        let udid = udidText.trimmingCharacters(in: .whitespaces)
        let code = codeText.trimmingCharacters(in: .whitespaces)
        if !udid.isEmpty { items.append(URLQueryItem(name: "udid", value: udid)) }
        if !code.isEmpty { items.append(URLQueryItem(name: "code", value: code.uppercased())) }
        components.queryItems = items.isEmpty ? nil : items
        return components.url ?? URL(string: base)
    }

    private func fetchUDIDFromHost() {
        fetchingUDID = true
        Task {
            let result = await ContainerBridge.shared.requestHostDeviceUDID()
            fetchingUDID = false
            switch result {
            case .found(let udid):
                udidText = udid
                statusText = "已自动获取 UDID"
                statusIsError = false
            case .hostTooOld(let version):
                statusText = "请先更新 zContainer 到 2.0.0.9（当前 \(version ?? "旧版本")），更新后即可自动获取 UDID"
                statusIsError = true
            case .unavailable:
                statusText = ContainerBridge.shared.hostInfo.kind == .zContainer
                    ? "未获取到 UDID，请确认 zContainer 已配对，或手动填写"
                    : "未获取到 UDID：自动获取需要 zContainer 宿主，请手动填写"
                statusIsError = true
            }
        }
    }

    private func unlock() {
        working = true
        statusText = nil
        Task {
            let outcome = await store.unlockStore(record: record, udid: udidText, code: codeText)
            working = false
            switch outcome {
            case .bound:
                statusText = "解锁成功，正在刷新源…"
                statusIsError = false
                await store.refreshSource(record.id, force: true)
                statusText = store.unlockState(for: record)
            case .rejected(let message):
                statusText = message
                statusIsError = true
            case .failed(let message):
                statusText = message
                statusIsError = true
            }
        }
    }
}
