//
//  SettingsIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The icon beside a row of Settings: the Settings app's own for the same
/// thing, where `graphicIcon` names one and the system draws it, and
/// otherwise a white symbol on a rounded square of color, shaded lighter at
/// the top, as the Settings app draws them. It grows with the text size.
struct SettingsIcon: View {
    /// The SF Symbol drawn on the tile.
    let systemImage: String
    /// The tile's color.
    let color: Color
    /// The Settings app's icon for the same thing, as an IconServices graphic
    /// icon type, such as com.apple.graphic-icon.gear.
    let graphicIcon: String?

    @ScaledMetric private var size: Double

    /// An icon `size` points square at the default text size: a row's, unless
    /// it's the larger one at the top of a page.
    init(systemImage: String, color: Color, graphicIcon: String? = nil, size: Double = SettingsDesign.iconSize) {
        self.systemImage = systemImage
        self.color = color
        self.graphicIcon = graphicIcon
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let key = graphicIcon.map { SettingsGraphicIcons.Key(type: $0, size: size) }

        Group {
            if let key, let image = SettingsGraphicIcons.shared.image(key) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: size, height: size)
                    .accessibilityHidden(true)
            } else {
                tile
            }
        }
        .task(id: key) {
            if let key {
                await SettingsGraphicIcons.shared.load(key)
            }
        }
    }

    /// The symbol on its tile.
    @ViewBuilder
    private var tile: some View {
        let tile = RoundedRectangle(cornerRadius: size * SettingsDesign.iconCornerRatio)

        Group {
            if systemImage == "zc.meteor" {
                MeteorGlyph()
                    .frame(width: size * SettingsDesign.glyphRatio,
                           height: size * SettingsDesign.glyphRatio)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: size * SettingsDesign.glyphRatio, weight: .medium))
                    // Not the larger scale a list gives the icons of its labels.
                    .imageScale(.medium)
            }
        }
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background {
                tile
                    .fill(color)
                    .overlay {
                        tile.fill(LinearGradient(
                            stops: [
                                .init(color: .white.opacity(SettingsDesign.iconSheen), location: 0),
                                .init(color: .white.opacity(0), location: SettingsDesign.iconSheenEnd),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ))
                    }
            }
            .accessibilityHidden(true)
    }
}

/// A meteor for the Animation row's tile, drawn as SF Symbols has none:
/// a four-point star head low at the left, a tapering tail streaking up
/// to the right with a thinner streak under it, and two small sparkles
/// where the tail fades. The tail is a filled, narrowing shape rather
/// than strokes, so it reads as a meteor's wake and not a broom.
private struct MeteorGlyph: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * w, y: y * h) }

            // A four-point star: points on the axes, sides pinched in
            // by quadratic curves through the waist.
            func star(center: CGPoint, radius: CGFloat) -> Path {
                let waist = radius * 0.2
                var path = Path()
                path.move(to: CGPoint(x: center.x, y: center.y - radius))
                path.addQuadCurve(to: CGPoint(x: center.x + radius, y: center.y),
                                  control: CGPoint(x: center.x + waist, y: center.y - waist))
                path.addQuadCurve(to: CGPoint(x: center.x, y: center.y + radius),
                                  control: CGPoint(x: center.x + waist, y: center.y + waist))
                path.addQuadCurve(to: CGPoint(x: center.x - radius, y: center.y),
                                  control: CGPoint(x: center.x - waist, y: center.y + waist))
                path.addQuadCurve(to: CGPoint(x: center.x, y: center.y - radius),
                                  control: CGPoint(x: center.x - waist, y: center.y - waist))
                path.closeSubpath()
                return path
            }

            // A tapering streak: wide where it leaves the head, narrowing
            // to a point, its sides bowed a touch so it sweeps.
            func streak(base: CGPoint, tip: CGPoint, halfWidth: CGFloat) -> Path {
                let dx = tip.x - base.x
                let dy = tip.y - base.y
                let length = max(hypot(dx, dy), 0.001)
                let px = -dy / length
                let py = dx / length
                let b1 = CGPoint(x: base.x + px * halfWidth, y: base.y + py * halfWidth)
                let b2 = CGPoint(x: base.x - px * halfWidth, y: base.y - py * halfWidth)
                let mid1 = CGPoint(x: (b1.x + tip.x) / 2 + px * halfWidth * 0.35,
                                   y: (b1.y + tip.y) / 2 + py * halfWidth * 0.35)
                let mid2 = CGPoint(x: (b2.x + tip.x) / 2 - px * halfWidth * 0.1,
                                   y: (b2.y + tip.y) / 2 - py * halfWidth * 0.1)
                var path = Path()
                path.move(to: b1)
                path.addQuadCurve(to: tip, control: mid1)
                path.addQuadCurve(to: b2, control: mid2)
                path.closeSubpath()
                return path
            }

            let head = pt(0.32, 0.68)
            // The wake first, the head over it.
            context.fill(streak(base: pt(0.40, 0.61), tip: pt(0.97, 0.05),
                                halfWidth: w * 0.085), with: .color(.white))
            context.fill(streak(base: pt(0.50, 0.55), tip: pt(0.84, 0.19),
                                halfWidth: w * 0.034), with: .color(.white.opacity(0.85)))
            context.fill(star(center: head, radius: w * 0.30), with: .color(.white))
            // Sparkles where the tail fades out.
            context.fill(star(center: pt(0.87, 0.40), radius: w * 0.07),
                         with: .color(.white.opacity(0.9)))
            context.fill(star(center: pt(0.63, 0.14), radius: w * 0.05),
                         with: .color(.white.opacity(0.75)))
        }
    }
}
