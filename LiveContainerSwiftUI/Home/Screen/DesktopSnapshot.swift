//
//  DesktopSnapshot.swift
//  LiveContainerSwiftUI
//
//  The desktop as it was left, saved before a classic guest
//  swap so the covers on both sides of the process change show
//  the desktop itself instead of bare wallpaper (2.0.0.10).
//  The pre-launch cover, the host return cover and the guest's
//  departure cover all read it; each checks the saved size
//  against its scene and falls back to the wallpaper when the
//  snapshot was taken at another size.
//

import UIKit

@MainActor
enum DesktopSnapshot {
    private static var lastCaptureAt: Date = .distantPast
    /// What the last saved snapshot shows (2.0.0.65
    /// heat pass): a non-forced capture with the
    /// same page, wallpaper, size and orientation
    /// would render the identical desktop, so it
    /// skips the full-screen render and PNG encode.
    private static var lastSavedKey: String?
    /// When the last saved snapshot rendered, for
    /// the forced-capture dedup window below.
    private static var lastSavedAt: Date = .distantPast
    /// When a probe last came back black: black
    /// renders cluster around scene transitions,
    /// so non-forced captures rest a while after
    /// one instead of re-rendering into the same
    /// transition (2.0.0.73 heat pass).
    private static var lastBlackAt: Date = .distantPast
    private static var frameWaiters: Set<FrameWaiter> = []

    /// Full renders taken this process (2.0.0.64
    /// heat sampler's wake counter).
    private(set) static var captureCount = 0
    /// Renders the probe turned away as black
    /// before the full render (2.0.0.73).
    private(set) static var blackCount = 0
    /// Captures skipped without rendering: the
    /// dedup key, the forced window, and the
    /// black backoff (2.0.0.73).
    private(set) static var skippedCount = 0

    /// Whether the desktop is mid-gesture (paging, a
    /// search pull, scrubbing): a capture then would
    /// render a moving desktop and hitch the gesture
    /// (2.0.0.33). The model sets it from its scroll
    /// phase; captures defer until it clears.
    static var desktopBusy = false

    /// The one deferred capture waiting for an idle
    /// desktop, coalesced so churn schedules one retry,
    /// not a queue.
    private static var idleRetry: (page: Int?, wallpaperID: String?, force: Bool, attempts: Int)?

    /// Saves the main window as it stands. Only the main
    /// window renders, so the floating button's window and any
    /// cover standing over the desktop stay out of the picture.
    /// Captures closer than eight seconds apart collapse into
    /// one, so layout churn doesn't keep re-rendering it
    /// (2.0.0.21 power audit: a full-screen render plus PNG
    /// encode is the desktop's priciest idle-adjacent work;
    /// forced captures before a swap keep a three-second
    /// floor). A capture never renders while the desktop is
    /// paging or covered by guest windows (2.0.0.33): the
    /// render is the priciest main-thread work the desktop
    /// does, a covered desktop renders black anyway, and
    /// both used to fire every couple of seconds through
    /// guest runs and page swipes, dropping frames.
    /// Drops the saved snapshot (2.0.0.83): called
    /// when the wallpaper changes, so no cover can
    /// flash the previous wallpaper while a fresh
    /// capture is still pending. The next cold
    /// start's cover falls back to the current
    /// wallpaper picture until a new snapshot lands.
    static func invalidate() {
        lastSavedKey = nil
        lastSavedAt = .distantPast
        lastCaptureAt = .distantPast
        guard let groupID = LCSharedUtils.appGroupID() as String?,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return
        }
        for base in ["DesktopSnapshot", "DesktopSnapshotLandscape"] {
            try? FileManager.default.removeItem(at: groupURL.appending(path: "\(base).png"))
            try? FileManager.default.removeItem(at: groupURL.appending(path: "\(base).json"))
        }
        LCUtils.zcLog("[ZC] desktop snapshot invalidated (wallpaper changed)")
    }

    /// Drops a snapshot saved before the current
    /// wallpaper was written (2.0.0.83) — one left
    /// by an older build, or by a capture the dedup
    /// key wrongly skipped. It shows the previous
    /// wallpaper, and a cold start covered by it
    /// flashes that wallpaper before the desktop
    /// lands.
    static func invalidateIfStaleThanWallpaper() {
        guard let groupID = LCSharedUtils.appGroupID() as String?,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return
        }
        let wallpaperAt = WallpaperFile.wallpaperModifiedAt
        for base in ["DesktopSnapshot", "DesktopSnapshotLandscape"] {
            let metadataURL = groupURL.appending(path: "\(base).json")
            guard let data = try? Data(contentsOf: metadataURL),
                  let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let savedAt = metadata["timestamp"] as? Double else {
                continue
            }
            let stale: Bool
            if let wallpaperAt {
                stale = savedAt < wallpaperAt.timeIntervalSince1970
            } else {
                // No custom wallpaper now; a snapshot
                // keyed to one shows the old custom
                // wallpaper over the halo.
                stale = (metadata["wallpaperID"] as? String ?? "").hasPrefix("custom")
            }
            if stale {
                try? FileManager.default.removeItem(at: groupURL.appending(path: "\(base).png"))
                try? FileManager.default.removeItem(at: metadataURL)
                lastSavedKey = nil
                LCUtils.zcLog("[ZC] desktop snapshot dropped: older than current wallpaper")
            }
        }
    }

    static func capture(page: Int?, wallpaperID: String?, force: Bool = false) {
        if desktopBusy || WallpaperCoverageMonitor.shared.lastShare >= 0.5 {
            deferCapture(page: page, wallpaperID: wallpaperID, force: force)
            return
        }
        let now = Date.now
        guard now.timeIntervalSince(lastCaptureAt) > (force ? 3 : 8) else { return }
        guard let window = MainWindow.window, window.bounds.width > 0, window.bounds.height > 0 else { return }
        // Nil means "whatever wallpaper is current"
        // (2.0.0.83): the fingerprint, never a
        // constant, so a wallpaper change re-captures
        // instead of deduping against the previous
        // wallpaper's snapshot.
        let effectiveWallpaperID = wallpaperID ?? WallpaperFile.snapshotFingerprint
        let captureKey = "\(page ?? 0)|\(effectiveWallpaperID)|\(Int(window.bounds.width))x\(Int(window.bounds.height))|\(window.windowScene?.interfaceOrientation.rawValue ?? 0)"
        if captureKey == lastSavedKey {
            // A non-forced capture of the desktop the
            // saved snapshot already shows renders
            // the identical picture (2.0.0.65). A
            // forced one does too when the save is
            // seconds old (2.0.0.73): resign-active
            // fires for banners and guest switches
            // alike, and the device log showed forced
            // saves of one page 3–9 seconds apart,
            // each a full render and PNG encode of
            // an unchanged desktop. Past the window
            // a forced capture renders as before, so
            // badges and the widget's ring never sit
            // more than the window behind.
            if !force || now.timeIntervalSince(lastSavedAt) < 20 {
                skippedCount += 1
                return
            }
        }
        // Black backoff (2.0.0.73): after a black
        // probe, non-forced captures rest 30
        // seconds. Forced captures still probe —
        // the probe is the cheap part — so a
        // departure into a settled desktop saves.
        if !force, now.timeIntervalSince(lastBlackAt) < 30 {
            skippedCount += 1
            return
        }
        lastCaptureAt = now
        let bounds = window.bounds
        // A capture taken after the scene left the render
        // server comes back black (2.0.0.32): the .31
        // background capture overwrote the good snapshot
        // with a black frame, and every cold start's cover
        // showed it. A near-uniform black render never
        // replaces a saved snapshot. The verdict now
        // comes from a thumbnail probe first (2.0.0.73):
        // on the .72 device log 14 of 29 renders were
        // black, each paying the full-screen render —
        // the desktop's priciest main-thread work —
        // for a picture thrown away. The probe renders
        // the same hierarchy at 1/24 scale, a few
        // percent of the pixels, and the same 4x4
        // average decides; only a passing probe pays
        // the full render.
        if isNearBlack(probeRender(of: window, bounds: bounds)) {
            blackCount += 1
            lastBlackAt = now
            LCUtils.zcLog("[ZC] desktop snapshot skipped: render is black")
            return
        }
        captureCount += 1
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.traitCollection.displayScale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            // Committed first (2.0.0.27): without the
            // update pass the capture could catch layers
            // whose icon artwork hadn't landed yet.
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        if isNearBlack(image) {
            blackCount += 1
            lastBlackAt = now
            LCUtils.zcLog("[ZC] desktop snapshot skipped: render is black")
            return
        }
        guard let groupID = LCSharedUtils.appGroupID() as String?,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return
        }
        let metadata: [String: Any] = [
            "width": bounds.width,
            "height": bounds.height,
            "scale": format.scale,
            "orientation": window.windowScene?.interfaceOrientation.rawValue ?? 0,
            "page": page ?? 0,
            "wallpaperID": effectiveWallpaperID,
            "timestamp": now.timeIntervalSince1970,
        ]
        // One file per orientation (2.0.0.31): a single file
        // meant a landscape capture (rotation churn while a
        // guest ran) evicted the portrait one, and the next
        // portrait cold start rejected the snapshot on aspect
        // and fell back past the desktop. Portrait keeps the
        // legacy name the guest covers already read.
        let landscape = bounds.width > bounds.height
        let imageName = landscape ? "DesktopSnapshotLandscape.png" : "DesktopSnapshot.png"
        let metadataName = landscape ? "DesktopSnapshotLandscape.json" : "DesktopSnapshot.json"
        // The PNG encode and writes leave the main thread
        // (2.0.0.33): encoding a full-screen image there
        // was a visible hitch after every page swipe.
        let pageForLog = page ?? 0
        Task.detached(priority: .utility) {
            guard let png = image.pngData() else { return }
            do {
                try png.write(to: groupURL.appending(path: imageName, directoryHint: .notDirectory), options: .atomic)
                let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
                try metadataData.write(to: groupURL.appending(path: metadataName, directoryHint: .notDirectory), options: .atomic)
                await MainActor.run {
                    lastSavedKey = captureKey
                    lastSavedAt = now
                }
                LCUtils.zcLog("[ZC] desktop snapshot saved \(Int(bounds.width))x\(Int(bounds.height)) page=\(pageForLog)")
            } catch {
                LCUtils.zcLog("[ZC] desktop snapshot save failed: \(error.localizedDescription)")
            }
        }
    }

    /// Holds a capture until the desktop is idle and
    /// uncovered, retrying briefly; a desktop that stays
    /// busy or covered drops it — the saved snapshot from
    /// the last idle moment is the one worth keeping.
    private static func deferCapture(page: Int?, wallpaperID: String?, force: Bool) {
        if var pending = idleRetry {
            pending.page = page
            pending.wallpaperID = wallpaperID
            pending.force = pending.force || force
            idleRetry = pending
            return
        }
        idleRetry = (page, wallpaperID, force, 0)
        scheduleIdleRetry()
    }

    private static func scheduleIdleRetry() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard var pending = idleRetry else { return }
            if desktopBusy || WallpaperCoverageMonitor.shared.lastShare >= 0.5 {
                pending.attempts += 1
                if pending.attempts >= 8 {
                    idleRetry = nil
                    LCUtils.zcLog("[ZC] desktop snapshot deferred: desktop stayed busy or covered, dropped")
                    return
                }
                idleRetry = pending
                scheduleIdleRetry()
                return
            }
            idleRetry = nil
            capture(page: pending.page, wallpaperID: pending.wallpaperID, force: pending.force)
        }
    }

    /// The window rendered at 1/24 scale, for the
    /// black verdict before the full render
    /// (2.0.0.73): the hierarchy is traversed and
    /// committed the same way, but a few percent
    /// of the pixels rasterize, and the 4x4
    /// average `isNearBlack` takes of it is the
    /// same average it took of the full render.
    private static func probeRender(of window: UIWindow, bounds: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let probeSize = CGSize(
            width: max(bounds.width / 24, 4),
            height: max(bounds.height / 24, 4)
        )
        return UIGraphicsImageRenderer(size: probeSize, format: format).image { context in
            context.cgContext.scaleBy(x: probeSize.width / bounds.width, y: probeSize.height / bounds.height)
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
    }

    /// Whether a render came back essentially black: the
    /// average of a 4x4 downscale under 2% luminance. A real
    /// desktop, even a dark one, carries icons and text far
    /// above that.
    private static func isNearBlack(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        var pixels = [UInt8](repeating: 0, count: 4 * 4 * 4)
        guard let context = CGContext(
            data: &pixels, width: 4, height: 4, bitsPerComponent: 8,
            bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        var total = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            total += Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])
        }
        return total < 4 * 4 * 3 * 5
    }

    /// Runs `completion` after `count` display-link beats on
    /// the main run loop: frames the desktop has actually
    /// presented, where a runloop turn only promises a commit.
    static func afterPresentedFrames(_ count: Int, completion: @escaping @MainActor () -> Void) {
        let waiter = FrameWaiter(remaining: count) {
            completion()
        }
        frameWaiters.insert(waiter)
        waiter.start { frameWaiters.remove(waiter) }
    }

    @MainActor
    private final class FrameWaiter: NSObject {
        private var remaining: Int
        private let completion: @MainActor () -> Void
        private var onFinish: (() -> Void)?
        private var link: CADisplayLink?

        init(remaining: Int, completion: @escaping @MainActor () -> Void) {
            self.remaining = remaining
            self.completion = completion
        }

        func start(onFinish: @escaping () -> Void) {
            self.onFinish = onFinish
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        @objc private func tick() {
            remaining -= 1
            guard remaining <= 0 else { return }
            link?.invalidate()
            link = nil
            onFinish?()
            onFinish = nil
            completion()
        }
    }
}
