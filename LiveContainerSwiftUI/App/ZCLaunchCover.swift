//
//  ZCLaunchCover.swift
//  LiveContainerSwiftUI
//

import UIKit

/// The opening cover for zContainer itself (2.0.0.45),
/// rebuilt in 2.0.0.47 around one rule: the fastest way
/// to the Home Screen wins, and the animation is only
/// the transition — a moment of ceremony, never a wait.
/// The launch screen shows the tinted field; the
/// cover's first frame is that same field with the
/// app icon on it (its light or dark variant, at
/// rest), so the icon is there from the app's first
/// frame and appears exactly once. The moment the desktop's first frame is up,
/// the cover zooms through — the icon grows toward the
/// viewer and is gone as the field lifts — and the
/// Home Screen is interactive throughout (the cover
/// never takes touches). Nothing holds the cover: no
/// minimum stay, no settle-in beat, no waiting on icon
/// preparation; the whole opening is the half-second
/// zoom-through, and it plays on cold start only
/// (2.0.0.46).
///
/// It is a UIKit view on the window, installed at scene
/// connect before the first frame (2.0.0.43's SwiftUI
/// overlay raced the window's first presentation: the
/// desktop showed first and the animation flashed late).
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
    private weak var iconImageView: UIImageView?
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
        // The desktop's first presented frame is the
        // real signal (2.0.0.47): the springboard posts
        // it after its first layout, and the cover
        // lifts on whichever of the two arrives first.
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZCDesktopFirstFrame"), object: nil, queue: .main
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
        // No cover on a warm return (2.0.0.46): the
        // opening plays on cold start only. Replaying
        // it after a spell in the background read as
        // a crash and restart; the Home Screen is
        // already there and the system snapshot
        // carries the return.
    }

    func sceneDidEnterBackground() {
        sceneActive = false
    }

    // MARK: - The cover

    private func installCover() {
        guard let window, coverView == nil else { return }
        // The cover's first frame is the launch
        // screen's frame (2.0.0.47): the tinted field
        // and the icon on it, both already visible —
        // the handover has no blank beat and no second
        // icon.
        let startColor = Self.tintColor(for: scene)
        window.backgroundColor = startColor

        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = startColor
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
        let icon = UIImageView(image: Self.currentIconImage(for: scene))
        icon.contentMode = .scaleAspectFit
        icon.frame = iconShadow.bounds
        icon.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        icon.layer.cornerRadius = 27
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        iconShadow.addSubview(icon)
        // The icon is simply there (2.0.0.47), at
        // rest, from the cover's first frame, on
        // the launch screen's own field — and the
        // only motion left is the zoom-through
        // into the Home Screen.
        cover.addSubview(iconShadow)
        window.addSubview(cover)

        coverView = cover
        iconView = iconShadow
        iconImageView = icon
        animating = false
        shownAt = CACurrentMediaTime()

        // The cover never traps the Home Screen: if
        // the desktop's first-frame signal somehow
        // never lands, the exit plays anyway. The cap
        // is a safety net, not a stay (2.0.0.47) — in
        // practice the first frame lands far sooner.
        fallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rootReady = true
                self.playExitIfReady()
            }
        }
        fallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)

        if sceneActive {
            playExitIfReady()
        }
    }

    /// Re-tints the cover when the appearance flips
    /// while it is up: the field and the icon's own
    /// variant both follow (2.0.0.47).
    private func retint() {
        guard let coverView else { return }
        let tint = Self.tintColor(for: scene)
        coverView.backgroundColor = tint
        window?.backgroundColor = tint
        iconImageView?.image = Self.currentIconImage(for: scene)
    }

    /// The one motion (2.0.0.47): the icon zooms
    /// through and the field lifts, the moment the
    /// desktop's first frame is under the cover and
    /// the scene is active. No held beat, no
    /// settle-in — the animation is the transition,
    /// half a second end to end, and the Home
    /// Screen takes touches throughout.
    private func playExitIfReady() {
        guard let coverView, let iconView, !animating, sceneActive, rootReady else { return }
        animating = true
        fallbackWork?.cancel()
        if UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.allowUserInteraction], animations: {
                coverView.alpha = 0
            }, completion: { _ in
                self.removeCover()
            })
            return
        }
        UIView.animateKeyframes(
            withDuration: 0.5, delay: 0,
            options: [.allowUserInteraction],
            animations: {
                UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 1) {
                    iconView.transform = CGAffineTransform(scaleX: 1.55, y: 1.55)
                }
                UIView.addKeyframe(withRelativeStartTime: 0.15, relativeDuration: 0.45) {
                    iconView.alpha = 0
                }
                UIView.addKeyframe(withRelativeStartTime: 0.3, relativeDuration: 0.7) {
                    coverView.alpha = 0
                }
            },
            completion: { _ in
                self.removeCover()
            }
        )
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

    /// The field behind the icon (2.0.0.47): for
    /// the default icon it is the launch screen's
    /// own field — ZCLaunchSolid's translucent tint
    /// composited over the system's white in a
    /// light appearance and black in a dark one,
    /// the exact colours the launch screen shows,
    /// so the handover has no step in either
    /// appearance; an alternate icon keeps the
    /// sampled easing — its colour toward white in
    /// a light appearance, toward black in a dark
    /// one.
    private static func tintColor(for scene: UIWindowScene?) -> UIColor {
        if UIApplication.shared.alternateIconName == nil {
            return isDark(for: scene)
                ? UIColor(red: 0.204, green: 0.086, blue: 0.161, alpha: 1)
                : UIColor(red: 0.953, green: 0.835, blue: 0.910, alpha: 1)
        }
        let base = sampledIconColor(for: scene) ?? UIColor(red: 0.81, green: 0.34, blue: 0.64, alpha: 1)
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

    /// The traits the cover resolves assets
    /// against: the scene's, with the Appearance
    /// choice folded in, so the icon's dark
    /// variant and the field's dark colour follow
    /// the same appearance the rest of zContainer
    /// wears (2.0.0.47).
    private static func traitCollection(for scene: UIWindowScene?) -> UITraitCollection {
        let style: UIUserInterfaceStyle = isDark(for: scene) ? .dark : .light
        return UITraitCollection(userInterfaceStyle: style)
    }

    /// The icon zContainer is using, primary or
    /// alternate, in the variant the appearance
    /// calls for (2.0.0.47): resolved against the
    /// scene's traits, so a dark appearance gets
    /// the dark icon — the plain named lookup
    /// always brought the light one.
    private static func currentIconImage(for scene: UIWindowScene?) -> UIImage? {
        let traits = traitCollection(for: scene)
        let name = UIApplication.shared.alternateIconName ?? "ZCAppIcon"
        return UIImage(named: name, in: nil, compatibleWith: traits)
            ?? UIImage(named: "ZCAppIcon", in: nil, compatibleWith: traits)
    }

    /// The icon's average colour, sampled at a tiny
    /// size so the launch never waits on it.
    private static func sampledIconColor(for scene: UIWindowScene?) -> UIColor? {
        guard let image = currentIconImage(for: scene), let cgImage = image.cgImage else {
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
