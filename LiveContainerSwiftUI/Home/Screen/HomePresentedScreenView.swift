//
//  HomePresentedScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The screen open over the Home Screen: zContainer's Settings, or an app's
/// settings. Each carries its own way back to the Home Screen in its
/// navigation bar: Settings its Home button, an app's settings its Done.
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
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        .background {
            // The zoom transition snapshots this screen as it scales; a
            // full-bleed background in the grouped-list color keeps the
            // white window behind from showing as a frame ring around
            // the scaling screen. The zoom itself is unchanged.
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
