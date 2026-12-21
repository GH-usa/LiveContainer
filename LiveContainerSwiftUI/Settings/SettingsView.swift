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
                        // The native edge-swipe back: pages
                        // pop level by level on UIKit's own
                        // recognizer, and the last swipe at
                        // the root closes Settings to the
                        // desktop. The bridge sits inside
                        // the stack so it can reach the
                        // stack's navigation controller
                        // (2.0.0.58: outside the stack the
                        // lookup never found it and the
                        // bridge never installed).
                        .background(SettingsPopGestureBridge {
                            model.dismissPresentedScreen()
                        })
                }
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

/// Gives Settings' last swipe somewhere to go
/// (2.0.0.58): pages pop level by level on UIKit's
/// own interactive pop recognizer, untouched, and a
/// root-level edge swipe closes Settings back to
/// the desktop. The root swipe is a separate edge
/// recognizer that only begins at the root; the
/// pop recognizer's delegate is UIKit's own and
/// must never be replaced — replacing it breaks
/// the pop transition itself (the .57 bridge did,
/// and swipe-back died with it).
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
    private var rootSwipe: UIScreenEdgePanGestureRecognizer?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        install()
    }

    func install() {
        guard let nav = navigationController else { return }
        nav.interactivePopGestureRecognizer?.isEnabled = true
        guard installedNav !== nav else { return }
        installedNav = nav
        let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(rootSwipeChanged(_:)))
        swipe.edges = .left
        swipe.delegate = self
        swipe.cancelsTouchesInView = false
        nav.view.addGestureRecognizer(swipe)
        rootSwipe = swipe
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // The root swipe only runs at the root; with a
        // page pushed the native pop recognizer owns
        // the edge.
        (installedNav?.viewControllers.count ?? 0) <= 1
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func rootSwipeChanged(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended,
              let nav = installedNav,
              nav.viewControllers.count <= 1 else { return }
        let translation = gesture.translation(in: gesture.view)
        if translation.x > 60 {
            onRootSwipe?()
        }
    }
}
