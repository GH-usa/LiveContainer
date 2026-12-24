//
//  HomePresentedScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The screen open over the Home Screen: zContainer's Settings, the
/// box, or an app's settings. Each carries its own way back to the
/// Home Screen in its navigation bar: Settings its Home button, an
/// app's settings its Done. Settings and the box open and close the
/// C way (2.0.0.50, box 2.0.0.100): the tile expands in place from
/// the desktop icon to the full screen, the screen fading in over
/// the second half, and shrinks back into the icon on the way out.
struct HomePresentedScreenView: View {
    /// Which screen to show.
    let screen: HomePresentedScreen

    @Environment(HomeScreenModel.self) private var model

    /// This screen's whole size, measured on iPad only and handed down as
    /// `presentedScreenSize`. It stays nil on iPhone.
    @State private var size: CGSize?

    /// How far the tile expansion has run, 0 at the
    /// icon's frame, 1 filling the screen.
    @State private var expandProgress = 0.0
    /// How far the tile shrink back into the icon
    /// has run.
    @State private var shrinkProgress = 0.0

    var body: some View {
        Group {
            switch screen {
            case .settings:
                tileScreen { SettingsView() }
            case .sourcebox:
                tileScreen { ZCSourceBoxScreen() }
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        .background {
            // The zoom transition snapshots this screen as it scales; a
            // full-bleed background in the grouped-list color keeps the
            // white window behind from showing as a frame ring around
            // the scaling screen. The zoom itself is unchanged.
            // Settings and the box expand inside the cover
            // the C way (2.0.0.50), so the ground stays
            // clear and the desktop shows around the
            // growing tile; the tile carries the grouped
            // color itself.
            if screen.tileSourceItem != nil {
                Color.clear
                    .ignoresSafeArea()
            } else {
                Color(uiColor: .systemGroupedBackground)
                    .ignoresSafeArea()
            }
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

    // MARK: Settings and the box, the C way

    /// The screen inside its expanding tile: the tile
    /// grows from the desktop icon's frame, the screen
    /// fading in over the second half. Closing runs it
    /// backward into the icon.
    private func tileScreen<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let contentView = content()
        return GeometryReader { geometry in
            let full = CGRect(origin: .zero, size: geometry.size)
            let iconFrame = model.presentedTileIconFrame ?? full
            let tile = tileFrame(iconFrame: iconFrame, full: full)

            ZStack {
                // The tile's ground: the grouped color
                // the screen sits on, so the expansion
                // reads as its own surface growing.
                Color(uiColor: .systemGroupedBackground)
                    .frame(width: tile.width, height: tile.height)
                    .position(x: tile.midX, y: tile.midY)

                // The screen at full size, top-anchored to
                // the tile and revealed by its mask as it
                // grows (2.0.0.85, B icon zoom): scaling
                // the whole screen non-uniformly into the
                // tile stretched the navigation bar
                // vertically while the tile's aspect
                // changed, and the top of the screen
                // jittered through the expansion. Anchored
                // at the tile's top edge, the bar only
                // travels with the tile, smoothly.
                contentView
                    .frame(width: full.width, height: full.height)
                    .offset(x: tile.midX - full.midX, y: tile.minY - full.minY)
                    .opacity(contentOpacity)
                    .allowsHitTesting(expandProgress == 1 && shrinkProgress == 0)

            }
            .frame(width: full.width, height: full.height)
            .mask {
                RoundedRectangle(cornerRadius: tileRadius(iconFrame: iconFrame), style: .continuous)
                    .frame(width: tile.width, height: tile.height)
                    .position(x: tile.midX, y: tile.midY)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.linear(duration: 0.18)) {
                expandProgress = 1
            }
        }
        .onChange(of: model.presentedTileShrinkRequested) {
            guard model.presentedTileShrinkRequested else {
                return
            }
            withAnimation(.linear(duration: 0.16)) {
                shrinkProgress = 1
            } completion: {
                model.finishPresentedTileShrink()
            }
        }
    }

    /// The tile partway between the icon's frame and
    /// the full screen, opening or closing.
    private func tileFrame(iconFrame: CGRect, full: CGRect) -> CGRect {
        let opening = lerp(iconFrame, full, expandProgress)
        return lerp(opening, iconFrame, shrinkProgress)
    }

    /// The tile's corner radius: the icon's at the
    /// icon's frame, square at full screen.
    private func tileRadius(iconFrame: CGRect) -> Double {
        let iconRadius = iconFrame.width * HomeDesign.iconCornerFraction
        let opening = iconRadius * (1 - expandProgress)
        return opening + (iconRadius - opening) * shrinkProgress
    }

    /// The screen itself: fades in over the expansion's
    /// second half, out again as the shrink runs.
    private var contentOpacity: Double {
        smoothstep(0.25, 1, expandProgress) * (1 - smoothstep(0.3, 0.8, shrinkProgress))
    }

    /// The frame partway from `from` to `to`.
    private func lerp(_ from: CGRect, _ to: CGRect, _ t: Double) -> CGRect {
        CGRect(
            x: from.origin.x + (to.origin.x - from.origin.x) * t,
            y: from.origin.y + (to.origin.y - from.origin.y) * t,
            width: from.width + (to.width - from.width) * t,
            height: from.height + (to.height - from.height) * t
        )
    }

    /// A smooth 0-to-1 ramp between two progress marks.
    private func smoothstep(_ from: Double, _ to: Double, _ t: Double) -> Double {
        let x = min(max((t - from) / (to - from), 0), 1)
        return x * x * (3 - 2 * x)
    }
}
