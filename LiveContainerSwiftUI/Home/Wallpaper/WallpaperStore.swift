//
//  WallpaperStore.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// What the Home Screen shows behind its icons: the halo zContainer comes
/// with, or a photo, Live Photo, or video chosen in Settings > Wallpaper
/// or from edit mode's add button. It keeps a blurred copy for behind
/// search, and whether Dark Mode dims it. A photo is kept as a file the
/// size of the largest screens; a video (or a Live Photo's paired video)
/// is transcoded to a bounded H.264 MP4 with a JPEG poster frame beside
/// it, which doubles as the picture shown until the video's first frame
/// is ready and the picture the blurred copy and brightness are measured
/// from. Either is loaded off the main thread at launch.
@MainActor
@Observable
final class WallpaperStore {
    /// The wallpaper's picture, ready to draw: the photo itself, or a
    /// video's poster frame. Nil only until it has loaded.
    private(set) var image: UIImage?

    /// The wallpaper blurred, shown behind search. Blurring it once here
    /// spares search a live blur of a full screen picture. Nil until it's
    /// made, a moment after the wallpaper shows.
    private(set) var blurredImage: UIImage?

    /// The wallpaper video's file, when the wallpaper is
    /// a video (or a Live Photo). Nil otherwise.
    private(set) var videoURL: URL?

    /// Whether the wallpaper is a photo or a video.
    private(set) var mediaType: WallpaperMediaType = .image

    /// Whether the wallpaper is media the person chose, rather than the
    /// halo zContainer comes with.
    private(set) var isCustom = false

    // Tendies prototype touch point: the current tendies package,
    // when the wallpaper is one. Its poster is `image`, as a video's
    // poster is.
    private(set) var tendiesPackage: TendiesPackage?
    var tendiesPackageID: String? { tendiesPackage?.id }

    /// Whether the current video wallpaper came from a
    /// Live Photo (kept as its paired video). A Live Photo
    /// has no resolution or frame rate choices — those
    /// belong to plain videos — so the settings hide them
    /// while this is true.
    private(set) var sourceIsLivePhoto = false

    /// Counts the times a wallpaper video has been put in
    /// place, so the Home Screen's player reloads when the
    /// video file is replaced at the same path (a
    /// re-transcode, or a new video chosen).
    private(set) var videoRevision = 0

    /// How bright the wallpaper is behind parts of the screen, for the
    /// wallpaper showing, so it's worked out once.
    @ObservationIgnored private var brightnesses: [String: Double] = [:]

    /// How bright the wallpaper is behind a part of a screen of `screenSize`,
    /// from 0 for black to 1 for white, as it shows: dimmed in Dark Mode when
    /// it's dimmed. Nil while there's no wallpaper. For a video the poster
    /// frame stands in for the moving picture.
    func brightness(behind rect: CGRect, onScreenOf screenSize: CGSize, isDark: Bool) -> Double? {
        guard let image else {
            return nil
        }
        let key = "\(ObjectIdentifier(image).hashValue) \(rect) \(screenSize)"
        let brightness: Double
        if let known = brightnesses[key] {
            brightness = known
        } else {
            guard let measured = WallpaperFile.brightness(of: image, behind: rect, onScreenOf: screenSize) else {
                return nil
            }
            if brightnesses.count > 16 {
                brightnesses.removeAll()
            }
            brightnesses[key] = measured
            brightness = measured
        }
        let isDimmed = isCustom && dimsInDarkMode && isDark
        return isDimmed ? brightness * (1 - HomeDesign.wallpaperDimming) : brightness
    }

    /// Whether a new wallpaper is being made from media.
    private(set) var isPreparing = false

    /// How far a video wallpaper's transcode has got, 0
    /// to 1. Nil while a photo is being made (that's
    /// quick) and when nothing is being made.
    private(set) var prepareProgress: Double?

    /// Whether the wallpaper is dimmed a little while Dark Mode is on, so the white
    /// names under the icons read over its bright parts, as on iOS. The halo
    /// is made dark already, so it's never dimmed.
    var dimsInDarkMode: Bool {
        didSet {
            UserDefaults.standard.set(dimsInDarkMode, forKey: Self.dimmedKey)
        }
    }

    /// The defaults key `dimsInDarkMode` is saved under.
    private static let dimmedKey = "ZCWallpaperDimmed"

    /// The longest side, in pixels, a video wallpaper is
    /// transcoded to at most, as the resolution choice
    /// spells it: 480, 720, or 1080. 720 until it's
    /// changed, which is all a wallpaper behind the icons
    /// needs.
    private(set) var videoResolution: Int {
        didSet {
            UserDefaults.standard.set(videoResolution, forKey: WallpaperFile.videoResolutionKey)
        }
    }

    /// The most frames per second a video wallpaper is
    /// transcoded to: 30, 60, or 120. 60 until it's
    /// changed.
    private(set) var videoFPS: Int {
        didSet {
            UserDefaults.standard.set(videoFPS, forKey: WallpaperFile.videoFPSKey)
        }
    }

    /// The current video wallpaper's source frame rate,
    /// rounded, when it's known. Nil for a photo
    /// wallpaper.
    private(set) var videoSourceFPS: Int?

    /// The frame rate the current video wallpaper
    /// actually plays at: the slower of its source rate
    /// and the chosen cap, since transcoding never
    /// duplicates frames to reach a higher cap. Nil
    /// when the source rate isn't known.
    var effectiveVideoFPS: Int? {
        videoSourceFPS.map { min($0, videoFPS) }
    }

    /// The highest frame-rate cap worth offering for
    /// the current source: transcoding never duplicates
    /// frames, so a cap above the source rate changes
    /// nothing. Source ≤30 → 30 only; ≤60 → 30/60;
    /// above 60 → all. Unknown source allows all.
    var maxSelectableVideoFPS: Int {
        guard let source = videoSourceFPS else {
            return 120
        }
        return source <= 30 ? 30 : source <= 60 ? 60 : 120
    }

    /// Applies the default selection for a newly
    /// picked video: 720P, and a frame rate hugging
    /// the source's tier (Jonny, 2026-12-22 23:57
    /// CST): source ≤45 fps → 30, 46–80 → 60,
    /// above 80 → 120; unknown source → 60. A
    /// choice the user made explicitly in settings
    /// is preserved (the commit's clamp still keeps
    /// it inside what the source can use). The
    /// explicit flags are materialized either way,
    /// so later picks read them directly.
    private func applyNewVideoDefaults(sourceFPS: Int?) {
        let resolutionExplicit = WallpaperFile.videoResolutionIsExplicit
        let fpsExplicit = WallpaperFile.videoFPSIsExplicit
        if !resolutionExplicit {
            videoResolution = 720
        }
        if !fpsExplicit {
            switch sourceFPS {
            case .some(let fps) where fps <= 45:
                videoFPS = 30
            case .some(let fps) where fps > 80:
                videoFPS = 120
            default:
                videoFPS = 60
            }
        }
        UserDefaults.standard.set(resolutionExplicit, forKey: WallpaperFile.videoResolutionExplicitKey)
        UserDefaults.standard.set(fpsExplicit, forKey: WallpaperFile.videoFPSExplicitKey)
    }

    /// Keeps the chosen cap inside what the current
    /// source can use, clamping to the highest allowed
    /// (and re-transcoding) when a slower source made
    /// the old choice meaningless.
    private func clampVideoFPSSelection() {
        if videoFPS > maxSelectableVideoFPS {
            setVideoFPS(maxSelectableVideoFPS)
        }
    }

    /// The current video wallpaper's source pixel size
    /// (its track's natural size with rotation applied),
    /// read off the main thread when it was picked. Nil
    /// for a photo wallpaper, whose picture carries its
    /// own size. The settings preview badges it top-left.
    private(set) var sourcePixelSize: CGSize?

    /// The stored wallpaper's pixel size for the
    /// settings preview badge: a video's source size,
    /// or the picture's own pixels.
    var wallpaperPixelSize: CGSize? {
        if mediaType == .video {
            return sourcePixelSize
        }
        guard let cgImage = image?.cgImage else {
            return nil
        }
        return CGSize(width: cgImage.width, height: cgImage.height)
    }

    /// Whether the current video wallpaper's original
    /// file is kept beside the transcoded one, so the
    /// resolution and frame rate choices can re-transcode
    /// it. False for one whose original was too big to
    /// keep.
    private(set) var hasVideoOriginal = false

    /// Whether the last attempt to re-transcode the
    /// current video at new resolution or frame rate
    /// settings failed, leaving the video as it was. The
    /// settings say so until a re-transcode succeeds or a
    /// new wallpaper is chosen.
    private(set) var videoRetranscodeFailed = false

    /// Counts the wallpapers set, and the times the halo is chosen again,
    /// so one that finishes loading or being made late can't replace a
    /// newer one.
    @ObservationIgnored private var generation = 0

    init() {
        dimsInDarkMode = UserDefaults.standard.object(forKey: Self.dimmedKey) as? Bool ?? true
        videoResolution = WallpaperFile.savedVideoResolution
        videoFPS = WallpaperFile.savedVideoFPS
        videoSourceFPS = WallpaperFile.savedVideoSourceFPS
        sourceIsLivePhoto = WallpaperFile.savedSourceIsLivePhoto
        load()
    }

    /// Makes a photo's data the wallpaper. Throws when it isn't a picture
    /// iOS can read, leaving the wallpaper as it was. Media or the halo
    /// chosen while it's being made wins, and this one is dropped.
    func set(_ data: Data) async throws {
        generation += 1
        let setting = generation
        isPreparing = true
        prepareProgress = nil
        defer {
            // Media chosen after this one is still being made.
            if setting == generation {
                isPreparing = false
                prepareProgress = nil
            }
        }
        let (image, jpeg, blurred) = try await Task.detached(priority: .userInitiated) {
            let made = try WallpaperFile.make(data)
            return (made.image, made.jpeg, WallpaperFile.blurred(made.image))
        }.value
        // Use Default, or media chosen after this one, came later and wins.
        // Saving here on the main actor, with no wait after the check, keeps
        // the files in the order useDefault removes them in.
        guard setting == generation else {
            return
        }
        try WallpaperFile.save(jpeg)
        DesktopSnapshot.invalidate()
        WallpaperFile.removeVideo()
        WallpaperFile.removeOriginal()
        UserDefaults.standard.removeObject(forKey: WallpaperFile.tendiesIDKey)
        UserDefaults.standard.set(WallpaperMediaType.image.rawValue, forKey: WallpaperFile.mediaTypeKey)
        UserDefaults.standard.set(false, forKey: WallpaperFile.sourceIsLivePhotoKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.videoSourceFPSKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelWidthKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelHeightKey)
        self.image = image
        blurredImage = blurred
        videoURL = nil
        mediaType = .image
        tendiesPackage = nil
        sourceIsLivePhoto = false
        isCustom = true
        hasVideoOriginal = false
        videoRetranscodeFailed = false
        videoSourceFPS = nil
        sourcePixelSize = nil
    }

    // Tendies prototype touch point: makes an imported tendies
    // package the wallpaper. Its poster becomes the wallpaper JPEG,
    // so the preview, blurred backdrop, and brightness keep working
    // exactly as they do for a video.
    func setTendies(_ package: TendiesPackage) async throws {
        generation += 1
        let setting = generation
        isPreparing = true
        prepareProgress = nil
        defer {
            if setting == generation {
                isPreparing = false
                prepareProgress = nil
            }
        }
        // The poster renders layer trees, so it renders here on the
        // main actor; encoding and blurring go off it.
        guard let poster = package.posterImage ?? TendiesRenderer.posterImage(for: package) else {
            throw WallpaperError.unreadableMedia
        }
        let prepared = await Task.detached(priority: .userInitiated) { () -> (UIImage, Data, UIImage?)? in
            guard let jpeg = poster.jpegData(compressionQuality: 0.9) else {
                return nil
            }
            return (poster, jpeg, WallpaperFile.blurred(poster))
        }.value
        guard setting == generation else { return }
        guard let prepared else {
            throw WallpaperError.unreadableMedia
        }
        try WallpaperFile.save(prepared.1)
        DesktopSnapshot.invalidate()
        WallpaperFile.removeVideo()
        WallpaperFile.removeOriginal()
        UserDefaults.standard.set(WallpaperMediaType.tendies.rawValue, forKey: WallpaperFile.mediaTypeKey)
        UserDefaults.standard.set(package.id, forKey: WallpaperFile.tendiesIDKey)
        UserDefaults.standard.set(false, forKey: WallpaperFile.sourceIsLivePhotoKey)
        image = prepared.0
        blurredImage = prepared.2
        videoURL = nil
        mediaType = .tendies
        tendiesPackage = package
        sourceIsLivePhoto = false
        isCustom = true
        hasVideoOriginal = false
        videoRetranscodeFailed = false
        videoSourceFPS = nil
        sourcePixelSize = nil
    }

    /// Makes a video file the wallpaper: transcoded to a
    /// bounded H.264 MP4 with a poster frame beside it.
    /// `stillData` is a Live Photo's still picture, used
    /// as the poster when there is one; without it the
    /// poster is a frame of the video. The source file is
    /// the picker's temporary copy and is deleted here,
    /// whatever happens. Throws when the video can't be
    /// read or stays too big, leaving the wallpaper as it
    /// was. Media or the halo chosen while it's being
    /// made wins, and this one is dropped.
    func setVideo(from source: URL, stillData: Data?, isLivePhoto: Bool = false) async throws {
        generation += 1
        let setting = generation
        isPreparing = true
        prepareProgress = 0
        // Every exit clears the spinner (2.0.0.83):
        // the generation early-returns used to leave
        // isPreparing set when a newer pick superseded
        // this one mid-flight, spinning the preview
        // with nothing running.
        defer {
            if setting == generation {
                isPreparing = false
                prepareProgress = nil
            }
        }
        ZCSideStoreSupport.log("wallpaper video pick start livePhoto=\(isLivePhoto)")
        var stagedOriginal: URL?
        do {
            // The default selection for a new video is
            // applied before transcoding, so the first
            // pass already runs at 720P and the
            // source-hugging frame-rate default wherever the user
            // never chose explicitly. The source's own
            // specs are read here too, for the preview
            // badges: they describe the original, not
            // the transcoded file.
            let specs = await WallpaperVideo.sourceSpecs(of: source)
            let (sourceFPS, sourceSize) = (specs.fps, specs.size)
            guard setting == generation else {
                try? FileManager.default.removeItem(at: source)
                return
            }
            ZCSideStoreSupport.log("wallpaper video pick probed sourceFPS=\(sourceFPS.map(String.init) ?? "unknown")")
            applyNewVideoDefaults(sourceFPS: sourceFPS)
            let prepared = try await WallpaperVideo.prepare(source: source, stillData: stillData) { progress in
                Task { @MainActor in
                    // A newer wallpaper owns the progress.
                    if setting == self.generation {
                        self.prepareProgress = progress
                    }
                }
            }
            // The original, staged beside the prepared
            // video while the picker's copy is still here
            // to copy from, so a later resolution or frame
            // rate change can re-transcode from it instead
            // of from the already-bounded copy. Nil when
            // the original is too big to keep.
            ZCSideStoreSupport.log("wallpaper video pick stage=stage-original")
            ZCSideStoreSupport.log("wallpaper video pick prepared, staging original")
            stagedOriginal = await Task.detached(priority: .userInitiated) {
                WallpaperFile.stageOriginal(source)
            }.value
            let blurred = await Task.detached(priority: .userInitiated) {
                WallpaperFile.blurred(prepared.posterImage)
            }.value
            // Use Default, or media chosen after this one,
            // came later and wins. Saving here on the main
            // actor, with no wait after the check, keeps
            // the files in the order useDefault removes
            // them in.
            guard setting == generation else {
                try? FileManager.default.removeItem(at: prepared.video)
                if let stagedOriginal {
                    try? FileManager.default.removeItem(at: stagedOriginal)
                }
                try? FileManager.default.removeItem(at: source)
                return
            }
            ZCSideStoreSupport.log("wallpaper video pick stage=commit")
            let url = try WallpaperFile.saveVideo(prepared.video, poster: prepared.posterJPEG)
            // The saved desktop snapshot still shows
            // the previous wallpaper; drop it so the
            // next cold start's cover falls back to
            // this poster instead of flashing the old
            // one (2.0.0.83).
            DesktopSnapshot.invalidate()
            WallpaperFile.saveOriginal(stagedOriginal)
            stagedOriginal = nil
            if let sourceFPS {
                UserDefaults.standard.set(sourceFPS, forKey: WallpaperFile.videoSourceFPSKey)
            } else {
                UserDefaults.standard.removeObject(forKey: WallpaperFile.videoSourceFPSKey)
            }
            if let sourceSize {
                UserDefaults.standard.set(Int(sourceSize.width), forKey: WallpaperFile.sourcePixelWidthKey)
                UserDefaults.standard.set(Int(sourceSize.height), forKey: WallpaperFile.sourcePixelHeightKey)
            } else {
                UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelWidthKey)
                UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelHeightKey)
            }
            UserDefaults.standard.set(WallpaperMediaType.video.rawValue, forKey: WallpaperFile.mediaTypeKey)
            UserDefaults.standard.removeObject(forKey: WallpaperFile.tendiesIDKey)
            UserDefaults.standard.set(isLivePhoto, forKey: WallpaperFile.sourceIsLivePhotoKey)
            videoSourceFPS = sourceFPS
            sourcePixelSize = sourceSize
            clampVideoFPSSelection()
            // The spinner clears before the commit
            // lands (2.0.0.88): the pick is done here —
            // file saved, poster ready — and the
            // preview must show it even if the desktop
            // player's install then stalls. It used to
            // clear in the defer after the revision
            // bump, so a wedged install left Settings
            // spinning over the old wallpaper while
            // the new one was already on disk (exit
            // and re-enter showed it normal).
            isPreparing = false
            prepareProgress = nil
            image = prepared.posterImage
            blurredImage = blurred
            videoURL = url
            videoRevision += 1
            mediaType = .video
            tendiesPackage = nil
            sourceIsLivePhoto = isLivePhoto
            isCustom = true
            hasVideoOriginal = WallpaperFile.savedOriginalURL != nil
            videoRetranscodeFailed = false
        } catch {
            ZCSideStoreSupport.log("wallpaper video pick failed: \(error.localizedDescription)")
            if setting == generation {
                isPreparing = false
                prepareProgress = nil
            }
            if let stagedOriginal {
                try? FileManager.default.removeItem(at: stagedOriginal)
            }
            try? FileManager.default.removeItem(at: source)
            throw error
        }
        try? FileManager.default.removeItem(at: source)
        ZCSideStoreSupport.log("wallpaper video pick done")
    }

    /// Chooses the resolution video wallpapers are
    /// transcoded to, and re-transcodes the current video
    /// from its kept original at the new choice. Without
    /// a kept original the choice is only saved, and
    /// applies to the next video chosen.
    func setVideoResolution(_ resolution: Int, userInitiated: Bool = false) {
        guard [480, 720, 1080].contains(resolution) else {
            return
        }
        if userInitiated {
            UserDefaults.standard.set(true, forKey: WallpaperFile.videoResolutionExplicitKey)
        }
        guard resolution != videoResolution else {
            return
        }
        videoResolution = resolution
        retranscodeVideoIfPossible()
    }

    /// Chooses the frame rate video wallpapers are
    /// transcoded to, re-transcoding the current video
    /// from its kept original as `setVideoResolution`
    /// does.
    func setVideoFPS(_ fps: Int, userInitiated: Bool = false) {
        guard [30, 60, 120].contains(fps), fps <= maxSelectableVideoFPS else {
            return
        }
        if userInitiated {
            UserDefaults.standard.set(true, forKey: WallpaperFile.videoFPSExplicitKey)
        }
        guard fps != videoFPS else {
            return
        }
        let oldEffective = effectiveVideoFPS
        videoFPS = fps
        // The source is slower than both caps: the
        // effective rate didn't move, so re-transcoding
        // would only rewrite the same frames.
        if let oldEffective, oldEffective == effectiveVideoFPS {
            return
        }
        retranscodeVideoIfPossible()
    }

    /// Re-transcodes the current video wallpaper from its
    /// kept original at the saved resolution and frame
    /// rate, swapping the video file in place and keeping
    /// the poster. Does nothing when the wallpaper isn't
    /// a video, when something is already being made (the
    /// change is picked up when that finishes), or when
    /// no original is kept. A failure leaves the current
    /// video playing and says so in
    /// `videoRetranscodeFailed`; the settings themselves
    /// stay saved for the next video chosen.
    private func retranscodeVideoIfPossible() {
        guard mediaType == .video, isCustom, !isPreparing,
              let original = WallpaperFile.savedOriginalURL else {
            return
        }
        generation += 1
        let setting = generation
        let usedResolution = videoResolution
        let usedFPS = videoFPS
        isPreparing = true
        prepareProgress = 0
        Task {
            do {
                let video = try await WallpaperVideo.transcodeOnly(source: original) { progress in
                    Task { @MainActor in
                        if setting == self.generation {
                            self.prepareProgress = progress
                        }
                    }
                }
                guard setting == generation else {
                    // A newer wallpaper owns the files now.
                    try? FileManager.default.removeItem(at: video)
                    return
                }
                let url = try WallpaperFile.replaceVideo(video)
                // Spinner first, commit second, as in
                // setVideo (2.0.0.88).
                isPreparing = false
                prepareProgress = nil
                videoURL = url
                videoRevision += 1
                videoRetranscodeFailed = false
            } catch {
                if setting == generation {
                    videoRetranscodeFailed = true
                    // The swap may have failed halfway, with
                    // the old video already gone: the player
                    // reloads on the revision bump and the
                    // poster shows until a video is back.
                    videoRevision += 1
                }
            }
            guard setting == generation else {
                return
            }
            isPreparing = false
            prepareProgress = nil
            // The choices moved again while this ran; run
            // once more at the ones now saved.
            if videoResolution != usedResolution || videoFPS != usedFPS {
                retranscodeVideoIfPossible()
            }
        }
    }

    /// Goes back to the halo zContainer comes with. The wallpaper stays,
    /// dimmed as it was, until the halo has loaded and takes its place.
    func useDefault() {
        generation += 1
        isPreparing = false
        prepareProgress = nil
        WallpaperFile.remove()
        DesktopSnapshot.invalidate()
        UserDefaults.standard.removeObject(forKey: WallpaperFile.mediaTypeKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.sourceIsLivePhotoKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.videoSourceFPSKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelWidthKey)
        UserDefaults.standard.removeObject(forKey: WallpaperFile.sourcePixelHeightKey)
        videoURL = nil
        mediaType = .image
        tendiesPackage = nil
        sourceIsLivePhoto = false
        videoSourceFPS = nil
        sourcePixelSize = nil
        hasVideoOriginal = false
        videoRetranscodeFailed = false
        load()
    }

    /// Loads the saved wallpaper, or the halo when there's none: the iPad's
    /// square one on an iPad, which fills the screen either way up. The
    /// wallpaper shows as soon as it's decoded, and the blurred copy for
    /// search follows once it's made.
    private func load() {
        let loading = generation
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        // Launch recovery (2.0.0.79) runs before the
        // saved wallpaper is touched: if the previous
        // launch never presented the desktop, the
        // video wallpaper state is quarantined first,
        // so this launch loads the poster instead of
        // wedging on the same state again.
        WallpaperFile.recoverFromUnpresentedLaunchIfNeeded()
        // A snapshot saved before the current
        // wallpaper was picked shows the previous
        // one; the cover readers check the same
        // freshness, and dropping it here keeps the
        // next launch clean too (2.0.0.83).
        DesktopSnapshot.invalidateIfStaleThanWallpaper()
        // Decode the saved wallpaper synchronously so the first
        // frame after a relaunch (returning from a guest kills and
        // restarts this process) already has it; the async path
        // left a black first frame that read as a springboard
        // flash. Only the blurred copy stays async.
        let preloaded = WallpaperFile.loadSaved()
        if let preloaded {
            image = preloaded.image
        } else {
            // The halo seeds synchronously too (2.0.0.10): the
            // async decode left the first frame black, which
            // read as a wallpaper flash behind the launch
            // cover. Only the blurred copy stays async.
            image = WallpaperFile.loadDefault(isPad: isPad)
        }
        // The whole saved state lands synchronously
        // (2.0.0.27): the video, the tendies package, the
        // media type and the custom flag used to arrive in
        // a Task after the first frame, so a cold start
        // showed the poster undimmed and still, then
        // swapped to the moving, dimmed wallpaper — the
        // default-state flash. Only the blurred copy for
        // search stays async; nothing on the first frame
        // reads it.
        if let loaded = preloaded {
            blurredImage = nil
            videoURL = loaded.videoURL
            if loaded.videoURL != nil {
                videoRevision += 1
                videoSourceFPS = loaded.sourceFPS
                sourcePixelSize = loaded.sourcePixelSize
                sourceIsLivePhoto = WallpaperFile.savedSourceIsLivePhoto
                if let fresh = loaded.sourceFPS {
                    UserDefaults.standard.set(fresh, forKey: WallpaperFile.videoSourceFPSKey)
                }
                clampVideoFPSSelection()
            } else {
                videoSourceFPS = nil
                sourcePixelSize = nil
                sourceIsLivePhoto = false
            }
            // Tendies prototype touch point.
            tendiesPackage = loaded.tendiesID.flatMap { TendiesStore.package(id: $0) }
            mediaType = tendiesPackage != nil ? .tendies : (loaded.videoURL == nil ? .image : .video)
            isCustom = true
            hasVideoOriginal = WallpaperFile.savedOriginalURL != nil
        } else {
            blurredImage = nil
            videoURL = nil
            mediaType = .image
            sourceIsLivePhoto = false
            isCustom = false
            hasVideoOriginal = false
        }
        Task {
            guard loading == generation, let shown = image else {
                return
            }
            let blurred = await Task.detached(priority: .userInitiated) {
                WallpaperFile.blurred(shown)
            }.value
            guard loading == generation else {
                return
            }
            blurredImage = blurred
        }
        // Badge specs that weren't saved when the
        // video was picked are probed off the main
        // thread (2.0.0.79): the synchronous AV read
        // used to run inside loadSaved on the launch
        // path, where a half-written video could hold
        // the main thread before the first frame. A
        // probe that wedges now only wedges its own
        // detached thread; the desktop is already up.
        if let video = videoURL, videoSourceFPS == nil || sourcePixelSize == nil {
            let specsURL = WallpaperFile.savedOriginalURL ?? video
            Task {
                let specs = await WallpaperVideo.sourceSpecs(of: specsURL)
                let probed = (specs.fps, specs.size)
                guard loading == generation, videoURL == video else {
                    return
                }
                if videoSourceFPS == nil, let fps = probed.0 {
                    videoSourceFPS = fps
                    UserDefaults.standard.set(fps, forKey: WallpaperFile.videoSourceFPSKey)
                    clampVideoFPSSelection()
                }
                if sourcePixelSize == nil, let size = probed.1 {
                    sourcePixelSize = size
                    UserDefaults.standard.set(Int(size.width), forKey: WallpaperFile.sourcePixelWidthKey)
                    UserDefaults.standard.set(Int(size.height), forKey: WallpaperFile.sourcePixelHeightKey)
                }
                ZCSideStoreSupport.log("wallpaper specs probed off-main sourceFPS=\(probed.0.map(String.init) ?? "unknown")")
            }
        }
    }
}
