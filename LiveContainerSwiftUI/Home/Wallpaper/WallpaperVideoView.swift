//
//  WallpaperVideoView.swift
//  LiveContainerSwiftUI
//
//  A muted video filling its frame, for the Home
//  Screen's wallpaper and its settings preview. A
//  plain video loops; a Live Photo's paired video
//  plays once and holds its last frame, as iOS's
//  Live Photo wallpapers do, replaying when the
//  desktop comes back into view or the wallpaper is
//  long-pressed. The player layer stays invisible
//  until its first frame is ready, so the poster
//  under it shows instead of a black flash; once
//  that frame is ready the poster is told it can
//  go. A replacement video is pre-rolled on a
//  second layer beside the playing one and swapped
//  in on its first frame, so changing the video
//  never drops back to the poster (or black) in
//  between. Playback pauses the moment the video
//  can't be seen: `isPlaying` turning false (the
//  Home Screen covered by a screen, search, a
//  folder or onboarding, the preview toggled off,
//  the scene inactive), guest windows covering
//  most of the desktop (WallpaperCoverageMonitor),
//  or its window stopping being the key one.
//  Pausing keeps the last frame on the layer, so
//  resuming continues from its own paused position
//  with no rebuild, no seek, and no flash: playback
//  is independent, paused only while covered.
//  Ported from LC's LCWallpaperVideoView.
//

import AVFoundation
import SwiftUI

struct WallpaperVideoView: UIViewRepresentable {
    let url: URL
    let isPlaying: Bool
    /// Bumped by the store when the video file is replaced
    /// at the same path, so the player reloads it.
    let revision: Int
    /// Whether the video loops. A Live Photo's paired
    /// video plays once and holds its last frame.
    var loops = true
    /// Bumped to replay a non-looping video from its
    /// start (the wallpaper was long-pressed).
    var replayToken = 0
    /// Called on the main thread when the first frame is
    /// ready to show.
    var onFirstFrame: () -> Void = {}

    func makeUIView(context: Context) -> WallpaperPlayerView {
        let view = WallpaperPlayerView()
        context.coordinator.attach(to: view, url: url, isPlaying: isPlaying, revision: revision, loops: loops, replayToken: replayToken, onFirstFrame: onFirstFrame)
        return view
    }

    func updateUIView(_ view: WallpaperPlayerView, context: Context) {
        context.coordinator.update(url: url, isPlaying: isPlaying, revision: revision, loops: loops, replayToken: replayToken, onFirstFrame: onFirstFrame)
    }

    static func dismantleUIView(_ view: WallpaperPlayerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        /// One playing (or pre-rolling) video: its player,
        /// looper when it loops, and layer, with the
        /// readiness of its first frame. The coordinator
        /// holds at most two: the one on screen and the
        /// one pre-rolling to replace it.
        private final class PlayerSlot {
            let player: AVPlayer
            let looper: AVPlayerLooper?
            let layer: AVPlayerLayer
            var itemObservation: NSKeyValueObservation?
            var layerObservation: NSKeyValueObservation?
            var endObservation: NSObjectProtocol?
            var isItemReady = false
            var isLayerReady = false
            var didReportFirstFrame = false
            /// A non-looping video that played to its end
            /// and is holding its last frame.
            var didFinish = false

            init(player: AVPlayer, looper: AVPlayerLooper?, layer: AVPlayerLayer) {
                self.player = player
                self.looper = looper
                self.layer = layer
            }

            func tearDown() {
                itemObservation?.invalidate()
                layerObservation?.invalidate()
                itemObservation = nil
                layerObservation = nil
                if let endObservation {
                    NotificationCenter.default.removeObserver(endObservation)
                }
                endObservation = nil
                player.pause()
                if let queuePlayer = player as? AVQueuePlayer {
                    queuePlayer.removeAllItems()
                }
                layer.player = nil
                layer.removeFromSuperlayer()
            }
        }

        private weak var view: WallpaperPlayerView?
        /// The slot on screen. Nil until the first load.
        private var current: PlayerSlot?
        /// A replacement pre-rolling beside `current`,
        /// swapped in on its first frame. Nil when no
        /// replacement is pending.
        private var incoming: PlayerSlot?
        private var url: URL?
        private var revision = -1
        private var onFirstFrame: (() -> Void)?

        /// Whether SwiftUI wants playback (Home Screen
        /// showing and uncovered, scene active; or the
        /// preview's play toggle on).
        private var wantsPlayback = false
        /// Whether this view sits in the key window.
        private var isInKeyWindow = true
        /// Whether the loaded video loops, and the last
        /// replay token acted on.
        private var loops = true
        private var replayToken = 0

        private var windowObservers: [NSObjectProtocol] = []

        func attach(to view: WallpaperPlayerView, url: URL, isPlaying: Bool, revision: Int, loops: Bool, replayToken: Int, onFirstFrame: @escaping () -> Void) {
            self.view = view
            // Clear, so the poster under this view shows
            // until the first frame lands; the player
            // layers themselves are opaque.
            view.isOpaque = false
            view.backgroundColor = .clear
            registerWindowNotifications()
            update(url: url, isPlaying: isPlaying, revision: revision, loops: loops, replayToken: replayToken, onFirstFrame: onFirstFrame)
        }

        func update(url: URL, isPlaying: Bool, revision: Int, loops: Bool, replayToken: Int, onFirstFrame: @escaping () -> Void) {
            self.onFirstFrame = onFirstFrame
            let wasWantsPlayback = wantsPlayback
            wantsPlayback = isPlaying
            // Only a new video (another file, the file
            // replaced at the same path, or looping
            // turned on or off) loads anything. Every
            // other update — a cover change above all —
            // just re-applies playback to the player
            // already on screen, whose layer kept its
            // last frame while paused.
            if url != self.url || revision != self.revision || loops != self.loops {
                self.url = url
                self.revision = revision
                self.loops = loops
                load(url)
            }
            // A Live Photo replays when the desktop comes
            // back into view (playback wanted again after
            // being covered, searched over, or inactive),
            // and from its start on a long press, which
            // bumps the token while playback stays wanted.
            if replayToken != self.replayToken {
                self.replayToken = replayToken
                replay(force: true)
            } else if isPlaying, !wasWantsPlayback {
                replay(force: false)
            }
            refreshCoverage()
            applyPlayback()
        }

        func detach() {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers = []
            current?.tearDown()
            incoming?.tearDown()
            current = nil
            incoming = nil
            url = nil
            onFirstFrame = nil
        }

        /// Pre-rolls `url` on a fresh layer above the one
        /// on screen. The playing video is untouched
        /// until the new one's first frame is ready; then
        /// the new layer fades in over it and the old
        /// slot is torn down — one transition, no poster
        /// or black in between. With nothing on screen
        /// yet, the new layer fades in over the poster.
        private func load(_ url: URL) {
            guard let view else {
                return
            }
            // A replacement already pre-rolling is stale
            // the moment a newer one is asked for.
            incoming?.tearDown()
            incoming = nil

            let item = AVPlayerItem(url: url)
            // The saved resolution and frame rate caps
            // bind at playback too, not only at transcode
            // time: decode no more picture than the cap,
            // and hold a file that exceeds the caps (a
            // kept original) to them with a composition.
            item.preferredMaximumResolution = WallpaperVideo.playbackMaxResolution(for: item.asset)
            if let composition = WallpaperVideo.playbackComposition(for: item.asset) {
                item.videoComposition = composition
            }
            let player: AVPlayer
            let looper: AVPlayerLooper?
            if loops {
                let queuePlayer = AVQueuePlayer()
                queuePlayer.actionAtItemEnd = .none
                looper = AVPlayerLooper(player: queuePlayer, templateItem: item)
                player = queuePlayer
            } else {
                // A Live Photo plays once and holds its
                // last frame: the player pauses at the
                // end with the frame still on its layer.
                let singlePlayer = AVPlayer(playerItem: item)
                singlePlayer.actionAtItemEnd = .pause
                looper = nil
                player = singlePlayer
            }
            player.isMuted = true
            // A wallpaper never waits for a stall to
            // recover on its own schedule; the looper
            // keeps the next pass queued.
            player.automaticallyWaitsToMinimizeStalling = false

            let layer = AVPlayerLayer(player: player)
            layer.frame = view.bounds
            layer.videoGravity = .resizeAspectFill
            layer.isOpaque = true
            layer.opacity = 0
            view.layer.addSublayer(layer)

            let slot = PlayerSlot(player: player, looper: looper, layer: layer)
            incoming = slot

            if !loops {
                slot.endObservation = NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.didPlayToEndTimeNotification,
                    object: item,
                    queue: .main
                ) { [weak slot] _ in
                    slot?.didFinish = true
                    slot?.player.pause()
                }
            }

            // A new player starts at the beginning:
            // playback is independent, with no saved
            // position to seek to. A player already on
            // screen is never rebuilt on a cover change,
            // so resuming needs no seek either — it
            // continues from where it paused.

            // The looper plays copies of the template, so
            // readiness is read from the item it put in
            // front; the layer reporting a frame ready
            // for display is the other half of "first
            // frame".
            if let currentItem = player.currentItem {
                slot.itemObservation = currentItem.observe(\.status, options: [.initial, .new]) { [weak self, weak slot] observedItem, _ in
                    guard observedItem.status == .readyToPlay else {
                        return
                    }
                    DispatchQueue.main.async {
                        slot?.isItemReady = true
                        if let slot {
                            self?.slotBecameReady(slot)
                        }
                    }
                }
            } else {
                // No item to watch: the layer's word is
                // enough, since a frame ready for display
                // means its item was ready to play.
                slot.isItemReady = true
            }
            slot.layerObservation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak slot] observedLayer, _ in
                guard observedLayer.isReadyForDisplay else {
                    return
                }
                DispatchQueue.main.async {
                    slot?.isLayerReady = true
                    if let slot {
                        self?.slotBecameReady(slot)
                    }
                }
            }
            applyPlayback()
        }

        /// A slot's first frame is ready. If it's the
        /// pre-rolling replacement, fade it in over
        /// whatever is on screen (the old video, or the
        /// poster on first load) and make it current;
        /// the poster is told it can go once the fade
        /// lands.
        private func slotBecameReady(_ slot: PlayerSlot) {
            guard slot.isItemReady, slot.isLayerReady, slot === incoming else {
                return
            }
            incoming = nil
            let replaced = current
            current = slot
            slot.layerObservation?.invalidate()
            slot.layerObservation = nil
            slot.itemObservation?.invalidate()
            slot.itemObservation = nil
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.25)
            CATransaction.setCompletionBlock { [weak self, weak slot] in
                replaced?.tearDown()
                guard let self, let slot, slot === self.current, !slot.didReportFirstFrame else {
                    return
                }
                slot.didReportFirstFrame = true
                self.onFirstFrame?()
            }
            slot.layer.opacity = 1
            CATransaction.commit()
            applyPlayback()
        }

        /// Starts a non-looping video over: from its
        /// still frame when it had finished, or from
        /// wherever it is when forced (a long press).
        /// A looping video has nothing to replay.
        private func replay(force: Bool) {
            guard !loops else {
                return
            }
            for slot in [current, incoming].compactMap({ $0 }) {
                guard force || slot.didFinish else {
                    continue
                }
                slot.didFinish = false
                slot.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    self?.applyPlayback()
                }
            }
            applyPlayback()
        }

        private func applyPlayback() {
            // Independent playback, mutual pause
            // only: the player stays alive in its
            // slot across cover changes, paused
            // while guest windows cover the desktop,
            // and resumes from its own paused
            // position. No seek, no shared state. A
            // finished Live Photo stays on its still
            // frame until a replay.
            // The coordinator only ever runs on the main
            // thread (representable lifecycle, main-queue
            // observers), where the monitor lives.
            let isCovered = MainActor.assumeIsolated { WallpaperCoverageMonitor.shared.isCovered }
            let shouldPlay = wantsPlayback && !isCovered && isInKeyWindow
            for slot in [current, incoming].compactMap({ $0 }) {
                if shouldPlay, !slot.didFinish {
                    slot.player.play()
                } else {
                    slot.player.pause()
                }
            }
        }

        // MARK: - Coverage

        /// Re-reads whether guest windows cover the
        /// desktop and whether this view's window is
        /// key, pausing or resuming to match. The
        /// coverage monitor refreshes on window and
        /// scene changes and a slow poll of its own;
        /// this only re-applies its verdict.
        private func refreshCoverage() {
            MainActor.assumeIsolated { WallpaperCoverageMonitor.shared.refresh() }
            if let window = view?.window {
                isInKeyWindow = !window.isHidden && window.isKeyWindow
            } else {
                isInKeyWindow = false
            }
            applyPlayback()
        }

        private func registerWindowNotifications() {
            let center = NotificationCenter.default
            for name in [UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification, UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeHiddenNotification] {
                let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.refreshCoverage()
                }
                windowObservers.append(observer)
            }
            let coverageObserver = center.addObserver(forName: .wallpaperCoverageDidChange, object: nil, queue: .main) { [weak self] _ in
                self?.applyPlayback()
            }
            windowObservers.append(coverageObserver)
        }
    }
}

/// A view hosting the player layers, so the video
/// fills it with no layout of its own beyond keeping
/// its sublayers at its bounds. A plain container
/// layer, not a player layer: a replacement video
/// pre-rolls on its own layer above the playing one.
final class WallpaperPlayerView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        for sublayer in layer.sublayers ?? [] {
            sublayer.frame = bounds
        }
    }
}

extension Notification.Name {
    /// WallpaperCoverageMonitor's covered verdict
    /// flipped; posted on the main queue.
    static let wallpaperCoverageDidChange = Notification.Name("ZCWallpaperCoverageDidChange")
    /// A virtual guest window was added, removed, or
    /// raised (LCVirtualWindowsChangedNotification,
    /// posted by VirtualWindowsHostView).
    static let virtualWindowsDidChange = Notification.Name("LCVirtualWindowsChangedNotification")
}

/// How much of the Home Screen's window guest
/// windows cover, and whether that is most of it:
/// the signal the video and tendies wallpapers
/// pause by, and edit mode's jiggle rests by.
/// Coverage is the union of every visible guest
/// window — virtual windows in the window host
/// (a split screen's two halves together cover
/// what neither covers alone) and native-window
/// guests in their own scenes on the same screen —
/// against the desktop window. It pauses at 80%
/// covered and resumes at 50%, so dragging a
/// window across the boundary doesn't flap
/// playback. Refresh is event-driven (window,
/// scene, and virtual-window changes) with a slow
/// two-second poll behind it for window drags
/// settling, which post nothing.
@MainActor
@Observable
final class WallpaperCoverageMonitor {
    static let shared = WallpaperCoverageMonitor()

    /// Whether guest windows cover most of the
    /// desktop (80% to cover, 50% to uncover).
    private(set) var isCovered = false

    /// The covered share the last refresh measured,
    /// for readers that gate on the desktop being
    /// visible at all (the snapshot capture).
    private(set) var lastShare = 0.0

    /// A cover verdict waiting out its sustain time
    /// (2.0.0.33): guest windows churning through
    /// rotations flipped coverage 46%↔100% every few
    /// seconds, pausing and resuming the wallpaper
    /// video each time. A verdict must hold for
    /// `sustain` before it flips playback.
    @ObservationIgnored private var pendingCovered: Bool?
    @ObservationIgnored private var pendingSince: Date?
    @ObservationIgnored private var sustainWork: DispatchWorkItem?
    private static let sustain: TimeInterval = 1.2

    /// Coverage recomputes run this process, and
    /// probe reports the same-window dedup turned
    /// away (2.0.0.73 heat sampler counters).
    private(set) var refreshCount = 0
    private(set) var skippedRegisterCount = 0

    /// The desktop window coverage is measured
    /// against, registered by the wallpaper views
    /// that live in it.
    @ObservationIgnored private weak var referenceWindow: UIWindow?
    /// How many wallpaper consumers are on screen;
    /// the slow poll runs only while one is.
    @ObservationIgnored private var consumerCount = 0
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {}

    /// A wallpaper consumer appeared in `window`
    /// (nil until its view lands in one; register
    /// reports the window then).
    func retain(window: UIWindow?) {
        consumerCount += 1
        if let window {
            referenceWindow = window
        }
        guard consumerCount == 1 else {
            refresh()
            return
        }
        registerObservers()
        // 10s, not 5s (2.0.0.65 heat pass; 5s since
        // the 2.0.0.21 power audit): the poll only
        // catches what events miss (a dragged window
        // settling), and events cover the rest, so a
        // slower cadence costs nothing visible and
        // wakes the run loop less.
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            // While the app isn't active the scene gate
            // pauses playback anyway. The timer runs on
            // the main run loop, so the main actor holds.
            MainActor.assumeIsolated {
                guard let self, UIApplication.shared.applicationState == .active else {
                    return
                }
                self.refresh()
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        refresh()
    }

    /// A wallpaper consumer went away.
    func release() {
        consumerCount = max(0, consumerCount - 1)
        guard consumerCount == 0 else {
            return
        }
        pollTimer?.invalidate()
        pollTimer = nil
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
    }

    /// The window a wallpaper consumer lives in,
    /// reported when its view lands in one. The
    /// probe reports on every SwiftUI update of
    /// the wallpaper view, not only when it moves
    /// windows (2.0.0.73): a search pull re-renders
    /// the wallpaper per frame, and each report
    /// used to recompute coverage — scene and
    /// window enumeration, rect unions — per
    /// frame. The same window changes nothing the
    /// window/scene observers and the slow poll
    /// don't already recompute, so it skips.
    func register(window: UIWindow) {
        if window === referenceWindow {
            skippedRegisterCount += 1
            return
        }
        referenceWindow = window
        refresh()
    }

    /// Recomputes coverage and flips `isCovered`
    /// across its thresholds, logging and posting
    /// the flip. Cheap enough to call on any
    /// window change; the verdict only moves at
    /// the thresholds.
    func refresh() {
        refreshCount += 1
        guard let reference = referenceWindow, reference.windowScene != nil else {
            return
        }
        let ownBounds = reference.bounds
        guard ownBounds.width > 0, ownBounds.height > 0 else {
            return
        }
        var rects: [CGRect] = []
        // Virtual windows: the window host's guest
        // subviews, all of them — their union is
        // what covers the desktop. Nearly invisible
        // windows (a stashed window's sliver, a fade
        // at its end) don't count.
        if MultitaskDockManager.hasWindows {
            let host = MultitaskDockManager.shared.windowHostingView
            for guestView in host.subviews where !guestView.isHidden && guestView.alpha > 0.05 {
                guard guestViewController(of: guestView) != nil else {
                    continue
                }
                rects.append(guestView.convert(guestView.bounds, to: reference))
            }
        }
        // Native-window guests live in their own
        // scenes, foreground-active beside the
        // desktop's scene, each with its own key
        // window; their windows cover the desktop
        // by their frames on the shared screen.
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene !== reference.windowScene,
                  windowScene.activationState == .foregroundActive,
                  windowScene.screen == reference.screen else {
                continue
            }
            for window in windowScene.windows where !window.isHidden && window.alpha > 0.05 {
                rects.append(reference.convert(window.frame, from: windowScene.coordinateSpace))
            }
        }
        let share = Self.coveredShare(of: ownBounds, by: rects)
        lastShare = share
        let desired: Bool
        if share >= 0.8 {
            desired = true
        } else if share <= 0.5 {
            desired = false
        } else {
            desired = isCovered
        }
        guard desired != isCovered else {
            pendingCovered = nil
            pendingSince = nil
            sustainWork?.cancel()
            sustainWork = nil
            return
        }
        // The verdict must hold before it flips playback
        // (2.0.0.33): window churn during guest
        // rotations crossed both thresholds every few
        // seconds, and each flip restarted the wallpaper
        // video. A one-shot re-check lands the flip
        // promptly once the share settles.
        let now = Date.now
        if pendingCovered != desired {
            pendingCovered = desired
            pendingSince = now
            sustainWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            sustainWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sustain, execute: work)
            return
        }
        guard let since = pendingSince, now.timeIntervalSince(since) >= Self.sustain else {
            return
        }
        pendingCovered = nil
        pendingSince = nil
        sustainWork?.cancel()
        sustainWork = nil
        isCovered = desired
        ZCSideStoreSupport.log("wallpaper coverage \(Int((share * 100).rounded()))% -> \(isCovered ? "pause" : "resume")")
        NotificationCenter.default.post(name: .wallpaperCoverageDidChange, object: self)
    }

    /// The share of `bounds` the rects cover
    /// between them, by coordinate compression:
    /// every cell the rect edges cut is wholly in
    /// or out of each rect, so testing its center
    /// settles it.
    private static func coveredShare(of bounds: CGRect, by rects: [CGRect]) -> Double {
        let clipped = rects
            .map { $0.intersection(bounds) }
            .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !clipped.isEmpty else {
            return 0
        }
        var xs = Set<CGFloat>()
        var ys = Set<CGFloat>()
        for rect in clipped {
            xs.insert(rect.minX)
            xs.insert(rect.maxX)
            ys.insert(rect.minY)
            ys.insert(rect.maxY)
        }
        let sortedX = xs.sorted()
        let sortedY = ys.sorted()
        var covered: CGFloat = 0
        for xIndex in 0..<(sortedX.count - 1) {
            for yIndex in 0..<(sortedY.count - 1) {
                let cell = CGRect(
                    x: sortedX[xIndex],
                    y: sortedY[yIndex],
                    width: sortedX[xIndex + 1] - sortedX[xIndex],
                    height: sortedY[yIndex + 1] - sortedY[yIndex]
                )
                let center = CGPoint(x: cell.midX, y: cell.midY)
                if clipped.contains(where: { $0.contains(center) }) {
                    covered += cell.width * cell.height
                }
            }
        }
        return Double(covered / (bounds.width * bounds.height))
    }

    /// The guest view controller a window-host
    /// subview belongs to, when it is one: a guest
    /// window is one whose view controller is a
    /// DecoratedAppSceneViewController, found by
    /// walking the responder chain. The split
    /// divider and other host furniture answer nil.
    private func guestViewController(of view: UIView) -> DecoratedAppSceneViewController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let guest = current as? DecoratedAppSceneViewController {
                return guest
            }
            responder = current.next
        }
        return nil
    }

    private func registerObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIWindow.didBecomeKeyNotification,
            UIWindow.didResignKeyNotification,
            UIWindow.didBecomeVisibleNotification,
            UIWindow.didBecomeHiddenNotification,
            UIScene.didActivateNotification,
            UIScene.willDeactivateNotification,
            UIScene.didEnterBackgroundNotification,
            UIScene.willEnterForegroundNotification,
            UIScene.didDisconnectNotification,
            UIScene.willConnectNotification,
            .virtualWindowsDidChange,
        ]
        for name in names {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
            observers.append(observer)
        }
    }
}
