import UIKit
import ObjectiveC

// Forces every system alert / action sheet presented by the app into the
// dark glass look, so popups no longer stand out as bright white cards on
// top of the custom wallpaper.
enum LCAlertTheme {
    static let install: Void = {
        let originalSel = #selector(UIViewController.viewWillAppear(_:))
        let swizzledSel = #selector(UIViewController.lcAlertTheme_viewWillAppear(_:))
        guard let original = class_getInstanceMethod(UIViewController.self, originalSel),
              let swizzled = class_getInstanceMethod(UIViewController.self, swizzledSel) else {
            return
        }
        method_exchangeImplementations(original, swizzled)
    }()
}

extension UIViewController {
    @objc fileprivate func lcAlertTheme_viewWillAppear(_ animated: Bool) {
        let cls = String(describing: type(of: self))
        if self is UIAlertController || cls.contains("AlertController") {
            overrideUserInterfaceStyle = .dark
        }
        // After the exchange this call reaches the original implementation.
        lcAlertTheme_viewWillAppear(animated)
    }
}