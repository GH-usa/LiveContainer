import SwiftUI
import UIKit

/// Resolves the icon a share target shows in the panel, the same way
/// the host desktop resolves it: the Home Screen icon cache the host
/// draws into each guest bundle (LCAppHomeScreenIcon*.png), masked to
/// the icon shape. The panel used to read only the older bordered
/// cache (LCAppIcon*.png), which the desktop no longer writes, so
/// most guests fell back to the placeholder. The older cache, the
/// bundle's own icon files and its asset catalog remain as fallbacks
/// for apps the desktop has not drawn yet; the placeholder shows
/// only when a bundle truly has no icon.
@MainActor
enum ShareIconResolver {
    /// Whether icons show in their dark versions, following the
    /// appearance chosen in zContainer (Settings > Appearance) the
    /// way the desktop does: a forced theme wins, automatic follows
    /// the system. Dark icon variants exist from iOS 18.
    static func prefersDarkIcons(sharedDefaults: UserDefaults?) -> Bool {
        guard #available(iOS 18.0, *) else {
            return false
        }
        switch sharedDefaults?.string(forKey: "ZCAppearance") {
        case "dark":
            return true
        case "light":
            return false
        default:
            return UIScreen.main.traitCollection.userInterfaceStyle == .dark
        }
    }

    static func guestIcon(bundleURL: URL, infoPlist: [String: Any], preferDark: Bool) -> UIImage? {
        // The desktop's Home Screen icon cache, drawn by IconServices
        // without a mask; masked here like the desktop masks it.
        for name in ordered(preferDark, light: "LCAppHomeScreenIconLight-v2.png", dark: "LCAppHomeScreenIconDark-v2.png")
            + ordered(preferDark, light: "LCAppHomeScreenIconLight.png", dark: "LCAppHomeScreenIconDark.png") {
            if let icon = loadImage(bundleURL.appendingPathComponent(name)) {
                return shareMaskedIcon(icon)
            }
        }
        // The older bordered cache IconServices drew already masked
        // with its border; it shows as saved.
        for name in ordered(preferDark, light: "LCAppIconLight-v2.png", dark: "LCAppIconDark-v2.png")
            + ordered(preferDark, light: "LCAppIconLight.png", dark: "LCAppIconDark.png") {
            if let icon = loadImage(bundleURL.appendingPathComponent(name)) {
                return icon
            }
        }
        if let icon = catalogIcon(bundleURL: bundleURL, infoPlist: infoPlist, preferDark: preferDark) {
            return shareMaskedIcon(icon)
        }
        if let icon = looseIcon(bundleURL: bundleURL, infoPlist: infoPlist) {
            return shareMaskedIcon(icon)
        }
        return nil
    }

    static func sideStoreIcon(frameworkURL: URL, privateDocURL: URL?, preferDark: Bool) -> UIImage? {
        // The alternate icon chosen inside SideStore, which the host
        // desktop reads from the app group the same way.
        if let icon = altIconImage() {
            return shareMaskedIcon(icon)
        }
        // The icon the desktop rendered, mirrored into the app group
        // (the desktop's own cache sits in the host sandbox, which
        // this extension cannot reach).
        for name in ordered(preferDark, light: "SideStoreIcon-light.png", dark: "SideStoreIcon-dark.png") {
            if let icon = appGroupImage(path: "ZCShareIcons/\(name)") {
                return shareMaskedIcon(icon)
            }
        }
        // The cache in SideStore's data container, from before the
        // desktop took over rendering its icon.
        if let privateDocURL {
            let cacheURL = privateDocURL
                .appendingPathComponent("SideStore/Library/Caches", isDirectory: true)
                .appendingPathComponent("BuiltInSideStoreIconCache", isDirectory: true)
            for name in ordered(preferDark, light: "LCAppIconLight-v2.png", dark: "LCAppIconDark-v2.png")
            + ordered(preferDark, light: "LCAppIconLight.png", dark: "LCAppIconDark.png") {
                if let icon = loadImage(cacheURL.appendingPathComponent(name)) {
                    return shareMaskedIcon(icon)
                }
            }
        }
        // The framework's own icon: its asset catalog (with the dark
        // variant when it has one), then its loose icon files.
        if let icon = catalogIcon(bundleURL: frameworkURL, infoPlist: frameworkInfoPlist(frameworkURL), preferDark: preferDark) {
            return shareMaskedIcon(icon)
        }
        let looseNames = preferDark
            ? ["DarkIcon60x60@3x.png", "AppIcon60x60@3x.png", "AppIcon60x60@2x.png"]
            : ["AppIcon60x60@3x.png", "AppIcon60x60@2x.png"]
        for name in looseNames {
            if let icon = loadImage(frameworkURL.appendingPathComponent(name)) {
                return shareMaskedIcon(icon)
            }
        }
        return nil
    }

    private static func ordered(_ preferDark: Bool, light: String, dark: String) -> [String] {
        preferDark ? [dark, light] : [light, dark]
    }

    private static func loadImage(_ url: URL) -> UIImage? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }

    private static func appGroupImage(path: String) -> UIImage? {
        guard let groupURL = LCSharedUtils.appGroupPath() else {
            return nil
        }
        return loadImage(groupURL.appendingPathComponent(path))
    }

    /// The alternate icon SideStore's guest saved into the app group
    /// (a name file plus the rendered PNG), as the desktop reads it.
    private static func altIconImage() -> UIImage? {
        guard let groupURL = LCSharedUtils.appGroupPath() else {
            return nil
        }
        let directory = groupURL.appendingPathComponent("ZCAltIcon", isDirectory: true)
        guard let name = try? String(contentsOf: directory.appendingPathComponent("SideStoreAltIconName.txt"), encoding: .utf8),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return loadImage(directory.appendingPathComponent("SideStoreAltIcon.png"))
    }

    private static func frameworkInfoPlist(_ frameworkURL: URL) -> [String: Any] {
        (NSDictionary(contentsOf: frameworkURL.appendingPathComponent("Info.plist")) as? [String: Any]) ?? [:]
    }

    /// The primary icon from the bundle's asset catalog, in its dark
    /// variant when the catalog has one and dark icons are showing.
    private static func catalogIcon(bundleURL: URL, infoPlist: [String: Any], preferDark: Bool) -> UIImage? {
        guard let bundle = Bundle(url: bundleURL) else {
            return nil
        }
        let traits = UITraitCollection(userInterfaceStyle: preferDark ? .dark : .light)
        return UIImage(named: primaryIconName(infoPlist), in: bundle, compatibleWith: traits)
    }

    private static func primaryIconName(_ infoPlist: [String: Any]) -> String {
        for iconsKey in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = infoPlist[iconsKey] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let name = primary["CFBundleIconName"] as? String, !name.isEmpty {
                return name
            }
        }
        return "AppIcon"
    }

    /// The largest loose icon file the bundle declares, or the usual
    /// AppIcon file names when it declares none.
    private static func looseIcon(bundleURL: URL, infoPlist: [String: Any]) -> UIImage? {
        var declared: [String] = []
        for iconsKey in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            if let icons = infoPlist[iconsKey] as? [String: Any],
               let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
               let files = primary["CFBundleIconFiles"] as? [String] {
                declared.append(contentsOf: files)
            }
        }
        if let files = infoPlist["CFBundleIconFiles"] as? [String] {
            declared.append(contentsOf: files)
        }

        var candidates: [String] = []
        for name in declared {
            if name.hasSuffix(".png") {
                candidates.append(name)
            } else {
                candidates.append(contentsOf: ["\(name)@3x.png", "\(name)@2x.png", "\(name)~ipad@2x.png", "\(name).png"])
            }
        }
        candidates.append(contentsOf: ["AppIcon60x60@3x.png", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png", "AppIcon83.5x83.5@2x~ipad.png"])

        for name in candidates {
            if let icon = loadImage(bundleURL.appendingPathComponent(name)) {
                return icon
            }
        }
        return nil
    }
}

/// The masked copies of icons, by the unmasked image they came from.
/// The source image is kept beside its masked copy: keyed by
/// ObjectIdentifier alone, a source that deallocated left its
/// address free for the next app's icon to reuse, and every later
/// app was served the first app's masked icon (2.0.0.31).
@MainActor
private enum ShareIconMaskCache {
    static var masked: [ObjectIdentifier: (source: UIImage, masked: UIImage)] = [:]
}

/// An icon image with its corners made transparent inside the Home
/// Screen icon shape, as the desktop masks its icons
/// (LCAppModel+HomeScreenIcon): IconServices draws the Home Screen
/// icon without its mask, and for layered icons the square canvas
/// outside the artwork's own rounded shape comes back opaque and
/// dark. Masking the image itself to the icon squircle — a hair
/// inside the shape the views clip to — leaves the panel background
/// showing at the corners. Artwork inset in a flat dark surround is
/// cropped out of the canvas first, as on the desktop.
@MainActor
func shareMaskedIcon(_ icon: UIImage) -> UIImage {
    let key = ObjectIdentifier(icon)
    if let entry = ShareIconMaskCache.masked[key], entry.source === icon {
        return entry.masked
    }
    guard let cgImage = icon.cgImage else {
        return icon
    }
    let size = icon.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = icon.scale
    format.opaque = false
    let hairline = 0.5 / max(icon.scale, 1)
    let masked = UIGraphicsImageRenderer(size: size, format: format).image { context in
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: hairline, dy: hairline)
        // The desktop's icon corner fraction (HomeDesign.iconCornerFraction).
        let shape = RoundedRectangle(cornerRadius: rect.width * 0.26, style: .continuous)
            .path(in: rect)
        context.cgContext.addPath(shape.cgPath)
        context.cgContext.clip()
        if let cropped = UIImage.shareIconArtworkCrop(cgImage) {
            UIImage(cgImage: cropped, scale: icon.scale, orientation: icon.imageOrientation)
                .draw(in: CGRect(origin: .zero, size: size))
        } else {
            icon.draw(in: CGRect(origin: .zero, size: size))
        }
    }
    if ShareIconMaskCache.masked.count > 256 {
        ShareIconMaskCache.masked.removeAll()
    }
    ShareIconMaskCache.masked[key] = (source: icon, masked: masked)
    return masked
}

extension UIImage {
    /// The artwork of an unmasked IconServices icon whose squircle
    /// sits inset in a flat dark surround, cropped out of the
    /// canvas, or nil when the artwork already reaches the canvas
    /// edges — the common case, and every case that isn't provably
    /// the inset shape. The desktop's crop, unchanged.
    fileprivate static func shareIconArtworkCrop(_ cgImage: CGImage) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 32, height >= 32, width == height else {
            return nil
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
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
        let crop = CGRect(x: mean, y: mean, width: width - mean * 2, height: height - mean * 2)
        return cgImage.cropping(to: crop)
    }
}
