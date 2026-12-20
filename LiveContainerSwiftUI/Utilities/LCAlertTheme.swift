import UIKit
import ObjectiveC.runtime

// Restyles system alerts/action sheets into a very light, highly transparent glass.
enum LCAlertTheme {
    static let install: Void = {
        let pairs: [(Selector, Selector)] = [
            (#selector(UIViewController.viewWillAppear(_:)),
             #selector(UIViewController.lcAlertTheme_viewWillAppear(_:))),
            (#selector(UIViewController.viewDidAppear(_:)),
             #selector(UIViewController.lcAlertTheme_viewDidAppear(_:)))
        ]
        for (original, custom) in pairs {
            guard let m1 = class_getInstanceMethod(UIViewController.self, original),
                  let m2 = class_getInstanceMethod(UIViewController.self, custom) else { continue }
            method_exchangeImplementations(m1, m2)
        }
        return ()
    }()

    private static var appliedKey: UInt8 = 0

    static func apply(_ alert: UIAlertController) {
        if objc_getAssociatedObject(alert, &appliedKey) != nil {
            return
        }
        alert.overrideUserInterfaceStyle = .light
        alert.view.backgroundColor = .clear
        if style(alert.view) {
            objc_setAssociatedObject(alert, &appliedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    static var fogAlpha: CGFloat {
        LCPopupFog.alpha
    }

    @discardableResult
    private static func style(_ root: UIView) -> Bool {
        var found = false
        for sub in root.subviews {
            if let effectView = sub as? UIVisualEffectView {
                if LCGlass.enabled {
                    effectView.effect = LCGlass.blurPercent > 0 ? UIBlurEffect(style: LCGlass.blurStyle(LCGlass.blurPercent)) : nil
                    effectView.contentView.backgroundColor = UIColor.white.withAlphaComponent(LCGlass.tintPercent / 100.0)
                } else {
                    effectView.effect = nil
                    effectView.contentView.backgroundColor = UIColor.white.withAlphaComponent(fogAlpha)
                }
                found = true
            }
            let name = String(describing: type(of: sub))
            if name.contains("AlertController") {
                sub.backgroundColor = .clear
            }
            if let label = sub as? UILabel {
                label.layer.shadowColor = UIColor.white.cgColor
                label.layer.shadowOpacity = 0.9
                label.layer.shadowRadius = 2.0
                label.layer.shadowOffset = .zero
            }
            if style(sub) {
                found = true
            }
        }
        return found
    }
}

extension UIViewController {
    @objc fileprivate func lcAlertTheme_viewWillAppear(_ animated: Bool) {
        if let alert = self as? UIAlertController {
            alert.overrideUserInterfaceStyle = .light
        }
        // After the exchange this call reaches the original implementation.
        lcAlertTheme_viewWillAppear(animated)
        if let alert = self as? UIAlertController {
            LCAlertTheme.apply(alert)
        }
    }

    @objc fileprivate func lcAlertTheme_viewDidAppear(_ animated: Bool) {
        // After the exchange this call reaches the original implementation.
        lcAlertTheme_viewDidAppear(animated)
        if let alert = self as? UIAlertController {
            LCAlertTheme.apply(alert)
        }
    }
}