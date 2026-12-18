//
//  LCAppModel+HomeScreenIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The masked copies of Home Screen icons, by the unmasked image they
/// came from. An icon is masked once and kept; the unmasked image is
/// replaced only when the app's icon is drawn again, which replaces
/// its identity here too.
@MainActor
private enum HomeIconMaskCache {
    static var masked: [ObjectIdentifier: UIImage] = [:]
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
@MainActor
func homeMaskedIcon(_ icon: UIImage) -> UIImage {
    let key = ObjectIdentifier(icon)
    if let masked = HomeIconMaskCache.masked[key] {
        return masked
    }
    guard icon.cgImage != nil else {
        return icon
    }
    let size = icon.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = icon.scale
    format.opaque = false
    let masked = UIGraphicsImageRenderer(size: size, format: format).image { context in
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
        let shape = RoundedRectangle(cornerRadius: rect.width * HomeDesign.iconCornerFraction, style: .continuous)
            .path(in: rect)
        context.cgContext.addPath(shape.cgPath)
        context.cgContext.clip()
        icon.draw(in: CGRect(origin: .zero, size: size))
    }
    if HomeIconMaskCache.masked.count > 256 {
        HomeIconMaskCache.masked.removeAll()
    }
    HomeIconMaskCache.masked[key] = masked
    return masked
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
