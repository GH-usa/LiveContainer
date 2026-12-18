//
//  APKIconRenderer.swift
//  LiveContainerSwiftUI
//
//  Turning an APK's icon into the square PNG the Home Screen icon
//  pipeline caches: the densest raster the APK ships when it has
//  one, else its adaptive icon composited the way Android does —
//  background and foreground layers on a 108dp canvas, the middle
//  72dp kept. A foreground drawn as a vector drawable is rendered
//  from its paths.
//

import UIKit

enum APKIconRenderer {
    /// The icon for a resource id as PNG data, or nil when nothing
    /// readable stands behind it.
    static func renderIcon(resourceID: UInt32, resources: APKResources, zip: APKZip) -> Data? {
        let values = resources.valuesByDensity(forResource: resourceID)
        // A raster beats the adaptive XML: it is the finished art.
        for (_, value) in values.reversed() {
            guard case .string(let path) = value,
                  isRasterPath(path),
                  let data = zip.data(forEntry: path),
                  let image = UIImage(data: data) else {
                continue
            }
            return normalizedPNG(image)
        }
        for (_, value) in values.reversed() {
            guard case .string(let path) = value, path.hasSuffix(".xml"),
                  let data = zip.data(forEntry: path),
                  let image = renderAdaptiveIcon(xmlData: data, resources: resources, zip: zip) else {
                continue
            }
            return normalizedPNG(image)
        }
        // The icon may itself be a plain drawable reference chain.
        if case .string(let path)? = resources.resolvedValue(forResource: resourceID),
           let data = zip.data(forEntry: path),
           let image = UIImage(data: data) {
            return normalizedPNG(image)
        }
        return nil
    }

    private static func isRasterPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".png") || lower.hasSuffix(".webp")
            || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
    }

    /// The image at the size the Home Screen cache keeps, PNG.
    private static func normalizedPNG(_ image: UIImage) -> Data? {
        let side: CGFloat = 512
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return rendered.pngData()
    }

    /// An adaptive icon: layers on a 108dp canvas, center 72dp kept.
    private static func renderAdaptiveIcon(xmlData: Data, resources: APKResources, zip: APKZip) -> UIImage? {
        guard let root = parseAPKBinaryXML(xmlData), root.name == "adaptive-icon" else {
            return nil
        }
        let canvas: CGFloat = 432
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let full = UIGraphicsImageRenderer(size: CGSize(width: canvas, height: canvas), format: format).image { context in
            for layerName in ["background", "foreground"] {
                guard let layer = root.children.first(where: { $0.name == layerName }),
                      let drawable = layer.attributes["drawable"] else {
                    continue
                }
                drawLayer(drawable, resources: resources, zip: zip, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), context: context.cgContext)
            }
        }
        // Android shows the middle 72 of the 108 canvas.
        let inset = canvas * (18.0 / 108.0)
        let visible = CGRect(x: inset, y: inset, width: canvas - inset * 2, height: canvas - inset * 2)
        guard let cropped = full.cgImage?.cropping(to: visible) else {
            return full
        }
        return UIImage(cgImage: cropped)
    }

    private static func drawLayer(_ value: APKValue, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        switch value {
        case .color(let argb):
            context.setFillColor(UIColor(argb: argb).cgColor)
            context.fill(rect)
        case .reference(let id):
            if let color = resources.color(forResource: id) {
                context.setFillColor(UIColor(argb: color).cgColor)
                context.fill(rect)
                return
            }
            guard case .string(let path)? = resources.resolvedValue(forResource: id),
                  let data = zip.data(forEntry: path) else {
                return
            }
            if isRasterPath(path), let image = UIImage(data: data) {
                image.draw(in: rect)
            } else if path.hasSuffix(".xml") {
                APKVectorRenderer.draw(xmlData: data, resources: resources, in: rect, context: context)
            }
        case .string(let path):
            if let data = zip.data(forEntry: path), let image = UIImage(data: data) {
                image.draw(in: rect)
            }
        default:
            break
        }
    }
}

extension UIColor {
    /// An Android ARGB color value.
    convenience init(argb: UInt32) {
        self.init(
            red: CGFloat((argb >> 16) & 0xff) / 255,
            green: CGFloat((argb >> 8) & 0xff) / 255,
            blue: CGFloat(argb & 0xff) / 255,
            alpha: CGFloat((argb >> 24) & 0xff) / 255
        )
    }
}

/// Rendering a vector drawable: its paths, filled and stroked,
/// groups carrying their transforms. Enough of the format for the
/// foregrounds adaptive icons are drawn with.
enum APKVectorRenderer {
    static func draw(xmlData: Data, resources: APKResources, in rect: CGRect, context: CGContext) {
        guard let root = parseAPKBinaryXML(xmlData), root.name == "vector" else {
            return
        }
        let viewportWidth = dimension(root.attributes["viewportWidth"]) ?? 108
        let viewportHeight = dimension(root.attributes["viewportHeight"]) ?? 108
        guard viewportWidth > 0, viewportHeight > 0 else {
            return
        }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / viewportWidth, y: rect.height / viewportHeight)
        for child in root.children {
            drawNode(child, resources: resources, context: context)
        }
        context.restoreGState()
    }

    private static func drawNode(_ node: APKXMLElement, resources: APKResources, context: CGContext) {
        switch node.name {
        case "group":
            context.saveGState()
            let pivotX = dimension(node.attributes["pivotX"]) ?? 0
            let pivotY = dimension(node.attributes["pivotY"]) ?? 0
            let translateX = dimension(node.attributes["translateX"]) ?? 0
            let translateY = dimension(node.attributes["translateY"]) ?? 0
            let scaleX = dimension(node.attributes["scaleX"]) ?? 1
            let scaleY = dimension(node.attributes["scaleY"]) ?? 1
            let rotation = dimension(node.attributes["rotation"]) ?? 0
            context.translateBy(x: pivotX + translateX, y: pivotY + translateY)
            context.rotate(by: rotation * .pi / 180)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -pivotX, y: -pivotY)
            for child in node.children {
                drawNode(child, resources: resources, context: context)
            }
            context.restoreGState()
        case "path":
            guard case .string(let pathData)? = node.attributes["pathData"],
                  let path = parsePathData(pathData) else {
                return
            }
            let fill = color(node.attributes["fillColor"], resources: resources)
            let stroke = color(node.attributes["strokeColor"], resources: resources)
            let fillAlpha = dimension(node.attributes["fillAlpha"]) ?? 1
            let strokeAlpha = dimension(node.attributes["strokeAlpha"]) ?? 1
            let strokeWidth = dimension(node.attributes["strokeWidth"]) ?? 0
            let evenOdd = node.attributes["fillType"] == .integer(1)
            context.saveGState()
            context.addPath(path)
            if let fill {
                context.setFillColor(fill.withAlphaComponent(fillAlpha).cgColor)
                context.fillPath(using: evenOdd ? .evenOdd : .winding)
                context.addPath(path)
            }
            if let stroke, strokeWidth > 0 {
                context.setStrokeColor(stroke.withAlphaComponent(strokeAlpha).cgColor)
                context.setLineWidth(strokeWidth)
                // strokeLineCap: 0 butt, 1 round, 2 square;
                // strokeLineJoin: 0 miter, 1 round, 2 bevel.
                if case .integer(let cap)? = node.attributes["strokeLineCap"] {
                    context.setLineCap([.butt, .round, .square][min(max(cap, 0), 2)])
                }
                if case .integer(let join)? = node.attributes["strokeLineJoin"] {
                    context.setLineJoin([.miter, .round, .bevel][min(max(join, 0), 2)])
                }
                if let miter = dimension(node.attributes["strokeMiterLimit"]) {
                    context.setMiterLimit(miter)
                }
                context.strokePath()
            }
            context.restoreGState()
        default:
            break
        }
    }

    private static func color(_ value: APKValue?, resources: APKResources) -> UIColor? {
        switch value {
        case .color(let argb)?:
            return UIColor(argb: argb)
        case .reference(let id)?:
            return resources.color(forResource: id).map(UIColor.init(argb:))
        case .string(let hex)?:
            return UIColor(androidHex: hex)
        default:
            return nil
        }
    }

    private static func dimension(_ value: APKValue?) -> CGFloat? {
        switch value {
        case .dimension(let number)?:
            return CGFloat(number)
        case .integer(let number)?:
            return CGFloat(number)
        default:
            return nil
        }
    }

    /// An SVG-style path string as a CGPath. The commands vector
    /// drawables use: M, L, H, V, C, S, Q, T, A, Z, both cases.
    static func parsePathData(_ string: String) -> CGPath? {
        var scanner = PathScanner(string)
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: Character = "M"
        var firstMove = true

        func point(relative: Bool) -> CGPoint? {
            guard let x = scanner.number(), let y = scanner.number() else {
                return nil
            }
            return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        }

        while let token = scanner.nextCommandOrNumber() {
            switch token {
            case .command(let letter):
                command = letter
                if letter == "Z" || letter == "z" {
                    path.closeSubpath()
                    current = start
                    lastControl = nil
                }
                continue
            case .number(let value):
                scanner.pushBack(value)
            }
            let relative = command.isLowercase
            switch command.uppercased() {
            case "M":
                guard let p = point(relative: relative && !firstMove) else { return path }
                path.move(to: p)
                current = p
                start = p
                firstMove = false
                command = relative ? "l" : "L"
                lastControl = nil
            case "L":
                guard let p = point(relative: relative) else { return path }
                path.addLine(to: p)
                current = p
                lastControl = nil
            case "H":
                guard let x = scanner.number() else { return path }
                current.x = relative ? current.x + x : x
                path.addLine(to: current)
                lastControl = nil
            case "V":
                guard let y = scanner.number() else { return path }
                current.y = relative ? current.y + y : y
                path.addLine(to: current)
                lastControl = nil
            case "C":
                guard let c1 = point(relative: relative), let c2 = point(relative: relative), let p = point(relative: relative) else { return path }
                path.addCurve(to: p, control1: c1, control2: c2)
                lastControl = c2
                current = p
            case "S":
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let c2 = point(relative: relative), let p = point(relative: relative) else { return path }
                path.addCurve(to: p, control1: c1, control2: c2)
                lastControl = c2
                current = p
            case "Q":
                guard let c = point(relative: relative), let p = point(relative: relative) else { return path }
                path.addQuadCurve(to: p, control: c)
                lastControl = c
                current = p
            case "T":
                let c = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let p = point(relative: relative) else { return path }
                path.addQuadCurve(to: p, control: c)
                lastControl = c
                current = p
            case "A":
                guard let rx = scanner.number(), let ry = scanner.number(), let rotation = scanner.number(),
                      let largeArc = scanner.flag(), let sweep = scanner.flag(),
                      let p = point(relative: relative) else { return path }
                addArc(to: path, from: current, to: p, rx: rx, ry: ry, rotation: rotation, largeArc: largeArc, sweep: sweep)
                current = p
                lastControl = nil
            default:
                return path
            }
        }
        return path
    }

    /// An elliptical arc in endpoint form, as cubic segments.
    private static func addArc(to path: CGMutablePath, from: CGPoint, to: CGPoint, rx: CGFloat, ry: CGFloat, rotation: CGFloat, largeArc: Bool, sweep: Bool) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, from != to else {
            path.addLine(to: to)
            return
        }
        let phi = rotation * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (from.x - to.x) / 2, dy = (from.y - to.y) / 2
        let x1p = cosPhi * dx + sinPhi * dy
        let y1p = -sinPhi * dx + cosPhi * dy
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1 {
            let scale = sqrt(lambda)
            rx *= scale
            ry *= scale
        }
        let sign: CGFloat = (largeArc != sweep) ? 1 : -1
        let numerator = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
        let denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        let factor = sign * sqrt(max(0, numerator / denominator))
        let cxp = factor * rx * y1p / ry
        let cyp = factor * -ry * x1p / rx
        let center = CGPoint(
            x: cosPhi * cxp - sinPhi * cyp + (from.x + to.x) / 2,
            y: sinPhi * cxp + cosPhi * cyp + (from.y + to.y) / 2
        )
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let length = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            var a = acos(min(1, max(-1, dot / length)))
            if ux * vy - uy * vx < 0 {
                a = -a
            }
            return a
        }
        let startAngle = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
        var sweepAngle = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
        if !sweep, sweepAngle > 0 {
            sweepAngle -= 2 * .pi
        } else if sweep, sweepAngle < 0 {
            sweepAngle += 2 * .pi
        }
        let segments = max(1, Int(ceil(abs(sweepAngle) / (.pi / 2))))
        let step = sweepAngle / CGFloat(segments)
        let kappa = 4.0 / 3.0 * tan(step / 4)
        var theta = startAngle
        var previous = from
        for _ in 0..<segments {
            let next = theta + step
            func pointAt(_ t: CGFloat) -> CGPoint {
                CGPoint(
                    x: center.x + rx * cos(t) * cosPhi - ry * sin(t) * sinPhi,
                    y: center.y + rx * cos(t) * sinPhi + ry * sin(t) * cosPhi
                )
            }
            func derivativeAt(_ t: CGFloat) -> CGPoint {
                CGPoint(
                    x: -rx * sin(t) * cosPhi - ry * cos(t) * sinPhi,
                    y: -rx * sin(t) * sinPhi + ry * cos(t) * cosPhi
                )
            }
            let end = pointAt(next)
            let d1 = derivativeAt(theta)
            let d2 = derivativeAt(next)
            path.addCurve(
                to: end,
                control1: CGPoint(x: previous.x + kappa * d1.x, y: previous.y + kappa * d1.y),
                control2: CGPoint(x: end.x - kappa * d2.x, y: end.y - kappa * d2.y)
            )
            previous = end
            theta = next
        }
    }
}

/// Splits a path string into commands and numbers. Numbers may run
/// together where a sign or a second dot starts the next one, and
/// arc flags are single digits that may touch their neighbours.
private struct PathScanner {
    enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private let characters: [Character]
    private var index = 0
    private var pushedBack: CGFloat?

    init(_ string: String) {
        characters = Array(string)
    }

    mutating func pushBack(_ value: CGFloat) {
        pushedBack = value
    }

    mutating func nextCommandOrNumber() -> Token? {
        if let pushedBack {
            self.pushedBack = nil
            return .number(pushedBack)
        }
        skipSeparators()
        guard index < characters.count else {
            return nil
        }
        let character = characters[index]
        if character.isLetter {
            index += 1
            return .command(character)
        }
        return number().map(Token.number)
    }

    mutating func number() -> CGFloat? {
        if let pushedBack {
            self.pushedBack = nil
            return pushedBack
        }
        skipSeparators()
        var text = ""
        var sawDot = false
        var sawDigit = false
        if index < characters.count, characters[index] == "-" || characters[index] == "+" {
            text.append(characters[index])
            index += 1
        }
        while index < characters.count {
            let character = characters[index]
            if character.isNumber {
                sawDigit = true
                text.append(character)
                index += 1
            } else if character == ".", !sawDot {
                sawDot = true
                text.append(character)
                index += 1
            } else if (character == "e" || character == "E"), sawDigit {
                text.append(character)
                index += 1
                if index < characters.count, characters[index] == "-" || characters[index] == "+" {
                    text.append(characters[index])
                    index += 1
                }
            } else {
                break
            }
        }
        guard sawDigit, let value = Double(text) else {
            return nil
        }
        return CGFloat(value)
    }

    /// An arc flag: one digit, 0 or 1.
    mutating func flag() -> Bool? {
        skipSeparators()
        guard index < characters.count, characters[index] == "0" || characters[index] == "1" else {
            return nil
        }
        let value = characters[index] == "1"
        index += 1
        return value
    }

    private mutating func skipSeparators() {
        while index < characters.count {
            let character = characters[index]
            if character == " " || character == "," || character == "\n" || character == "\t" || character == "\r" {
                index += 1
            } else {
                break
            }
        }
    }
}

extension UIColor {
    /// A color written the Android way: #RGB, #ARGB, #RRGGBB, #AARRGGBB.
    convenience init?(androidHex hex: String) {
        var text = hex
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        guard let value = UInt32(text, radix: 16) else {
            return nil
        }
        switch text.count {
        case 3:
            self.init(argb: 0xff000000
                | ((value >> 8) & 0xf) * 0x110000
                | ((value >> 4) & 0xf) * 0x1100
                | (value & 0xf) * 0x11)
        case 4:
            self.init(argb: ((value >> 12) & 0xf) * 0x11000000
                | ((value >> 8) & 0xf) * 0x110000
                | ((value >> 4) & 0xf) * 0x1100
                | (value & 0xf) * 0x11)
        case 6:
            self.init(argb: 0xff000000 | value)
        case 8:
            self.init(argb: value)
        default:
            return nil
        }
    }
}
