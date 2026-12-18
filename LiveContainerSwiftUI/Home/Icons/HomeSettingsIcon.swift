//
//  HomeSettingsIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The Settings icon with its name under it.
struct HomeSettingsIcon: View {
    /// Where things go on this screen, for the icon's size.
    let metrics: HomeMetrics
    /// Whether the name shows under the icon. Icons in the dock have none.
    let showsLabel: Bool
    /// Marks the icon as the place Settings zooms out of.
    let zoomSource: HomeZoomSource

    var body: some View {
        VStack(spacing: HomeDesign.labelSpacing) {
            HomeSettingsArtwork(size: metrics.iconSize, cornerRadius: metrics.iconCornerRadius)
                .modifier(HomeIconPointerLift(cornerRadius: metrics.iconCornerRadius))
                .modifier(zoomSource)
                // Every pending update badges the Settings entry
                // itself (2.0.0.9 modules; 2.0.0.16 adds the
                // zContainer and 汉化词表 updates to the count),
                // as iOS badges Software Update: the reminder is
                // visible on the desktop, and the badges on the
                // Advanced and module-management rows lead from
                // here to the update prompt.
                .overlay(alignment: .topTrailing) {
                    ModuleUpdateBadge(count: DesktopUpdateCenter.shared.pendingUpdateCount)
                        .offset(x: 11.3, y: -11.6)
                }
            if showsLabel {
                HomeIconLabel(title: "lc.tabView.settings".loc)
            }
        }
    }
}
