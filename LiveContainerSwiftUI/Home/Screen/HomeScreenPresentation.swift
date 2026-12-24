//
//  HomeScreenPresentation.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Opens Settings, the box or an app's settings over the Home Screen. On iOS 18 and
/// later the screen zooms out of its icon and covers the Home Screen, the way
/// an app opens, and swiping down closes it again. iOS 17 opens it as a sheet
/// on iPhone. On an iPad, iOS 17's sheet would be a narrow card too small for
/// Settings' sidebar, so there it covers the Home Screen too, without the zoom.
struct HomeScreenPresentation: ViewModifier {
    @Bindable var model: HomeScreenModel
    /// The namespace the icons are marked in as zoom sources.
    let zoomNamespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.fullScreenCover(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
                coveredScreen(screen)
                    .modifier(HomeScreenZoom(screen: screen, namespace: zoomNamespace))
            }
        } else if SharedModel.isPhone {
            content.sheet(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
                HomePresentedScreenView(screen: screen)
            }
        } else {
            content.fullScreenCover(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
                coveredScreen(screen)
            }
        }
    }

    /// A screen covering the Home Screen. While an app's settings
    /// zoom, the parts the scaling screen doesn't cover yet — its
    /// corners rounding out of the icon's squircle, and the frame
    /// around it while it shrinks back — show the screen's own
    /// grouped-list color, the same color the screen's background
    /// is (2.0.0.35). Settings and the box open and close the C
    /// way (2.0.0.50): the tile expands out of the desktop icon
    /// inside the cover, so the cover's ground is clear and
    /// the desktop shows around the growing tile.
    private func coveredScreen(_ screen: HomePresentedScreen) -> some View {
        HomePresentedScreenView(screen: screen)
            .presentationBackground {
                if screen.tileSourceItem != nil {
                    Color.clear
                } else {
                    Color(uiColor: .systemGroupedBackground)
                        .ignoresSafeArea()
                }
            }
    }

    /// The floating Home button over a presented screen lives in
    /// its own window (HostHomeButtonController), which keeps it
    /// here whatever the Appearance switch says (2.0.0.10).

    /// Whether a screen opened over the Home Screen covers it completely,
    /// which it does from iOS 18, and on iPad on iOS 17. The status bar then
    /// follows the screen while it's open.
    static var coversHomeScreen: Bool {
        if #available(iOS 18.0, *) {
            true
        } else {
            !SharedModel.isPhone
        }
    }
}

/// The zoom out of the icon, for an app's settings. zContainer's own
/// Settings and the box open without it (2.0.0.37): the zoom scales
/// a snapshot of the screen over the desktop, and that snapshot's
/// edge read as a frame outline around the screen while it opened
/// and closed, in either direction, whatever sat behind it. They
/// take the cover's plain animation instead, so nothing scales over
/// the desktop while they come and go, and their tile expansion is
/// the whole animation. An app's settings keep the zoom.
private struct HomeScreenZoom: ViewModifier {
    let screen: HomePresentedScreen
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), screen.tileSourceItem == nil {
            content.navigationTransition(.zoom(sourceID: screen.id, in: namespace))
        } else {
            content
        }
    }
}
