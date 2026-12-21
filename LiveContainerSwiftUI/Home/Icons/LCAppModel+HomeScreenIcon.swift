//
//  LCAppModel+HomeScreenIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The masked copies of Home Screen icons, by the unmasked image they
/// came from. An icon is masked once and kept; the unmasked image is
/// replaced only when the app's icon is drawn again, which replaces
/// its identity here too. The source is kept beside its masked copy:
/// keyed by ObjectIdentifier alone, a deallocated source's address
/// could be reused by another app's icon, serving it the wrong
/// masked copy (the share panel's identical icons, 2.0.0.31).
@MainActor
private enum HomeIconMaskCache {
    static var masked: [ObjectIdentifier: (source: UIImage, masked: UIImage)] = [:]
}

/// An icon image with its corners made transparent inside the Home
/// Screen icon shape. IconServices draws the Home Screen icon without
/// its mask (`shouldApplyMask` off, so no border either), and for
/// layered icons the square canvas outside the artwork's own rounded
/// shape comes back opaque and dark: clipped only in SwiftUI, that
/// dark square showed behind the icon's rounded corners on the
/// desktop, and in the Settings icon's zoom snapshot (2.0.0.8).
/// Masking the image itself to the same squircle the views clip to —
/// a hair inside it, so no fringe of the square survives — leaves
/// the wallpaper showing at the corners whatever draws the image.
///
/// Some layered icons come back with the artwork itself inset in the
/// canvas, framed by that same dark surround on all four sides
/// (2.0.0.8's B shape, left unfixed then): masking alone leaves the
/// frame inside the squircle, and the zoom snapshot magnifies it
/// into a black square under the icon. Those are detected by
/// scanning the four midlines for the surround's flat color ending
/// at a sharp edge the same distance in on every side, cropped to
/// the artwork, and only then masked. Anything that doesn't match
/// that shape exactly falls back to masking alone.
@MainActor
func homeMaskedIcon(_ icon: UIImage) -> UIImage {
    let key = ObjectIdentifier(icon)
    if let entry = HomeIconMaskCache.masked[key], entry.source === icon {
        return entry.masked
    }
    guard let cgImage = icon.cgImage else {
        return icon
    }
    let size = icon.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = icon.scale
    format.opaque = false
    // Half a pixel inside the views' clip, so no fringe of the
    // square survives and no hairline of transparency opens
    // between the artwork's edge and the rim drawn on the clip.
    let hairline = 0.5 / max(icon.scale, 1)
    let masked = UIGraphicsImageRenderer(size: size, format: format).image { context in
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: hairline, dy: hairline)
        let shape = RoundedRectangle(cornerRadius: rect.width * HomeDesign.iconCornerFraction, style: .continuous)
            .path(in: rect)
        context.cgContext.addPath(shape.cgPath)
        context.cgContext.clip()
        if let cropped = UIImage.homeIconArtworkCrop(cgImage) {
            UIImage(cgImage: cropped, scale: icon.scale, orientation: icon.imageOrientation)
                .draw(in: CGRect(origin: .zero, size: size))
        } else {
            icon.draw(in: CGRect(origin: .zero, size: size))
        }
    }
    if HomeIconMaskCache.masked.count > 256 {
        // Drop half, not all (2.0.0.65 heat pass):
        // clearing the whole cache re-renders every
        // visible icon on the next frame.
        for key in Array(HomeIconMaskCache.masked.keys.prefix(128)) {
            HomeIconMaskCache.masked.removeValue(forKey: key)
        }
    }
    HomeIconMaskCache.masked[key] = (source: icon, masked: masked)
    return masked
}

extension UIImage {
    /// The artwork of an unmasked IconServices icon whose squircle
    /// sits inset in a flat dark surround, cropped out of the
    /// canvas, or nil when the artwork already reaches the canvas
    /// edges — the common case, and every case that isn't provably
    /// the inset shape.
    fileprivate static func homeIconArtworkCrop(_ cgImage: CGImage) -> CGImage? {
        let sourceWidth = cgImage.width
        let sourceHeight = cgImage.height
        guard sourceWidth >= 32, sourceHeight >= 32, sourceWidth == sourceHeight else {
            return nil
        }
        // The scan runs on a 64-pixel copy (2.0.0.31): the
        // surround is flat and its edge sharp, so the small
        // copy decides the same inset, and the first frame
        // stops paying a full-size rasterization per icon.
        // The crop itself still cuts the original pixels.
        let width = 64
        let height = 64
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .none
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
            let offset = (y * width + x) * 4
            return (Int(pixels[offset]), Int(pixels[offset + 1]), Int(pixels[offset + 2]), Int(pixels[offset + 3]))
        }
        func difference(_ a: (Int, Int, Int, Int), _ b: (Int, Int, Int, Int)) -> Int {
            max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2), abs(a.3 - b.3))
        }
        // The surround: the four corners, which must agree on one
        // flat, opaque color.
        let corners = [pixel(1, 1), pixel(width - 2, 1), pixel(1, height - 2), pixel(width - 2, height - 2)]
        guard corners.allSatisfy({ $0.3 > 240 }),
              corners.dropFirst().allSatisfy({ difference($0, corners[0]) <= 16 }) else {
            return nil
        }
        let surround = corners[0]
        // How far in each midline the surround runs before the
        // artwork starts at a sharp edge.
        func inset(along points: [(Int, Int)]) -> Int? {
            for (index, point) in points.enumerated() {
                let value = pixel(point.0, point.1)
                if difference(value, surround) > 40 {
                    // The pixel just before must still be the flat
                    // surround, or this is artwork texture, not
                    // the canvas edge.
                    if index == 0 {
                        return 0
                    }
                    let before = pixel(points[index - 1].0, points[index - 1].1)
                    return difference(before, surround) <= 8 ? index : nil
                }
            }
            return nil
        }
        let midX = width / 2
        let midY = height / 2
        let reach = width / 4
        guard let top = inset(along: (0..<reach).map { (midX, $0) }),
              let bottom = inset(along: (0..<reach).map { (midX, height - 1 - $0) }),
              let left = inset(along: (0..<reach).map { ($0, midY) }),
              let right = inset(along: (0..<reach).map { (width - 1 - $0, midY) }) else {
            return nil
        }
        let insets = [top, bottom, left, right]
        let mean = insets.reduce(0, +) / 4
        // The artwork inset by the same amount on every side, by
        // at least a couple of pixels and never by more than an
        // eighth of the canvas: anything else is the artwork's
        // own border, which stays.
        guard mean >= 2, mean <= width / 8,
              insets.allSatisfy({ abs($0 - mean) <= max(2, width / 64) }) else {
            return nil
        }
        // The inset was measured on the 64-pixel copy; scale
        // it back to the original's pixels for the crop.
        let scaledMean = Int((Double(mean) * Double(sourceWidth) / Double(width)).rounded())
        guard scaledMean >= 2, scaledMean <= sourceWidth / 8 else {
            return nil
        }
        let crop = CGRect(x: scaledMean, y: scaledMean, width: sourceWidth - scaledMean * 2, height: sourceHeight - scaledMean * 2)
        return cgImage.cropping(to: crop)
    }
}

extension LCAppModel {
    /// The app's Home Screen icon, in its dark version when asked, as LCAppInfo
    /// has it in memory or saved: until that version has been drawn, the
    /// other one, or nil when neither has. It never draws, so views can read
    /// it as they draw. The image's corners are transparent inside the
    /// icon shape (see `homeMaskedIcon`).
    @MainActor
    func homeScreenIcon(isDark: Bool) -> UIImage? {
        guard let icon = appInfo.cachedHomeScreenIconIsDarkIcon(isDark) ?? appInfo.cachedHomeScreenIconIsDarkIcon(!isDark) else {
            return nil
        }
        return homeMaskedIcon(icon)
    }

    /// Draws the app's Home Screen icon off the main thread when it hasn't
    /// been drawn yet, such as the first time dark icons show, then has the
    /// views showing the app draw it.
    @MainActor
    func drawHomeScreenIcon(isDark: Bool) async {
        guard appInfo.cachedHomeScreenIconIsDarkIcon(isDark) == nil else {
            return
        }
        await withCheckedContinuation { continuation in
            appInfo.drawHomeScreenIconIsDarkIcon(isDark) {
                continuation.resume()
            }
        }
        objectWillChange.send()
    }
}
