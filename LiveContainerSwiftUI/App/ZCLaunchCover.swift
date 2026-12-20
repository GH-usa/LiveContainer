//
//  ZCLaunchCover.swift
//  LiveContainerSwiftUI
//

import UIKit

/// The opening cover for zContainer itself (2.0.0.45): the
/// screen takes the app icon's colour — light in a light
/// appearance, deep in a dark one, following the system
/// and the Appearance choice the way the rest of
/// zContainer does — the icon settles in with a gentle
/// zoom, then the cover zooms through and fades into the
/// Home Screen, the way iOS opens an app.
///
/// It is a UIKit view on the window, installed at scene
/// connect before the first frame (2.0.0.43's SwiftUI
/// overlay raced the window's first presentation: the
/// desktop showed first and the animation flashed late).
/// The launch screen (UILaunchScreen) shows the same
/// colour and icon from the tap, so tap, launch screen,
/// cover and Home Screen read as one motion with no
/// black frame between them. On a return from the
/// background the cover replays over the ready Home
/// Screen.
@MainActor
final class ZCLaunchCover {
    static let shared = ZCLaunchCover()

    /// Posted by the root view once it is on screen, so
    /// the cover's exit waits for the Home Screen to be
    /// under it.
    static let rootReadyNotification = Notification.Name("ZCLaunchCoverRootReady")

    private weak var window: UIWindow?
    private weak var scene: UIWindowScene?
    private var coverView: UIView?
    private var iconView: UIView?
    private var rootReady = false
    private var didFinishFirstLaunch = false
    private var sceneActive = false
    private var animating = false
    private var shownAt: TimeInterval = 0
    private var traitRegistration: (any UITraitChangeRegistration)?
    private var fallbackWork: DispatchWorkItem?

    private init() {
        NotificationCenter.default.addObserver(
            forName: Self.rootReadyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rootReady = true
                self.playExitIfReady()
            }
        }
    }

    // MARK: - Scene hooks

    /// Installs the cover on the scene's window at
    /// connect, before the first frame renders.
    func sceneWillConnect(_ scene: UIWindowScene) {
        self.scene = scene
        guard let window = scene.keyWindow ?? scene.windows.first else { return }
        self.window = window
        installCover()
        traitRegistration = scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (scene: UIWindowScene, _: UITraitCollection) in
            MainActor.assumeIsolated { self?.retint() }
        }
    }

    func sceneDidBecomeActive() {
        sceneActive = true
        playExitIfReady()
    }

    func sceneWillEnterForeground() {
        // A warm return replays the opening over the
        // ready Home Screen. The cold start's own
        // foreground entry is not a return: the first
        // cover is still up and the root is not ready
        // yet.
        guard didFinishFirstLaunch else { return }
        rootReady = true
        installCover()
    }

    func sceneDidEnterBackground() {
        sceneActive = false
    }

    // MARK: - The cover

    private func installCover() {
        guard let window, coverView == nil else { return }
        let tint = Self.tintColor(for: scene)
        window.backgroundColor = tint

        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = tint
        cover.isUserInteractionEnabled = false

        // The shadow rides a wrapper: a layer that
        // clips to its rounded corners clips its own
        // shadow away with them.
        let iconShadow = UIView(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
        iconShadow.center = CGPoint(x: cover.bounds.midX, y: cover.bounds.midY)
        iconShadow.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        iconShadow.layer.shadowColor = UIColor.black.cgColor
        iconShadow.layer.shadowOpacity = 0.18
        iconShadow.layer.shadowRadius = 24
        iconShadow.layer.shadowOffset = CGSize(width: 0, height: 10)
        iconShadow.layer.shadowPath = UIBezierPath(
            roundedRect: iconShadow.bounds, cornerRadius: 27
        ).cgPath
        let icon = UIImageView(image: Self.currentIconImage)
        icon.contentMode = .scaleAspectFit
        icon.frame = iconShadow.bounds
        icon.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        icon.layer.cornerRadius = 27
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        iconShadow.addSubview(icon)
        if UIAccessibility.isReduceMotionEnabled {
            iconShadow.alpha = 0
        } else {
            iconShadow.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)
        }
        cover.addSubview(iconShadow)
        window.addSubview(cover)

        coverView = cover
        iconView = iconShadow
        animating = false
        shownAt = CACurrentMediaTime()

        // The cover never traps the Home Screen: if the
        // root-ready signal somehow never lands, the
        // exit plays anyway.
        fallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rootReady = true
                self.playExitIfReady()
            }
        }
        fallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)

        if sceneActive {
            playExitIfReady()
        }
    }

    /// Re-tints the cover when the appearance flips
    /// while it is up.
    private func retint() {
        guard let coverView else { return }
        let tint = Self.tintColor(for: scene)
        coverView.backgroundColor = tint
        window?.backgroundColor = tint
    }

    /// Settles the icon in, holds a beat, then zooms
    /// the cover through into the Home Screen. Waits
    /// until the scene is active and the root view is
    /// ready, and keeps the cover up at least half a
    /// second so the opening reads as an opening.
    private func playExitIfReady() {
        guard let coverView, let iconView, !animating, sceneActive, rootReady else { return }
        animating = true
        fallbackWork?.cancel()
        let elapsed = CACurrentMediaTime() - shownAt
        let hold = max(0, 0.5 - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.coverView === coverView else { return }
                if UIAccessibility.isReduceMotionEnabled {
                    UIView.animate(withDuration: 0.3, animations: {
                        iconView.alpha = 1
                    }) { _ in
                        UIView.animate(withDuration: 0.3, delay: 0.15, animations: {
                            coverView.alpha = 0
                        }) { _ in self.removeCover() }
                    }
                    return
                }
                UIView.animate(
                    withDuration: 0.45, delay: 0,
                    usingSpringWithDamping: 0.82, initialSpringVelocity: 0.4,
                    options: [.allowUserInteraction]
                ) {
                    iconView.transform = .identity
                } completion: { _ in
                    UIView.animate(
                        withDuration: 0.38, delay: 0.12,
                        options: [.curveEaseInOut, .allowUserInteraction]
                    ) {
                        iconView.transform = CGAffineTransform(scaleX: 1.2, y: 1.2)
                        coverView.alpha = 0
                    } completion: { _ in
                        self.removeCover()
                    }
                }
            }
        }
    }

    private func removeCover() {
        coverView?.removeFromSuperview()
        coverView = nil
        iconView = nil
        animating = false
        didFinishFirstLaunch = true
    }

    // MARK: - Colour and icon

    /// Whether the cover wears its dark tint: the
    /// Appearance choice when one is made, else the
    /// system's, read from the scene at connect the
    /// way SystemAppearance reads it.
    private static func isDark(for scene: UIWindowScene?) -> Bool {
        if let style = AppAppearance.saved.interfaceStyle {
            return style == .dark
        }
        return scene?.traitCollection.userInterfaceStyle == .dark
    }

    /// The icon's colour eased toward the appearance:
    /// mostly white in a light appearance, mostly
    /// black in a dark one.
    private static func tintColor(for scene: UIWindowScene?) -> UIColor {
        let base = sampledIconColor() ?? UIColor(red: 0.81, green: 0.34, blue: 0.64, alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getRed(&r, green: &g, blue: &b, alpha: &a)
        if isDark(for: scene) {
            let keep: CGFloat = 0.28
            return UIColor(red: r * keep, green: g * keep, blue: b * keep, alpha: 1)
        }
        let amount: CGFloat = 0.78
        return UIColor(
            red: r + (1 - r) * amount,
            green: g + (1 - g) * amount,
            blue: b + (1 - b) * amount,
            alpha: 1
        )
    }

    /// The icon zContainer is using, primary or alternate.
    private static var currentIconImage: UIImage? {
        let name = UIApplication.shared.alternateIconName ?? "ZCAppIcon"
        return UIImage(named: name) ?? UIImage(named: "ZCAppIcon")
    }

    /// The icon's average colour, sampled at a tiny
    /// size so the launch never waits on it.
    private static func sampledIconColor() -> UIColor? {
        guard let image = currentIconImage, let cgImage = image.cgImage else {
            return nil
        }
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) where pixels[index + 3] > 200 {
            red += Double(pixels[index])
            green += Double(pixels[index + 1])
            blue += Double(pixels[index + 2])
            count += 1
        }
        guard count > 0 else { return nil }
        return UIColor(
            red: CGFloat(red / count / 255),
            green: CGFloat(green / count / 255),
            blue: CGFloat(blue / count / 255),
            alpha: 1
        )
    }
}
