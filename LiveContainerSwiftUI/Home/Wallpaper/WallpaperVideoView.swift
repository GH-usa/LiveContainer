//
//  WallpaperVideoView.swift
//  LiveContainerSwiftUI
//
//  A muted, looping video filling its frame, for the
//  Home Screen's wallpaper and its settings preview.
//  The player layer stays invisible until its first
//  frame is ready, so the poster under it shows instead
//  of a black flash; once that frame is ready the
//  poster is told it can go. A replacement video is
//  pre-rolled on a second layer beside the playing one
//  and swapped in on its first frame, so changing the
//  video never drops back to the poster (or black) in
//  between. Playback pauses the moment the video can't
//  be seen: `isPlaying` turning false (the Home Screen
//  covered by a screen, the preview toggled off, the
//  scene inactive), a guest window covering most of
//  it, or its window stopping being the key one.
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
    /// Called on the main thread when the first frame is
    /// ready to show.
    var onFirstFrame: () -> Void = {}

    func makeUIView(context: Context) -> WallpaperPlayerView {
        let view = WallpaperPlayerView()
        context.coordinator.attach(to: view, url: url, isPlaying: isPlaying, revision: revision, onFirstFrame: onFirstFrame)
        return view
    }

    func updateUIView(_ view: WallpaperPlayerView, context: Context) {
        context.coordinator.update(url: url, isPlaying: isPlaying, revision: revision, onFirstFrame: onFirstFrame)
    }

    static func dismantleUIView(_ view: WallpaperPlayerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        /// One playing (or pre-rolling) video: its player,
        /// looper, and layer, with the readiness of its
        /// first frame. The coordinator holds at most two:
        /// the one on screen and the one pre-rolling to
        /// replace it.
        private final class PlayerSlot {
            let player: AVQueuePlayer
            let looper: AVPlayerLooper
            let layer: AVPlayerLayer
            var itemObservation: NSKeyValueObservation?
            var layerObservation: NSKeyValueObservation?
            var isItemReady = false
            var isLayerReady = false
            var didReportFirstFrame = false

            init(player: AVQueuePlayer, looper: AVPlayerLooper, layer: AVPlayerLayer) {
                self.player = player
                self.looper = looper
                self.layer = layer
            }

            func tearDown() {
                itemObservation?.invalidate()
                layerObservation?.invalidate()
                itemObservation = nil
                layerObservation = nil
                player.pause()
                player.removeAllItems()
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
        /// Whether a guest window covers most of this view.
        private var isGuestCovering = false
        /// Whether this view sits in the key window.
        private var isInKeyWindow = true

        private var coverageTimer: Timer?
        private var windowObservers: [NSObjectProtocol] = []

        func attach(to view: WallpaperPlayerView, url: URL, isPlaying: Bool, revision: Int, onFirstFrame: @escaping () -> Void) {
            self.view = view
            // Clear, so the poster under this view shows
            // until the first frame lands; the player
            // layers themselves are opaque.
            view.isOpaque = false
            view.backgroundColor = .clear
            registerWindowNotifications()
            startCoveragePolling()
            update(url: url, isPlaying: isPlaying, revision: revision, onFirstFrame: onFirstFrame)
        }

        func update(url: URL, isPlaying: Bool, revision: Int, onFirstFrame: @escaping () -> Void) {
            self.onFirstFrame = onFirstFrame
            wantsPlayback = isPlaying
            // Only a new video (another file, or the file
            // replaced at the same path) loads anything.
            // Every other update — a cover change above
            // all — just re-applies playback to the
            // player already on screen, whose layer kept
            // its last frame while paused.
            if url != self.url || revision != self.revision {
                self.url = url
                self.revision = revision
                load(url)
            }
            refreshCoverage()
            applyPlayback()
        }

        func detach() {
            coverageTimer?.invalidate()
            coverageTimer = nil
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
            // Never decode more picture than the screen
            // can show.
            item.preferredMaximumResolution = UIScreen.main.nativeBounds.size
            let player = AVQueuePlayer()
            player.isMuted = true
            player.actionAtItemEnd = .none
            // A wallpaper never waits for a stall to
            // recover on its own schedule; the looper
            // keeps the next pass queued.
            player.automaticallyWaitsToMinimizeStalling = false
            let looper = AVPlayerLooper(player: player, templateItem: item)

            let layer = AVPlayerLayer(player: player)
            layer.frame = view.bounds
            layer.videoGravity = .resizeAspectFill
            layer.isOpaque = true
            layer.opacity = 0
            view.layer.addSublayer(layer)

            let slot = PlayerSlot(player: player, looper: looper, layer: layer)
            incoming = slot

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

        private func applyPlayback() {
            // Independent playback, mutual pause
            // only: the player stays alive in its
            // slot across cover changes, paused
            // while a guest covers it, and resumes
            // from its own paused position. No seek,
            // no shared state.
            let shouldPlay = wantsPlayback && !isGuestCovering && isInKeyWindow
            if shouldPlay {
                current?.player.play()
                incoming?.player.play()
            } else {
                current?.player.pause()
                incoming?.player.pause()
            }
        }

        // MARK: - Coverage

        /// Re-reads whether a guest window covers this
        /// view and whether its window is key, pausing or
        /// resuming to match. Runs on window changes and
        /// twice a second while attached, since a guest
        /// window can come and go without anything in
        /// SwiftUI changing.
        private func refreshCoverage() {
            isGuestCovering = guestCoversView()
            if let window = view?.window {
                isInKeyWindow = !window.isHidden && window.isKeyWindow
            } else {
                isInKeyWindow = false
            }
            applyPlayback()
        }

        /// Whether the frontmost multitask guest window
        /// covers most of this view. The window host's
        /// subviews are read back to front, and the first
        /// visible guest window wins — a guest window is
        /// one whose view controller is a
        /// DecoratedAppSceneViewController, found by
        /// walking the responder chain. A small floating
        /// window leaves wallpaper showing around it, so
        /// only a window covering most of the view
        /// pauses the video.
        private func guestCoversView() -> Bool {
            guard let view, view.window != nil else {
                return false
            }
            let host = MultitaskDockManager.shared.windowHostingView
            for guestView in host.subviews.reversed() {
                guard !guestView.isHidden, guestViewController(of: guestView) != nil else {
                    continue
                }
                let ownFrame = view.convert(view.bounds, to: nil)
                let guestFrame = guestView.convert(guestView.bounds, to: nil)
                let covered = ownFrame.intersection(guestFrame)
                guard !covered.isNull, ownFrame.width > 0, ownFrame.height > 0 else {
                    return false
                }
                let coveredShare = (covered.width * covered.height) / (ownFrame.width * ownFrame.height)
                return coveredShare >= 0.8
            }
            return false
        }

        /// The guest view controller a window-host subview
        /// belongs to, when it is one.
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

        private func startCoveragePolling() {
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                // Paused by SwiftUI anyway (covered, an
                // inactive scene): nothing to re-read until
                // playback is wanted again, which refreshes
                // coverage on its way in.
                guard let self, self.wantsPlayback else {
                    return
                }
                self.refreshCoverage()
            }
            RunLoop.main.add(timer, forMode: .common)
            coverageTimer = timer
        }

        private func registerWindowNotifications() {
            let center = NotificationCenter.default
            for name in [UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification, UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeHiddenNotification] {
                let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.refreshCoverage()
                }
                windowObservers.append(observer)
            }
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
