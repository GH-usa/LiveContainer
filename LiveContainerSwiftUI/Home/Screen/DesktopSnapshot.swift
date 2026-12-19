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
    private static var frameWaiters: Set<FrameWaiter> = []

    /// Saves the main window as it stands. Only the main
    /// window renders, so the floating button's window and any
    /// cover standing over the desktop stay out of the picture.
    /// Captures closer than five seconds apart collapse into
    /// one, so layout churn doesn't keep re-rendering it
    /// (2.0.0.21 power audit: a full-screen render plus PNG
    /// encode is the desktop's priciest idle-adjacent work;
    /// forced captures before a swap are unaffected).
    static func capture(page: Int?, wallpaperID: String?, force: Bool = false) {
        let now = Date.now
        // Forced captures (departures, swaps) still respect
        // a two-second floor (2.0.0.32): resign-active fires
        // for banners and Control Center too, and a
        // full-screen render per banner is a hitch the
        // desktop doesn't need.
        guard now.timeIntervalSince(lastCaptureAt) > (force ? 2 : 5) else { return }
        guard let window = MainWindow.window, window.bounds.width > 0, window.bounds.height > 0 else { return }
        lastCaptureAt = now
        let bounds = window.bounds
        let format = UIGraphicsImageRendererFormat()
        format.scale = window.traitCollection.displayScale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            // Committed first (2.0.0.27): without the
            // update pass the capture could catch layers
            // whose icon artwork hadn't landed yet.
            window.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        // A capture taken after the scene left the render
        // server comes back black (2.0.0.32): the .31
        // background capture overwrote the good snapshot
        // with a black frame, and every cold start's cover
        // showed it. A near-uniform black render never
        // replaces a saved snapshot.
        if isNearBlack(image) {
            LCUtils.zcLog("[ZC] desktop snapshot skipped: render is black")
            return
        }
        guard let png = image.pngData(),
              let groupID = LCSharedUtils.appGroupID() as String?,
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return
        }
        let metadata: [String: Any] = [
            "width": bounds.width,
            "height": bounds.height,
            "scale": format.scale,
            "orientation": window.windowScene?.interfaceOrientation.rawValue ?? 0,
            "page": page ?? 0,
            "wallpaperID": wallpaperID ?? "",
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
        do {
            try png.write(to: groupURL.appending(path: imageName, directoryHint: .notDirectory), options: .atomic)
            let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
            try metadataData.write(to: groupURL.appending(path: metadataName, directoryHint: .notDirectory), options: .atomic)
            LCUtils.zcLog("[ZC] desktop snapshot saved \(Int(bounds.width))x\(Int(bounds.height)) page=\(page ?? 0)")
        } catch {
            LCUtils.zcLog("[ZC] desktop snapshot save failed: \(error.localizedDescription)")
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
