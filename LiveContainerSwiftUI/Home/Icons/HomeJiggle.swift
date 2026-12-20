//
//  HomeJiggle.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The wobble icons make in edit mode, as SpringBoard makes it: three
/// motions at once, each back and forth at its own pace, easing in and out
/// at each end: a tilt around the icon's center, a shift across and a shift
/// up and down. Each icon starts each motion at its own point, so no two
/// move in step. When edit mode ends, the icon eases back to rest. The
/// whole icon moves as one, its glass, name and badge with it.
struct HomeJiggle: ViewModifier {
    /// Whether the icon jiggles. It comes to rest when this turns false.
    let isActive: Bool
    /// Picks where in each motion the icon starts. It is 0 or more.
    let seed: Int
    /// The point it tilts around: its icon's center.
    var anchor = UnitPoint.center
    /// Scales the tilt (2.0.0.55): a widget many
    /// icons wide tilting by an icon's angle moves
    /// its corners many times farther and reads as
    /// shivering, so wide views pass a fraction that
    /// keeps their corner travel an icon's.
    var tiltScale: Double = 1

    func body(content: Content) -> some View {
        // The swings take about a second each way, so
        // 30 steps a second draw them as smoothly as
        // the display's full rate, at a quarter of the
        // per-icon body work on a 120Hz screen.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isActive)) { timeline in
            let motion = isActive
                ? HomeJiggleMotion(time: timeline.date.timeIntervalSinceReferenceDate, seed: seed)
                : .rest
            // Only the motion's own change back to rest animates, not every
            // step while it jiggles, nor anything else in the icon.
            content.animation(isActive ? nil : HomeDesign.jiggleSettle) { icon in
                icon
                    .rotationEffect(.radians(motion.tilt * tiltScale), anchor: anchor)
                    .offset(x: motion.x, y: motion.y)
            }
        }
    }
}

/// Where a jiggling icon is at a moment: how far it's tilted and shifted.
struct HomeJiggleMotion: Equatable {
    /// The tilt, in radians.
    var tilt: Double
    /// The shift across and down, in points.
    var x: Double
    var y: Double

    /// Level and in its place.
    static let rest = HomeJiggleMotion(tilt: 0, x: 0, y: 0)

    init(tilt: Double, x: Double, y: Double) {
        self.tilt = tilt
        self.x = x
        self.y = y
    }

    /// Where an icon is at `time`, in seconds. As in SpringBoard, the tilt
    /// starts from one side and the shifts from the other, each at a point
    /// up to a second into its swing that `seed` picks.
    init(time: TimeInterval, seed: Int) {
        tilt = -HomeDesign.jiggleTilt * Self.swing(time + Self.start(seed, motion: 0), oneWay: HomeDesign.jiggleTiltDuration)
        x = HomeDesign.jiggleShift * Self.swing(time + Self.start(seed, motion: 1), oneWay: HomeDesign.jiggleShiftXDuration)
        y = HomeDesign.jiggleShift * Self.swing(time + Self.start(seed, motion: 2), oneWay: HomeDesign.jiggleShiftYDuration)
    }

    /// From 1 to -1 and back, taking `oneWay` seconds each way, easing in
    /// and out at each end.
    private static func swing(_ time: Double, oneWay: Double) -> Double {
        let cycle = (time / oneWay).truncatingRemainder(dividingBy: 2)
        if cycle < 1 {
            return 1 - 2 * HomeDesign.jiggleCurve.value(at: cycle)
        }
        return -1 + 2 * HomeDesign.jiggleCurve.value(at: cycle - 1)
    }

    /// How far into a motion an icon starts, in hundredths of a second up
    /// to 0.99, as SpringBoard picks it, the same for an icon each time.
    private static func start(_ seed: Int, motion: UInt64) -> Double {
        var hash = UInt64(truncatingIfNeeded: seed) &* 0x9E37_79B9_7F4A_7C15 &+ (motion &+ 1) &* 0xBF58_476D_1CE4_E5B9
        hash ^= hash >> 31
        hash = hash &* 0x94D0_49BB_1331_11EB
        hash ^= hash >> 29
        return Double(hash % 100) / 100
    }
}

extension View {
    /// Makes the view jiggle like a Home Screen icon in edit mode while
    /// `isActive` is true, tilting around `anchor`.
    func homeJiggle(isActive: Bool, seed: Int, anchor: UnitPoint = .center, tiltScale: Double = 1) -> some View {
        modifier(HomeJiggle(isActive: isActive, seed: seed, anchor: anchor, tiltScale: tiltScale))
    }
}
