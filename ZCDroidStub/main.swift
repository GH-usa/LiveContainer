//
//  main.swift
//  ZCDroidStub
//
//  The ZCDroid placeholder guest (2.0.0.24): a tiny app with
//  the core's bundle ID that zContainer seeds hidden when
//  ZCDroid is first enabled, so the core's install has a
//  copy to replace and its data container exists before the
//  core arrives. It never stands on the desktop and never
//  opens an APK; if it is ever launched it only says the
//  core isn't installed. The ZCDroidStub key in its
//  Info.plist is how the host tells it from the real core.
//

import UIKit

@main
final class ZCDroidStubAppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        root.view.backgroundColor = .systemBackground
        let label = UILabel()
        label.text = "ZC Droid 核心未安装\n请在 zContainer 设置 → 高级 → ZCDroid 设置中下载核心。"
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 17)
        label.translatesAutoresizingMaskIntoConstraints = false
        root.view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: root.view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: root.view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: root.view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: root.view.trailingAnchor, constant: -24),
        ])
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}
