//
//  HomeIconMenu.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The menu a long press on an icon opens, as on the iOS Home Screen. An app's
/// menu has its own actions first, then Face ID, Edit Home Screen and Remove
/// App; a folder's has Rename and Edit Home Screen; Settings' has only Edit
/// Home Screen. In edit mode the menu is empty, so a long press picks the
/// icon up instead. A drag out of the menu starts edit mode while the menu is
/// still closing, and changing a closing menu crashes UIKit, so the menus keep
/// their actions until that drag ends.
struct HomeIconMenu: View {
    /// The icon the menu belongs to.
    let item: HomeItem
    /// The app behind the icon, or nil for Settings.
    let app: LCAppModel?
    /// Whether the icon is a recent app in the iPad's dock.
    var isRecent = false

    @Environment(HomeScreenModel.self) private var model
    @Environment(AppLaunchCoordinator.self) private var coordinator

    var body: some View {
        if !model.isEditing || model.isMenuDragging {
            switch item {
            case .app:
                if let app {
                    HomeAppMenu(app: app, showsEditHomeScreen: true, isRecent: isRecent)
                }
            case .folder(let id):
                Button("zc.home.renameFolder".loc, systemImage: "pencil") {
                    model.renameFolderFromMenu(id)
                }
                Button("zc.home.editHomeScreen".loc, systemImage: .homeScreenSymbol, action: model.beginEditingAfterMenu)
            case .settings:
                Button("zc.home.editWallpaper".loc, systemImage: "camera.macro", action: model.chooseWallpaper)
                DesktopAnimationMenuItem()
                Button("zc.home.importTendies".loc, systemImage: "photo.stack", action: model.importTendies)
                Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus", action: model.chooseIPA)
                    .disabled(coordinator.isInstalling)
                Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus", action: model.askForInstallURL)
                    .disabled(coordinator.isInstalling)
                Button("zc.home.editHomeScreen".loc, systemImage: .homeScreenSymbol, action: model.beginEditingAfterMenu)
            case .sourcebox:
                // The box alias long-presses as the
                // guest it stands for (2.0.0.114):
                // the guest's own menu — containers,
                // settings, Face ID, Remove App, whose
                // uninstall the next tap reseeds from.
                // A hidden guest's menu stays shut
                // until the hidden apps are unlocked,
                // and an uninstalled box has only Edit
                // Home Screen, as SideStore does.
                if let app,
                   !app.appInfo.isHidden || model.sharedModel.isHiddenAppUnlocked {
                    HomeAppMenu(app: app, showsEditHomeScreen: true, isRecent: isRecent)
                } else {
                    Button("zc.home.editHomeScreen".loc, systemImage: .homeScreenSymbol, action: model.beginEditingAfterMenu)
                }
            case .sidestore:
                // No custom menu (2.0.0.18): SideStore's
                // icon long-presses like any app's, with
                // only Edit Home Screen. Installing goes
                // through the edit menu, Settings'
                // long-press, or Settings > Add App.
                Button("zc.home.editHomeScreen".loc, systemImage: .homeScreenSymbol, action: model.beginEditingAfterMenu)
            case .widget:
                // Pure display (2.0.0.51): refreshing
                // lives in the Widget app, so the menu
                // only removes and edits.
                Button("zc.home.removeWidget".loc, systemImage: "minus.circle", role: .destructive) {
                    model.removeWidget(item)
                }
                Button("zc.home.editHomeScreen".loc, systemImage: .homeScreenSymbol, action: model.beginEditingAfterMenu)
            }
        }
    }
}
