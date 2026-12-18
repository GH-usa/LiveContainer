//
//  HomeIconPreviewShape.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The part of an icon's view that lifts when its long-press menu opens: the
/// icon alone, at the top center, without its name, as on the iOS Home Screen.
/// The badge's corner capsule lifts with it: the badge straddles the icon's
/// top-right corner (11.3 right, 11.6 up, 26.4 tall), and a preview shaped
/// to the icon alone clipped it mid-badge (2.0.0.12).
struct HomeIconPreviewShape: Shape {
    /// The icon's width and height.
    let iconSize: Double
    /// The icon's corner radius.
    let cornerRadius: Double

    func path(in rect: CGRect) -> Path {
        let icon = CGRect(x: rect.midX - iconSize / 2, y: rect.minY, width: iconSize, height: iconSize)
        var path = Path(roundedRect: icon, cornerRadius: cornerRadius)
        // The widest badge (99+) at its straddle position, with a
        // point of slack on every side so the capsule's edge and
        // shadow survive the mask.
        let badge = CGRect(x: icon.maxX - 38, y: icon.minY - 13, width: 51, height: 29)
        path.addPath(Path(roundedRect: badge, cornerRadius: badge.height / 2))
        return path
    }
}
