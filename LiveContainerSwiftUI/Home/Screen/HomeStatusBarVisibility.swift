//
//  HomeStatusBarVisibility.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Hides the status bar while edit mode's buttons take its place. The
/// iOS 27 toolbar placement (`toolbarVisibility(.hidden, for: .statusBar)`)
/// did not hide the bar on device in 2.0.0.10 — the bar stayed over the
/// Edit/Done capsules — so the classic modifier is used on every version
/// (2.0.0.11), applied at the window root in AppRootView as well as on
/// the Home Screen.
struct HomeStatusBarVisibility: ViewModifier {
    /// Whether the status bar is hidden.
    let isHidden: Bool

    func body(content: Content) -> some View {
        content.statusBarHidden(isHidden)
    }
}

extension View {
    /// Hides the status bar while `isHidden` is true.
    func homeStatusBarHidden(_ isHidden: Bool) -> some View {
        modifier(HomeStatusBarVisibility(isHidden: isHidden))
    }
}
