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
    /// Whether this overlay is the one on stage (multitask mount).
    var isFront = true
    /// Animate in/out per screen (2.0.0.107 trial): Settings
    /// button-style, SourceBox Harmony 370ms near-critical.
    var animated = false
    @State private var shown = false

    private var enterScale: Double {
        switch screen {
        case .settings: return 0.96
        case .sourcebox: return 0.92
        case .appSettings: return 1
        }
    }
    private var enterAnchor: UnitPoint {
        if case .sourcebox = screen { return .bottom }
        return .center
    }
    private var enterAnimation: Animation {
        switch screen {
        case .settings: return .spring(response: 0.28, dampingFraction: 0.72)
        case .sourcebox: return .spring(response: 0.37, dampingFraction: 0.99)
        case .appSettings: return .default
        }
    }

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
        .scaleEffect(animated && !shown ? enterScale : 1, anchor: enterAnchor)
        .opacity(animated && !shown ? 0 : 1)
        .onAppear {
            guard animated else { shown = true; return }
            if isFront {
                withAnimation(enterAnimation) { shown = true }
            }
        }
        .onChange(of: isFront) { _, front in
            guard animated else { shown = front; return }
            withAnimation(enterAnimation) { shown = front }
        }
    }

    private func sizeChanged(_ newSize: CGSize) {
        size = newSize
    }
}
