//
//  ZCLaunchCover.swift
//  LiveContainerSwiftUI
//

import UIKit

/// The opening cover for zContainer itself (2.0.0.45),
/// rebuilt in 2.0.0.47 around one rule: the fastest way
/// to the Home Screen wins, and the animation is only
/// the transition — a moment of ceremony, never a wait.
/// Since 2.0.0.49 the launch storyboard itself carries
/// the icon: the system's first frame is the
/// ZCLaunchBackground field with ZCLaunchIcon on it
/// (light or dark variant), so the icon is on screen
/// from the tap. The cover's first frame repeats that
/// exact frame — same field, same icon, same size and
/// place — so the handover has no seam, and the icon
/// appears exactly once. The moment the desktop's
/// first presented frame is under it, the picked
/// opening plays (Settings > General, 2.0.0.49):
/// 破晓 breathes the icon small to large and expands
/// it through while the field diffuses away over
/// the still desktop, 渐显 crossfades, 关闭 goes
/// straight in. The Home Screen is interactive
/// throughout (the cover never takes touches).
/// Nothing holds the cover: no minimum stay; the
/// opening plays on cold start only (2.0.0.46).
///
/// It is a UIKit view on the window, installed at scene
/// connect before the first frame (2.0.0.43's SwiftUI
/// overlay raced the window's first presentation: the
/// desktop showed first and the animation flashed late).
/// How zContainer opens (2.0.0.49), picked in
/// Settings > General: 破晓 grows the launch icon
/// through to the Home Screen, 渐显 crossfades from
/// the system launch screen, 关闭 goes straight in.
/// Cold start only, whichever is picked.
enum ZCLaunchAnimationMode: String {
    case dawn
    case fade
    case off

    static let key = "ZCLaunchAnimationMode"

    static var saved: ZCLaunchAnimationMode {
        ZCLaunchAnimationMode(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .dawn
    }
}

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
    /// The desktop's first frame has actually
    /// presented (2.0.0.49): the exit waits for this,
    /// not for the root view merely being on screen —
    /// leaving on the root signal faded the cover
    /// over a desktop that had not drawn yet, and
    /// the opening washed white.
    private var desktopPresented = false
    /// The cover's own first frame has presented
    /// (2.0.0.49): the exit never starts before the
    /// icon has been on screen for a frame.
    private var coverPresented = false
    private var presentedLink: CADisplayLink?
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
        // exit signal (2.0.0.49): the springboard
        // posts it after two presented frames, so the
        // Home Screen is really drawn under the cover
        // when it lifts. The root view's own signal
        // only records readiness — it used to release
        // the exit on its own, and the cover faded
        // over an unrendered desktop.
        NotificationCenter.default.addObserver(
            forName: Notification.Name("ZCDesktopFirstFrame"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rootReady = true
                self.desktopPresented = true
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

        // The icon exactly as the launch storyboard
        // shows it (2.0.0.49): 120 points, centred,
        // its corners already rounded in the artwork,
        // no shadow the storyboard cannot match — the
        // cover's first frame and the system's first
        // frame are the same picture.
        let icon = UIImageView(image: Self.currentIconImage(for: scene))
        icon.contentMode = .scaleAspectFit
        icon.frame = CGRect(x: 0, y: 0, width: 120, height: 120)
        icon.center = CGPoint(x: cover.bounds.midX, y: cover.bounds.midY)
        icon.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        // The icon is simply there, at rest, from the
        // cover's first frame, on the launch screen's
        // own field — and the only motion left is the
        // zoom-through into the Home Screen.
        cover.addSubview(icon)
        window.addSubview(cover)

        coverView = cover
        iconView = icon
        iconImageView = icon

        // Mark the cover presented on its first
        // display-link beat (2.0.0.49): the exit
        // waits until the icon has truly been on
        // screen for a frame.
        presentedLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(coverFramePresented))
        link.add(to: .main, forMode: .common)
        presentedLink = link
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
                self.desktopPresented = true
                self.coverPresented = true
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

    /// The opening (2.0.0.49, as previewed and
    /// approved): 破晓 breathes the icon small to
    /// large and expands it through the viewer
    /// while the field diffuses away over the
    /// still desktop; 渐显 crossfades; 关闭 lifts
    /// the cover with no motion at all. Every mode
    /// starts the moment the desktop's first
    /// presented frame is under the cover — ready
    /// means enter, with no blank wait before it —
    /// and the Home Screen takes touches
    /// throughout.
    @objc private func coverFramePresented() {
        presentedLink?.invalidate()
        presentedLink = nil
        coverPresented = true
        playExitIfReady()
    }

    private func playExitIfReady() {
        guard let coverView, let iconView, !animating, sceneActive, rootReady, desktopPresented, coverPresented else { return }
        animating = true
        fallbackWork?.cancel()
        let mode = ZCLaunchAnimationMode.saved
        if mode == .off {
            removeCover()
            return
        }
        if mode == .fade || UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.35, delay: 0, options: [.allowUserInteraction], animations: {
                coverView.alpha = 0
            }, completion: { _ in
                self.removeCover()
            })
            return
        }
        // 破晓: a breath small to large, then the
        // exponential expansion, the field diffusing
        // away in the second half over the still
        // desktop. Eight tenths of a second.
        let duration = 0.8
        UIView.animateKeyframes(
            withDuration: duration, delay: 0,
            options: [.allowUserInteraction],
            animations: {
                // The breath: in to 0.88, out past
                // rest to 1.06.
                UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.16) {
                    iconView.transform = CGAffineTransform(scaleX: 0.88, y: 0.88)
                }
                UIView.addKeyframe(withRelativeStartTime: 0.16, relativeDuration: 0.2) {
                    iconView.transform = CGAffineTransform(scaleX: 1.06, y: 1.06)
                }
                // The field diffuses away in the
                // second half, and the icon fades
                // through the last of its travel.
                UIView.addKeyframe(withRelativeStartTime: 0.42, relativeDuration: 0.58) {
                    coverView.alpha = 0
                }
                UIView.addKeyframe(withRelativeStartTime: 0.58, relativeDuration: 0.42) {
                    iconView.alpha = 0
                }
            },
            completion: { _ in
                self.removeCover()
            }
        )
        // The expansion itself, from the breath's
        // crest: scale sampled from
        // 1.06 * 7.1^(t^1.5), so the icon leaves
        // slowly and rushes past the viewer.
        let steps = 24
        let scales: [NSNumber] = (0...steps).map { step in
            let t = Double(step) / Double(steps)
            return NSNumber(value: 1.06 * pow(7.1, pow(t, 1.5)))
        }
        let scaleAnimation = CAKeyframeAnimation(keyPath: "transform.scale")
        scaleAnimation.values = scales
        scaleAnimation.duration = duration * 0.64
        scaleAnimation.beginTime = CACurrentMediaTime() + duration * 0.36
        scaleAnimation.timingFunction = CAMediaTimingFunction(name: .linear)
        scaleAnimation.fillMode = .forwards
        scaleAnimation.isRemovedOnCompletion = false
        iconView.layer.add(scaleAnimation, forKey: "zcLaunchExpand")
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

    /// The field behind the icon (2.0.0.49): for
    /// the default icon it is the launch
    /// storyboard's own named colour, resolved
    /// against the same traits, so the cover's
    /// field and the system's first frame are the
    /// same colour by construction; an alternate
    /// icon keeps the sampled easing — its colour
    /// toward white in a light appearance, toward
    /// black in a dark one.
    private static func tintColor(for scene: UIWindowScene?) -> UIColor {
        if UIApplication.shared.alternateIconName == nil {
            if let named = UIColor(named: "ZCLaunchBackground") {
                return named.resolvedColor(with: traitCollection(for: scene))
            }
            return isDark(for: scene)
                ? UIColor(red: 0.000, green: 0.000, blue: 0.000, alpha: 1)
                : UIColor(red: 0.902, green: 0.294, blue: 0.682, alpha: 1)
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
    /// against: the scene's own (scale, idiom and
    /// all), with the Appearance choice folded in,
    /// so the icon's dark variant and the field's
    /// dark colour follow the same appearance the
    /// rest of zContainer wears (2.0.0.49). A bare
    /// style-only collection left the catalog
    /// nothing to match renditions against, and
    /// the icon lookup came back empty.
    private static func traitCollection(for scene: UIWindowScene?) -> UITraitCollection {
        let style: UIUserInterfaceStyle = isDark(for: scene) ? .dark : .light
        let base = scene?.traitCollection ?? UITraitCollection.current
        return UITraitCollection(traitsFrom: [base, UITraitCollection(userInterfaceStyle: style)])
    }

    /// The icon on the cover (2.0.0.49): for the
    /// default icon it is ZCLaunchIcon, the very
    /// artwork the launch storyboard shows, in the
    /// variant the appearance calls for; an
    /// alternate icon keeps its own artwork. The
    /// image is decoded before it is handed over,
    /// so the cover's first frame draws the icon
    /// instead of an empty view waiting on decode.
    private static func currentIconImage(for scene: UIWindowScene?) -> UIImage? {
        let traits = traitCollection(for: scene)
        let image: UIImage?
        if let alternate = UIApplication.shared.alternateIconName {
            image = UIImage(named: alternate, in: nil, compatibleWith: traits)
                ?? UIImage(named: "ZCLaunchIcon", in: nil, compatibleWith: traits)
        } else {
            image = UIImage(named: "ZCLaunchIcon", in: nil, compatibleWith: traits)
        }
        return image?.preparingForDisplay() ?? image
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
