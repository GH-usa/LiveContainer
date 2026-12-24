//
//  HomePresentedScreen.swift
//  LiveContainerSwiftUI
//

import Foundation

/// A screen that opens over the Home Screen the way an app opens: zooming out
/// of the icon it belongs to.
enum HomePresentedScreen: Identifiable {
    /// zContainer's Settings.
    case settings
    /// The built-in SourceBox （盒子） (2.0.0.100).
    case sourcebox
    /// One app's settings.
    case appSettings(LCAppModel)

    var id: String {
        sourceItem?.id ?? "appSettings"
    }

    /// The icon the screen zooms out of: Settings, the box, or the app's icon.
    var sourceItem: HomeItem? {
        switch self {
        case .settings:
            .settings
        case .sourcebox:
            .sourcebox
        case .appSettings(let app):
            app.homeKey.map(HomeItem.app)
        }
    }

    /// The multitask window this screen runs in
    /// (2.0.0.102), Settings and the box; an app's
    /// settings keep their cover.
    var hostWindowUUID: String? {
        switch self {
        case .settings:
            MultitaskDockManager.builtinSettingsUUID
        case .sourcebox:
            MultitaskDockManager.builtinSourceBoxUUID
        case .appSettings:
            nil
        }
    }

    /// The icon the screen's tile expands out of and
    /// shrinks back into, the C way (2.0.0.50): Settings
    /// and the box. An app's settings zoom instead, so
    /// they have none.
    var tileSourceItem: HomeItem? {
        switch self {
        case .settings, .sourcebox:
            sourceItem
        case .appSettings:
            nil
        }
    }
}
