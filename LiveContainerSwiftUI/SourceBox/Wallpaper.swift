import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Custom wallpaper (1.0.44): the user picks a photo from the
/// home + menu; it becomes the backdrop of every page. The
/// image is downscaled once and stored as JPEG under
/// Application Support/SourceBoxState so it survives relaunch.
/// Clearing it returns to the system grouped background, which
/// follows light/dark automatically — the default look.
///
/// 1.0.48 model (Jonny 18:27 CST, after three rounds of
/// display bugs from layered per-page backdrops): the
/// wallpaper IS the main background. One backdrop layer at
/// the window root fills the whole screen including the
/// status-bar safe area; every page above it is transparent
/// and simply shows it through. No per-page backdrops, no
/// overlay layers. Restoring the default puts back the
/// original system black/white grouped background untouched.
///
/// 1.0.49 (Jonny 18:37 CST, 1.0.48 device test): the
/// wallpaper is only a background image — light/dark
/// follows the system exactly as without one. The 1.0.48
/// brightness-driven forced color scheme locked the UI to
/// the photo's polarity (turning system dark mode off in
/// Control Center left the box dark), so it is removed:
/// no luminance measurement, no preferredColorScheme.
/// Cards keep one simple translucent glass whose fill
/// polarity follows the system color scheme, so the
/// wallpaper shows through and card text stays readable
/// in both appearances.
/// Which kind of wallpaper is set (1.0.67). The cover image
/// is always stored as wallpaper.jpg exactly as before; a
/// video adds wallpaper.mp4 and a Live Photo adds the paired
/// wallpaper.mov plus the untouched still it pairs with.
enum WallpaperKind {
    case image
    case livePhoto
    case video
}

final class SBWallpaperStore: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var kind: WallpaperKind = .image
    @Published private(set) var livePhoto: PHLivePhoto?
    @Published private(set) var videoURL: URL?

    private var directoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appending(path: "SourceBoxState", directoryHint: .isDirectory)
    }

    private var fileURL: URL { directoryURL.appending(path: "wallpaper.jpg") }
    private var videoFileURL: URL { directoryURL.appending(path: "wallpaper.mp4") }
    private var liveVideoFileURL: URL { directoryURL.appending(path: "wallpaper.mov") }

    private func liveStillFileURL(extension ext: String) -> URL {
        directoryURL.appending(path: "wallpaper-live-still.\(ext)")
    }

    private var existingLiveStillURL: URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? []
        guard let name = names.first(where: { $0.hasPrefix("wallpaper-live-still.") }) else { return nil }
        return directoryURL.appending(path: name)
    }

    init() {
        if let loaded = UIImage(contentsOfFile: fileURL.path) {
            image = loaded
        }
        if FileManager.default.fileExists(atPath: videoFileURL.path) {
            kind = .video
            videoURL = videoFileURL
        } else if FileManager.default.fileExists(atPath: liveVideoFileURL.path) {
            kind = .livePhoto
            loadLivePhoto()
        }
    }

    /// Stores a picked photo as the wallpaper. The longest side
    /// is capped so a 48MP original never sits in memory at full
    /// size behind every page; 1800pt still covers the tallest
    /// phone screen at fill scale.
    func setImage(from data: Data) {
        guard let picked = UIImage(data: data) else { return }
        let scaled = Self.downscaled(picked, maxDimension: 1800)
        guard writeCover(scaled) else { return }
        removeDynamicFiles()
        kind = .image
        livePhoto = nil
        videoURL = nil
        image = scaled
    }

    /// Routes one picker selection to the right store path:
    /// Live Photo first (its still alone would lose the
    /// motion), then video, then a plain image.
    func setPicked(_ item: PhotosPickerItem) async {
        let types = item.supportedContentTypes
        if types.contains(.livePhoto),
           let picked = try? await item.loadTransferable(type: PHLivePhoto.self) {
            await setLivePhoto(picked)
            return
        }
        if types.contains(where: { $0.conforms(to: .movie) }),
           let movie = try? await item.loadTransferable(type: WallpaperMovie.self) {
            await setVideo(from: movie.url)
            return
        }
        if let data = try? await item.loadTransferable(type: Data.self) {
            setImage(from: data)
        }
    }

    /// Stores a picked video: the file itself plus a cover
    /// frame as wallpaper.jpg, so the backdrop shows the
    /// cover until the first video frame is ready (no black
    /// flash) and every existing cover-based surface keeps
    /// working unchanged.
    func setVideo(from pickedURL: URL) async {
        // Cover first: a video we cannot read a frame from
        // never replaces the current wallpaper.
        guard let cover = await Self.coverFrame(of: pickedURL) else { return }
        ensureDirectory()
        let target = videoFileURL
        try? FileManager.default.removeItem(at: target)
        do {
            try FileManager.default.copyItem(at: pickedURL, to: target)
        } catch {
            return
        }
        try? FileManager.default.removeItem(at: pickedURL)
        guard writeCover(cover) else {
            try? FileManager.default.removeItem(at: target)
            return
        }
        removeLiveFiles()
        kind = .video
        livePhoto = nil
        videoURL = target
        image = cover
    }

    /// Stores a picked Live Photo: the untouched still and
    /// its paired video (kept byte-for-byte so the pair can
    /// be rebuilt after relaunch), plus the usual downscaled
    /// cover for the resting backdrop.
    func setLivePhoto(_ picked: PHLivePhoto) async {
        let resources = PHAssetResource.assetResources(for: picked)
        guard let still = resources.first(where: { $0.type == .photo }),
              let paired = resources.first(where: { $0.type == .pairedVideo }) else {
            // No pairable resources: fall back to the still.
            let fallback = resources.first(where: { $0.type == .photo }) ?? resources.first
            if let data = await Self.resourceData(fallback) {
                setImage(from: data)
            }
            return
        }
        ensureDirectory()
        let ext = UTType(still.uniformTypeIdentifier)?.preferredFilenameExtension ?? "jpg"
        let stillURL = liveStillFileURL(extension: ext)
        removeLiveFiles()
        guard await Self.writeResource(paired, to: liveVideoFileURL),
              let stillData = await Self.resourceData(still) else {
            removeLiveFiles()
            return
        }
        do {
            try stillData.write(to: stillURL, options: .atomic)
        } catch {
            removeLiveFiles()
            return
        }
        guard let pickedImage = UIImage(data: stillData) else {
            removeLiveFiles()
            return
        }
        let scaled = Self.downscaled(pickedImage, maxDimension: 1800)
        guard writeCover(scaled) else {
            removeLiveFiles()
            return
        }
        try? FileManager.default.removeItem(at: videoFileURL)
        kind = .livePhoto
        videoURL = nil
        livePhoto = picked
        image = scaled
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
        removeDynamicFiles()
        kind = .image
        livePhoto = nil
        videoURL = nil
        image = nil
    }

    // MARK: Dynamic-wallpaper file handling

    private func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directoryURL,
                                                 withIntermediateDirectories: true)
    }

    private func writeCover(_ cover: UIImage) -> Bool {
        guard let jpeg = cover.jpegData(compressionQuality: 0.85) else { return false }
        ensureDirectory()
        do {
            try jpeg.write(to: fileURL, options: .atomic)
            return true
        } catch {
            // A failed write leaves the previous wallpaper (or
            // the default) untouched rather than half-applied.
            return false
        }
    }

    private func removeLiveFiles() {
        try? FileManager.default.removeItem(at: liveVideoFileURL)
        if let still = existingLiveStillURL {
            try? FileManager.default.removeItem(at: still)
        }
    }

    private func removeDynamicFiles() {
        try? FileManager.default.removeItem(at: videoFileURL)
        removeLiveFiles()
    }

    private func loadLivePhoto() {
        guard let stillURL = existingLiveStillURL else { return }
        let placeholder = image
        let target = placeholder?.size ?? CGSize(width: 1800, height: 1800)
        PHLivePhoto.request(withResourceFileURLs: [stillURL, liveVideoFileURL],
                            placeholderImage: placeholder,
                            targetSize: target,
                            contentMode: .aspectFill) { [weak self] livePhoto, info in
            guard let livePhoto else { return }
            let degraded = (info[PHLivePhotoInfoIsDegradedKey] as? Bool) ?? false
            DispatchQueue.main.async {
                guard let self, self.kind == .livePhoto else { return }
                if !degraded || self.livePhoto == nil {
                    self.livePhoto = livePhoto
                }
            }
        }
    }

    private static func coverFrame(of url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1800, height: 1800)
        guard let result = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: result.image)
    }

    private static func resourceData(_ resource: PHAssetResource?) async -> Data? {
        guard let resource else { return nil }
        return await withCheckedContinuation { continuation in
            var collected = Data()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().requestData(for: resource, options: options) { chunk in
                collected.append(chunk)
            } completionHandler: { error in
                continuation.resume(returning: error == nil ? collected : nil)
            }
        }
    }

    private static func writeResource(_ resource: PHAssetResource, to url: URL) async -> Bool {
        await withCheckedContinuation { continuation in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    private static func downscaled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: (size.width * scale).rounded(),
                            height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

}

/// The one root background layer (1.0.48). It sits behind
/// everything at the window root and fills the full screen
/// including the status-bar safe area — the earlier
/// per-page `.background` backdrops were clipped to each
/// page's safe-area bounds (composited page layers), leaving
/// a white/black block across the status bar where the
/// wallpaper never reached. With a wallpaper set the photo
/// IS the background, edge to edge, nothing generated over
/// it. Without one it is exactly the system grouped
/// background the box always used, following light/dark —
/// restoring the default returns the original look.
///
/// Sheets still use this as their own background: a sheet is
/// a separate presentation layer the root backdrop cannot
/// show through.
struct WallpaperBackdrop: View {
    @EnvironmentObject private var wallpaper: SBWallpaperStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sourceBoxWindowVisible) private var windowVisible

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image = wallpaper.image {
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                        // Dynamic kinds (1.0.67) layer over the
                        // cover, which stays underneath as the
                        // resting frame: a video fades in only
                        // once its first frame is ready, and a
                        // Live Photo rests on its still until a
                        // long press plays it.
                        switch wallpaper.kind {
                        case .image:
                            EmptyView()
                        case .video:
                            if let url = wallpaper.videoURL {
                                VideoWallpaperView(url: url, playing: scenePhase == .active && windowVisible)
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .clipped()
                                    .allowsHitTesting(false)
                            }
                        case .livePhoto:
                            if let livePhoto = wallpaper.livePhoto {
                                LivePhotoWallpaperView(livePhoto: livePhoto)
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .clipped()
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                } else {
                    Color(uiColor: .systemGroupedBackground)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// A picked movie file, copied out of the picker's sandbox
/// so the store can move it into place.
struct WallpaperMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appending(path: "wallpaper-pick-\(UUID().uuidString).mov")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return WallpaperMovie(url: dest)
        }
    }
}

/// Looping muted video layer for a video wallpaper. The
/// cover image sits underneath in the backdrop; this layer
/// starts transparent and fades in when the first frame is
/// ready, so there is never a black flash. Playback pauses
/// whenever the scene leaves the active phase (including
/// container window minimize, which surfaces as a scene
/// phase change) and while Low Power Mode is on.
private struct VideoWallpaperView: UIViewRepresentable {
    let url: URL
    let playing: Bool

    func makeUIView(context: Context) -> VideoWallpaperUIView {
        let view = VideoWallpaperUIView()
        context.coordinator.attach(to: view, url: url)
        context.coordinator.setSceneActive(playing)
        return view
    }

    func updateUIView(_ view: VideoWallpaperUIView, context: Context) {
        // A new pick reuses this view identity: re-attach
        // when the file changes, or the old player would
        // keep looping the previous video.
        if context.coordinator.currentURL != url {
            context.coordinator.attach(to: view, url: url)
        }
        context.coordinator.setSceneActive(playing)
    }

    static func dismantleUIView(_ view: VideoWallpaperUIView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        private(set) var currentURL: URL?
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var readyObservation: NSKeyValueObservation?
        private var itemObservation: NSKeyValueObservation?
        private weak var playerLayer: AVPlayerLayer?
        private var sceneActive = true
        private var appActive = true
        private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        private var observingLifecycle = false

        func attach(to view: VideoWallpaperUIView, url: URL) {
            teardownPlayer()
            currentURL = url
            let item = AVPlayerItem(url: url)
            let queue = AVQueuePlayer()
            queue.isMuted = true
            queue.actionAtItemEnd = .advance
            queue.automaticallyWaitsToMinimizeStalling = false
            looper = AVPlayerLooper(player: queue, templateItem: item)
            player = queue
            view.playerLayer.player = queue
            view.playerLayer.opacity = 0
            playerLayer = view.playerLayer
            // 1.0.68 (Jonny 10:21 CST: picked video never
            // played): readiness must come from the layer,
            // not the looper's template item. AVPlayerLooper
            // plays COPIES of the template; the template's
            // own status stays .unknown forever, so the
            // 1.0.67 ready gate never opened — play() was
            // never called and the layer stayed invisible
            // over the cover. isReadyForDisplay flips when
            // the first frame can actually show.
            readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    CATransaction.begin()
                    CATransaction.setAnimationDuration(0.3)
                    self.playerLayer?.opacity = 1
                    CATransaction.commit()
                    self.applyPlayback()
                }
            }
            // A failed item keeps the cover (no black flash,
            // no crash); nothing else to do.
            itemObservation = queue.observe(\.currentItem?.status, options: [.initial, .new]) { [weak self] queue, _ in
                guard queue.currentItem?.status == .readyToPlay else { return }
                DispatchQueue.main.async { self?.applyPlayback() }
            }
            if !observingLifecycle {
                observingLifecycle = true
                let center = NotificationCenter.default
                center.addObserver(self, selector: #selector(powerStateChanged),
                                   name: .NSProcessInfoPowerStateDidChange, object: nil)
                // Backup resume/pause next to scenePhase:
                // inside a container window the scene phase
                // can lag the real foreground state.
                center.addObserver(self, selector: #selector(appBecameActive),
                                   name: UIApplication.didBecomeActiveNotification, object: nil)
                center.addObserver(self, selector: #selector(appResignedActive),
                                   name: UIApplication.willResignActiveNotification, object: nil)
            }
            applyPlayback()
        }

        func setSceneActive(_ active: Bool) {
            sceneActive = active
            applyPlayback()
        }

        @objc private func powerStateChanged() {
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            applyPlayback()
        }

        @objc private func appBecameActive() {
            appActive = true
            applyPlayback()
        }

        @objc private func appResignedActive() {
            appActive = false
            applyPlayback()
        }

        private func applyPlayback() {
            // No readiness gate: play() before the item is
            // ready simply starts as soon as frames arrive.
            if sceneActive && appActive && !lowPower {
                player?.play()
            } else {
                player?.pause()
            }
        }

        private func teardownPlayer() {
            readyObservation?.invalidate()
            readyObservation = nil
            itemObservation?.invalidate()
            itemObservation = nil
            player?.pause()
            playerLayer?.player = nil
            looper = nil
            player = nil
        }

        func teardown() {
            NotificationCenter.default.removeObserver(self)
            observingLifecycle = false
            teardownPlayer()
            currentURL = nil
        }
    }
}

private final class VideoWallpaperUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = UIColor.clear.cgColor
        isOpaque = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Live Photo layer: rests on the still, plays muted on a
/// long press anywhere in the window (the backdrop itself
/// sits under the pages, so the recognizer lives on the
/// window and recognizes simultaneously with page gestures).
private struct LivePhotoWallpaperView: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    func makeUIView(context: Context) -> LiveWallpaperUIView {
        let view = LiveWallpaperUIView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.isMuted = true
        view.livePhoto = livePhoto
        return view
    }

    func updateUIView(_ view: LiveWallpaperUIView, context: Context) {
        if view.livePhoto !== livePhoto {
            view.livePhoto = livePhoto
        }
    }
}

private final class LiveWallpaperUIView: PHLivePhotoView, UIGestureRecognizerDelegate {
    private var pressRecognizer: UILongPressGestureRecognizer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let pressRecognizer {
            pressRecognizer.view?.removeGestureRecognizer(pressRecognizer)
            self.pressRecognizer = nil
        }
        guard let window else { return }
        let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        window.addGestureRecognizer(recognizer)
        pressRecognizer = recognizer
    }

    @objc private func handlePress(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            startPlayback(with: .full)
        case .ended, .cancelled, .failed:
            stopPlayback()
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Form variant of the backdrop (sheets). Only while a
/// wallpaper is set does it hide the form's own grouped
/// background so the photo shows through the sections; with
/// no wallpaper the form is left completely untouched,
/// exactly as it was before the wallpaper feature (1.0.46).
private struct WallpaperFormBackdropModifier: ViewModifier {
    @EnvironmentObject private var wallpaper: SBWallpaperStore

    func body(content: Content) -> some View {
        if wallpaper.image != nil {
            content
                .scrollContentBackground(.hidden)
                .background { WallpaperBackdrop() }
        } else {
            content
        }
    }
}

/// The one card/bar glass over a wallpaper (1.0.48): a light
/// blur under a low-opacity fill in the system color
/// scheme's polarity (dark system → dark fill under light
/// text, light system → light fill under dark text; the
/// wallpaper never changes the scheme, 1.0.49). The
/// wallpaper clearly shows through — plain materials read
/// too solid even at ultraThin (1.0.47) — while the fill
/// polarity keeps card text readable. With no wallpaper
/// the surface is exactly the original grouped fill.
struct WallpaperSurfaceModifier<S: Shape>: ViewModifier {
    var shape: S
    @Environment(\.wallpaperActive) private var wallpaperActive
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background {
            if wallpaperActive {
                // 1.0.63: C tier (Jonny picked the most
                // transparent preview) — blur 0.14,
                // polarity fill 0.10, rim 0.12; the
                // wallpaper shows through far more.
                shape.fill(.ultraThinMaterial)
                    .opacity(0.14)
                    .overlay {
                        shape.fill(colorScheme == .dark
                                   ? Color.black.opacity(0.10)
                                   : Color.white.opacity(0.10))
                    }
                    .overlay {
                        shape.stroke(Color.primary.opacity(0.12), lineWidth: 1)
                    }
            } else {
                shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
        }
    }
}

/// Contrast aid for bare text sitting directly on the
/// wallpaper (page titles, empty states, hints): a halo
/// in the opposite polarity of the text (system dark
/// scheme → light text with a dark halo, and the reverse
/// in light scheme), keeping glyphs readable over busy
/// areas of the photo. Two layers (1.0.52, Jonny 20:56
/// CST: secondary text washed out over the photo): a
/// tight strong edge plus a soft spread — the text
/// itself is strengthened, the wallpaper is never
/// darkened or covered. Inert with no wallpaper.
struct WallpaperReadableTextModifier: ViewModifier {
    @Environment(\.wallpaperActive) private var wallpaperActive
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if wallpaperActive {
            let halo = colorScheme == .dark ? Color.black : Color.white
            content
                .shadow(color: halo.opacity(0.85), radius: 1.5, x: 0, y: 0.5)
                .shadow(color: halo.opacity(0.5), radius: 5, x: 0, y: 1)
        } else {
            content
        }
    }
}

/// Secondary text on cards over a wallpaper (version
/// lines, source chips, meta rows): system secondary
/// (~60% label) washes out over a photo (Jonny 20:56
/// CST). With a wallpaper the text steps up to near-
/// primary at semibold with the readable halo; with no
/// wallpaper it is exactly `.secondary`, so the default
/// interface Jonny confirmed stays byte-identical.
struct WallpaperSecondaryTextModifier: ViewModifier {
    @Environment(\.wallpaperActive) private var wallpaperActive

    func body(content: Content) -> some View {
        if wallpaperActive {
            content
                .foregroundStyle(Color.primary.opacity(0.85))
                .fontWeight(.semibold)
                .wallpaperReadableText()
        } else {
            content.foregroundStyle(.secondary)
        }
    }
}

/// Removes the system scroll edge effect while a wallpaper
/// is set (1.0.47). iOS 26 paints a material fade band along
/// the top (and bottom) safe-area edge of every scroll
/// container; over a photo that band reads as a tinted
/// press layer over the wallpaper's top. Hiding the edge
/// effect leaves the wallpaper exactly as-is, edge to edge.
/// With no wallpaper the scroll views keep the system
/// default, unchanged from before the wallpaper feature.
struct WallpaperScrollEdgeModifier: ViewModifier {
    @Environment(\.wallpaperActive) private var wallpaperActive

    func body(content: Content) -> some View {
        if wallpaperActive {
            if #available(iOS 26.0, *) {
                content.scrollEdgeEffectHidden(true, for: [.top, .bottom])
            } else {
                // Below iOS 26 there is no scroll edge effect
                // to hide; the wallpaper already shows edge
                // to edge.
                content
            }
        } else {
            content
        }
    }
}

/// Makes the navigation container transparent while a
/// wallpaper is set (1.0.49). SwiftUI paints an opaque
/// container background behind every NavigationStack's
/// content (system background — solid black in dark mode),
/// which covered the root wallpaper layer at rest; the
/// photo only flashed through mid-crossfade while both
/// pages sat at partial opacity (Jonny 18:37/18:38 CST).
/// Clearing the navigation container background removes
/// that opaque layer at its source, so the root backdrop
/// shows through every page stably. With no wallpaper the
/// container keeps its system default, byte-for-byte the
/// pre-wallpaper look Jonny confirmed OK.
struct WallpaperTransparentNavigationModifier: ViewModifier {
    @Environment(\.wallpaperActive) private var wallpaperActive

    func body(content: Content) -> some View {
        if wallpaperActive {
            if #available(iOS 18.0, *) {
                content.containerBackground(Color.clear, for: .navigation)
            } else {
                // iOS 17 has no container-background API
                // (1.0.50 compat): paint the photo as the
                // scroll content's own background instead —
                // it sits above the container background
                // inside the scroll bounds and the backdrop
                // ignores the safe area, so the result is
                // the same full-screen wallpaper.
                content.background { WallpaperBackdrop() }
            }
        } else {
            content
        }
    }
}

extension View {
    /// Paints the wallpaper backdrop behind a sheet (pages
    /// rely on the single root backdrop instead, 1.0.48).
    func wallpaperBackdrop() -> some View {
        background { WallpaperBackdrop() }
    }

    /// Form variant: hides the form's own grouped background so
    /// the wallpaper shows through its sections (only while a
    /// wallpaper is set; otherwise the form is untouched).
    func wallpaperFormBackdrop() -> some View {
        modifier(WallpaperFormBackdropModifier())
    }

    /// Grouped-fill surface that turns into translucent
    /// glass over a custom wallpaper.
    func wallpaperSurface<S: Shape>(_ shape: S) -> some View {
        modifier(WallpaperSurfaceModifier(shape: shape))
    }

    /// Contrast halo for bare text over the wallpaper.
    func wallpaperReadableText() -> some View {
        modifier(WallpaperReadableTextModifier())
    }

    /// Secondary text strengthened over a wallpaper;
    /// exactly `.secondary` without one. Replaces a
    /// plain `.foregroundStyle(.secondary)` on card
    /// meta lines.
    func wallpaperSecondaryText() -> some View {
        modifier(WallpaperSecondaryTextModifier())
    }

    /// Hides the system scroll edge fade while a wallpaper is
    /// set, so no material band presses over the photo's top.
    func wallpaperScrollEdges() -> some View {
        modifier(WallpaperScrollEdgeModifier())
    }

    /// Clears the navigation container's opaque background
    /// while a wallpaper is set, so the root backdrop shows
    /// through the page at rest, not only mid-transition.
    func wallpaperTransparentNavigation() -> some View {
        modifier(WallpaperTransparentNavigationModifier())
    }
}

/// Whether a custom wallpaper is active, for surfaces that go
/// translucent over it (app cards).
private struct WallpaperActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var wallpaperActive: Bool {
        get { self[WallpaperActiveKey.self] }
        set { self[WallpaperActiveKey.self] = newValue }
    }
}
