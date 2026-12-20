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
    /// An APK raster decoded to plain RGBA pixels (2.0.0.57).
    /// The image is decoded by ImageIO and redrawn into a
    /// premultiplied RGBA bitmap, which expands palette
    /// PNGs (color type 3, the pngquant output many APK
    /// icons are) through their tRNS alpha: a transparent
    /// palette entry's garbage RGB — Pinduoduo's is a muted
    /// green — never reaches a pixel. The .56 thumbnail
    /// decode left that to ImageIO's thumbnail path; the
    /// explicit redraw makes the expansion certain and
    /// gives every later pixel read one known layout.
    static func decodedImage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return UIImage(data: data)
        }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return UIImage(cgImage: cgImage)
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let decoded = context.makeImage() else {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(cgImage: decoded)
    }

    /// Whether the bytes are a raster image, by signature
    /// (2.0.0.57): obfuscated APKs ship icon files with no
    /// extension at all — MT管理器's rasters are bare
    /// unicode names — and the extension check read those
    /// as not rasters, leaving the adaptive composite with
    /// no fallback and its layers undrawn.
    static func isRasterData(_ data: Data) -> Bool {
        guard data.count >= 12 else {
            return false
        }
        let png: [UInt8] = [0x89, 0x50, 0x4e, 0x47]
        if Array(data.prefix(4)) == png {
            return true
        }
        if data.prefix(3) == Data([0xff, 0xd8, 0xff]) {
            return true
        }
        // RIFF....WEBP
        return data.prefix(4) == Data("RIFF".utf8) && data[8..<12] == Data("WEBP".utf8)
    }

    /// The icon for the manifest's candidate resource ids
    /// as PNG data, or nil when nothing readable stands
    /// behind any of them (2.0.0.57). Candidates arrive
    /// best first — launcher icon, application icon, round
    /// icons — and each resolves through reference chains
    /// into config-scored values, so an alias icon whose
    /// only value points at the real mipmap renders like
    /// the mipmap itself. The adaptive icon wins when the
    /// APK ships one (2.0.0.35): its layers composite to
    /// the art Android launchers show, while the legacy
    /// raster beside it is often a small unmasked square.
    /// Every result goes through the normalization below,
    /// so all desktop APK icons share one canvas, one
    /// squircle and one glyph size.
    static func renderIcon(resourceIDs: [UInt32], resources: APKResources, zip: APKZip) -> Data? {
        for resourceID in resourceIDs {
            if let png = renderIcon(resourceID: resourceID, resources: resources, zip: zip) {
                return png
            }
        }
        // Last resort (2.0.0.57): the resource table named
        // nothing readable — a framework default icon, a
        // resource in a split the base table points at, a
        // table shape this parser still misses — but the
        // archive itself holds the launcher art under the
        // conventional names. The largest decodable
        // launcher raster wins over the letter placeholder.
        if let image = scannedLauncherRaster(zip: zip) {
            return normalizedPNG(image, adaptive: false)
        }
        return nil
    }

    private static func renderIcon(resourceID: UInt32, resources: APKResources, zip: APKZip) -> Data? {
        let values = resources.candidates(forResource: resourceID)
        var adaptiveImage: UIImage?
        for value in values {
            guard case .string(let path) = value, path.hasSuffix(".xml"),
                  let data = zip.data(forEntry: path),
                  let image = renderAdaptiveIcon(xmlData: data, resources: resources, zip: zip) else {
                continue
            }
            adaptiveImage = image
            break
        }
        var rasterImage: UIImage?
        for value in values {
            guard case .string(let path) = value,
                  let data = zip.data(forEntry: path),
                  isRasterData(data),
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
        return nil
    }

    /// The largest launcher raster the archive carries
    /// under a conventional name, decoded (2.0.0.57).
    private static func scannedLauncherRaster(zip: APKZip) -> UIImage? {
        let names = zip.entryNames.filter { name in
            let lower = name.lowercased()
            guard lower.contains("mipmap") || lower.contains("drawable") else {
                return false
            }
            let file = (lower as NSString).lastPathComponent
            return file.contains("ic_launcher") || file.contains("launcher_icon")
                || file == "icon.png" || file == "icon.webp" || file == "appicon.png"
        }
        var best: (pixels: Int, image: UIImage)?
        for name in names {
            guard let data = zip.data(forEntry: name), isRasterData(data),
                  let image = decodedImage(data), let cg = image.cgImage else {
                continue
            }
            let pixels = cg.width * cg.height
            if best == nil || pixels > best!.pixels {
                best = (pixels, image)
            }
        }
        return best?.image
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

    /// The image cropped to its opaque content when a
    /// transparent margin surrounds it (2.0.0.57). Some
    /// adaptive icons carry an empty background layer and
    /// foreground art inset in the 108 canvas （淘宝）:
    /// Android's 72dp mask fills the icon with that art,
    /// while the 96dp window kept here left a transparent
    /// frame inside the squircle. Cropping to the content
    /// box restores the full-bleed art; a composite whose
    /// background fills the canvas has no margin and is
    /// returned untouched.
    private static func contentCropped(_ image: UIImage) -> UIImage {
        guard let buffer = PixelBuffer(image: image, side: 256),
              let box = buffer.opaqueBBox() else {
            return image
        }
        let side: CGFloat = 256
        let margin: CGFloat = 4
        guard box.minX > margin || box.minY > margin
            || box.maxX < side - margin || box.maxY < side - margin else {
            return image
        }
        let scaleX = image.size.width / side
        let scaleY = image.size.height / side
        let crop = CGRect(x: box.minX * scaleX, y: box.minY * scaleY,
                          width: box.width * scaleX, height: box.height * scaleY)
        guard crop.width > 8, crop.height > 8,
              let cropped = image.cgImage?.cropping(to: crop) else {
            return image
        }
        return UIImage(cgImage: cropped)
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
            let image = contentCropped(image)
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
                drawCoverFill(contentCropped(image), in: CGRect(x: 0, y: 0, width: canvas, height: canvas), overscan: 1.05)
            }
        }
    }

    /// Whether a lifted glyph, laid back on its sampled
    /// ground, still looks like the icon it came from
    /// (2.0.0.57). The lift feathers alpha by color
    /// distance, which can wash a light glyph out or eat
    /// a same-hue one; comparing the recomposite against
    /// the original catches that before the desktop does,
    /// and a glyph that fails is not lifted at all — the
    /// original cover-fills instead, colors intact.
    private static func glyphReproduces(_ glyph: UIImage, box: CGRect, background: (r: Double, g: Double, b: Double), original: UIImage) -> Bool {
        let side = 256
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let recomposite = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            context.cgContext.setFillColor(UIColor(red: background.r / 255, green: background.g / 255,
                                                   blue: background.b / 255, alpha: 1).cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: side, height: side))
            // Lay the glyph back into the box its extraction
            // cropped it from (512-space, scaled to 256).
            let scale = CGFloat(side) / 512
            glyph.draw(in: CGRect(x: box.minX * scale, y: box.minY * scale,
                                  width: box.width * scale, height: box.height * scale))
        }
        guard let a = PixelBuffer(image: recomposite, side: side),
              let b = PixelBuffer(image: original, side: side) else {
            return false
        }
        var totalDiff = 0.0
        var badPixels = 0
        var counted = 0
        for y in stride(from: 0, to: side, by: 2) {
            for x in stride(from: 0, to: side, by: 2) {
                let pa = a.pixel(x, y)
                let pb = b.pixel(x, y)
                guard pb.a > 200 else {
                    continue
                }
                let diff = PixelBuffer.distance((pa.r, pa.g, pa.b), (pb.r, pb.g, pb.b))
                totalDiff += diff
                if diff > 70 {
                    badPixels += 1
                }
                counted += 1
            }
        }
        guard counted > 0 else {
            return false
        }
        return totalDiff / Double(counted) < 26 && Double(badPixels) / Double(counted) < 0.10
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
               let lifted = PixelBuffer(image: image, side: 512)?.glyphImage(against: background),
               glyphReproduces(lifted.glyph, box: lifted.box, background: background, original: image) {
                let glyph = lifted.glyph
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

        /// The median opaque color of each corner patch, nil
        /// where a corner is transparent. The patches sit at
        /// the true corners (2.0.0.57): the 20% inset they
        /// used to sit at is inside the glyph of most icons,
        /// so a large glyph's own colors were sampled as
        /// "corners" and the ground came out a blend of
        /// glyph and ground — the pink, green and washed
        /// grounds raster icons rendered with.
        func cornerColors() -> [(r: Double, g: Double, b: Double)?] {
            let patch = max(4, side / 16)
            let inset = patch / 2 + 1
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

        /// The most common opaque color, averaged over its
        /// quantization bucket (2.0.0.57). The channel-wise
        /// median this replaces invents colors that exist
        /// nowhere in the icon — red ground with white text
        /// medians to pink, blue with white to near-white —
        /// and those inventions became icon grounds. The
        /// mode is the ground the icon actually wears.
        func dominantColor() -> (r: Double, g: Double, b: Double)? {
            var buckets: [Int: (count: Int, r: Double, g: Double, b: Double)] = [:]
            for y in stride(from: 0, to: side, by: 2) {
                for x in stride(from: 0, to: side, by: 2) {
                    let p = pixel(x, y)
                    guard p.a > 200 else {
                        continue
                    }
                    let key = ((Int(p.r) >> 4) << 8) | ((Int(p.g) >> 4) << 4) | (Int(p.b) >> 4)
                    var bucket = buckets[key] ?? (0, 0, 0, 0)
                    bucket.count += 1
                    bucket.r += p.r
                    bucket.g += p.g
                    bucket.b += p.b
                    buckets[key] = bucket
                }
            }
            guard let best = buckets.values.max(by: { $0.count < $1.count }) else {
                return nil
            }
            let n = Double(best.count)
            return (best.r / n, best.g / n, best.b / n)
        }

        /// The box of pixels with any real alpha, for the
        /// transparent-margin crop (2.0.0.57).
        func opaqueBBox() -> CGRect? {
            var minX = side, maxX = -1, minY = side, maxY = -1
            for y in 0..<side {
                for x in 0..<side where pixel(x, y).a > 10 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            guard maxX >= minX, maxY >= minY else {
                return nil
            }
            return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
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
            // The ground is the icon's most common color
            // (2.0.0.57): corner medians at glyph depth
            // measured the glyph as ground and the ink as
            // nearly nothing, waving broken composites
            // through and flagging sound ones.
            guard let ground = dominantColor() else {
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
        func glyphImage(against background: (r: Double, g: Double, b: Double)) -> (glyph: UIImage, box: CGRect)? {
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
            return (UIImage(cgImage: cropped), box)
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
                if layerName == "foreground" {
                    // The foreground is masked to the center
                    // 72dp Android launchers show (2.0.0.57):
                    // art drawn outside the safe zone — a
                    // campaign banner along the bottom edge,
                    // as 抖音 ships — is clipped by every
                    // Android mask, and the 96dp window kept
                    // below would otherwise reveal it. The
                    // background still fills the whole canvas,
                    // and full-bleed foreground art clipped
                    // to 72 is restored to the edges by the
                    // normalization's content crop.
                    let safeInset = canvas * (18.0 / 108.0)
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: CGRect(x: safeInset, y: safeInset,
                                                      width: canvas - safeInset * 2,
                                                      height: canvas - safeInset * 2))
                    drawLayer(drawable, resources: resources, zip: zip, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), context: context.cgContext)
                    context.cgContext.restoreGState()
                } else {
                    drawLayer(drawable, resources: resources, zip: zip, in: CGRect(x: 0, y: 0, width: canvas, height: canvas), context: context.cgContext)
                }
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
            if let color = resources.color(forResource: id, zip: zip) {
                context.setFillColor(UIColor(argb: color).cgColor)
                context.fill(rect)
                return
            }
            guard case .string(let path)? = resources.resolvedValue(forResource: id),
                  let data = zip.data(forEntry: path) else {
                return
            }
            if isRasterData(data), let image = decodedImage(data) {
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
            APKVectorRenderer.draw(root: node, resources: resources, zip: zip, in: rect, context: context)
        case "inset":
            let inset = insetRect(node, in: rect)
            drawInnerDrawable(node, resources: resources, zip: zip, in: inset, context: context)
        case "layer-list":
            for item in node.children where item.name == "item" {
                let itemRect = itemRect(item, in: rect)
                drawInnerDrawable(item, resources: resources, zip: zip, in: itemRect, context: context)
            }
        case "selector":
            // The default item carries no state attributes
            // (2.0.0.57): the first item is often a pressed
            // or focused variant, and drawing it put the
            // wrong art on the desktop.
            let items = node.children.filter { $0.name == "item" }
            let chosen = items.first { item in
                !item.attributes.keys.contains { $0.hasPrefix("state_") }
            } ?? items.first
            if let chosen {
                if chosen.attributes["drawable"] != nil || !chosen.children.isEmpty {
                    drawInnerDrawable(chosen, resources: resources, zip: zip, in: rect, context: context)
                } else if let color = drawableColor(chosen.attributes["color"], resources: resources, zip: zip) {
                    context.setFillColor(color.cgColor)
                    context.fill(rect)
                }
            }
        case "bitmap":
            drawBitmap(node, resources: resources, zip: zip, in: rect, context: context)
        case "shape":
            drawShape(node, resources: resources, zip: zip, in: rect, context: context)
        case "gradient":
            // A standalone gradient drawable, the shape aapt
            // compiles an inline vector gradient into.
            if let gradient = APKGradient(node: node, resources: resources, zip: zip) {
                gradient.fill(rect: rect, clipPath: nil, context: context)
            }
        default:
            break
        }
    }

    /// A bitmap drawable: its image at the rect its gravity
    /// and tile mode place it, tinted when it names a tint
    /// (2.0.0.57: tint and gravity were ignored, so tinted
    /// foregrounds drew in their raw colors, stretched).
    private static func drawBitmap(_ node: APKXMLElement, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        guard let src = node.attributes["src"],
              case .reference(let id) = src,
              case .string(let path)? = resources.resolvedValue(forResource: id),
              let data = zip.data(forEntry: path),
              let image = decodedImage(data) else {
            if let src = node.attributes["src"] {
                drawLayer(src, resources: resources, zip: zip, in: rect, context: context)
            }
            return
        }
        let gravity = integerValue(node.attributes["gravity"]) ?? 0x77
        let tileMode = integerValue(node.attributes["tileMode"]) ?? -1
        var drawRect = rect
        if tileMode < 0, image.size.width > 0, image.size.height > 0 {
            // No tiling: the bitmap keeps its aspect inside
            // the rect, placed by gravity. Fill gravity (the
            // adaptive-layer norm, where the bitmap already
            // matches the canvas) stretches as before.
            if gravity & 0x07 != 0x07 || gravity & 0x70 != 0x70 {
                let scale = min(rect.width / image.size.width, rect.height / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                drawRect = CGRect(x: rect.minX + gravityOffset(gravity & 0x07, span: rect.width - size.width),
                                  y: rect.minY + gravityOffset((gravity & 0x70) >> 4, span: rect.height - size.height, vertical: true),
                                  width: size.width, height: size.height)
            }
        }
        context.saveGState()
        context.clip(to: rect)
        if let tint = drawableColor(node.attributes["tint"], resources: resources, zip: zip) {
            // The tint composites against the bitmap's own
            // alpha inside a layer, never against whatever
            // the canvas already holds beneath it.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            image.draw(in: drawRect)
            context.setBlendMode(blendMode(tintMode: integerValue(node.attributes["tintMode"])))
            context.setFillColor(tint.cgColor)
            context.fill(drawRect)
            context.setBlendMode(.normal)
            context.endTransparencyLayer()
        } else {
            image.draw(in: drawRect)
        }
        context.restoreGState()
    }

    /// Where a gravity places content of the leftover span:
    /// start, center, or end (2.0.0.57).
    private static func gravityOffset(_ gravity: Int, span: CGFloat, vertical: Bool = false) -> CGFloat {
        // Horizontal: left 3, right 5, center 1, fill 7.
        // Vertical (shifted): top 3, bottom 5, center 1,
        // fill 7 — the same low bits once shifted down.
        switch gravity {
        case 1, 7:
            return span / 2
        case 5:
            return span
        default:
            return 0
        }
    }

    /// A shape drawable: rectangle or oval, solid or
    /// gradient fill, corner radius, stroke (2.0.0.57: a
    /// gradient shape — a common adaptive background —
    /// used to draw nothing at all).
    private static func drawShape(_ node: APKXMLElement, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        let shapeKind = integerValue(node.attributes["shape"]) ?? 0
        var radius: CGFloat = 0
        if let corners = node.children.first(where: { $0.name == "corners" }) {
            radius = dimensionPoints(corners.attributes["radius"], in: rect) ?? 0
        }
        let path: CGPath
        if shapeKind == 1 {
            path = CGPath(ellipseIn: rect, transform: nil)
        } else if radius > 0 {
            path = UIBezierPath(roundedRect: rect, cornerRadius: radius).cgPath
        } else {
            path = CGPath(rect: rect, transform: nil)
        }
        if let gradientNode = node.children.first(where: { $0.name == "gradient" }),
           let gradient = APKGradient(node: gradientNode, resources: resources, zip: zip, fractionGeometry: true) {
            gradient.fill(rect: rect, clipPath: path, context: context)
        } else if let solid = node.children.first(where: { $0.name == "solid" }),
                  let color = drawableColor(solid.attributes["color"], resources: resources, zip: zip) {
            context.saveGState()
            context.addPath(path)
            context.setFillColor(color.cgColor)
            context.fillPath()
            context.restoreGState()
        }
        if let stroke = node.children.first(where: { $0.name == "stroke" }),
           let color = drawableColor(stroke.attributes["color"], resources: resources, zip: zip) {
            let width = dimensionPoints(stroke.attributes["width"], in: rect) ?? 0
            if width > 0 {
                context.saveGState()
                context.addPath(path)
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(width)
                context.strokePath()
                context.restoreGState()
            }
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

    /// An inset drawable's inner rect (2.0.0.57): a
    /// fraction inset is that share of the canvas, a
    /// dimension inset is dp on the 108dp adaptive
    /// canvas. The two used to merge into one number
    /// guessed at by size.
    private static func insetRect(_ node: APKXMLElement, in rect: CGRect) -> CGRect {
        func inset(_ name: String, fallback: CGFloat) -> CGFloat {
            dimensionPoints(node.attributes[name], in: rect) ?? fallback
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

    /// A layer item's rect (2.0.0.57): the canvas shifted
    /// by its offsets, sized by its width/height when it
    /// names them, and placed by its gravity — a centered
    /// badge item used to stretch across the whole icon.
    private static func itemRect(_ node: APKXMLElement, in rect: CGRect) -> CGRect {
        let left = dimensionPoints(node.attributes["left"], in: rect) ?? 0
        let top = dimensionPoints(node.attributes["top"], in: rect) ?? 0
        let right = dimensionPoints(node.attributes["right"], in: rect) ?? 0
        let bottom = dimensionPoints(node.attributes["bottom"], in: rect) ?? 0
        let area = CGRect(x: rect.minX + left, y: rect.minY + top,
                          width: max(0, rect.width - left - right),
                          height: max(0, rect.height - top - bottom))
        guard let width = dimensionPoints(node.attributes["width"], in: rect),
              let height = dimensionPoints(node.attributes["height"], in: rect) else {
            return area
        }
        let gravity = integerValue(node.attributes["gravity"]) ?? 0x11
        return CGRect(x: area.minX + gravityOffset(gravity & 0x07, span: area.width - width),
                      y: area.minY + gravityOffset((gravity & 0x70) >> 4, span: area.height - height, vertical: true),
                      width: width, height: height)
    }

    /// A drawable dimension in canvas points: a fraction
    /// of the rect, or dp on the 108dp canvas (2.0.0.57).
    private static func dimensionPoints(_ value: APKValue?, in rect: CGRect) -> CGFloat? {
        switch value {
        case .fraction(let fraction)?:
            return CGFloat(fraction) * rect.width
        case .dimension(let number, _)?:
            return CGFloat(number) / 108 * rect.width
        case .integer(let number)?:
            return CGFloat(number) / 108 * rect.width
        default:
            return nil
        }
    }

    private static func dimensionValue(_ value: APKValue?) -> CGFloat? {
        switch value {
        case .dimension(let number, _)?:
            return CGFloat(number)
        case .integer(let number)?:
            return CGFloat(number)
        case .fraction(let fraction)?:
            return CGFloat(fraction)
        default:
            return nil
        }
    }

    private static func integerValue(_ value: APKValue?) -> Int? {
        if case .integer(let number)? = value {
            return number
        }
        return nil
    }

    /// The blend a tint mode names (2.0.0.57).
    private static func blendMode(tintMode: Int?) -> CGBlendMode {
        switch tintMode {
        case 3: return .normal // src_over
        case 9: return .sourceAtop // src_atop
        case 14: return .multiply
        case 15: return .screen
        case 16: return .plusLighter // add
        default: return .sourceIn // src_in, the default
        }
    }

    private static func drawableColor(_ value: APKValue?, resources: APKResources, zip: APKZip?) -> UIColor? {
        switch value {
        case .color(let argb)?:
            return UIColor(argb: argb)
        case .reference(let id)?:
            return resources.color(forResource: id, zip: zip).map(UIColor.init(argb:))
        case .string(let hex)?:
            return UIColor(androidHex: hex)
        default:
            return nil
        }
    }
}

/// A gradient fill (2.0.0.57): linear, radial, or sweep,
/// from a `<gradient>` element's stops or its
/// start/center/end colors. Vector paths fill with these
/// through a reference to the gradient drawable aapt
/// compiles an inline gradient into, and shape drawables
/// carry one as a child; both used to draw nothing, so
/// gradient grounds and glyphs vanished from their icons
/// (Kiwi's sky among them).
struct APKGradient {
    enum Kind {
        case linear(start: CGPoint, end: CGPoint)
        case radial(center: CGPoint, radius: CGFloat)
        case sweep(center: CGPoint)
    }

    var kind: Kind
    var colors: [CGColor]
    var locations: [CGFloat]
    /// Whether the geometry is in viewport coordinates
    /// (a vector gradient) rather than fractions of the
    /// filled rect (a shape gradient).
    var viewportSpace: Bool
    var viewport: CGSize

    init?(node: APKXMLElement, resources: APKResources, zip: APKZip?, viewport: CGSize = CGSize(width: 108, height: 108), fractionGeometry: Bool = false) {
        self.viewport = viewport
        var stops: [(offset: CGFloat, color: CGColor)] = []
        for item in node.children where item.name == "item" {
            guard let color = APKIconRenderer.gradientColor(item.attributes["color"], resources: resources, zip: zip) else {
                continue
            }
            let offset = APKIconRenderer.gradientNumber(item.attributes["offset"]) ?? 0
            stops.append((offset, color.cgColor))
        }
        if stops.isEmpty {
            let start = APKIconRenderer.gradientColor(node.attributes["startColor"], resources: resources, zip: zip)
            let center = APKIconRenderer.gradientColor(node.attributes["centerColor"], resources: resources, zip: zip)
            let end = APKIconRenderer.gradientColor(node.attributes["endColor"], resources: resources, zip: zip)
            if let start {
                stops.append((0, start.cgColor))
            }
            if let center {
                stops.append((0.5, center.cgColor))
            }
            if let end {
                stops.append((1, end.cgColor))
            }
        }
        if stops.count < 2 {
            if let only = stops.first {
                stops = [(0, only.color), (1, only.color)]
            } else {
                return nil
            }
        }
        stops.sort { $0.offset < $1.offset }
        colors = stops.map(\.color)
        locations = stops.map(\.offset)
        let type = APKIconRenderer.gradientInteger(node.attributes["type"]) ?? 0
        let startX = APKIconRenderer.gradientNumber(node.attributes["startX"])
        let centerX = APKIconRenderer.gradientNumber(node.attributes["centerX"])
        viewportSpace = !fractionGeometry && (startX != nil || node.attributes["gradientRadius"] != nil)
        switch type {
        case 1:
            let cx = centerX ?? (viewportSpace ? viewport.width / 2 : 0.5)
            let cy = APKIconRenderer.gradientNumber(node.attributes["centerY"]) ?? (viewportSpace ? viewport.height / 2 : 0.5)
            // A shape gradient's radius is a fraction of
            // the shape or a dp length on the 108 canvas;
            // a vector gradient's is in viewport units.
            let radius: CGFloat
            if fractionGeometry {
                switch node.attributes["gradientRadius"] {
                case .fraction(let fraction)?:
                    radius = CGFloat(fraction)
                case .dimension(let number, _)?:
                    radius = CGFloat(number) / 108
                default:
                    radius = 0.5
                }
            } else {
                radius = APKIconRenderer.gradientNumber(node.attributes["gradientRadius"]) ?? (viewportSpace ? max(viewport.width, viewport.height) / 2 : 0.5)
            }
            kind = .radial(center: CGPoint(x: cx, y: cy), radius: radius)
        case 2:
            let cx = centerX ?? (viewportSpace ? viewport.width / 2 : 0.5)
            let cy = APKIconRenderer.gradientNumber(node.attributes["centerY"]) ?? (viewportSpace ? viewport.height / 2 : 0.5)
            kind = .sweep(center: CGPoint(x: cx, y: cy))
        default:
            if let startX, let endX = APKIconRenderer.gradientNumber(node.attributes["endX"]) {
                kind = .linear(start: CGPoint(x: startX, y: APKIconRenderer.gradientNumber(node.attributes["startY"]) ?? 0),
                               end: CGPoint(x: endX, y: APKIconRenderer.gradientNumber(node.attributes["endY"]) ?? 0))
            } else {
                // Angle in degrees: 0 left-to-right, 90
                // bottom-to-top, counter-clockwise.
                let angle = (APKIconRenderer.gradientNumber(node.attributes["angle"]) ?? 0) * .pi / 180
                let dx = cos(angle), dy = -sin(angle)
                kind = .linear(start: CGPoint(x: 0.5 - dx / 2, y: 0.5 - dy / 2),
                               end: CGPoint(x: 0.5 + dx / 2, y: 0.5 + dy / 2))
                viewportSpace = false
            }
        }
    }

    /// Fills `rect` (clipped to `clipPath` when given)
    /// with the gradient. The context is expected to be
    /// in the space the gradient's geometry was authored
    /// for when `viewportSpace` — the vector renderer
    /// calls this inside its viewport transform.
    func fill(rect: CGRect, clipPath: CGPath?, context: CGContext) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: colors as CFArray,
                                        locations: locations) else {
            return
        }
        context.saveGState()
        if let clipPath {
            context.addPath(clipPath)
            context.clip()
        } else {
            context.clip(to: rect)
        }
        func point(_ p: CGPoint) -> CGPoint {
            viewportSpace ? p : CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
        }
        switch kind {
        case .linear(let start, let end):
            context.drawLinearGradient(gradient, start: point(start), end: point(end),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case .radial(let center, let radius):
            let r = viewportSpace ? radius : radius * max(rect.width, rect.height)
            context.drawRadialGradient(gradient, startCenter: point(center), startRadius: 0,
                                       endCenter: point(center), endRadius: max(r, 1),
                                       options: [.drawsAfterEndLocation])
        case .sweep(let center):
            // No conic gradient in Core Graphics: wedges
            // of interpolated color, clipped as above.
            let c = point(center)
            let reach = max(rect.width, rect.height) * 1.5
            let steps = 72
            for i in 0..<steps {
                let fraction = CGFloat(i) / CGFloat(steps)
                let a0 = fraction * 2 * .pi
                let a1 = CGFloat(i + 1) / CGFloat(steps) * 2 * .pi
                let path = CGMutablePath()
                path.move(to: c)
                path.addLine(to: CGPoint(x: c.x + reach * cos(a0), y: c.y + reach * sin(a0)))
                path.addLine(to: CGPoint(x: c.x + reach * cos(a1), y: c.y + reach * sin(a1)))
                path.closeSubpath()
                context.addPath(path)
                context.setFillColor(color(at: fraction))
                context.fillPath()
            }
        }
        context.restoreGState()
    }

    private func color(at fraction: CGFloat) -> CGColor {
        guard colors.count >= 2 else {
            return colors.first ?? UIColor.clear.cgColor
        }
        var lower = 0
        while lower < locations.count - 2, locations[lower + 1] < fraction {
            lower += 1
        }
        let span = max(locations[lower + 1] - locations[lower], 0.0001)
        let t = min(max((fraction - locations[lower]) / span, 0), 1)
        func components(_ color: CGColor) -> [CGFloat] {
            color.components ?? [0, 0, 0, 1]
        }
        let a = components(colors[lower])
        let b = components(colors[lower + 1])
        let mixed = (0..<4).map { i in
            (a.indices.contains(i) ? a[i] : 1) * (1 - t) + (b.indices.contains(i) ? b[i] : 1) * t
        }
        return CGColor(red: mixed[0], green: mixed[1], blue: mixed[2], alpha: mixed[3])
    }
}

extension APKIconRenderer {
    /// The blend a vector tint mode names (2.0.0.57).
    fileprivate static func tintBlendMode(_ value: APKValue?) -> CGBlendMode {
        blendMode(tintMode: integerValue(value))
    }

    fileprivate static func gradientColor(_ value: APKValue?, resources: APKResources, zip: APKZip?) -> UIColor? {
        drawableColor(value, resources: resources, zip: zip)
    }

    fileprivate static func gradientNumber(_ value: APKValue?) -> CGFloat? {
        dimensionValue(value)
    }

    fileprivate static func gradientInteger(_ value: APKValue?) -> Int? {
        integerValue(value)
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
    // 6 (2.0.0.57): the icon pipeline's systematic fixes —
    // reference-chain icons, extensionless rasters, vector
    // orientation and gradients, config scoring, ground
    // sampling — so every installed APK icon regenerates.
    static let currentVersion = "6"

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
                      let bundlePath = app.appInfo.bundlePath() else {
                    continue
                }
                guard let iconPNG = metadata.iconPNG else {
                    // No readable icon even after the .57
                    // fallbacks: keep the icon already on
                    // the desktop and stamp the marker, so
                    // the migration does not retry (and
                    // re-log) on every launch; the next
                    // pipeline version retries it
                    // (2.0.0.57: a nil render used to leave
                    // the stale broken icon in place while
                    // retrying forever).
                    LCUtils.zcLog("[ZC] APK icon re-render found no icon for \(metadata.package), keeping existing")
                    try? currentVersion.write(
                        to: URL(filePath: bundlePath).appending(path: markerName, directoryHint: .notDirectory),
                        atomically: true, encoding: .utf8)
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
                    if let package = app.appInfo.apkPackage {
                        // The staged icon lives beside
                        // base.apk: Android/Apps since
                        // since 2.0.0.57, the core
                        // container's Apps folder before.
                        var candidates: [URL] = []
                        if let container = APKRuntimeSupport.container(of: app) {
                            candidates.append(APKRuntimeSupport.androidDataDir(package: package, isShared: container.isShared)
                                .appending(path: "icon.png", directoryHint: .notDirectory))
                        }
                        if let documents = ZCDroidCoreManager.shared.guestDocumentsURL() {
                            candidates.append(documents
                                .appending(path: "ZCModules/ZCDroid/Apps/\(package)/icon.png", directoryHint: .notDirectory))
                        }
                        for staged in candidates where FileManager.default.fileExists(atPath: staged.path) {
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
    static func draw(xmlData: Data, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        guard let root = parseAPKBinaryXML(xmlData), root.name == "vector" else {
            return
        }
        draw(root: root, resources: resources, zip: zip, in: rect, context: context)
    }

    static func draw(root: APKXMLElement, resources: APKResources, zip: APKZip, in rect: CGRect, context: CGContext) {
        guard root.name == "vector" else {
            return
        }
        let viewportWidth = dimension(root.attributes["viewportWidth"]) ?? 108
        let viewportHeight = dimension(root.attributes["viewportHeight"]) ?? 108
        guard viewportWidth > 0, viewportHeight > 0 else {
            return
        }
        let viewport = CGSize(width: viewportWidth, height: viewportHeight)
        context.saveGState()
        // The renderer context is UIKit's (Y down on screen)
        // and drawable coordinates are Y down too, so the
        // viewport maps with a plain positive scale
        // (2.0.0.57: .56 anchored a negative Y scale at the
        // rect's bottom, which turned every vector glyph
        // upside down — 抖音's note and MT's folder both
        // rendered flipped on device).
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / viewportWidth, y: rect.height / viewportHeight)
        if let alpha = dimension(root.attributes["alpha"]) {
            context.setAlpha(alpha)
        }
        let tint = color(root.attributes["tintColor"], resources: resources, zip: zip)
        if tint != nil {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        for child in root.children {
            drawNode(child, resources: resources, zip: zip, viewport: viewport, context: context)
        }
        if let tint {
            context.setBlendMode(APKIconRenderer.tintBlendMode(root.attributes["tintMode"]))
            context.setFillColor(tint.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: viewportWidth, height: viewportHeight))
            context.setBlendMode(.normal)
            context.endTransparencyLayer()
        }
        context.restoreGState()
    }

    private static func drawNode(_ node: APKXMLElement, resources: APKResources, zip: APKZip, viewport: CGSize, context: CGContext) {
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
            // Android group rotation is clockwise in Y-down
            // drawable space; CGContext.rotate in UIKit's
            // flipped context turns clockwise on screen for
            // a positive angle, so the angle passes through
            // unchanged (2.0.0.57: .56 negated it to match
            // its Y flip).
            context.rotate(by: rotation * .pi / 180)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -pivotX, y: -pivotY)
            for child in node.children {
                drawNode(child, resources: resources, zip: zip, viewport: viewport, context: context)
            }
            context.restoreGState()
        case "clip-path":
            // A clip path clips its following siblings in
            // the group (2.0.0.57: clips were ignored, so
            // art authored to be clipped — Kiwi's full-
            // canvas gradient wash — spilled over the icon).
            // The group's save/restore bounds the clip.
            if case .string(let pathData)? = node.attributes["pathData"],
               let path = parsePathData(pathData) {
                context.addPath(path)
                context.clip()
            }
        case "path":
            guard case .string(let pathData)? = node.attributes["pathData"],
                  var path = parsePathData(pathData) else {
                return
            }
            // trimPathStart/End/Offset keep a slice of the
            // path's length (2.0.0.57).
            let trimStart = dimension(node.attributes["trimPathStart"]) ?? 0
            let trimEnd = dimension(node.attributes["trimPathEnd"]) ?? 1
            let trimOffset = dimension(node.attributes["trimPathOffset"]) ?? 0
            if trimEnd - trimStart >= 1 {
                // A full-length trim draws the whole path.
            } else if trimStart != 0 || trimEnd != 1 || trimOffset != 0 {
                path = trimmed(path, start: trimStart, end: trimEnd, offset: trimOffset)
            }
            let fill = color(node.attributes["fillColor"], resources: resources, zip: zip)
            let fillGradient = fill == nil
                ? gradient(node.attributes["fillColor"], resources: resources, zip: zip, viewport: viewport)
                : nil
            let stroke = color(node.attributes["strokeColor"], resources: resources, zip: zip)
            let fillAlpha = dimension(node.attributes["fillAlpha"]) ?? 1
            let strokeAlpha = dimension(node.attributes["strokeAlpha"]) ?? 1
            let strokeWidth = dimension(node.attributes["strokeWidth"]) ?? 0
            let evenOdd = node.attributes["fillType"] == .integer(1)
            context.saveGState()
            if let fillGradient {
                if fillAlpha < 1 {
                    context.setAlpha(fillAlpha)
                }
                fillGradient.fill(rect: CGRect(origin: .zero, size: viewport), clipPath: path, context: context)
            } else if let fill {
                context.addPath(path)
                context.setFillColor(fill.withAlphaComponent(fillAlpha).cgColor)
                context.fillPath(using: evenOdd ? .evenOdd : .winding)
            }
            if let stroke, strokeWidth > 0 {
                context.addPath(path)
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

    /// The gradient a fill reference names: a drawable
    /// resource whose file is a `<gradient>` (2.0.0.57).
    private static func gradient(_ value: APKValue?, resources: APKResources, zip: APKZip, viewport: CGSize) -> APKGradient? {
        guard case .reference(let id)? = value,
              case .string(let path)? = resources.resolvedValue(forResource: id),
              path.hasSuffix(".xml"),
              let data = zip.data(forEntry: path),
              let root = parseAPKBinaryXML(data), root.name == "gradient" else {
            return nil
        }
        return APKGradient(node: root, resources: resources, zip: zip, viewport: viewport)
    }

    /// The slice of a path between two fractions of its
    /// length, offset around the path (2.0.0.57). Curves
    /// flatten to short segments; icon glyphs trim rarely
    /// and coarsely, so the flattening is invisible.
    private static func trimmed(_ path: CGPath, start: CGFloat, end: CGFloat, offset: CGFloat) -> CGPath {
        var subpaths: [[CGPoint]] = []
        var current: [CGPoint] = []
        var currentPoint = CGPoint.zero
        var subpathStart = CGPoint.zero
        func flattenCurve(to end: CGPoint, control1: CGPoint, control2: CGPoint) {
            let steps = 24
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let mt = 1 - t
                let x = mt * mt * mt * currentPoint.x + 3 * mt * mt * t * control1.x
                    + 3 * mt * t * t * control2.x + t * t * t * end.x
                let y = mt * mt * mt * currentPoint.y + 3 * mt * mt * t * control1.y
                    + 3 * mt * t * t * control2.y + t * t * t * end.y
                current.append(CGPoint(x: x, y: y))
            }
            currentPoint = end
        }
        path.applyWithBlock { element in
            let points = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint:
                if current.count > 1 {
                    subpaths.append(current)
                }
                current = [points[0]]
                currentPoint = points[0]
                subpathStart = points[0]
            case .addLineToPoint:
                current.append(points[0])
                currentPoint = points[0]
            case .addQuadCurveToPoint:
                let control = CGPoint(x: (currentPoint.x + 2 * points[0].x) / 3,
                                      y: (currentPoint.y + 2 * points[0].y) / 3)
                let control2 = CGPoint(x: (points[1].x + 2 * points[0].x) / 3,
                                       y: (points[1].y + 2 * points[0].y) / 3)
                flattenCurve(to: points[1], control1: control, control2: control2)
            case .addCurveToPoint:
                flattenCurve(to: points[2], control1: points[0], control2: points[1])
            case .closeSubpath:
                current.append(subpathStart)
                currentPoint = subpathStart
            @unknown default:
                break
            }
        }
        if current.count > 1 {
            subpaths.append(current)
        }
        // Measure and slice each subpath by length.
        let result = CGMutablePath()
        for subpath in subpaths {
            var lengths: [CGFloat] = [0]
            for i in 1..<subpath.count {
                let dx = subpath[i].x - subpath[i - 1].x
                let dy = subpath[i].y - subpath[i - 1].y
                lengths.append(lengths[i - 1] + sqrt(dx * dx + dy * dy))
            }
            let total = lengths.last ?? 0
            guard total > 0 else {
                continue
            }
            var from = (start + offset).truncatingRemainder(dividingBy: 1)
            var to = (end + offset).truncatingRemainder(dividingBy: 1)
            if from < 0 { from += 1 }
            if to < 0 { to += 1 }
            if to == 0 { to = 1 }
            let ranges: [(CGFloat, CGFloat)] = from <= to ? [(from, to)] : [(from, 1), (0, to)]
            for (rangeStart, rangeEnd) in ranges {
                let startDistance = rangeStart * total
                let endDistance = rangeEnd * total
                var started = false
                for i in 1..<subpath.count {
                    let segmentStart = lengths[i - 1]
                    let segmentEnd = lengths[i]
                    guard segmentEnd > startDistance, segmentStart < endDistance else {
                        continue
                    }
                    func point(at distance: CGFloat) -> CGPoint {
                        let span = max(segmentEnd - segmentStart, 0.0001)
                        let t = (distance - segmentStart) / span
                        return CGPoint(x: subpath[i - 1].x + (subpath[i].x - subpath[i - 1].x) * t,
                                       y: subpath[i - 1].y + (subpath[i].y - subpath[i - 1].y) * t)
                    }
                    if !started {
                        result.move(to: point(at: max(startDistance, segmentStart)))
                        started = true
                    }
                    result.addLine(to: point(at: min(endDistance, segmentEnd)))
                }
            }
        }
        return result
    }

    private static func color(_ value: APKValue?, resources: APKResources, zip: APKZip) -> UIColor? {
        switch value {
        case .color(let argb)?:
            return UIColor(argb: argb)
        case .reference(let id)?:
            return resources.color(forResource: id, zip: zip).map(UIColor.init(argb:))
        case .string(let hex)?:
            return UIColor(androidHex: hex)
        default:
            return nil
        }
    }

    private static func dimension(_ value: APKValue?) -> CGFloat? {
        switch value {
        case .dimension(let number, _)?:
            return CGFloat(number)
        case .integer(let number)?:
            return CGFloat(number)
        case .fraction(let fraction)?:
            return CGFloat(fraction)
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
