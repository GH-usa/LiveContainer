//
//  HomeEditMenu.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// Edit, the glass capsule edit mode shows at the top left, as iOS's does,
/// and its menu: Customize, which picks the app theme, and Edit Wallpaper,
/// which chooses a photo, as on iOS; then installing an app from an IPA in
/// Files or from a link, through the same install as everything else.
struct HomeEditMenu: View {
    /// The capsule's size, which HomeMetrics picks for the screen.
    let size: CGSize

    @Environment(HomeScreenModel.self) private var model
    @Environment(AppLaunchCoordinator.self) private var coordinator

    var body: some View {
        Menu {
            Section {
                Button("zc.home.customize".loc, systemImage: "paintbrush", action: customize)
                Button("zc.home.editWallpaper".loc, systemImage: "camera.macro", action: chooseWallpaper)
                DesktopAnimationMenuItem()
            }
            // The App IDs widget (2.0.0.51): two sizes,
            // the wide one across four places. It is the
            // combined build's own tile (2.0.0.76), so the
            // entry stands whenever SideStore is built in,
            // Widget app or no Widget app; the standalone
            // build has no signing data and offers none.
            if model.canAddSigningWidget {
                Section {
                    Menu {
                        Button("zc.home.signingWidget2x2".loc, systemImage: "square.grid.2x2") {
                            model.addSigningWidget(wide: false)
                        }
                        Button("zc.home.signingWidget4x2".loc, systemImage: "rectangle.grid.1x2") {
                            model.addSigningWidget(wide: true)
                        }
                    } label: {
                        // iOS's own Add Widget symbol where
                        // the system has it (2.0.0.76).
                        Label {
                            Text("zc.home.addSigningWidget".loc)
                        } icon: {
                            Image(systemName: UIImage(systemName: "widget.small.badge.plus") != nil
                                  ? "widget.small.badge.plus" : "plus.square")
                        }
                    }
                }
            }
            Section {
                Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus", action: model.chooseIPA)
                    .disabled(coordinator.isInstalling)
                Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus", action: model.askForInstallURL)
                    .disabled(coordinator.isInstalling)
            }
        } label: {
            HomeEditCapsule(title: "zc.home.edit".loc, size: size)
        }
        // Its items' symbols white, as iOS's are, not in the accent.
        .tint(.primary)
    }

    private func customize() {
        model.isCustomizing = true
    }

    private func chooseWallpaper() {
        // The picker lives on the desktop's presentations
        // (2.0.0.78), not on this capsule: presented from
        // edit mode's own view, picking a video left the
        // desktop stuck behind the closing picker while
        // the transcode ran. Edit mode ends first, as
        // the wallpaper changes under a still desktop.
        model.endEditing()
        model.chooseWallpaper()
    }
}

/// One of edit mode's glass capsules, Edit or Done, with its word in white,
/// as iOS draws them, at least `size` across, wider for a longer word. It
/// lights up under a trackpad or mouse pointer, and takes touches across the
/// least touch size.
struct HomeEditCapsule: View {
    let title: String
    let size: CGSize

    var body: some View {
        Text(title)
            .font(.system(size: HomeDesign.editCapsuleFontSize, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, HomeDesign.editCapsulePadding)
            .frame(minWidth: size.width, minHeight: size.height, maxHeight: size.height)
            .homeGlass(.capsule, isInteractive: true)
            .contentShape(.hoverEffect, .capsule)
            .hoverEffect(.highlight)
            .frame(minHeight: HomeDesign.minimumTouchSize)
            .contentShape(.rect)
    }
}
