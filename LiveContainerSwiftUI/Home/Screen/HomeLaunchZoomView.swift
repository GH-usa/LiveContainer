//
//  HomeLaunchZoomView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// A tapped app opening: its icon grows from its place into a black screen,
/// the way iOS zooms an app open, just before zContainer turns into the app.
/// With Reduce Motion on, the screen fades to black instead. It tells the
/// model once the screen is covered, which lets the launch go ahead. The
/// growing icon doesn't lift under a trackpad or mouse pointer the way the
/// icon it grows from does.
struct HomeLaunchZoomView: View {
    /// The app opening, the icon it opens from, and where it is.
    let zoom: HomeLaunchZoom
    /// Where things go on this screen.
    let metrics: HomeMetrics

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon
    @State private var isOpen = false
    /// Whether the zoom has finished filling the screen, when the
    /// cover backs the whole screen (see the background below).
    @State private var coverIsFull = false

    var body: some View {
        let frame = isOpen || reduceMotion ? CGRect(origin: .zero, size: metrics.size) : zoom.iconFrame
        // On iPad the artwork is drawn at the pages' icon size, which a
        // shrunken dock icon starts smaller than. The iPhone keeps measuring
        // from the tapped icon, as it always has.
        let baseWidth = SharedModel.isPhone ? zoom.iconFrame.width : metrics.iconSize
        let iconScale = baseWidth > 0 ? frame.width / baseWidth : 1
        let startRadius = SharedModel.isPhone ? metrics.iconCornerRadius : zoom.iconFrame.width * HomeDesign.iconCornerFraction

        ZStack {
            cover
            HomeIconContent(item: zoom.item, app: zoom.app, metrics: metrics, showsLabel: false, darkModeIcon: darkModeIcon)
                .scaleEffect(reduceMotion ? 1 : iconScale)
                .opacity(isOpen || reduceMotion ? 0 : 1)
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(.rect(cornerRadius: isOpen ? 0 : startRadius))
        .position(x: frame.midX, y: frame.midY)
        // Once the zoom has filled the screen, the cover also
        // backs the whole screen edge to edge, past the safe area
        // and past wherever the metrics' size stops: the process
        // switch happens behind this, and any uncovered strip
        // showed the desktop or SpringBoard around the cover
        // (2.0.0.8). It waits for the fill to finish so the
        // growing zoom still shows the desktop around it.
        .background {
            if coverIsFull {
                cover.ignoresSafeArea()
            }
        }
        .opacity(reduceMotion && !isOpen ? 0 : 1)
        .hoverEffectDisabled()
        // Once open the zoom is a cover, not a control: it must
        // never swallow touches if it ever outlives its launch.
        .allowsHitTesting(!isOpen)
        .accessibilityHidden(true)
        .onAppear(perform: open)
    }

    /// What the zoom ends on, and what backs it once open:
    /// SideStore's 变身 lands on the wallpaper launch screen, so
    /// its zoom ends on the wallpaper instead of black; other
    /// apps keep the black end state.
    @ViewBuilder
    private var cover: some View {
        if zoom.item == .sidestore {
            Image(SharedModel.isPhone ? "DefaultWallpaperPhone" : "DefaultWallpaperPad")
                .resizable()
                .scaledToFill()
        } else {
            Color.black
        }
    }

    private func open() {
        if reduceMotion {
            coverIsFull = true
        }
        withAnimation(HomeDesign.launchZoom) {
            isOpen = true
        } completion: {
            coverIsFull = true
            model.launchZoomDidFinish()
        }
    }
}
