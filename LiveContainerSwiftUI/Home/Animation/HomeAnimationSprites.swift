//
//  HomeAnimationSprites.swift
//  LiveContainerSwiftUI
//

import UIKit

/// The particles' pictures, drawn once with Core Graphics and kept: a
/// meteor's streak, a sakura petal, a snowflake and the rest, in the sizes
/// Camlo draws them. The drawing follows LCHome's port of Camlo's
/// ParticleSpriteRenderer.
@MainActor
enum HomeAnimationSprites {
    private static var cache: [String: CGImage] = [:]

    /// The picture for a sprite name, drawn the first time it's asked for.
    static func image(named name: String) -> CGImage? {
        if let cached = cache[name] {
            return cached
        }
        let draw: (CGContext, CGSize) -> Void
        let size: CGSize
        switch name {
        case "meteor_streak": draw = drawMeteorStreak; size = CGSize(width: 220, height: 220)
        case "meteor_star": draw = drawMeteorStar; size = CGSize(width: 128, height: 128)
        case "sunbeam_veil": draw = drawSunbeamVeil; size = CGSize(width: 420, height: 760)
        case "sunbeam_mote": draw = drawSunbeamMote; size = CGSize(width: 96, height: 96)
        case "aurora_silk": draw = drawAuroraSilk; size = CGSize(width: 440, height: 520)
        case "aurora_flare": draw = drawAuroraFlare; size = CGSize(width: 112, height: 112)
        case "sakura_a": draw = drawSakuraFront; size = CGSize(width: 128, height: 128)
        case "sakura_b": draw = drawSakuraCurled; size = CGSize(width: 128, height: 128)
        case "sakura_bokeh": draw = drawSakuraBokeh; size = CGSize(width: 128, height: 128)
        case "snow_a": draw = drawSnowDendrite; size = CGSize(width: 128, height: 128)
        case "snow_b": draw = drawSnowStarPlate; size = CGSize(width: 128, height: 128)
        case "star_cross": draw = drawStarCross; size = CGSize(width: 144, height: 144)
        case "star_octa": draw = drawStarOcta; size = CGSize(width: 128, height: 128)
        case "ember_streak": draw = drawEmberStreak; size = CGSize(width: 128, height: 160)
        case "ember_shard": draw = drawEmberShard; size = CGSize(width: 96, height: 96)
        case "firefly_wisp": draw = drawFireflyWisp; size = CGSize(width: 128, height: 128)
        case "firefly_hex": draw = drawFireflyHex; size = CGSize(width: 128, height: 128)
        case "muse_dot": draw = drawMuseDot; size = CGSize(width: 64, height: 64)
        default: return nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            let cg = context.cgContext
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)
            draw(cg, size)
        }
        guard let cgImage = image.cgImage else {
            return nil
        }
        cache[name] = cgImage
        return cgImage
    }

    // MARK: - Drawing helpers

    private static func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor {
        CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func gradient(_ rgba: [CGFloat], _ locations: [CGFloat]) -> CGGradient {
        let colors = stride(from: 0, to: rgba.count, by: 4).map {
            color(rgba[$0], rgba[$0 + 1], rgba[$0 + 2], rgba[$0 + 3])
        }
        return CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations)!
    }

    /// A four-pointed star with a pinched waist, the glint on most sprites.
    private static func needleStar(_ cg: CGContext, center: CGPoint, rx: CGFloat, ry: CGFloat, waist: CGFloat, color: CGColor) {
        let star = CGMutablePath()
        star.move(to: CGPoint(x: center.x, y: center.y - ry))
        star.addQuadCurve(to: CGPoint(x: center.x + rx, y: center.y), control: CGPoint(x: center.x + waist, y: center.y - waist))
        star.addQuadCurve(to: CGPoint(x: center.x, y: center.y + ry), control: CGPoint(x: center.x + waist, y: center.y + waist))
        star.addQuadCurve(to: CGPoint(x: center.x - rx, y: center.y), control: CGPoint(x: center.x - waist, y: center.y + waist))
        star.addQuadCurve(to: CGPoint(x: center.x, y: center.y - ry), control: CGPoint(x: center.x - waist, y: center.y - waist))
        star.closeSubpath()
        cg.addPath(star)
        cg.setFillColor(color)
        cg.fillPath()
    }

    private static func hexagon(center: CGPoint, radius: CGFloat, softness: CGFloat) -> CGPath {
        let points = (0..<6).map { i -> CGPoint in
            let angle = CGFloat(i) * (.pi / 3) - (.pi / 6)
            return CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
        }
        let path = CGMutablePath()
        if softness <= 0.2 {
            path.move(to: points[0])
            for point in points.dropFirst() {
                path.addLine(to: point)
            }
            path.closeSubpath()
            return path
        }
        for i in 0..<6 {
            let previous = points[(i + 5) % 6], current = points[i], next = points[(i + 1) % 6]
            let v1 = CGPoint(x: previous.x - current.x, y: previous.y - current.y)
            let v2 = CGPoint(x: next.x - current.x, y: next.y - current.y)
            let d1 = max(1, hypot(v1.x, v1.y)), d2 = max(1, hypot(v2.x, v2.y))
            let p1 = CGPoint(x: current.x + v1.x / d1 * softness, y: current.y + v1.y / d1 * softness)
            let p2 = CGPoint(x: current.x + v2.x / d2 * softness, y: current.y + v2.y / d2 * softness)
            if i == 0 {
                path.move(to: p1)
            } else {
                path.addLine(to: p1)
            }
            path.addQuadCurve(to: p2, control: current)
        }
        path.closeSubpath()
        return path
    }

    /// Fades a veil's edges away, so its rectangle never shows.
    private static func softEnvelope(_ cg: CGContext, size: CGSize, insetX: CGFloat, insetY: CGFloat) {
        let w = size.width, h = size.height
        cg.saveGState()
        cg.setBlendMode(.destinationIn)
        let colors: [CGFloat] = [1, 1, 1, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0]
        let horizontal = gradient(colors, [0, insetX / max(1, w), 1 - insetX / max(1, w), 1])
        cg.drawLinearGradient(horizontal, start: .zero, end: CGPoint(x: w, y: 0), options: [])
        let vertical = gradient(colors, [0, insetY / max(1, h), 1 - insetY / max(1, h), 1])
        cg.drawLinearGradient(vertical, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        cg.restoreGState()
    }

    // MARK: - Meteor

    private static func drawMeteorStreak(_ cg: CGContext, size: CGSize) {
        let head = CGPoint(x: 44, y: 176), tail = CGPoint(x: 204, y: 16)
        let n: CGFloat = 0.7071
        cg.saveGState()
        let outer = CGMutablePath()
        outer.move(to: CGPoint(x: head.x - n * 8.5, y: head.y - n * 8.5))
        outer.addLine(to: CGPoint(x: head.x + n * 8.5, y: head.y + n * 8.5))
        outer.addLine(to: tail)
        outer.closeSubpath()
        cg.addPath(outer)
        cg.clip()
        let outerGradient = gradient([0.78, 0.94, 1, 0.44, 0.46, 0.74, 1, 0.22, 0.52, 0.42, 1, 0.08, 0.52, 0.42, 1, 0], [0, 0.28, 0.65, 1])
        cg.drawLinearGradient(outerGradient, start: head, end: tail, options: .drawsBeforeStartLocation)
        cg.restoreGState()

        cg.saveGState()
        let core = CGMutablePath()
        core.move(to: CGPoint(x: head.x - n * 2.8, y: head.y - n * 2.8))
        core.addLine(to: CGPoint(x: head.x + n * 2.8, y: head.y + n * 2.8))
        core.addLine(to: CGPoint(x: tail.x - 16, y: tail.y + 16))
        core.closeSubpath()
        cg.addPath(core)
        cg.clip()
        let coreGradient = gradient([1, 1, 1, 0.98, 0.74, 0.95, 1, 0.72, 0.55, 0.80, 1, 0], [0, 0.40, 1])
        cg.drawLinearGradient(coreGradient, start: head, end: CGPoint(x: tail.x - 16, y: tail.y + 16), options: [])
        cg.restoreGState()

        let glow = gradient([1, 1, 1, 0.92, 0.60, 0.88, 1, 0.42, 0.50, 0.75, 1, 0], [0, 0.35, 1])
        cg.drawRadialGradient(glow, startCenter: head, startRadius: 0, endCenter: head, endRadius: 20, options: [])
        needleStar(cg, center: head, rx: 28, ry: 28, waist: 1.8, color: color(1, 1, 1, 0.96))
    }

    private static func drawMeteorStar(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let glow = gradient([1, 1, 1, 0.60, 0.62, 0.88, 1, 0.22, 0.62, 0.88, 1, 0], [0, 0.40, 1])
        cg.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 24, options: [])
        needleStar(cg, center: center, rx: 52, ry: 44, waist: 2.2, color: color(1, 1, 1, 0.98))
    }

    // MARK: - Sunbeams

    private static func drawSunbeamVeil(_ cg: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        struct Ray { var xTop, xBottom, halfWidthTop, halfWidthBottom, alpha, warmth: CGFloat }
        let rays = [
            Ray(xTop: 95, xBottom: 215, halfWidthTop: 22, halfWidthBottom: 58, alpha: 0.28, warmth: 1.0),
            Ray(xTop: 145, xBottom: 305, halfWidthTop: 30, halfWidthBottom: 74, alpha: 0.34, warmth: 0.94),
            Ray(xTop: 205, xBottom: 365, halfWidthTop: 18, halfWidthBottom: 46, alpha: 0.24, warmth: 0.88),
            Ray(xTop: 65, xBottom: 165, halfWidthTop: 16, halfWidthBottom: 44, alpha: 0.22, warmth: 0.90),
            Ray(xTop: 248, xBottom: 382, halfWidthTop: 14, halfWidthBottom: 36, alpha: 0.20, warmth: 1.0),
        ]
        for ray in rays {
            for step in stride(from: -14, through: 14, by: 2) {
                let fraction = CGFloat(step) / 14
                let falloff = pow(max(0, 1 - fraction * fraction), 1.6)
                let sliceTop = ray.halfWidthTop * (abs(fraction) + 0.14)
                let sliceBottom = ray.halfWidthBottom * (abs(fraction) + 0.14)
                let offsetTop = fraction * ray.halfWidthTop * 0.55
                let offsetBottom = fraction * ray.halfWidthBottom * 0.55
                let path = CGMutablePath()
                path.move(to: CGPoint(x: ray.xTop + offsetTop - sliceTop * 0.35, y: 28))
                path.addLine(to: CGPoint(x: ray.xTop + offsetTop + sliceTop * 0.35, y: 28))
                path.addLine(to: CGPoint(x: ray.xBottom + offsetBottom + sliceBottom * 0.35, y: h - 28))
                path.addLine(to: CGPoint(x: ray.xBottom + offsetBottom - sliceBottom * 0.35, y: h - 28))
                path.closeSubpath()
                cg.saveGState()
                cg.addPath(path)
                cg.clip()
                let a = ray.alpha * falloff * 0.24
                let r: CGFloat = 1.0, g = 0.88 + 0.08 * ray.warmth, b = 0.56 + 0.24 * ray.warmth
                let slice = gradient([r, g, b, 0, r, g, b, a * 1.15, r, g, b, a * 0.72, r, g, b, 0], [0, 0.18, 0.65, 1])
                cg.drawLinearGradient(slice, start: CGPoint(x: ray.xTop, y: 28), end: CGPoint(x: ray.xBottom, y: h - 28), options: [])
                cg.restoreGState()
            }
        }
        softEnvelope(cg, size: size, insetX: min(44, w * 0.11), insetY: min(56, h * 0.08))
    }

    private static func drawSunbeamMote(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let halo = gradient([1, 0.94, 0.72, 0.65, 1, 0.84, 0.44, 0.24, 1, 0.84, 0.44, 0], [0, 0.42, 1])
        cg.drawRadialGradient(halo, startCenter: center, startRadius: 0, endCenter: center, endRadius: 24, options: [])
        cg.saveGState()
        cg.addPath(hexagon(center: center, radius: 22, softness: 2))
        cg.setStrokeColor(color(1, 0.90, 0.60, 0.28))
        cg.setLineWidth(1.6)
        cg.strokePath()
        cg.restoreGState()
        needleStar(cg, center: center, rx: 32, ry: 32, waist: 2.4, color: color(1, 0.97, 0.86, 0.96))
    }

    // MARK: - Aurora

    private static func drawAuroraSilk(_ cg: CGContext, size: CGSize) {
        let w = size.width, h = size.height
        let steps = 96
        let startX: CGFloat = 34, endX = w - 34
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = startX + (endX - startX) * t
            let waveA = sin(t * .pi * 1.9 + 0.4)
            let waveB = cos(t * .pi * 3.2 - 0.5)
            let spineY = h * 0.64 - waveA * 68 + waveB * 22
            let heightUp = 148 + 46 * sin(t * .pi * 2.7 + 1.1)
            let tiltX = -22 + 10 * waveA
            let edgeFade = sin(t * .pi)
            let ripple = 0.45 + 0.55 * pow(abs(sin(t * .pi * 5.2 + 0.7)), 1.3)
            let intensity = pow(edgeFade, 0.75) * ripple
            let r: CGFloat, g: CGFloat, b: CGFloat
            if t < 0.52 {
                let u = t / 0.52
                r = 0.18 + (0.24 - 0.18) * u
                g = 0.98 + (0.86 - 0.98) * u
                b = 0.74 + (1.00 - 0.74) * u
            } else {
                let u = (t - 0.52) / 0.48
                r = 0.24 + (0.78 - 0.24) * u
                g = 0.86 + (0.42 - 0.86) * u
                b = 1.00
            }
            let top = CGPoint(x: x + tiltX, y: max(36, spineY - heightUp))
            let bottom = CGPoint(x: x - tiltX * 0.12, y: min(h - 36, spineY + 26))
            let bandWidth: CGFloat = 11.5
            let band = CGMutablePath()
            band.move(to: CGPoint(x: top.x - bandWidth, y: top.y))
            band.addLine(to: CGPoint(x: top.x + bandWidth, y: top.y))
            band.addLine(to: CGPoint(x: bottom.x + bandWidth * 0.7, y: bottom.y))
            band.addLine(to: CGPoint(x: bottom.x - bandWidth * 0.7, y: bottom.y))
            band.closeSubpath()
            cg.saveGState()
            cg.addPath(band)
            cg.clip()
            let peak = 0.26 * intensity
            let slice = gradient([r, g, b, 0, r, g, b, peak * 0.55, r, g, b, peak, r, g, b, 0], [0, 0.48, 0.84, 1])
            cg.drawLinearGradient(slice, start: top, end: bottom, options: [])
            cg.restoreGState()
        }
        softEnvelope(cg, size: size, insetX: 46, insetY: 46)
    }

    private static func drawAuroraFlare(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let halo = gradient([0.90, 1, 1, 0.65, 0.42, 0.90, 1, 0.28, 0.68, 0.48, 1, 0], [0, 0.42, 1])
        cg.drawRadialGradient(halo, startCenter: center, startRadius: 0, endCenter: center, endRadius: 24, options: [])
        for degrees in [0.0, 60, 120] {
            cg.saveGState()
            cg.translateBy(x: center.x, y: center.y)
            cg.rotate(by: degrees * .pi / 180)
            let blade = CGMutablePath()
            blade.move(to: CGPoint(x: -44, y: 0))
            blade.addQuadCurve(to: CGPoint(x: 44, y: 0), control: CGPoint(x: 0, y: -2.6))
            blade.addQuadCurve(to: CGPoint(x: -44, y: 0), control: CGPoint(x: 0, y: 2.6))
            blade.closeSubpath()
            cg.addPath(blade)
            cg.setFillColor(color(0.96, 1, 1, 0.92))
            cg.fillPath()
            cg.restoreGState()
        }
    }

    // MARK: - Sakura

    private static func drawSakuraFront(_ cg: CGContext, size: CGSize) {
        cg.saveGState()
        cg.translateBy(x: 64, y: 64)
        cg.rotate(by: -0.16)
        let petal = CGMutablePath()
        petal.move(to: CGPoint(x: 0, y: 44))
        petal.addCurve(to: CGPoint(x: 33, y: -20), control1: CGPoint(x: 34, y: 30), control2: CGPoint(x: 44, y: -2))
        petal.addQuadCurve(to: CGPoint(x: 10, y: -40), control: CGPoint(x: 24, y: -38))
        petal.addLine(to: CGPoint(x: 0, y: -26))
        petal.addLine(to: CGPoint(x: -10, y: -40))
        petal.addQuadCurve(to: CGPoint(x: -33, y: -20), control: CGPoint(x: -24, y: -38))
        petal.addCurve(to: CGPoint(x: 0, y: 44), control1: CGPoint(x: -44, y: -2), control2: CGPoint(x: -34, y: 30))
        petal.closeSubpath()
        cg.saveGState()
        cg.addPath(petal)
        cg.clip()
        let fill = gradient([1, 0.48, 0.70, 0.96, 1, 0.78, 0.88, 0.96, 1, 0.95, 0.97, 0.98], [0, 0.50, 1])
        cg.drawLinearGradient(fill, start: CGPoint(x: 0, y: 44), end: CGPoint(x: 0, y: -42), options: [])
        cg.setStrokeColor(color(0.96, 0.36, 0.62, 0.30))
        cg.setLineWidth(1.4)
        cg.setLineCap(.round)
        for dx in [-14.0, 0, 14] {
            let vein = CGMutablePath()
            vein.move(to: CGPoint(x: 0, y: 36))
            vein.addQuadCurve(to: CGPoint(x: dx, y: -18), control: CGPoint(x: dx * 0.7, y: 12))
            cg.addPath(vein)
            cg.strokePath()
        }
        cg.restoreGState()
        cg.restoreGState()
    }

    private static func drawSakuraCurled(_ cg: CGContext, size: CGSize) {
        cg.saveGState()
        cg.translateBy(x: 64, y: 64)
        cg.rotate(by: 0.36)
        let body = CGMutablePath()
        body.move(to: CGPoint(x: -6, y: 46))
        body.addCurve(to: CGPoint(x: 16, y: -42), control1: CGPoint(x: 34, y: 20), control2: CGPoint(x: 34, y: -22))
        body.addQuadCurve(to: CGPoint(x: 4, y: -44), control: CGPoint(x: 10, y: -48))
        body.addCurve(to: CGPoint(x: -6, y: 46), control1: CGPoint(x: -10, y: -12), control2: CGPoint(x: -18, y: 22))
        body.closeSubpath()
        cg.saveGState()
        cg.addPath(body)
        cg.clip()
        let fill = gradient([0.96, 0.42, 0.66, 0.95, 1, 0.76, 0.87, 0.95, 1, 0.95, 0.98, 0.98], [0, 0.55, 1])
        cg.drawLinearGradient(fill, start: CGPoint(x: -8, y: 46), end: CGPoint(x: 16, y: -44), options: [])
        cg.restoreGState()
        let rim = CGMutablePath()
        rim.move(to: CGPoint(x: -4, y: 38))
        rim.addCurve(to: CGPoint(x: 6, y: -38), control1: CGPoint(x: 8, y: 12), control2: CGPoint(x: 12, y: -16))
        cg.addPath(rim)
        cg.setStrokeColor(color(1, 0.96, 0.98, 0.85))
        cg.setLineWidth(2.4)
        cg.setLineCap(.round)
        cg.strokePath()
        cg.restoreGState()
    }

    private static func drawSakuraBokeh(_ cg: CGContext, size: CGSize) {
        cg.saveGState()
        cg.translateBy(x: 64, y: 64)
        cg.rotate(by: 0.24)
        let bokeh = CGMutablePath()
        bokeh.move(to: CGPoint(x: 0, y: 50))
        bokeh.addCurve(to: CGPoint(x: 40, y: -22), control1: CGPoint(x: 42, y: 36), control2: CGPoint(x: 52, y: -2))
        bokeh.addQuadCurve(to: CGPoint(x: 12, y: -46), control: CGPoint(x: 28, y: -44))
        bokeh.addLine(to: CGPoint(x: 0, y: -30))
        bokeh.addLine(to: CGPoint(x: -12, y: -46))
        bokeh.addQuadCurve(to: CGPoint(x: -40, y: -22), control: CGPoint(x: -28, y: -44))
        bokeh.addCurve(to: CGPoint(x: 0, y: 50), control1: CGPoint(x: -52, y: -2), control2: CGPoint(x: -42, y: 36))
        bokeh.closeSubpath()
        cg.setShadow(offset: .zero, blur: 10, color: color(1, 0.72, 0.84, 0.45))
        cg.addPath(bokeh)
        cg.clip()
        let fill = gradient([1, 0.88, 0.93, 0.44, 1, 0.70, 0.84, 0.26, 1, 0.70, 0.84, 0.04], [0, 0.58, 1])
        cg.drawRadialGradient(fill, startCenter: .zero, startRadius: 4, endCenter: .zero, endRadius: 54, options: [])
        cg.restoreGState()
    }

    // MARK: - Snow

    private static func drawSnowDendrite(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: 64, y: 64)
        let frost = gradient([0.92, 0.97, 1, 0.34, 0.86, 0.94, 1, 0], [0, 1])
        cg.drawRadialGradient(frost, startCenter: center, startRadius: 0, endCenter: center, endRadius: 46, options: [])
        cg.setStrokeColor(color(0.96, 0.99, 1, 0.98))
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.addPath(hexagon(center: center, radius: 10.5, softness: 0))
        cg.setLineWidth(2)
        cg.strokePath()
        for k in 0..<6 {
            cg.saveGState()
            cg.translateBy(x: center.x, y: center.y)
            cg.rotate(by: CGFloat(k) * (.pi / 3))
            cg.setLineWidth(2.8)
            cg.move(to: .zero)
            cg.addLine(to: CGPoint(x: 0, y: 51))
            cg.strokePath()
            let twigs: [(r: CGFloat, length: CGFloat, width: CGFloat)] = [(17, 15, 2.2), (30, 12.5, 2.0), (41, 8, 1.7)]
            for twig in twigs {
                cg.setLineWidth(twig.width)
                let dx = twig.length * 0.866, dy = twig.length * 0.50
                cg.move(to: CGPoint(x: 0, y: twig.r))
                cg.addLine(to: CGPoint(x: -dx, y: twig.r + dy))
                cg.move(to: CGPoint(x: 0, y: twig.r))
                cg.addLine(to: CGPoint(x: dx, y: twig.r + dy))
                cg.strokePath()
            }
            cg.restoreGState()
        }
    }

    private static func drawSnowStarPlate(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: 64, y: 64)
        let frost = gradient([0.94, 0.98, 1, 0.36, 0.88, 0.95, 1, 0], [0, 1])
        cg.drawRadialGradient(frost, startCenter: center, startRadius: 0, endCenter: center, endRadius: 42, options: [])
        for k in 0..<6 {
            cg.saveGState()
            cg.translateBy(x: center.x, y: center.y)
            cg.rotate(by: CGFloat(k) * (.pi / 3))
            let needle = CGMutablePath()
            needle.move(to: CGPoint(x: 0, y: 4))
            needle.addLine(to: CGPoint(x: -6.5, y: 24))
            needle.addLine(to: CGPoint(x: 0, y: 45))
            needle.addLine(to: CGPoint(x: 6.5, y: 24))
            needle.closeSubpath()
            cg.addPath(needle)
            cg.setFillColor(color(0.96, 0.99, 1, 0.94))
            cg.fillPath()
            cg.restoreGState()

            cg.saveGState()
            cg.translateBy(x: center.x, y: center.y)
            cg.rotate(by: CGFloat(k) * (.pi / 3) + (.pi / 6))
            cg.setStrokeColor(color(0.92, 0.97, 1, 0.85))
            cg.setLineWidth(2.2)
            cg.setLineCap(.round)
            cg.move(to: CGPoint(x: 0, y: 6))
            cg.addLine(to: CGPoint(x: 0, y: 22))
            cg.strokePath()
            cg.restoreGState()
        }
    }

    // MARK: - Starlight

    private static func drawStarCross(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let halo = gradient([1, 1, 1, 0.72, 0.66, 0.88, 1, 0.28, 0.66, 0.88, 1, 0], [0, 0.36, 1])
        cg.drawRadialGradient(halo, startCenter: center, startRadius: 0, endCenter: center, endRadius: 24, options: [])
        needleStar(cg, center: center, rx: 66, ry: 46, waist: 2, color: color(0.98, 0.99, 1, 0.98))
        cg.saveGState()
        cg.translateBy(x: center.x, y: center.y)
        cg.rotate(by: .pi / 4)
        needleStar(cg, center: .zero, rx: 22, ry: 22, waist: 1.1, color: color(0.88, 0.95, 1, 0.75))
        cg.restoreGState()
    }

    private static func drawStarOcta(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let halo = gradient([1, 0.99, 0.94, 0.68, 1, 0.88, 0.72, 0.24, 0.82, 0.90, 1, 0], [0, 0.38, 1])
        cg.drawRadialGradient(halo, startCenter: center, startRadius: 0, endCenter: center, endRadius: 24, options: [])
        needleStar(cg, center: center, rx: 54, ry: 54, waist: 2.2, color: color(1, 0.99, 0.96, 0.98))
        cg.saveGState()
        cg.translateBy(x: center.x, y: center.y)
        cg.rotate(by: .pi / 4)
        needleStar(cg, center: .zero, rx: 34, ry: 34, waist: 1.8, color: color(0.94, 0.97, 1, 0.88))
        cg.restoreGState()
    }

    // MARK: - Embers

    private static func drawEmberStreak(_ cg: CGContext, size: CGSize) {
        let head = CGPoint(x: 68, y: 22), tail = CGPoint(x: 54, y: 144)
        cg.saveGState()
        let outer = CGMutablePath()
        outer.move(to: CGPoint(x: head.x - 6.5, y: head.y))
        outer.addLine(to: CGPoint(x: head.x + 6.5, y: head.y))
        outer.addQuadCurve(to: tail, control: CGPoint(x: 66, y: 84))
        outer.addQuadCurve(to: CGPoint(x: head.x - 6.5, y: head.y), control: CGPoint(x: 56, y: 84))
        outer.closeSubpath()
        cg.addPath(outer)
        cg.clip()
        let outerGradient = gradient([1, 0.95, 0.70, 0.75, 1, 0.48, 0.12, 0.45, 0.92, 0.20, 0.04, 0], [0, 0.35, 1])
        cg.drawLinearGradient(outerGradient, start: head, end: tail, options: .drawsBeforeStartLocation)
        cg.restoreGState()

        cg.saveGState()
        let core = CGMutablePath()
        core.move(to: CGPoint(x: head.x - 2.4, y: head.y))
        core.addLine(to: CGPoint(x: head.x + 2.4, y: head.y))
        core.addQuadCurve(to: CGPoint(x: tail.x + 2, y: tail.y - 14), control: CGPoint(x: 64, y: 78))
        core.closeSubpath()
        cg.addPath(core)
        cg.clip()
        let coreGradient = gradient([1, 0.99, 0.90, 1, 1, 0.72, 0.22, 0.85, 1, 0.36, 0.08, 0], [0, 0.45, 1])
        cg.drawLinearGradient(coreGradient, start: head, end: CGPoint(x: tail.x + 2, y: tail.y - 14), options: [])
        cg.restoreGState()

        let glow = gradient([1, 0.98, 0.88, 0.96, 1, 0.62, 0.20, 0.45, 1, 0.35, 0.05, 0], [0, 0.40, 1])
        cg.drawRadialGradient(glow, startCenter: head, startRadius: 0, endCenter: head, endRadius: 13, options: [])
    }

    private static func drawEmberShard(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: 48, y: 48)
        let glow = gradient([1, 0.56, 0.14, 0.52, 1, 0.34, 0.06, 0], [0, 1])
        cg.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 28, options: [])
        let points = [CGPoint(x: 48, y: 26), CGPoint(x: 68, y: 38), CGPoint(x: 62, y: 63), CGPoint(x: 41, y: 69), CGPoint(x: 29, y: 47)]
        let shard = CGMutablePath()
        shard.move(to: points[0])
        for point in points.dropFirst() {
            shard.addLine(to: point)
        }
        shard.closeSubpath()
        cg.saveGState()
        cg.addPath(shard)
        cg.clip()
        let fill = gradient([1, 0.96, 0.72, 1, 1, 0.54, 0.14, 0.95, 0.85, 0.22, 0.06, 0.90], [0, 0.50, 1])
        cg.drawLinearGradient(fill, start: CGPoint(x: 66, y: 32), end: CGPoint(x: 34, y: 66), options: [])
        cg.restoreGState()
    }

    // MARK: - Fireflies

    private static func drawFireflyWisp(_ cg: CGContext, size: CGSize) {
        let head = CGPoint(x: 80, y: 40), tail = CGPoint(x: 24, y: 102)
        cg.saveGState()
        let wake = CGMutablePath()
        wake.move(to: CGPoint(x: head.x - 4, y: head.y - 4))
        wake.addCurve(to: tail, control1: CGPoint(x: 66, y: 74), control2: CGPoint(x: 40, y: 74))
        wake.addCurve(to: CGPoint(x: head.x + 5, y: head.y + 5), control1: CGPoint(x: 46, y: 80), control2: CGPoint(x: 72, y: 78))
        wake.closeSubpath()
        cg.addPath(wake)
        cg.clip()
        let fill = gradient([0.96, 1, 0.62, 0.85, 0.72, 0.98, 0.36, 0.42, 0.55, 0.92, 0.28, 0], [0, 0.45, 1])
        cg.drawLinearGradient(fill, start: head, end: tail, options: .drawsBeforeStartLocation)
        cg.restoreGState()
        let glow = gradient([1, 1, 0.88, 0.98, 0.86, 1, 0.48, 0.52, 0.64, 0.94, 0.32, 0], [0, 0.32, 1])
        cg.drawRadialGradient(glow, startCenter: head, startRadius: 0, endCenter: head, endRadius: 24, options: [])
    }

    /// Muse's snowfall dot (2.0.0.115): a soft
    /// round dot, bright core fading out — no
    /// flake shape.
    private static func drawMuseDot(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let g = gradient([1, 1, 1, 1, 1, 1, 1, 0.55, 1, 1, 1, 0], [0, 0.45, 1])
        cg.drawRadialGradient(g, startCenter: center, startRadius: 0,
                              endCenter: center, endRadius: size.width / 2,
                              options: [])
    }

    private static func drawFireflyHex(_ cg: CGContext, size: CGSize) {
        let center = CGPoint(x: 64, y: 64)
        let hex = hexagon(center: center, radius: 44, softness: 3.5)
        cg.saveGState()
        cg.addPath(hex)
        cg.setFillColor(color(0.92, 0.98, 0.56, 0.22))
        cg.fillPath()
        cg.addPath(hex)
        cg.setStrokeColor(color(0.98, 1, 0.72, 0.52))
        cg.setLineWidth(2.8)
        cg.strokePath()
        cg.restoreGState()
    }
}
