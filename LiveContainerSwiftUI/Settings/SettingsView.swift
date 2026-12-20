//
//  SettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// zContainer's Settings, opened from the Settings icon on the Home Screen
/// and laid out like the Settings app: a large "Settings" title over a
/// grouped list, with Zeus at the top where the Apple Account sits. On iPad
/// the list is a sidebar with the page picked in it beside it, as in the
/// iPad's Settings app (SettingsSplitView).
///
/// Every page is pushed with NavigationLink's destination form, because the
/// LiveContainer pages it reuses (About, Storage, the app settings, Tweaks
/// and the rest) push theirs that way, and the two forms shouldn't be mixed
/// in one navigation stack.
struct SettingsView: View {
    /// The certificate and setup state the pages share.
    @State private var connection = ZeusConnection()
    @Environment(HomeScreenModel.self) private var model

    var body: some View {
        Group {
            // SharedModel.isPhone never changes while zContainer runs, so
            // Settings never switches between the two layouts.
            if SharedModel.isPhone {
                NavigationStack {
                    SettingsRootList()
                        .navigationTitle("lc.tabView.settings".loc)
                }
                // The native edge-swipe back (2.0.0.57):
                // pages pop level by level, and the last
                // swipe at the root closes Settings to
                // the desktop.
                .background(SettingsPopGestureBridge {
                    model.dismissPresentedScreen()
                })
            } else {
                SettingsSplitView()
            }
        }
        .environment(connection)
        // Entering Settings re-checks module updates, so the
        // badges on the way to module management are current
        // (2.0.0.9).
        .task {
            await ModuleUpdateCenter.shared.checkAll()
        }
    }
}

/// Keeps Settings' native interactive pop gesture
/// alive (2.0.0.57) and gives the last swipe
/// somewhere to go: pages pop level by level on the
/// system's own recognizer, and a root-level swipe
/// closes Settings back to the desktop. The bridge
/// only re-enables the recognizer and listens to it;
/// the pop itself stays UIKit's.
struct SettingsPopGestureBridge: UIViewControllerRepresentable {
    let onRootSwipe: () -> Void

    func makeUIViewController(context: Context) -> SettingsPopGestureHost {
        let host = SettingsPopGestureHost()
        host.onRootSwipe = onRootSwipe
        return host
    }

    func updateUIViewController(_ host: SettingsPopGestureHost, context: Context) {
        host.onRootSwipe = onRootSwipe
        host.install()
    }
}

final class SettingsPopGestureHost: UIViewController, UIGestureRecognizerDelegate {
    var onRootSwipe: (() -> Void)?
    private weak var installedNav: UINavigationController?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        install()
    }

    func install() {
        guard let nav = navigationController ?? findNavController() else { return }
        guard let pop = nav.interactivePopGestureRecognizer else { return }
        pop.isEnabled = true
        pop.delegate = self
        if installedNav !== nav {
            pop.addTarget(self, action: #selector(popGestureChanged(_:)))
            installedNav = nav
        }
    }

    private func findNavController() -> UINavigationController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let nav = current as? UINavigationController { return nav }
            if let vc = current as? UIViewController, let nav = vc.navigationController { return nav }
            responder = current.next
        }
        return nil
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Always let the native recognizer run: with a
        // page pushed it pops; at the root it tracks
        // harmlessly and the target below closes
        // Settings when the swipe completes.
        true
    }

    @objc private func popGestureChanged(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended,
              let nav = installedNav,
              nav.viewControllers.count <= 1 else { return }
        let translation = gesture.translation(in: gesture.view)
        if translation.x > 60 {
            onRootSwipe?()
        }
    }
}
