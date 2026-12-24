//
//  HomeScreenPresentation.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The single-task cover over the Home Screen (2.0.0.105): an app's
/// settings, and Settings/SourceBox when the multitask window layer
/// refused them. It shows and closes directly — full-screen cover on
/// every iOS, presented and dismissed inside a transaction with
/// animations disabled, no zoom transition, no sheet slide (Jonny,
/// 2026-12-24: 所有打开/关闭动画都删了，直接显示/关闭).
struct HomeScreenPresentation: ViewModifier {
    @Bindable var model: HomeScreenModel
    /// Kept for the call site; the zoom it fed is deleted.
    let zoomNamespace: Namespace.ID

    func body(content: Content) -> some View {
        content.fullScreenCover(item: $model.presentedScreen, onDismiss: model.presentedScreenDidClose) { screen in
            HomePresentedScreenView(screen: screen, animated: screen.hostWindowUUID != nil)
                .presentationBackground {
                    Color(uiColor: .systemGroupedBackground)
                        .ignoresSafeArea()
                }
                .transaction { transaction in
                    transaction.disablesAnimations = true
                }
        }
    }

    /// Whether a screen opened over the Home Screen covers it
    /// completely. The cover is full-screen on every iOS now, so
    /// the status bar follows the screen while it's open.
    static var coversHomeScreen: Bool { true }
}
