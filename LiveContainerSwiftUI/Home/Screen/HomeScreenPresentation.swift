//
//  HomeScreenPresentation.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Opens Settings or an app's settings over the Home Screen. On iOS 18 and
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
                    .navigationTransition(.zoom(sourceID: screen.id, in: zoomNamespace))
            }
        } else if SharedModel.isPhone {
            content.sheet(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
                ZStack {
                    HomePresentedScreenView(screen: screen)
                    presentedFloatingButton(screen)
                }
            }
        } else {
            content.fullScreenCover(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
                coveredScreen(screen)
            }
        }
    }

    /// A screen covering the Home Screen, over the wallpaper. While the zoom
    /// scales the screen, the parts it doesn't cover yet — its corners
    /// rounding out of the icon's squircle, and the frame around it while it
    /// shrinks back — show the wallpaper, in both directions, instead of the
    /// cover window's own white or black. The screen keeps its own
    /// grouped-list background for the area it covers, so it reads light or
    /// dark as the appearance setting says; only the uncovered area changes.
    /// A video wallpaper stays paused here, on its poster frame, as it does
    /// under the covered Home Screen.
    private func coveredScreen(_ screen: HomePresentedScreen) -> some View {
        ZStack {
            // Poster only: these copies of the wallpaper never
            // play, so they build no player for a video nobody
            // is watching (the desktop's own player is paused
            // under the screen meanwhile).
            HomeWallpaperImage(playsVideo: false, buildsPlayerWhenPaused: false)
            HomePresentedScreenView(screen: screen)
            presentedFloatingButton(screen)
        }
        // The presentation's own background is what shows around the
        // scaling screen during the zoom, so it is the wallpaper too:
        // the zoom snapshot alone can't cover its own corners.
        .presentationBackground {
            HomeWallpaperImage(playsVideo: false, buildsPlayerWhenPaused: false)
        }
    }

    /// The floating Home button over a presented screen: pressing it
    /// dismisses the screen back to the desktop (goHome closes the
    /// presented screen first), holding it closes every app. On
    /// zContainer's own Settings it shows by default even with the
    /// 屏幕悬浮按钮 switch off; app settings follow the switch.
    @ViewBuilder
    private func presentedFloatingButton(_ screen: HomePresentedScreen) -> some View {
        if let metrics = model.metrics {
            let isSettings: Bool = {
                if case .settings = screen { return true }
                return false
            }()
            HomeFloatingButton(metrics: metrics, showsByDefault: isSettings)
        }
    }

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
