//
//  APKIconRenderer.swift
//  LiveContainerSwiftUI
//
//  Turning an APK's icon into the square PNG the Home Screen icon
//  pipeline caches: its adaptive icon composited the way Android
//  does — background and foreground layers on a 108dp canvas, the
//  middle 96dp kept — or the densest raster it ships. A foreground
//  drawn as a vector drawable is rendered from its paths. Either
//  way the result is normalized onto one canvas, one squircle
//  and one glyph size, so desktop APK icons sit alike.
//

import UIKit

enum APKIconRenderer {
    /// An APK raster decoded to plain RGBA pixels. Palette PNGs
    /// (color type 3, the pngquant output many APK icons are)
    /// come back from UIImage(data:) as indexed images whose
    /// transparent palette entries carry garbage RGB; drawing
    /// them drops the alpha and the garbage shows as a solid
    /// ground (2.0.0.56: Pinduoduo's transparent entry is a
    /// muted green, so its icon rendered green). Decoding
    /// through ImageIO's thumbnail path expands the palette
    /// and honors tRNS, so transparency survives.
    static func decodedImage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1024,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: image)
    }

    /// The icon for a resource id as PNG data, or nil when nothing
    /// readable stands behind it. The adaptive icon wins when the
    /// APK ships one (2.0.0.35): its layers composite to the art
    /// Android launchers show, while the legacy raster beside it
    /// is often a small unmasked square — the mix of the two was
    /// why desktop APK icons looked inconsistent. Every result
    /// goes through the normalization below, so all desktop APK
    /// icons share one canvas, one squircle and one glyph size.
    static func renderIcon(resourceID: UInt32, resources: APKResources, zip: APKZip) -> Data? {
        let values = resources.valuesByDensity(forResource: resourceID)
        var adaptiveImage: UIImage?
        for (_, value) in values.reversed() {
            guard case .string(let path) = value, path.hasSuffix(".xml"),
                  let data = zip.data(forEntry: path),
                  let image = renderAdaptiveIcon(xmlData: data, resources: resources, zip: zip) else {
                continue
            }
            adaptiveImage = image
            break
        }
        var rasterImage: UIImage?
        for (_, value) in values.reversed() {
            guard case .string(let path) = value,
                  isRasterPath(path),
                  let data = zip.data(forEntry: path),
                  let image = decodedImage(data) else {
                continue
            }
            rasterImage = image
            break
        }
        if let adaptiveImage {
            // An adaptive icon whose foreground drew nothing, or
            // whose art sits far smaller than the raster beside
            // it, is a broken composite — a plain-color square or
            // a shrunken glyph on the desktop (2.0.0.37). The
            // raster is the icon Android shipped for launchers
            // without adaptive support, so it wins then.
            if let rasterImage, adaptiveLooksBroken(adaptiveImage, raster: rasterImage) {
                return normalizedPNG(rasterImage, adaptive: false)
            }
            return normalizedPNG(adaptiveImage, adaptive: true)
        }
        if let rasterImage {
            return normalizedPNG(rasterImage, adaptive: false)
        }
        // The icon may itself be a plain drawable reference chain.
        if case .string(let path)? = resources.resolvedValue(forResource: resourceID),
           let data = zip.data(forEntry: path),
           let image = decodedImage(data) {
            return normalizedPNG(image, adaptive: false)
        }
        return nil
    }

    /// Whether an adaptive composite lost its art: the ink (the
    /// pixels standing off the ground color) is missing entirely,
    /// or covers far less of the canvas than the raster's ink
    /// does. Either way the composite is not the icon its APK
    /// means to show, and the raster takes its place.
    private static func adaptiveLooksBroken(_ adaptive: UIImage, raster: UIImage) -> Bool {
        guard let adaptiveInk = PixelBuffer(image: adaptive, side: 256)?.inkOccupancy() else {
            return false
        }
        if adaptiveInk < 0.01 {
            return true
        }
        guard adaptiveInk < 0.40,
              let rasterInk = PixelBuffer(image: raster.uprighted(), side: 256)?.inkOccupancy() else {
            return false
        }
        return rasterInk > adaptiveInk + 0.20
    }

    private static func isRasterPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasSuffix(".png") || lower.hasSuffix(".webp")
            || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
    }

    /// The icon normalized for the desktop (2.0.0.35), PNG at
    /// 1024: the iOS squircle (22.37% continuous corner), and
    /// one glyph size across icons — a glyph on a solid ground
    /// is extracted and scaled so its long edge is 68.4% of the
    /// canvas, centered on its sampled ground color; artwork
    /// cover-fills the canvas. Adaptive icons arrive already
    /// composited and cropped, their glyph at the same 68%
    /// by construction, so they only take the canvas and clip.
    /// The Android badge is drawn over the result by the Home
    /// Screen, never baked in.
    static func normalizedPNG(_ image: UIImage, adaptive: Bool) -> Data? {
        normalize(image, adaptive: adaptive)?.pngData()
    }

    static func normalize(_ image: UIImage, adaptive: Bool) -> UIImage? {
        // Everything below reads the image's raw pixels or draws
        // it into a fresh canvas; an image carrying an EXIF-style
        // orientation would come out turned or flipped there
        // (2.0.0.37). Upright it first, once.
        let image = image.uprighted()
        let canvas: CGFloat = 1024
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: canvas, height: canvas), format: format)
        if adaptive {
            return renderer.image { context in
                clipSquircle(context.cgContext, side: canvas)
                drawCoverFill(image, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), overscan: 1)
            }
        }
        guard let analysis = IconAnalysis(image: image) else {
            return renderer.image { context in
                clipSquircle(context.cgContext, side: canvas)
                drawCoverFill(image, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), overscan: 1.05)
            }
        }
        return renderer.image { context in
            let cg = context.cgContext
            clipSquircle(cg, side: canvas)
            switch analysis.kind {
            case .glyph(let background, let glyph):
                cg.setFillColor(background.cgColor)
                cg.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
                let target: CGFloat = 700
                let scale = target / max(glyph.size.width, glyph.size.height)
                let size = CGSize(width: glyph.size.width * scale, height: glyph.size.height * scale)
                glyph.draw(in: CGRect(x: (canvas - size.width) / 2, y: (canvas - size.height) / 2,
                                      width: size.width, height: size.height))
            case .cover(let content):
                drawCoverFill(content, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), overscan: 1)
            case .artwork(let base):
                cg.setFillColor(base.cgColor)
                cg.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
                drawCoverFill(image, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), overscan: 1.05)
            }
        }
    }

    private static func clipSquircle(_ context: CGContext, side: CGFloat) {
        let path = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: side, height: side),
                                cornerRadius: side * 0.2237)
        context.addPath(path.cgPath)
        context.clip()
    }

    private static func drawCoverFill(_ image: UIImage, in rect: CGRect, overscan: CGFloat) {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return }
        let scale = max(rect.width / size.width, rect.height / size.height) * overscan
        let drawn = CGSize(width: size.width * scale, height: size.height * scale)
        image.draw(in: CGRect(x: rect.midX - drawn.width / 2, y: rect.midY - drawn.height / 2,
                              width: drawn.width, height: drawn.height))
    }

    /// What a raster icon is, read off a downscaled copy: a glyph
    /// on a solid ground, non-square artwork to cover-fill, or
    /// full-bleed artwork. The thresholds are the approved mock's.
    private struct IconAnalysis {
        enum Kind {
            case glyph(background: UIColor, glyph: UIImage)
            case cover(content: UIImage)
            case artwork(base: UIColor)
        }

        var kind: Kind

        init?(image: UIImage) {
            guard let small = PixelBuffer(image: image, side: 256) else {
                return nil
            }
            // Non-square content (a screenshot-style icon) cover-fills.
            if let bbox = small.contentBBox() {
                let aspect = CGFloat(bbox.width) / max(1, CGFloat(bbox.height))
                if aspect < 0.90 || aspect > 1.11 {
                    let scaleX = image.size.width / 256
                    let scaleY = image.size.height / 256
                    let crop = CGRect(x: CGFloat(bbox.minX) * scaleX, y: CGFloat(bbox.minY) * scaleY,
                                      width: CGFloat(bbox.width) * scaleX, height: CGFloat(bbox.height) * scaleY)
                    if let cropped = image.cgImage?.cropping(to: crop) {
                        kind = .cover(content: UIImage(cgImage: cropped))
                        return
                    }
                }
            }
            let corners = small.cornerColors()
            let opaque = corners.compactMap { $0 }
            var background: (r: Double, g: Double, b: Double)?
            if opaque.count >= 3 {
                var maxDistance = 0.0
                for a in opaque {
                    for b in opaque {
                        maxDistance = max(maxDistance, PixelBuffer.distance(a, b))
                    }
                }
                if maxDistance <= 42 {
                    background = PixelBuffer.median(opaque)
                }
            }
            if background == nil, opaque.count < 4 {
                // Transparent corners (a circular icon): the ground
                // is the dominant color inside the shape.
                background = small.dominantColor()
            }
            if let background,
               let glyph = PixelBuffer(image: image, side: 512)?.glyphImage(against: background) {
                kind = .glyph(background: UIColor(red: background.r / 255, green: background.g / 255,
                                                  blue: background.b / 255, alpha: 1),
                              glyph: glyph)
                return
            }
            let base = small.dominantColor() ?? (128, 128, 128)
            kind = .artwork(base: UIColor(red: base.r / 255, green: base.g / 255, blue: base.b / 255, alpha: 1))
        }
    }

    /// An image's pixels at a fixed square size, RGBA, colors
    /// un-premultiplied where alpha allows.
    private struct PixelBuffer {
        let side: Int
        var pixels: [UInt8]

        init?(image: UIImage, side: Int) {
            self.side = side
            pixels = [UInt8](repeating: 0, count: side * side * 4)
            guard let context = CGContext(data: &pixels, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let cgImage = image.cgImage else {
                return nil
            }
            context.interpolationQuality = .high
            // A bitmap context's memory already runs top
            // row first, the order every reader here (and
            // the data provider below) works in. Drawing
            // the image straight in keeps buffer row 0 the
            // image's top row; the flip this used to apply
            // turned every lifted glyph upside down
            // (2.0.0.38).
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            // Un-premultiply so colors compare as authored.
            for index in stride(from: 0, to: pixels.count, by: 4) {
                let alpha = Double(pixels[index + 3])
                if alpha > 0, alpha < 255 {
                    for channel in 0..<3 {
                        pixels[index + channel] = UInt8(min(255, Double(pixels[index + channel]) * 255 / alpha))
                    }
                }
            }
        }

        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            let index = (y * side + x) * 4
            return (Double(pixels[index]), Double(pixels[index + 1]),
                    Double(pixels[index + 2]), Double(pixels[index + 3]))
        }

        static func distance(_ a: (r: Double, g: Double, b: Double),
                             _ b: (r: Double, g: Double, b: Double)) -> Double {
            let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b
            return (dr * dr + dg * dg + db * db).squareRoot()
        }

        static func median(_ colors: [(r: Double, g: Double, b: Double)]) -> (r: Double, g: Double, b: Double) {
            guard !colors.isEmpty else { return (0, 0, 0) }
            func channel(_ keyPath: KeyPath<(r: Double, g: Double, b: Double), Double>) -> Double {
                colors.map { $0[keyPath: keyPath] }.sorted()[colors.count / 2]
            }
            return (channel(\.r), channel(\.g), channel(\.b))
        }

        /// The median opaque color of each corner patch (20% inset,
        /// 5% patch), nil where a corner is transparent.
        func cornerColors() -> [(r: Double, g: Double, b: Double)?] {
            let patch = max(4, side / 20)
            let inset = side / 5
            var colors: [(r: Double, g: Double, b: Double)?] = []
            for (cx, cy) in [(inset, inset), (side - inset, inset), (inset, side - inset), (side - inset, side - inset)] {
                var samples: [(r: Double, g: Double, b: Double)] = []
                for y in max(0, cy - patch / 2)..<min(side, cy + patch / 2) {
                    for x in max(0, cx - patch / 2)..<min(side, cx + patch / 2) {
                        let p = pixel(x, y)
                        if p.a >= 200 {
                            samples.append((p.r, p.g, p.b))
                        }
                    }
                }
                colors.append(samples.isEmpty ? nil : Self.median(samples))
            }
            return colors
        }

        func dominantColor() -> (r: Double, g: Double, b: Double)? {
            var samples: [(r: Double, g: Double, b: Double)] = []
            for y in stride(from: 0, to: side, by: 4) {
                for x in stride(from: 0, to: side, by: 4) {
                    let p = pixel(x, y)
                    if p.a > 200 {
                        samples.append((p.r, p.g, p.b))
                    }
                }
            }
            return samples.isEmpty ? nil : Self.median(samples)
        }

        /// The box of rows and columns more than 40% opaque.
        func contentBBox() -> CGRect? {
            var columns = [Int](repeating: 0, count: side)
            var rows = [Int](repeating: 0, count: side)
            for y in 0..<side {
                for x in 0..<side where pixel(x, y).a > 200 {
                    columns[x] += 1
                    rows[y] += 1
                }
            }
            let threshold = side * 2 / 5
            guard let minX = columns.firstIndex(where: { $0 > threshold }),
                  let maxX = columns.lastIndex(where: { $0 > threshold }),
                  let minY = rows.firstIndex(where: { $0 > threshold }),
                  let maxY = rows.lastIndex(where: { $0 > threshold }) else {
                return nil
            }
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        }

        /// How much of the canvas the ink covers: the long edge
        /// of the box of pixels standing off the ground color,
        /// as a fraction of the side. A composite that lost its
        /// foreground measures near zero; a shrunken glyph
        /// measures its shrunken size.
        func inkOccupancy() -> Double {
            let corners = cornerColors().compactMap { $0 }
            guard let ground = corners.isEmpty ? dominantColor() : Self.median(corners) else {
                return 0
            }
            var minX = side, maxX = -1, minY = side, maxY = -1
            for y in 0..<side {
                for x in 0..<side {
                    let p = pixel(x, y)
                    guard p.a > 200, Self.distance((p.r, p.g, p.b), ground) > 40 else {
                        continue
                    }
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= minX, maxY >= minY else {
                return 0
            }
            return Double(max(maxX - minX + 1, maxY - minY + 1)) / Double(side)
        }

        /// The glyph lifted off its ground: alpha feathered by
        /// color distance (18…38), the ground's own shadow
        /// suppressed, cropped to the strong pixels' box.
        /// Extraction is fail-closed (2.0.0.37): a glyph whose
        /// strong pixels are too few, whose edges live mostly
        /// in the feather band (thin light strokes the feather
        /// washes out), whose box is inflated by stray pixels
        /// (the glyph would shrink inside it), or whose box is
        /// the whole canvas, is not lifted at all — the caller
        /// cover-fills the original instead, keeping its art.
        func glyphImage(against background: (r: Double, g: Double, b: Double)) -> UIImage? {
            func luminance(_ c: (r: Double, g: Double, b: Double)) -> Double {
                0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
            }
            func saturation(_ c: (r: Double, g: Double, b: Double)) -> Double {
                let maxChannel = max(c.r, c.g, c.b)
                return maxChannel > 0 ? (maxChannel - min(c.r, c.g, c.b)) / maxChannel : 0
            }
            let backgroundLuminance = luminance(background)
            let backgroundSaturation = saturation(background)
            var output = [UInt8](repeating: 0, count: side * side * 4)
            var strongColumns = [Int](repeating: 0, count: side)
            var strongRows = [Int](repeating: 0, count: side)
            var strongCount = 0
            var featherCount = 0
            for y in 0..<side {
                for x in 0..<side {
                    let p = pixel(x, y)
                    guard p.a >= 10 else { continue }
                    let color = (p.r, p.g, p.b)
                    let distance = Self.distance(color, background)
                    // The ground's own drop shadow: a slight
                    // darkening of the ground itself. A glyph in
                    // a darker shade of the ground's hue stands
                    // farther off it than a shadow does, so the
                    // suppression stops at shadow distances and
                    // leaves such glyphs standing (2.0.0.37).
                    let shadowLike = distance < 70
                        && backgroundSaturation > 0.15
                        && luminance(color) < backgroundLuminance
                        && saturation(color) >= backgroundSaturation - 0.05
                    var alpha = min(255, max(0, (distance - 18) / 20 * 255))
                    alpha = min(alpha, p.a)
                    if shadowLike {
                        alpha = 0
                    }
                    guard alpha > 8 else { continue }
                    if distance <= 55 {
                        featherCount += 1
                    }
                    let index = (y * side + x) * 4
                    // Premultiply for the context that reads this back.
                    output[index] = UInt8(p.r * alpha / 255)
                    output[index + 1] = UInt8(p.g * alpha / 255)
                    output[index + 2] = UInt8(p.b * alpha / 255)
                    output[index + 3] = UInt8(alpha)
                    if distance > 50, p.a > 200,
                       abs(luminance(color) - backgroundLuminance) > 25
                        || backgroundSaturation - saturation(color) > 0.16 {
                        strongColumns[x] += 1
                        strongRows[y] += 1
                        strongCount += 1
                    }
                }
            }
            // Fail closed when the extraction can't be trusted:
            // too little strong ink, edges mostly feather (the
            // lift would come out washed), or a box the ink
            // barely fills (stray pixels inflated it; the glyph
            // would shrink inside its own box).
            let canvasArea = Double(side * side)
            guard Double(strongCount) / canvasArea >= 0.004,
                  Double(featherCount) <= Double(strongCount) * 1.5 else {
                return nil
            }
            let trim = max(2, side / 64)
            guard let minX = strongColumns.firstIndex(where: { $0 > trim }),
                  let maxX = strongColumns.lastIndex(where: { $0 > trim }),
                  let minY = strongRows.firstIndex(where: { $0 > trim }),
                  let maxY = strongRows.lastIndex(where: { $0 > trim }) else {
                return nil
            }
            let boxWidth = maxX - minX + 1
            let boxHeight = maxY - minY + 1
            guard Double(strongCount) / Double(boxWidth * boxHeight) >= 0.015,
                  !(boxWidth > side * 93 / 100 && boxHeight > side * 93 / 100) else {
                return nil
            }
            let pad = side / 50
            let box = CGRect(x: max(0, minX - pad), y: max(0, minY - pad),
                             width: min(side - 1, maxX + pad) - max(0, minX - pad) + 1,
                             height: min(side - 1, maxY + pad) - max(0, minY - pad) + 1)
            guard box.width > 4, box.height > 4,
                  let provider = CGDataProvider(data: Data(output) as CFData),
                  let full = CGImage(width: side, height: side, bitsPerComponent: 8,
                                     bitsPerPixel: 32, bytesPerRow: side * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true,
                                     intent: .defaultIntent),
                  let cropped = full.cropping(to: box) else {
                return nil
            }
            return UIImage(cgImage: cropped)
        }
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
        // The middle 96 of the 108 canvas (2.0.0.35): Android's
        // 72dp window would crop the glyph to 66/72 of the icon;
        // keeping 96 leaves the safe-zone glyph at 66/96 ≈ 68%,
        // the size every normalized icon shares.
        let inset = canvas * (6.0 / 108.0)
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
            if isRasterPath(path), let image = decodedImage(data) {
                image.draw(in: rect)
            } else if path.hasSuffix(".xml") {
                drawDrawableXML(data, resources: resources, zip: zip, in: rect, context: context)
            }
        case .string(let path):
            if let data = zip.data(forEntry: path), let image = decodedImage(data) {
                image.draw(in: rect)
            }
        default:
            break
        }
    }

    /// A drawable written as XML, drawn into a rect: a vector's
    /// paths, an inset's drawable shrunk by its insets, a layer
    /// list's items in order, a bitmap's image, a selector's
    /// first item, a shape's solid fill. Adaptive foregrounds
    /// are often inset or layer-list wrappers around the art;
    /// drawing only bare vectors left those foregrounds empty
    /// and their icons plain ground color (2.0.0.37).
    private static func drawDrawableXML(_ data: Data, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        guard let root = parseAPKBinaryXML(data) else {
            return
        }
        drawDrawableNode(root, resources: resources, zip: zip, in: rect, context: context)
    }

    private static func drawDrawableNode(_ node: APKXMLElement, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        switch node.name {
        case "vector":
            APKVectorRenderer.draw(root: node, resources: resources, in: rect, context: context)
        case "inset":
            let inset = insetRect(node, in: rect)
            drawInnerDrawable(node, resources: resources, zip: zip, in: inset, context: context)
        case "layer-list":
            for item in node.children where item.name == "item" {
                let itemRect = itemRect(item, in: rect)
                drawInnerDrawable(item, resources: resources, zip: zip, in: itemRect, context: context)
            }
        case "selector":
            if let item = node.children.first(where: { $0.name == "item" }) {
                drawInnerDrawable(item, resources: resources, zip: zip, in: rect, context: context)
            }
        case "bitmap":
            if let src = node.attributes["src"] {
                drawLayer(src, resources: resources, zip: zip, in: rect, context: context)
            }
        case "shape":
            if let solid = node.children.first(where: { $0.name == "solid" }),
               let color = drawableColor(solid.attributes["color"], resources: resources) {
                context.setFillColor(color.cgColor)
                context.fill(rect)
            }
        default:
            break
        }
    }

    /// The drawable an inset or layer item wraps: its `drawable`
    /// attribute, or a drawable element written inside it.
    private static func drawInnerDrawable(_ node: APKXMLElement, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        if let drawable = node.attributes["drawable"] {
            drawLayer(drawable, resources: resources, zip: zip, in: rect, context: context)
            return
        }
        for child in node.children {
            drawDrawableNode(child, resources: resources, zip: zip, in: rect, context: context)
        }
    }

    /// An inset drawable's inner rect. Insets arrive as
    /// fractions of the canvas (values up to 1) or as dp on the
    /// 108dp adaptive canvas.
    private static func insetRect(_ node: APKXMLElement, in rect: CGRect) -> CGRect {
        func inset(_ name: String, fallback: CGFloat) -> CGFloat {
            guard let value = dimensionValue(node.attributes[name]) else {
                return fallback
            }
            return value <= 1 ? value * rect.width : value / 108 * rect.width
        }
        let all = inset("inset", fallback: 0)
        let left = inset("insetLeft", fallback: all)
        let top = inset("insetTop", fallback: all)
        let right = inset("insetRight", fallback: all)
        let bottom = inset("insetBottom", fallback: all)
        return CGRect(x: rect.minX + left, y: rect.minY + top,
                      width: max(0, rect.width - left - right),
                      height: max(0, rect.height - top - bottom))
    }

    /// A layer item's rect: the whole canvas shifted by its
    /// left/top/right/bottom offsets (dp on the 108 canvas).
    private static func itemRect(_ node: APKXMLElement, in rect: CGRect) -> CGRect {
        func offset(_ name: String) -> CGFloat {
            guard let value = dimensionValue(node.attributes[name]) else {
                return 0
            }
            return value <= 1 && value > 0 ? value * rect.width : value / 108 * rect.width
        }
        let left = offset("left"), top = offset("top")
        let right = offset("right"), bottom = offset("bottom")
        return CGRect(x: rect.minX + left, y: rect.minY + top,
                      width: max(0, rect.width - left - right),
                      height: max(0, rect.height - top - bottom))
    }

    private static func dimensionValue(_ value: APKValue?) -> CGFloat? {
        switch value {
        case .dimension(let number)?:
            return CGFloat(number)
        case .integer(let number)?:
            return CGFloat(number)
        default:
            return nil
        }
    }

    private static func drawableColor(_ value: APKValue?, resources: APKResources) -> UIColor? {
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
}

/// Re-normalizing the icons of APK apps installed before
/// normalization existed (2.0.0.35): each APK bundle carries a
/// marker with the normalization version its icon files were
/// written under; a bundle behind the current version gets its
/// icon re-rendered from its own APK once, off the main thread,
/// and its cached icons dropped so the desktop redraws it.
enum APKIconMigration {
    static let markerName = "icon-normalize-version.txt"
    static let currentVersion = "5"

    private static var didRun = false

    @MainActor
    static func runOnce(apps: [LCAppModel]) {
        guard !didRun else { return }
        didRun = true
        let stale = apps.filter { app in
            guard app.uiIsAPKApp, let bundlePath = app.appInfo.bundlePath() else {
                return false
            }
            let marker = URL(filePath: bundlePath).appending(path: markerName, directoryHint: .notDirectory)
            return (try? String(contentsOf: marker, encoding: .utf8)) != currentVersion
        }
        guard !stale.isEmpty else { return }
        LCUtils.zcLog("[ZC] re-normalizing \(stale.count) APK icons")
        Task.detached(priority: .utility) {
            for app in stale {
                guard let apkURL = app.appInfo.apkFileURL,
                      let metadata = try? readAPKMetadata(at: apkURL),
                      let iconPNG = metadata.iconPNG,
                      let bundlePath = app.appInfo.bundlePath() else {
                    continue
                }
                let folder = URL(filePath: bundlePath)
                await MainActor.run {
                    app.appInfo.clearIconCache()
                    for name in ["LCAppHomeScreenIconLight.png", "LCAppHomeScreenIconDark.png",
                                 "LCAppIconLight.png", "LCAppIconDark.png"] {
                        try? iconPNG.write(to: folder.appending(path: name, directoryHint: .notDirectory))
                    }
                    // The staged copy beside base.apk is
                    // what the dock and the core's loading
                    // screen read (2.0.0.44): refresh it
                    // with the same bytes, stamped like
                    // the bundle file, so a running APK's
                    // dock icon follows the desktop's
                    // without waiting for the next launch
                    // to re-stage.
                    if let package = app.appInfo.apkPackage,
                       let documents = ZCDroidCoreManager.shared.guestDocumentsURL() {
                        let staged = documents
                            .appending(path: "ZCModules/ZCDroid/Apps/\(package)/icon.png", directoryHint: .notDirectory)
                        if FileManager.default.fileExists(atPath: staged.path) {
                            try? iconPNG.write(to: staged, options: .atomic)
                            let bundleIcon = folder.appending(path: "LCAppHomeScreenIconLight.png", directoryHint: .notDirectory)
                            if let modified = (try? FileManager.default.attributesOfItem(atPath: bundleIcon.path))?[.modificationDate] as? Date {
                                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: staged.path)
                            }
                        }
                    }
                    try? currentVersion.write(
                        to: folder.appending(path: markerName, directoryHint: .notDirectory),
                        atomically: true, encoding: .utf8)
                    app.objectWillChange.send()
                }
            }
            LCUtils.zcLog("[ZC] APK icon re-normalization done")
        }
    }
}

extension UIImage {
    /// The image with its orientation baked into its pixels.
    /// `UIImage.draw` honors orientation but `cgImage` does
    /// not, so pixel-level work on an oriented image reads it
    /// turned or flipped; drawing it once into a fresh canvas
    /// makes the two agree (2.0.0.37).
    func uprighted() -> UIImage {
        guard imageOrientation != .up else {
            return self
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let pixelSize = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: pixelSize))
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
        draw(root: root, resources: resources, in: rect, context: context)
    }

    static func draw(root: APKXMLElement, resources: APKResources, in rect: CGRect, context: CGContext) {
        guard root.name == "vector" else {
            return
        }
        let viewportWidth = dimension(root.attributes["viewportWidth"]) ?? 108
        let viewportHeight = dimension(root.attributes["viewportHeight"]) ?? 108
        guard viewportWidth > 0, viewportHeight > 0 else {
            return
        }
        context.saveGState()
        // The renderer context is UIKit-flipped (Y down on
        // screen, path coordinates Y down in the drawable), so
        // the viewport maps with a negative Y scale anchored
        // at the rect's bottom; a plain positive scale drew
        // every vector glyph upside down (2.0.0.56).
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / viewportWidth, y: -rect.height / viewportHeight)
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
            // Negated: the viewport's Y flip turns CG's
            // rotation sense around, and Android group
            // rotation is clockwise in drawable space.
            context.rotate(by: -rotation * .pi / 180)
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
