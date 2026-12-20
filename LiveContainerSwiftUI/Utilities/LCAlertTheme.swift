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
        if style(alert.view) {
            objc_setAssociatedObject(alert, &appliedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    @discardableResult
    private static func style(_ root: UIView) -> Bool {
        var found = false
        for sub in root.subviews {
            if let effectView = sub as? UIVisualEffectView {
                effectView.effect = UIBlurEffect(style: .systemUltraThinMaterialLight)
                effectView.contentView.backgroundColor = UIColor.white.withAlphaComponent(0.22)
                found = true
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