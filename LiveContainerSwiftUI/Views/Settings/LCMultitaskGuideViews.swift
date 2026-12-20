//
//  LCMultitaskGuideViews.swift
//  LiveContainer
//
//  The two tutorial pages behind the entries at the
//  bottom of the multitask settings (Ann 2026-11-27).
//  "Multitask Guide": the two skeleton figures (edge
//  handle / expanded dock) side by side on top, the
//  text and the numbered legend 1-7 below. "Window
//  Bar Gestures": text on the left (title, intro and
//  the legend 8-11), the window four-corner figure
//  on the right. The figures are
//  drawn, not images, on a 430x932 canvas at the real
//  proportions (dock width 80, icons 54, handle 14x80,
//  corner gesture areas 44), so they stay truthful at
//  whatever size the page gives them.
//

import SwiftUI

/// A numbered badge in a legend row (display size).
private struct LCGuideNumberBadge: View {
    let number: Int

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 19, height: 19)
            Text("\(number)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(.white)
        }
    }
}

/// One legend row: badge, bold title, description.
private struct LCGuideLegendRow: View {
    let number: Int
    let titleKey: String
    let descKey: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            LCGuideNumberBadge(number: number)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleKey.loc)
                    .font(.subheadline.weight(.semibold))
                Text(descKey.loc)
                    .font(.footnote)
                    .foregroundStyle(.primary).lcTextHalo()
            }
        }
    }
}

/// The skeleton figures. Everything is laid out on a
/// 430x932 canvas (points on the real screen) and
/// scaled by the width the page hands in, so the
/// proportions are the device's own: the window bar's
/// dots sit where the real bar puts them (first dot's
/// left edge at 26, 20 across, 16 apart), the dock is
/// 80 wide with 54 icons and the home button last, the
/// handle is 14 wide and as tall as the dock is wide,
/// and the corner gesture areas are 44 squares.
private struct LCGuideFigure: View {
    enum Kind {
        case handle
        case dock
        case corners
    }

    let kind: Kind

    // The window bar's dot colors, taken from
    // DecoratedAppSceneViewController so the drawing
    // matches the real bar exactly.
    private let dotRed = Color(red: 1.0, green: 0.373, blue: 0.341)
    private let dotYellow = Color(red: 0.996, green: 0.737, blue: 0.180)
    private let dotGreen = Color(red: 0.157, green: 0.784, blue: 0.251)

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 430
            ZStack(alignment: .topLeading) {
                // Screen frame.
                RoundedRectangle(cornerRadius: 50 * s)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .frame(width: 430 * s, height: 932 * s)
                    .overlay(
                        RoundedRectangle(cornerRadius: 50 * s)
                            .stroke(Color(uiColor: .separator), lineWidth: 1.2)
                    )
                // Dynamic island.
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(width: 126 * s, height: 30 * s)
                    .offset(x: 152 * s, y: 24 * s)
                switch kind {
                case .handle:
                    windowWithBar(s)
                    handle(s)
                    badge(6, centerX: 48, centerY: 104, s: s)
                    badge(1, centerX: 390, centerY: 402, s: s)
                case .dock:
                    windowWithBar(s)
                    // The tap-outside region: the whole
                    // screen except the dock, tinted.
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.10))
                        .frame(width: 430 * s, height: 932 * s)
                    expandedDock(s)
                    badge(5, centerX: 90, centerY: 330, s: s)
                case .corners:
                    cornerWindow(s)
                    // The badges sit half outside the
                    // corners (Ann 2026-11-27): centered on
                    // the corner they covered the shaded
                    // gesture areas completely.
                    badge(8, centerX: 31, centerY: 109, s: s)
                    badge(9, centerX: 399, centerY: 109, s: s)
                    badge(10, centerX: 31, centerY: 804, s: s)
                    badge(11, centerX: 399, centerY: 804, s: s)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 50 * s))
        }
        .aspectRatio(430.0 / 932.0, contentMode: .fit)
    }

    /// A badge inside a figure, at canvas scale.
    private func badge(_ number: Int, centerX: CGFloat, centerY: CGFloat, s: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 44 * s, height: 44 * s)
            Text("\(number)")
                .font(.system(size: 22 * s, weight: .bold))
                .foregroundColor(.white)
        }
        .offset(x: (centerX - 22) * s, y: (centerY - 22) * s)
    }

    /// A skeleton text line inside a window.
    private func skeletonLine(_ width: CGFloat, s: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 8 * s)
            .fill(Color.secondary.opacity(0.18))
            .frame(width: width * s, height: 16 * s)
    }

    /// The guest window with its bar: three colored
    /// dots, the chevron, and a few content lines.
    private func windowWithBar(_ s: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16 * s)
                .fill(Color(uiColor: .systemBackground))
                .frame(width: 310 * s, height: 541 * s)
                .overlay(
                    RoundedRectangle(cornerRadius: 16 * s)
                        .stroke(Color(uiColor: .separator), lineWidth: 1)
                )
            HStack(spacing: 16 * s) {
                Circle().fill(dotRed).frame(width: 20 * s, height: 20 * s)
                Circle().fill(dotYellow).frame(width: 20 * s, height: 20 * s)
                Circle().fill(dotGreen).frame(width: 20 * s, height: 20 * s)
            }
            .offset(x: 26 * s, y: 8 * s)
            Image(systemName: "chevron.down")
                .font(.system(size: 16 * s, weight: .semibold))
                .foregroundStyle(.primary).lcTextHalo()
                .offset(x: 278 * s, y: 10 * s)
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(width: 310 * s, height: 1)
                .offset(y: 36 * s)
            VStack(alignment: .leading, spacing: 14 * s) {
                skeletonLine(230, s: s)
                skeletonLine(170, s: s)
                skeletonLine(205, s: s)
            }
            .offset(x: 24 * s, y: 64 * s)
        }
        .offset(x: 39 * s, y: 112 * s)
    }

    /// The resting handle on the right edge, as tall
    /// as the dock is wide, with its grip and the
    /// breathing dot.
    private func handle(_ s: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7 * s)
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 14 * s, height: 80 * s)
            VStack(spacing: 4 * s) {
                RoundedRectangle(cornerRadius: 1.5 * s)
                    .fill(Color.white.opacity(0.75))
                    .frame(width: 3 * s, height: 22 * s)
                Circle()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 6 * s, height: 6 * s)
                RoundedRectangle(cornerRadius: 1.5 * s)
                    .fill(Color.white.opacity(0.75))
                    .frame(width: 3 * s, height: 22 * s)
            }
        }
        .offset(x: 416 * s, y: 426 * s)
    }

    /// The expanded dock: a capsule against the right
    /// edge, app icons in a column, home button last.
    private func expandedDock(_ s: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Capsule()
                .fill(Color(uiColor: .systemBackground))
                .frame(width: 80 * s, height: 300 * s)
                .overlay(
                    Capsule()
                        .stroke(Color(uiColor: .separator), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.12), radius: 10 * s, y: 4 * s)
            VStack(spacing: 8 * s) {
                dockIcon(current: false, s: s)
                dockIcon(current: true, s: s)
                dockIcon(current: false, s: s)
                ZStack {
                    RoundedRectangle(cornerRadius: 14 * s)
                        .fill(Color(uiColor: .secondarySystemBackground))
                        .frame(width: 54 * s, height: 54 * s)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14 * s)
                                .stroke(Color(uiColor: .separator), lineWidth: 1)
                        )
                    Image(systemName: "house.fill")
                        .font(.system(size: 26 * s))
                        .foregroundStyle(.primary).lcTextHalo()
                }
            }
            .frame(width: 80 * s)
            .offset(y: 30 * s)
            badge(2, centerX: 11, centerY: 28, s: s)
            badge(3, centerX: 11, centerY: 90, s: s)
            badge(4, centerX: 11, centerY: 276, s: s)
        }
        .offset(x: 342 * s, y: 316 * s)
    }

    private func dockIcon(current: Bool, s: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 14 * s)
            .fill(Color(uiColor: .secondarySystemBackground))
            .frame(width: 54 * s, height: 54 * s)
            .overlay(
                RoundedRectangle(cornerRadius: 14 * s)
                    .stroke(current ? Color.accentColor : Color(uiColor: .separator),
                            lineWidth: current ? 4 * s : 1)
            )
    }

    /// The corner-gesture window: large but not full
    /// screen, no window bar (the bar is hidden in
    /// this mode), the four 44-point corner areas
    /// shaded. The corner radius is the real
    /// window's 16 (DecoratedAppSceneViewController);
    /// at the 40 it carried before, the clip ate
    /// most of each corner triangle (Ann 2026-11-29).
    private func cornerWindow(_ s: CGFloat) -> some View {
        // Everything is a direct child of this one
        // stack, which the window rectangle sizes — so
        // offsets measure from the window's true
        // top-left, the pattern windowWithBar uses. The
        // wedges used to live in a nested stack sized by
        // its own small content (the text lines) and
        // then centered inside a forced window-size
        // frame: displaced by half the size difference,
        // the right and bottom wedges landed outside
        // the clip and were never drawn at all, in any
        // build (found 2026-11-27, after two builds in
        // which only their color and the badges moved).
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16 * s)
                .fill(Color(uiColor: .systemBackground))
                .frame(width: 344 * s, height: 671 * s)
                .overlay(
                    RoundedRectangle(cornerRadius: 16 * s)
                        .stroke(Color(uiColor: .separator), lineWidth: 1)
                )
            cornerWedge(s: s, flipX: true, flipY: true)
            cornerWedge(s: s, flipY: true)
                .offset(x: 300 * s)
            cornerWedge(s: s, flipX: true)
                .offset(y: 627 * s)
            cornerWedge(s: s)
                .offset(x: 300 * s, y: 627 * s)
            VStack(alignment: .leading, spacing: 14 * s) {
                skeletonLine(250, s: s)
                skeletonLine(180, s: s)
                skeletonLine(215, s: s)
                skeletonLine(150, s: s)
            }
            .offset(x: 24 * s, y: 40 * s)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16 * s))
        .offset(x: 43 * s, y: 121 * s)
    }

    /// One corner gesture area, shaped the way the
    /// real handle draws itself (ResizeHandleView):
    /// not the full 44-point square but the half of
    /// it cut along the diagonal that misses the
    /// corner — a right triangle with its right angle
    /// in the corner. The shape's base orientation is
    /// the bottom-right (resize) handle; the flips
    /// aim it at the other corners exactly like the
    /// real handles' transforms do (top-left is the
    /// 180° rotation = both flips, top-right the
    /// vertical flip, bottom-left the horizontal
    /// one). The guide shaded the whole square until
    /// 2026-11-29, which is not the gesture area's
    /// shape at all (Ann, on device).
    private func cornerWedge(s: CGFloat, flipX: Bool = false, flipY: Bool = false) -> some View {
        CornerWedgeShape()
            .fill(Color.accentColor.opacity(0.38))
            .frame(width: 44 * s, height: 44 * s)
            .scaleEffect(x: flipX ? -1 : 1, y: flipY ? -1 : 1)
    }
}

/// The bottom-right corner handle's triangle: the
/// half of the square on the corner's side of the
/// diagonal joining the two neighbouring corners.
private struct CornerWedgeShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// "Multitask Guide": figures 1 and 2 side by side,
/// filling the width, then the text and legend 1-6.
struct LCMultitaskGuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Title and subtitle above the figures
                // (Ann 2026-12-06), the same order the
                // other two guide pages use.
                VStack(alignment: .leading, spacing: 8) {
                    Text("lc.multitask.guide.lead".loc)
                        .font(.title3.weight(.bold))
                    Text("lc.multitask.guide.sharedNote".loc)
                        .font(.subheadline)
                        .foregroundStyle(.primary).lcTextHalo()
                }
                HStack(alignment: .top, spacing: 14) {
                    figureColumn(kind: .handle, captionKey: "lc.multitask.guide.figureHandle")
                    figureColumn(kind: .dock, captionKey: "lc.multitask.guide.figureDock")
                }
                VStack(alignment: .leading, spacing: 14) {
                    LCGuideLegendRow(number: 1, titleKey: "lc.multitask.legend1.title", descKey: "lc.multitask.legend1.desc")
                    LCGuideLegendRow(number: 2, titleKey: "lc.multitask.legend2.title", descKey: "lc.multitask.legend2.desc")
                    LCGuideLegendRow(number: 3, titleKey: "lc.multitask.legend3.title", descKey: "lc.multitask.legend3.desc")
                    LCGuideLegendRow(number: 4, titleKey: "lc.multitask.legend4.title", descKey: "lc.multitask.legend4.desc")
                    LCGuideLegendRow(number: 5, titleKey: "lc.multitask.legend5.title", descKey: "lc.multitask.legend5.desc")
                    LCGuideLegendRow(number: 6, titleKey: "lc.multitask.legend6.title", descKey: "lc.multitask.legend6.desc")
                    // Legend 7 is the handoff to the
                    // corner gestures (Ann 2026-11-27):
                    // the note itself, then a line whose
                    // middle is the link to the gestures
                    // page — "Tap Window Bar Gestures to
                    // view the tutorial".
                    HStack(alignment: .top, spacing: 10) {
                        LCGuideNumberBadge(number: 7)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.multitask.guide.hiddenBarNote".loc)
                                .font(.footnote)
                                .foregroundStyle(.primary).lcTextHalo()
                            HStack(spacing: 4) {
                                Text("lc.multitask.guide.tap".loc)
                                NavigationLink {
                                    LCMultitaskGestureGuideView()
                                } label: {
                                    HStack(spacing: 3) {
                                        Text("lc.multitask.gestures.title".loc)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.accentColor)
                                }
                                Text("lc.multitask.guide.toViewTutorial".loc)
                            }
                            .font(.footnote)
                            .foregroundStyle(.primary).lcTextHalo()
                            .padding(.top, 2)
                        }
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle("lc.multitask.guide.title".loc)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func figureColumn(kind: LCGuideFigure.Kind, captionKey: String) -> some View {
        VStack(spacing: 8) {
            LCGuideFigure(kind: kind)
            Text(captionKey.loc)
                .font(.footnote.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
    }
}

/// "Window Bar Gestures": a single column, like
/// the other guide pages — title and intro, the
/// four-corner figure centred at a reduced width,
/// then legend 8-11 full width. It was two equal
/// columns until 2026-12-06 (Ann 2026-11-27's
/// layout): on the phone's narrow screen both
/// halves were squeezed — the text column wrapped
/// into a thin strip and the figure shrank until
/// its corners and badges were hard to read (Ann,
/// on device). The numbering continues the guide
/// page's legend, so the corners are 8-11 here.
struct LCMultitaskGestureGuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("lc.multitask.gesture.cornersTitle".loc)
                        .font(.title3.weight(.bold))
                    Text("lc.multitask.gesture.cornersIntro".loc)
                        .font(.subheadline)
                        .foregroundStyle(.primary).lcTextHalo()
                }
                LCGuideFigure(kind: .corners)
                    // Ann (2026-12-06): a third smaller
                    // than the 40-padding width — 93 of
                    // padding leaves the figure two
                    // thirds of its former 318pt on the
                    // 430-wide canvas. The quick-switch
                    // page below uses the same padding
                    // so its figure matches this size.
                    .padding(.horizontal, 93)
                VStack(alignment: .leading, spacing: 14) {
                    LCGuideLegendRow(number: 8, titleKey: "lc.multitask.legend7.title", descKey: "lc.multitask.legend7.desc")
                    LCGuideLegendRow(number: 9, titleKey: "lc.multitask.legend8.title", descKey: "lc.multitask.legend8.desc")
                    LCGuideLegendRow(number: 10, titleKey: "lc.multitask.legend9.title", descKey: "lc.multitask.legend9.desc")
                    LCGuideLegendRow(number: 11, titleKey: "lc.multitask.legend10.title", descKey: "lc.multitask.legend10.desc")
                }
            }
            .padding(16)
        }
        .navigationTitle("lc.multitask.gestures.title".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// "Multitask Gestures" (Ann 2026-12-06): the
/// side-swipe quick switch, on its own page. Unlike
/// the two older pages, the figure carries its own
/// words — text labels and arrows drawn on the
/// schematic, the layout Ann approved from a mock —
/// so there is no numbered legend under it: the
/// heading, one line on the prerequisite, and the
/// figure.
struct LCMultitaskQuickSwitchGuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("lc.settings.sideSwipeQuickSwitch".loc)
                        .font(.title3.weight(.bold))
                    Text("lc.multitask.quickSwitchGuide.intro".loc)
                        .font(.subheadline)
                        .foregroundStyle(.primary).lcTextHalo()
                }
                LCQuickSwitchGuideFigure()
                    // Ann (2026-12-06): a third larger
                    // than the window bar gestures page's
                    // figure (212 -> 282 pt on a 398-wide
                    // page) - the text drawn on this
                    // figure was too small at 212.
                    .padding(.horizontal, 58)
            }
            .padding(16)
        }
        .navigationTitle("lc.multitask.quickSwitchGuide.title".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// One label chip on the quick-switch figure: the
/// words ride on the drawing itself (Ann
/// 2026-12-06), so the chip is a small rounded
/// card with the sentence, sized by the canvas
/// scale like everything else in the figure.
private struct LCQuickSwitchChip: View {
    let textKey: String
    let width: CGFloat
    let s: CGFloat

    var body: some View {
        Text(textKey.loc)
            .font(.system(size: 15 * s))
            .frame(width: width * s, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10 * s)
            .background(
                RoundedRectangle(cornerRadius: 10 * s)
                    .fill(Color(uiColor: .systemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10 * s)
                    .stroke(Color(uiColor: .separator), lineWidth: 1)
            )
    }
}

/// An accent arrow on the quick-switch figure, in
/// canvas points: a line with a head at the `to`
/// end, and a second head at the `from` end when
/// double-headed.
private struct LCGuideArrow: View {
    let from: CGPoint
    let to: CGPoint
    var doubleHeaded = false
    let s: CGFloat

    var body: some View {
        Path { path in
            let a = CGPoint(x: from.x * s, y: from.y * s)
            let b = CGPoint(x: to.x * s, y: to.y * s)
            path.move(to: a)
            path.addLine(to: b)
            addHead(&path, tip: b, direction: atan2(b.y - a.y, b.x - a.x))
            if doubleHeaded {
                addHead(&path, tip: a, direction: atan2(a.y - b.y, a.x - b.x))
            }
        }
        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 4.5 * s, lineCap: .round, lineJoin: .round))
    }

    private func addHead(_ path: inout Path, tip: CGPoint, direction: CGFloat) {
        for da: CGFloat in [2.65, -2.65] {
            path.move(to: tip)
            path.addLine(to: CGPoint(x: tip.x + 13 * s * cos(direction + da),
                                     y: tip.y + 13 * s * sin(direction + da)))
        }
    }
}

/// The quick-switch figure, on the same 430x932
/// canvas as LCGuideFigure: two scenes on one
/// screen. The first is the summon — the handle on
/// the screen's edge, an arrow pulling it inward,
/// and the label. The second is the bar itself as
/// it really looks (checked against
/// LCDockQuickSwitchView): no capsule behind it —
/// a bare column of app icons over the dimmed
/// stage, the glass lens over the picked icon and
/// the black name chip beside it — with the three
/// sentences by their arrows.
private struct LCQuickSwitchGuideFigure: View {
    // The window bar's dot colors, the same values
    // LCGuideFigure uses.
    private let dotRed = Color(red: 1.0, green: 0.373, blue: 0.341)
    private let dotYellow = Color(red: 0.996, green: 0.737, blue: 0.180)
    private let dotGreen = Color(red: 0.157, green: 0.784, blue: 0.251)

    var body: some View {
        GeometryReader { geo in
            let s = geo.size.width / 430
            ZStack(alignment: .topLeading) {
                // Screen frame.
                RoundedRectangle(cornerRadius: 50 * s)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .frame(width: 430 * s, height: 932 * s)
                    .overlay(
                        RoundedRectangle(cornerRadius: 50 * s)
                            .stroke(Color(uiColor: .separator), lineWidth: 1.2)
                    )
                // Dynamic island.
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(width: 126 * s, height: 30 * s)
                    .offset(x: 152 * s, y: 24 * s)

                // Scene 1: the summon.
                guideWindow(s: s, y: 96, height: 200, skeletonWidths: [190, 140])
                handle(s: s)
                LCGuideArrow(from: CGPoint(x: 408, y: 196), to: CGPoint(x: 334, y: 196), s: s)
                LCQuickSwitchChip(textKey: "lc.multitask.quickSwitch.summon", width: 300, s: s)
                    .offset(x: 55 * s, y: 232 * s)

                // Scene 2: the bar, out.
                guideWindow(s: s, y: 330, height: 520, skeletonWidths: [170, 120])
                // The veil over the stage.
                RoundedRectangle(cornerRadius: 16 * s)
                    .fill(Color.gray.opacity(0.20))
                    .frame(width: 352 * s, height: 520 * s)
                    .offset(x: 39 * s, y: 330 * s)
                // The bare icon column.
                ForEach([530, 588, 646, 704], id: \.self) { cy in
                    RoundedRectangle(cornerRadius: 13 * s)
                        .fill(Color(uiColor: .secondarySystemBackground))
                        .frame(width: 54 * s, height: 54 * s)
                        .overlay(
                            RoundedRectangle(cornerRadius: 13 * s)
                                .stroke(Color(uiColor: .separator), lineWidth: 1)
                        )
                        .offset(x: 357 * s, y: CGFloat(cy - 27) * s)
                }
                // The glass lens over the picked icon.
                RoundedRectangle(cornerRadius: 16 * s)
                    .fill(Color.white.opacity(0.26))
                    .frame(width: 68 * s, height: 68 * s)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16 * s)
                            .stroke(Color.white.opacity(0.9), lineWidth: 2 * s)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 8 * s, x: 0, y: 2 * s)
                    .offset(x: 350 * s, y: 554 * s)
                // The name chip beside the lens.
                Text("App")
                    .font(.system(size: 13 * s, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10 * s)
                    .padding(.vertical, 5 * s)
                    .background(
                        RoundedRectangle(cornerRadius: 8 * s)
                            .fill(Color.black.opacity(0.45))
                    )
                    .offset(x: 292 * s, y: 575 * s)
                // The arrows.
                LCGuideArrow(from: CGPoint(x: 282, y: 500), to: CGPoint(x: 282, y: 736), doubleHeaded: true, s: s)
                LCGuideArrow(from: CGPoint(x: 384, y: 486), to: CGPoint(x: 384, y: 440), s: s)
                LCGuideArrow(from: CGPoint(x: 384, y: 748), to: CGPoint(x: 384, y: 794), s: s)
                LCGuideArrow(from: CGPoint(x: 350, y: 646), to: CGPoint(x: 304, y: 646), s: s)
                // The three sentences, by their arrows.
                LCQuickSwitchChip(textKey: "lc.multitask.quickSwitch.select", width: 176, s: s)
                    .offset(x: 55 * s, y: 478 * s)
                LCQuickSwitchChip(textKey: "lc.multitask.quickSwitch.homeEnds", width: 190, s: s)
                    .offset(x: 55 * s, y: 612 * s)
                LCQuickSwitchChip(textKey: "lc.multitask.quickSwitch.homeOut", width: 168, s: s)
                    .offset(x: 55 * s, y: 724 * s)
            }
            .clipShape(RoundedRectangle(cornerRadius: 50 * s))
        }
        .aspectRatio(430.0 / 932.0, contentMode: .fit)
    }

    /// A guest window with its bar, the same
    /// drawing LCGuideFigure's windowWithBar makes,
    /// at a given canvas position and height.
    private func guideWindow(s: CGFloat, y: CGFloat, height: CGFloat, skeletonWidths: [CGFloat]) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 16 * s)
                .fill(Color(uiColor: .systemBackground))
                .frame(width: 352 * s, height: height * s)
                .overlay(
                    RoundedRectangle(cornerRadius: 16 * s)
                        .stroke(Color(uiColor: .separator), lineWidth: 1)
                )
            HStack(spacing: 6 * s) {
                Circle().fill(dotRed).frame(width: 20 * s, height: 20 * s)
                Circle().fill(dotYellow).frame(width: 20 * s, height: 20 * s)
                Circle().fill(dotGreen).frame(width: 20 * s, height: 20 * s)
            }
            .offset(x: 26 * s, y: 10 * s)
            Image(systemName: "chevron.down")
                .font(.system(size: 16 * s, weight: .semibold))
                .foregroundStyle(.primary).lcTextHalo()
                .offset(x: 316 * s, y: 10 * s)
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(width: 352 * s, height: 1)
                .offset(y: 38 * s)
            VStack(alignment: .leading, spacing: 14 * s) {
                ForEach(skeletonWidths, id: \.self) { w in
                    RoundedRectangle(cornerRadius: 8 * s)
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: w * s, height: 16 * s)
                }
            }
            .offset(x: 26 * s, y: 56 * s)
        }
        .offset(x: 39 * s, y: y * s)
    }

    /// The resting handle on the screen's right
    /// edge, the same drawing LCGuideFigure's handle
    /// makes: an accent pill with its grip and the
    /// breathing dot.
    private func handle(s: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8 * s)
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 16 * s, height: 88 * s)
            RoundedRectangle(cornerRadius: 1.5 * s)
                .fill(Color.white.opacity(0.75))
                .frame(width: 3 * s, height: 22 * s)
                .offset(x: 6.5 * s, y: 10 * s)
            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 6 * s, height: 6 * s)
                .offset(x: 5 * s, y: 41 * s)
            RoundedRectangle(cornerRadius: 1.5 * s)
                .fill(Color.white.opacity(0.75))
                .frame(width: 3 * s, height: 22 * s)
                .offset(x: 6.5 * s, y: 56 * s)
        }
        .offset(x: 412 * s, y: 152 * s)
    }
}
