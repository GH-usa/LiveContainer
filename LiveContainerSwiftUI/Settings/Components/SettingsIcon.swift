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
            if systemImage == "meteorGlyph" {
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
/// a four-point star at the lower left with three trails running up to
/// the right, the middle one longest.
private struct MeteorGlyph: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            // The star's head.
            let cx = w * 0.3
            let cy = h * 0.7
            let r = w * 0.3
            let waist = r * 0.22
            var star = Path()
            star.move(to: CGPoint(x: cx, y: cy - r))
            star.addQuadCurve(to: CGPoint(x: cx + r, y: cy),
                              control: CGPoint(x: cx + waist, y: cy - waist))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy + r),
                              control: CGPoint(x: cx + waist, y: cy + waist))
            star.addQuadCurve(to: CGPoint(x: cx - r, y: cy),
                              control: CGPoint(x: cx - waist, y: cy + waist))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy - r),
                              control: CGPoint(x: cx - waist, y: cy - waist))
            star.closeSubpath()
            context.fill(star, with: .color(.white))
            // The trails: three strokes up and to the right, the middle
            // longest, each tapering by being drawn thinner.
            let trails: [(from: CGPoint, to: CGPoint, width: CGFloat)] = [
                (CGPoint(x: cx + r * 0.35, y: cy - r * 0.55),
                 CGPoint(x: w * 0.97, y: h * 0.06), w * 0.11),
                (CGPoint(x: cx + r * 0.75, y: cy - r * 0.15),
                 CGPoint(x: w * 0.94, y: h * 0.3), w * 0.09),
                (CGPoint(x: cx + r * 0.3, y: cy - r * 0.95),
                 CGPoint(x: w * 0.72, y: h * 0.05), w * 0.09),
            ]
            for trail in trails {
                var path = Path()
                path.move(to: trail.from)
                path.addLine(to: trail.to)
                context.stroke(path, with: .color(.white),
                               style: StrokeStyle(lineWidth: trail.width, lineCap: .round))
            }
        }
    }
}
