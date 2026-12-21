//
//  HomeEditMenu.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Edit, the glass capsule edit mode shows at the top left, as iOS's does,
/// and its menu: Customize, which picks the app theme, and Edit Wallpaper,
/// which chooses a photo, as on iOS; then installing an app from an IPA in
/// Files or from a link, through the same install as everything else.
struct HomeEditMenu: View {
    /// The capsule's size, which HomeMetrics picks for the screen.
    let size: CGSize

    @Environment(HomeScreenModel.self) private var model
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @State private var isChoosingWallpaper = false

    var body: some View {
        Menu {
            Section {
                Button("zc.home.customize".loc, systemImage: "paintbrush", action: customize)
                Button("zc.home.editWallpaper".loc, systemImage: "camera.macro", action: chooseWallpaper)
            }
            // The signing widget (2.0.0.51): two sizes,
            // the wide one across four places, offered
            // while the Widget app is installed.
            if model.hasWidgetApp {
                Section {
                    Menu {
                        Button("zc.home.signingWidget2x2".loc, systemImage: "square.grid.2x2") {
                            model.addSigningWidget(wide: false)
                        }
                        Button("zc.home.signingWidget4x2".loc, systemImage: "rectangle.grid.1x2") {
                            model.addSigningWidget(wide: true)
                        }
                    } label: {
                        Label("zc.home.addSigningWidget".loc, systemImage: "calendar.badge.clock")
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
        .wallpaperPicker(isPresented: $isChoosingWallpaper)
    }

    private func customize() {
        model.isCustomizing = true
    }

    private func chooseWallpaper() {
        isChoosingWallpaper = true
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
            .font(ZCFont.system(size: HomeDesign.editCapsuleFontSize, weight: .semibold))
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
