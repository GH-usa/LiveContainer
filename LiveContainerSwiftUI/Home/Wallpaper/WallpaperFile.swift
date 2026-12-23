//
//  WallpaperFile.swift
//  LiveContainerSwiftUI
//

import CoreImage
import ImageIO
import UIKit

/// What kind of media the wallpaper is. A Live Photo is
/// kept as its paired video, so it counts as a video here.
enum WallpaperMediaType: String {
    case image
    case video
    // Tendies prototype touch point: a .tendies package, kept unpacked
    // under Application Support/Tendies with its poster as the JPEG.
    case tendies
}

/// A saved wallpaper, loaded: its picture (the photo, or
/// a video's poster), and its video file when it has one.
/// A video's source frame rate and pixel size come with
/// it, for the settings preview badges.
struct WallpaperLoaded {
    let image: UIImage
    let videoURL: URL?
    var sourceFPS: Int?
    var sourcePixelSize: CGSize?
    // Tendies prototype touch point.
    var tendiesID: String?
}

/// The wallpaper's files: the halo zContainer comes with, in its bundle, and
/// in Application Support a JPEG made from the chosen photo, turned upright and made no bigger than the largest screens need,
/// so it loads quickly and doesn't hold a 48 megapixel photo in memory.
/// For a video wallpaper the JPEG is its poster frame, and its transcoded
/// MP4 sits beside it, with the original kept beside that so the resolution
/// and frame rate choices can re-transcode from it.
enum WallpaperFile {
    /// The defaults key the saved wallpaper's media type
    /// is under. A wallpaper saved before videos existed
    /// has no value here, and is a photo.
    static let mediaTypeKey = "ZCWallpaperMediaType"

    // Tendies prototype touch point: the current tendies package's id.
    static let tendiesIDKey = "ZCWallpaperTendiesID"

    /// The defaults key the video resolution choice (480,
    /// 720, or 1080) is under.
    static let videoResolutionKey = "ZCWallpaperVideoResolution"

    /// The defaults key the video frame rate choice (30,
    /// 60, or 120) is under.
    static let videoFPSKey = "ZCWallpaperVideoFPS"

    /// The defaults key saying whether the current video
    /// wallpaper came from a Live Photo is under.
    static let sourceIsLivePhotoKey = "ZCWallpaperSourceIsLivePhoto"

    /// Whether the saved video wallpaper came from a Live
    /// Photo. False when none is saved.
    static var savedSourceIsLivePhoto: Bool {
        UserDefaults.standard.bool(forKey: sourceIsLivePhotoKey)
    }

    /// The saved video resolution choice, 720 when none
    /// is saved or the saved value isn't a choice.
    static var savedVideoResolution: Int {
        let saved = UserDefaults.standard.integer(forKey: videoResolutionKey)
        return [480, 720, 1080].contains(saved) ? saved : 720
    }

    /// The saved video frame rate choice, 60 when none
    /// is saved or the saved value isn't a choice.
    static var savedVideoFPS: Int {
        let saved = UserDefaults.standard.integer(forKey: videoFPSKey)
        return [30, 60, 120].contains(saved) ? saved : 60
    }

    /// The defaults keys saying whether the resolution
    /// / frame rate choices were made explicitly in
    /// settings. A new video pick applies the default
    /// selection (720P; 60Hz, or 30Hz under a slower
    /// source) only where no explicit choice exists.
    static let videoResolutionExplicitKey = "ZCWallpaperVideoResolutionExplicit"
    static let videoFPSExplicitKey = "ZCWallpaperVideoFPSExplicit"

    /// Whether the resolution choice is the user's
    /// own. Before the flag existed, a saved
    /// non-default value can only be one.
    static var videoResolutionIsExplicit: Bool {
        if let flag = UserDefaults.standard.object(forKey: videoResolutionExplicitKey) as? Bool {
            return flag
        }
        return UserDefaults.standard.object(forKey: videoResolutionKey) != nil
            && savedVideoResolution != 720
    }

    /// Whether the frame rate choice is the user's
    /// own, with the same pre-flag reading.
    static var videoFPSIsExplicit: Bool {
        if let flag = UserDefaults.standard.object(forKey: videoFPSExplicitKey) as? Bool {
            return flag
        }
        return UserDefaults.standard.object(forKey: videoFPSKey) != nil
            && savedVideoFPS != 60
    }

    /// The defaults key the current video wallpaper's
    /// source frame rate is under, so the settings can
    /// say what rate the video actually plays at: the
    /// slower of the source's rate and the chosen cap,
    /// since transcoding never invents frames.
    static let videoSourceFPSKey = "ZCWallpaperVideoSourceFPS"

    /// The current video wallpaper's source frame rate,
    /// rounded, when it's known.
    static var savedVideoSourceFPS: Int? {
        let saved = UserDefaults.standard.integer(forKey: videoSourceFPSKey)
        return saved > 0 ? saved : nil
    }

    /// The defaults keys the current video wallpaper's
    /// source pixel size is under, for the settings
    /// preview's resolution badge: the original's size,
    /// not the transcoded file's.
    static let sourcePixelWidthKey = "ZCWallpaperSourcePixelWidth"
    static let sourcePixelHeightKey = "ZCWallpaperSourcePixelHeight"

    /// The current video wallpaper's source pixel size,
    /// when it's known.
    static var savedSourcePixelSize: CGSize? {
        let width = UserDefaults.standard.integer(forKey: sourcePixelWidthKey)
        let height = UserDefaults.standard.integer(forKey: sourcePixelHeightKey)
        return width > 0 && height > 0 ? CGSize(width: width, height: height) : nil
    }

    /// The biggest an original video may be to be kept
    /// beside its transcoded wallpaper for later
    /// re-transcoding: 200 MB, the same bound a
    /// transcoded wallpaper may not pass.
    private static let maximumRetainedOriginalBytes = 200 * 1024 * 1024

    /// The longest side, in pixels, a wallpaper is made at on iPhone: a little
    /// more than the largest iPhone screen. iPads never go below it either.
    private static let maximumPixelSize = 3000

    /// The longest side of the largest iPad screen, in pixels: the 13 inch
    /// iPad Pro's 2752. The photo's short side has to reach it, since an
    /// iPad turns and a photo then fills the screen along its short side.
    private static let padScreenLongSide = 2752

    /// The longest side, in pixels, a wallpaper is made at on iPad, however
    /// long and narrow the photo, so a panorama doesn't take up a lot of memory.
    private static let padMaximumPixelSize = 4096

    /// The JPEG quality the wallpaper is saved at.
    private static let quality = 0.9

    /// The extensions a saved wallpaper video can have:
    /// MP4 from transcoding, or the original's when a
    /// video too small to bother transcoding couldn't be
    /// transcoded and was kept as-is.
    private static let videoExtensions = ["mp4", "mov", "m4v"]

    private static var url: URL {
        URL.applicationSupportDirectory.appending(path: "Wallpaper.jpg")
    }

    private static func videoURL(extension ext: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Wallpaper.\(ext)")
    }

    /// A fresh video file name for one commit
    /// (2.0.0.90), so a pick never overwrites the
    /// file the desktop player has open.
    private static func uniqueVideoURL(extension ext: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Wallpaper-\(Int(Date().timeIntervalSince1970 * 1000)).\(ext)")
    }

    /// Every saved wallpaper video file: the legacy
    /// fixed name and the per-commit unique names
    /// (2.0.0.90). A commit used to overwrite the
    /// fixed path while the desktop player still had
    /// it open; each commit now lands at a fresh
    /// name and the old file is pruned at the next
    /// launch, when no player holds it.
    private static var allVideoURLs: [URL] {
        let directory = URL.applicationSupportDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.compactMap { name in
            let ext = (name as NSString).pathExtension.lowercased()
            guard videoExtensions.contains(ext),
                  name == "Wallpaper.\(ext)" || name.hasPrefix("Wallpaper-") else {
                return nil
            }
            return directory.appending(path: name)
        }
    }

    /// The saved wallpaper video's file, when there is
    /// one: the newest of them.
    static var savedVideoURL: URL? {
        allVideoURLs.max { lhs, rhs in
            let left = (try? FileManager.default.attributesOfItem(atPath: lhs.path(percentEncoded: false)))?[.modificationDate] as? Date ?? .distantPast
            let right = (try? FileManager.default.attributesOfItem(atPath: rhs.path(percentEncoded: false)))?[.modificationDate] as? Date ?? .distantPast
            return left < right
        }
    }

    /// Deletes every saved video file but the newest.
    /// Called at launch load, before any player is
    /// built, so no open file is pulled away.
    private static func pruneOldVideoFiles() {
        guard let keep = savedVideoURL else {
            return
        }
        for candidate in allVideoURLs where candidate != keep {
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    private static func originalURL(extension ext: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Wallpaper-original.\(ext)")
    }

    /// The kept original of the saved wallpaper video,
    /// when there is one.
    static var savedOriginalURL: URL? {
        for ext in videoExtensions {
            let candidate = originalURL(extension: ext)
            if FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return nil
    }

    /// When the saved wallpaper picture was last
    /// written, or nil when none is saved. A desktop
    /// snapshot older than this shows the previous
    /// wallpaper and must not cover a cold start
    /// (2.0.0.83).
    static var wallpaperModifiedAt: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
    }

    /// What the current wallpaper is, for the desktop
    /// snapshot's dedup key (2.0.0.83): the picture's
    /// size and write time (and the video's), so
    /// picking a different custom wallpaper actually
    /// changes the key. The old key was the constant
    /// "custom" for every chosen wallpaper, so the
    /// capture after a change deduped away and the
    /// saved snapshot kept showing the previous
    /// wallpaper on cold starts.
    static var snapshotFingerprint: String {
        func stamp(_ file: URL) -> String {
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
            let size = attributes?[.size] as? Int ?? -1
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            return "\(size)@\(Int(modified))"
        }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            return "halo"
        }
        var fingerprint = "custom-\(stamp(url))"
        if let video = savedVideoURL {
            fingerprint += "-\(stamp(video))"
        }
        return fingerprint
    }

    /// The saved wallpaper, decoded for drawing, or nil when there's none.
    /// The saved media type says whether the JPEG is the wallpaper or a
    /// video's poster; no saved type (a wallpaper from before videos)
    /// means the JPEG is the wallpaper. A video whose file has gone
    /// missing falls back to its poster as a photo wallpaper, so
    /// something of the chosen wallpaper survives.
    static func loadSaved() -> WallpaperLoaded? {
        pruneOldVideoFiles()
        guard let image = UIImage(contentsOfFile: url.path(percentEncoded: false))?.preparingForDisplay() else {
            return nil
        }
        let savedType = UserDefaults.standard.string(forKey: mediaTypeKey)
            .flatMap(WallpaperMediaType.init(rawValue:))
        // Tendies prototype touch point: the JPEG is the package's
        // poster; the package id rides along for the renderer. A
        // package that no longer parses falls back to its poster as
        // a photo, as a missing video does.
        if savedType == .tendies {
            let id = UserDefaults.standard.string(forKey: tendiesIDKey)
            return WallpaperLoaded(image: image, videoURL: nil, tendiesID: id.flatMap { TendiesStore.package(id: $0) != nil ? $0 : nil })
        }
        guard savedType == .video, let video = savedVideoURL else {
            return WallpaperLoaded(image: image, videoURL: nil)
        }
        // Badge specs describe the SOURCE video, not
        // the transcoded file: only the ones saved when
        // it was picked. Reading them off the file here
        // (2.0.0.79) ran AVURLAsset's synchronous track
        // load on the main thread during launch, and a
        // half-written video from an interrupted pick
        // could hold it there before the desktop's
        // first frame — every launch, since the state
        // persists. Missing specs are probed off the
        // main thread by the store after load instead.
        ZCSideStoreSupport.log("wallpaper load mediaType=video videoBytes=\(fileSize(video) ?? -1) originalBytes=\(savedOriginalURL.flatMap(fileSize) ?? -1) sourceFPS=\(savedVideoSourceFPS.map(String.init) ?? "unknown")")
        return WallpaperLoaded(
            image: image,
            videoURL: video,
            sourceFPS: savedVideoSourceFPS,
            sourcePixelSize: savedSourcePixelSize
        )
    }

    /// The launch-recovery state file (2.0.0.79): the
    /// last launch writes "unpresented" here before the
    /// wallpaper loads and "presented" once the
    /// desktop's first frame lands. A file is used
    /// instead of defaults so the write is on disk
    /// before anything can wedge — a stuck process
    /// killed by hand never flushes defaults.
    private static var launchStateURL: URL {
        URL.applicationSupportDirectory.appending(path: "ZCLaunchDesktopState.txt")
    }

    /// Whether this process already ran the launch
    /// check, so later loads (Use Default) don't
    /// re-arm it.
    private static var launchRecoveryChecked = false

    /// Launch recovery (2.0.0.79; 2.0.0.90 per
    /// Jonny 23:00 CST): a launch that never
    /// presented the desktop — wedged or crashed
    /// before its first frames — quarantines the
    /// whole custom wallpaper before this launch
    /// loads it (video, kept original and poster
    /// renamed aside, never deleted), so the
    /// default wallpaper shows: no black desktop,
    /// no video first frame left standing. Runs
    /// once per process, at the first wallpaper
    /// load; the state file is re-armed to
    /// unpresented until `markDesktopPresented`
    /// lands after presented frames.
    static func recoverFromUnpresentedLaunchIfNeeded() {
        guard !launchRecoveryChecked else {
            return
        }
        launchRecoveryChecked = true
        let previous = (try? String(contentsOf: launchStateURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        writeLaunchState("unpresented")
        guard let previous, previous.hasPrefix("unpresented") else {
            return
        }
        // "unpresented" or "unpresented:<count>": how
        // many launches in a row never presented,
        // counting the one that just ended.
        let count = Int(previous.split(separator: ":").last ?? "") ?? 1
        let stamp = Int(Date().timeIntervalSince1970)
        var quarantined: [String] = []
        for candidate in allVideoURLs {
            if quarantine(candidate, stamp: stamp) {
                quarantined.append(candidate.lastPathComponent)
            }
        }
        for ext in videoExtensions {
            let candidate = originalURL(extension: ext)
            if quarantine(candidate, stamp: stamp) {
                quarantined.append(candidate.lastPathComponent)
            }
        }
        let savedType = UserDefaults.standard.string(forKey: mediaTypeKey)
        if savedType == WallpaperMediaType.video.rawValue
            || savedType == WallpaperMediaType.tendies.rawValue {
            UserDefaults.standard.set(WallpaperMediaType.image.rawValue, forKey: mediaTypeKey)
            UserDefaults.standard.removeObject(forKey: tendiesIDKey)
            UserDefaults.standard.removeObject(forKey: videoSourceFPSKey)
            UserDefaults.standard.removeObject(forKey: sourcePixelWidthKey)
            UserDefaults.standard.removeObject(forKey: sourcePixelHeightKey)
        }
        // Back to the default wallpaper whole
        // (Jonny 23:00 CST): no black desktop, no
        // video first frame left standing as the
        // wallpaper. The poster is quarantined with
        // the video, so the halo shows.
        if quarantine(url, stamp: stamp) {
            quarantined.append(url.lastPathComponent)
        }
        // Keep the count climbing while launches keep
        // failing to present, so the poster tier can
        // trigger; a presented desktop resets it.
        writeLaunchState("unpresented:\(count + 1)")
        ZCSideStoreSupport.log("launch recovery: previous launch never presented (count=\(count)), quarantined=\(quarantined.isEmpty ? "none" : quarantined.joined(separator: ",")) mediaTypeWas=\(savedType ?? "none")")
    }

    /// The desktop's first frame presented: this
    /// launch is healthy, so the next one needs no
    /// recovery.
    static func markDesktopPresented() {
        writeLaunchState("presented")
    }

    private static func writeLaunchState(_ state: String) {
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        guard let handle = try? FileHandle(forWritingTo: launchStateURL) else {
            try? state.write(to: launchStateURL, atomically: false, encoding: .utf8)
            return
        }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: 0)
        try? handle.write(contentsOf: Data(state.utf8))
        try? handle.synchronize()
    }

    /// Renames a wallpaper file aside with a
    /// quarantine suffix, keeping it recoverable by
    /// hand. True when the file was there and moved.
    private static func quarantine(_ file: URL, stamp: Int) -> Bool {
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            return false
        }
        let aside = file.appendingPathExtension("quarantined-\(stamp)")
        do {
            try FileManager.default.moveItem(at: file, to: aside)
            return true
        } catch {
            ZCSideStoreSupport.log("launch recovery: could not quarantine \(file.lastPathComponent): \(error)")
            return false
        }
    }

    /// The halo zContainer comes with, decoded for drawing: a square one for
    /// iPads, which fills their screens in both orientations, and a tall one
    /// for iPhones. `Scripts/zc/art/wallpaper` renders both. It ships as a
    /// loose HEIC at the bundle root (2.0.0.72) and is loaded by explicit
    /// path: `UIImage(named:)` does not resolve it, and the desktop came
    /// up black (2.0.0.73). The outcome lands in ZCSS.log either way, path
    /// included, so the next black screen names its own cause. Decoded
    /// once and kept: a contents-of-file load has no name cache behind
    /// it, and the launch zoom asks every frame.
    static func loadDefault(isPad: Bool) -> UIImage? {
        if let cached = DefaultCache.shared.image(isPad: isPad) {
            return cached
        }
        // A failed load stays failed for this process
        // (2.0.0.73 heat pass): the bundle doesn't
        // change under a running process, so a missing
        // or undecodable HEIC would only fail again —
        // and the launch zoom asks every frame of its
        // animation, which used to repeat the bundle
        // lookup and the failure log per frame. The
        // first failure logs its path; repeats count
        // here and surface in the heat sampler's
        // line instead.
        if DefaultCache.shared.hasFailed(isPad: isPad) {
            DefaultCache.shared.countSuppressedRetry()
            return nil
        }
        let name = isPad ? "DefaultWallpaperPad" : "DefaultWallpaperPhone"
        guard let path = Bundle.main.path(forResource: name, ofType: "heic") else {
            ZCSideStoreSupport.log("default wallpaper load failed: \(name).heic not found in bundle \(Bundle.main.bundlePath)")
            DefaultCache.shared.storeFailure(isPad: isPad)
            return nil
        }
        guard let image = UIImage(contentsOfFile: path)?.preparingForDisplay() else {
            ZCSideStoreSupport.log("default wallpaper load failed: \(path) did not decode")
            DefaultCache.shared.storeFailure(isPad: isPad)
            return nil
        }
        ZCSideStoreSupport.log("default wallpaper loaded \(path)")
        DefaultCache.shared.store(image, isPad: isPad)
        return image
    }

    /// Default-wallpaper loads the failure cache
    /// turned away this process, for the heat
    /// sampler's line (2.0.0.73).
    static var defaultLoadSuppressedRetries: Int {
        DefaultCache.shared.suppressedRetries
    }

    /// The decoded default wallpapers, by idiom, and
    /// the idioms whose load already failed.
    private final class DefaultCache: @unchecked Sendable {
        static let shared = DefaultCache()

        private let lock = NSLock()
        private var images: [Bool: UIImage] = [:]
        private var failures: Set<Bool> = []
        private var suppressed = 0

        func image(isPad: Bool) -> UIImage? {
            lock.lock()
            defer { lock.unlock() }
            return images[isPad]
        }

        func store(_ image: UIImage, isPad: Bool) {
            lock.lock()
            defer { lock.unlock() }
            images[isPad] = image
        }

        func hasFailed(isPad: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return failures.contains(isPad)
        }

        func storeFailure(isPad: Bool) {
            lock.lock()
            defer { lock.unlock() }
            failures.insert(isPad)
        }

        func countSuppressedRetry() {
            lock.lock()
            defer { lock.unlock() }
            suppressed += 1
        }

        var suppressedRetries: Int {
            lock.lock()
            defer { lock.unlock() }
            return suppressed
        }
    }

    /// Makes a wallpaper from a photo's data: the picture decoded for
    /// drawing, and the JPEG to save it as.
    static func make(_ data: Data) throws -> (image: UIImage, jpeg: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw WallpaperError.unreadable
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize(for: source)
        ] as CFDictionary
        guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw WallpaperError.unreadable
        }
        let image = UIImage(cgImage: picture)
        guard let jpeg = image.jpegData(compressionQuality: quality) else {
            throw WallpaperError.unreadable
        }
        return (image.preparingForDisplay() ?? image, jpeg)
    }

    /// Saves a wallpaper `make` made in place of the last one.
    static func save(_ jpeg: Data) throws {
        try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try jpeg.write(to: url, options: .atomic)
    }

    /// Puts a prepared wallpaper video and its poster in
    /// place of the last wallpaper, and returns the
    /// video's saved file. The prepared video file is
    /// moved, not copied, so it's gone from where it was.
    static func saveVideo(_ prepared: URL, poster jpeg: Data) throws -> URL {
        let ext = prepared.pathExtension.lowercased()
        guard videoExtensions.contains(ext) else {
            throw WallpaperError.unreadableMedia
        }
        let destination = uniqueVideoURL(extension: ext)
        try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        // The poster first: if the video move then fails,
        // what's saved is still a picture wallpaper, not
        // a video pointing at a stale poster. The old
        // video file stays until the next launch prunes
        // it: the desktop player may still hold it open.
        try save(jpeg)
        try FileManager.default.moveItem(at: prepared, to: destination)
        return destination
    }

    /// Puts a re-transcoded video in place of the saved
    /// one, leaving the poster as it is, and returns its
    /// saved file. The prepared file is moved, not
    /// copied.
    static func replaceVideo(_ prepared: URL) throws -> URL {
        let ext = prepared.pathExtension.lowercased()
        guard videoExtensions.contains(ext) else {
            throw WallpaperError.unreadableMedia
        }
        let destination = uniqueVideoURL(extension: ext)
        try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: prepared, to: destination)
        return destination
    }

    /// Copies a video's original file to a temporary
    /// place, for the store to put away as the kept
    /// original once the wallpaper commits, and returns
    /// the copy. Nil when the original is too big to
    /// keep, or can't be copied: the wallpaper still
    /// sets, it just can't be re-transcoded later.
    static func stageOriginal(_ source: URL) -> URL? {
        let ext = source.pathExtension.lowercased()
        guard videoExtensions.contains(ext),
              let size = fileSize(source), size <= maximumRetainedOriginalBytes else {
            return nil
        }
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZCWallpaperOriginal-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: source, to: staged)
            return staged
        } catch {
            return nil
        }
    }

    /// Puts a staged original in place of the last
    /// wallpaper's, or clears the kept original when
    /// there is none to keep. Best effort: a failure
    /// leaves no original kept, which only costs later
    /// re-transcoding.
    static func saveOriginal(_ staged: URL?) {
        removeOriginal()
        guard let staged else {
            return
        }
        let destination = originalURL(extension: staged.pathExtension.lowercased())
        do {
            try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: staged, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staged)
        }
    }

    private static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    /// The longest side, in pixels, to make a photo's wallpaper at. On iPhone
    /// it's always `maximumPixelSize`. On iPad it's enough for the photo's
    /// short side to cover the largest iPad's long side, so the wallpaper
    /// stays sharp in both orientations, up to `padMaximumPixelSize`. A photo
    /// smaller than that keeps its own size, since thumbnails never grow.
    private static func pixelSize(for source: CGImageSource) -> Int {
        guard
            !SharedModel.isPhone,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else {
            return maximumPixelSize
        }
        let long = max(width, height)
        let short = min(width, height)
        let covering = (padScreenLongSide * long + short - 1) / short
        return min(max(covering, maximumPixelSize), padMaximumPixelSize)
    }

    /// The wallpaper blurred as search blurs the Home Screen, made at a
    /// quarter of its size, which the blur hides, or nil if it can't be made.
    static func blurred(_ image: UIImage) -> UIImage? {
        guard let picture = image.cgImage else {
            return nil
        }
        let small = CIImage(cgImage: picture).transformed(by: CGAffineTransform(scaleX: blurScale, y: blurScale))
        let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: blurRadius).cropped(to: small.extent)
        guard let output = blurContext.createCGImage(blurred, from: blurred.extent) else {
            return nil
        }
        return UIImage(cgImage: output).preparingForDisplay()
    }

    /// How bright a wallpaper is behind a part of a screen of `screenSize` it
    /// fills, from 0 for black to 1 for white: the part's average color's
    /// luminance. Nil when the part is off the picture.
    static func brightness(of image: UIImage, behind rect: CGRect, onScreenOf screenSize: CGSize) -> Double? {
        guard let picture = image.cgImage, image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        // Where the part falls on the picture, which fills the screen and is
        // centered on it, in the picture's pixels.
        let fill = max(screenSize.width / image.size.width, screenSize.height / image.size.height)
        let left = (screenSize.width - image.size.width * fill) / 2
        let top = (screenSize.height - image.size.height * fill) / 2
        let pixels = Double(picture.width) / image.size.width
        let part = CGRect(
            x: (rect.minX - left) / fill * pixels,
            y: (rect.minY - top) / fill * pixels,
            width: rect.width / fill * pixels,
            height: rect.height / fill * pixels
        ).integral.intersection(CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        guard !part.isEmpty, let cropped = picture.cropping(to: part) else {
            return nil
        }
        // Drawn into one pixel, which averages it.
        var pixel: [UInt8] = [0, 0, 0, 0]
        let drawn: Bool = pixel.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else {
            return nil
        }
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }

    /// The Core Image context every blurred copy is made in. Making one is
    /// slow, so it's made once and shared.
    private static let blurContext = CIContext()

    /// How much smaller the blurred copy is made.
    private static let blurScale = 0.25

    /// The blur's radius on the smaller copy, in its pixels: past the 24
    /// points search blurs the icons by, on a 3x screen, so the
    /// backdrop never reads sharper than the pages over it
    /// (2.0.0.33).
    private static let blurRadius = 26.0

    /// Deletes the saved wallpaper video, whichever
    /// extension it has. The kept original stays: a
    /// re-transcode replaces the video from it.
    static func removeVideo() {
        for candidate in allVideoURLs {
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    /// Deletes the kept original, whichever extension it
    /// has.
    static func removeOriginal() {
        for ext in videoExtensions {
            try? FileManager.default.removeItem(at: originalURL(extension: ext))
        }
    }

    /// Deletes the saved wallpaper, picture, video, and
    /// kept original.
    static func remove() {
        try? FileManager.default.removeItem(at: url)
        removeVideo()
        removeOriginal()
        // Tendies prototype touch point: the selection goes, the
        // imported packages stay (they're deleted from settings).
        UserDefaults.standard.removeObject(forKey: tendiesIDKey)
    }
}
