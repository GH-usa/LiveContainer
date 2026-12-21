//
//  HomeLaunchZoomView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// A tapped app opening, the C way (2.0.0.50, Jonny): the
/// icon expands in place from its desktop frame to the
/// full screen — the first frame is the icon exactly as
/// it sat — and the app's first frame (its launch screen:
/// a solid ground with the icon centered) fades in over
/// the second half of the expansion. Then zContainer
/// turns into the app, or its window fades in over the
/// cover. SideStore keeps its own launch (the wallpaper
/// cover it has always landed on). With Reduce Motion
/// on, the screen fades instead. It tells the model once
/// the screen is covered, which lets the launch go
/// ahead.
struct HomeLaunchZoomView: View {
    /// The app opening, the icon it opens from, and where it is.
    let zoom: HomeLaunchZoom
    /// Where things go on this screen.
    let metrics: HomeMetrics

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon
    /// How far the expansion has run, 0 at the icon's
    /// frame, 1 filling the screen.
    @State private var progress = 0.0
    /// Whether the expansion has finished filling the
    /// screen, when the cover backs the whole screen
    /// (see the background below).
    @State private var coverIsFull = false

    var body: some View {
        let full = CGRect(origin: .zero, size: metrics.size)
        let frame = reduceMotion ? full : lerp(zoom.iconFrame, full, progress)
        // On iPad the artwork is drawn at the pages' icon size, which a
        // shrunken dock icon starts smaller than. The iPhone keeps measuring
        // from the tapped icon, as it always has.
        let baseWidth = SharedModel.isPhone ? zoom.iconFrame.width : metrics.iconSize
        let iconScale = baseWidth > 0 ? frame.width / baseWidth : 1
        let startRadius = SharedModel.isPhone ? metrics.iconCornerRadius : zoom.iconFrame.width * HomeDesign.iconCornerFraction

        ZStack {
            cover
            // The app's first frame, fading in over the
            // second half of the expansion.
            firstFrame
                .opacity(firstFrameOpacity)
            HomeIconContent(item: zoom.item, app: zoom.app, metrics: metrics, showsLabel: false, darkModeIcon: darkModeIcon)
                .scaleEffect(reduceMotion ? 1 : iconScale)
                .opacity(iconOpacity)
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(.rect(cornerRadius: startRadius * (1 - progress)))
        .position(x: frame.midX, y: frame.midY)
        // Once the expansion has filled the screen, the cover also
        // backs the whole screen edge to edge, past the safe area
        // and past wherever the metrics' size stops: the process
        // switch happens behind this, and any uncovered strip
        // showed the desktop or SpringBoard around the cover
        // (2.0.0.8). It waits for the fill to finish so the
        // growing tile still shows the desktop around it.
        .background {
            if coverIsFull {
                cover.ignoresSafeArea()
            }
        }
        .opacity(reduceMotion && progress == 0 ? 0 : 1)
        .hoverEffectDisabled()
        // Once open the zoom is a cover, not a control: it must
        // never swallow touches if it ever outlives its launch.
        .allowsHitTesting(progress == 0)
        .accessibilityHidden(true)
        .onAppear(perform: open)
    }

    /// The expanding icon itself: fully there at the
    /// first frame, gone by the time the first frame
    /// has faded in. SideStore's launch keeps its old
    /// timing.
    private var iconOpacity: Double {
        if zoom.item == .sidestore {
            return 1 - progress
        }
        return 1 - smoothstep(0.35, 0.7, progress)
    }

    /// The first frame's fade: nothing in the first
    /// half, fully there at the end.
    private var firstFrameOpacity: Double {
        if zoom.item == .sidestore {
            return 0
        }
        return smoothstep(0.5, 1, progress)
    }

    /// What backs the tile and the finished cover:
    /// SideStore's 变身 lands on the wallpaper launch
    /// screen, so its zoom ends on the wallpaper;
    /// other apps expand over their first frame's
    /// ground.
    @ViewBuilder
    private var cover: some View {
        if zoom.item == .sidestore {
            // The default wallpaper by explicit bundle path
            // (2.0.0.73): Image(name) cannot resolve the
            // loose HEIC it ships as since 2.0.0.72. The
            // system background stands in when it can't
            // load.
            if let wallpaper = WallpaperFile.loadDefault(isPad: !SharedModel.isPhone) {
                Image(uiImage: wallpaper)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(uiColor: .systemBackground)
            }
        } else {
            Color(uiColor: .systemBackground)
        }
    }

    /// The app's first frame as iOS shows it: the icon
    /// centered on a solid ground. A window guest's
    /// real UI fades in over this when its window
    /// appears; a process-switch guest's own launch
    /// screen takes over behind the cover.
    private var firstFrame: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            HomeIconContent(item: zoom.item, app: zoom.app, metrics: metrics, showsLabel: false, darkModeIcon: darkModeIcon)
                .scaleEffect(84 / max(metrics.iconSize, 1))
        }
    }

    private func open() {
        if reduceMotion {
            coverIsFull = true
        }
        withAnimation(.easeOut(duration: 0.3)) {
            progress = 1
        } completion: {
            coverIsFull = true
            model.launchZoomDidFinish()
        }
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
