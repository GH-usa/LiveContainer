//
//  HomeZoomSource.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Marks an icon as the place its screen zooms out of on iOS 18 and later,
/// such as Settings out of the Settings icon. Earlier versions open those
/// screens as sheets, and icons outside the Home Screen's pages and dock have
/// no namespace, so those stay as they are.
struct HomeZoomSource: ViewModifier {
    /// The icon's item ID, which the screen's zoom names as its source.
    let id: String
    /// The namespace the zoom is matched in, or nil when nothing zooms out
    /// of this icon.
    let namespace: Namespace.ID?
    /// The icon's corner radius, which the source is clipped to so the
    /// zoom's snapshot hugs the icon's squircle and its corners stay
    /// transparent instead of carrying a square mask.
    let cornerRadius: Double

    func body(content: Content) -> some View {
        // The clip goes on the artwork, its rim and the overlays that
        // belong inside the squircle, so everything the zoom snapshots
        // is inside it. Corner badges overlay after this modifier
        // instead, so their overhang isn't cut at rest. It matches the
        // artwork's clip, so at rest nothing moves.
        let clipped = content.clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        if #available(iOS 18.0, *), let namespace {
            clipped.matchedTransitionSource(id: id, in: namespace)
        } else {
            clipped
        }
    }
}
