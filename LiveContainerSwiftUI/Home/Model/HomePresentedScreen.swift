//
//  HomePresentedScreen.swift
//  LiveContainerSwiftUI
//

import Foundation

/// A screen that opens over the Home Screen directly, no animation
/// (2.0.0.105): Settings as a multitask overlay window, an app's
/// settings as a cover. The box is a guest since 2.0.0.114 and
/// opens as one, never as a host screen.
enum HomePresentedScreen: Identifiable {
    /// zContainer's Settings.
    case settings
    /// One app's settings.
    case appSettings(LCAppModel)

    var id: String {
        sourceItem?.id ?? "appSettings"
    }

    /// The icon the screen belongs to: Settings, or the app's icon.
    var sourceItem: HomeItem? {
        switch self {
        case .settings:
            .settings
        case .appSettings(let app):
            app.homeKey.map(HomeItem.app)
        }
    }

    /// The multitask window this screen runs in
    /// (2.0.0.102), Settings; an app's settings
    /// keep their cover.
    var hostWindowUUID: String? {
        switch self {
        case .settings:
            MultitaskDockManager.builtinSettingsUUID
        case .appSettings:
            nil
        }
    }
}
