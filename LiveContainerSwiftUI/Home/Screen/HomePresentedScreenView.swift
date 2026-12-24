//
//  HomePresentedScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The screen open over the Home Screen: zContainer's Settings, the
/// box, or an app's settings. Settings and the box normally run as
/// multitask windows — this same view mounted as an overlay in the
/// root view tree (2.0.0.105) — and this view is also what the
/// single-task cover fallback and an app's settings show. It is
/// full-screen and direct: no tile expansion, no zoom, no fade
/// (Jonny, 2026-12-24: 所有打开/关闭动画都删了，直接显示/关闭).
struct HomePresentedScreenView: View {
    /// Which screen to show.
    let screen: HomePresentedScreen

    /// This screen's whole size, measured on iPad only and handed down as
    /// `presentedScreenSize`. It stays nil on iPhone.
    @State private var size: CGSize?

    var body: some View {
        Group {
            switch screen {
            case .settings:
                SettingsView()
            case .sourcebox:
                ZCSourceBoxScreen()
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Overlay mount double-counted the bottom safe
        // area (2.0.0.106): the screen's own Dock sat
        // ~34pt too high. Content ignores the bottom
        // inset; Dock h68/bottom24 stay as tuned.
        .ignoresSafeArea(.container, edges: .bottom)
        .background {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            if !SharedModel.isPhone {
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGSize.self, of: { $0.size }, action: sizeChanged)
            }
        }
        .environment(\.presentedScreenSize, size)
        // A screen presented over the Home Screen doesn't keep the tint given
        // the window's root, so it's given again: Zeus's pink, switches too.
        .tint(AppAccent.color)
    }

    private func sizeChanged(_ newSize: CGSize) {
        size = newSize
    }
}
