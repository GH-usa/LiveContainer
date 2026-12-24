//
//  HomePageIcons.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The icons of the pages, side by side, each at its place in its page's
/// grid, plus the icon holding a new app's place while it installs. Only the
/// pages near the one showing are built (HomeScreenModel's `builtPages`), so
/// icons far away don't load, and only the page showing jiggles in edit mode.
struct HomePageIcons: View {
    /// Where things go on this screen.
    let metrics: HomeMetrics
    /// How many pages wide the layer is.
    let pageCount: Int
    /// The namespace Settings and app settings zoom out of icons in.
    let zoomNamespace: Namespace.ID

    @Environment(HomeScreenModel.self) private var model
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon

    var body: some View {
        let currentPage = model.page ?? 0
        let shown = model.displayedLayout

        ZStack(alignment: .topLeading) {
            ForEach(model.visibleGridPlacements) { placement in
                if placement.item.isWidget, case .page(let page, let index) = placement.slot {
                    // The signing widget spans its places
                    // (2.0.0.51), drawing in their frame.
                    let frame = shown.widgetFrame(ofPage: page, index: index, on: metrics)
                    HomeWidgetCell(
                        item: placement.item,
                        metrics: metrics,
                        frame: frame,
                        isLifted: placement.isLifted,
                        isOnScreen: placement.slot.page == currentPage,
                        darkModeIcon: darkModeIcon
                    )
                    .position(x: Double(page) * metrics.size.width + frame.midX, y: frame.midY)
                } else {
                    HomeIconCell(
                        item: placement.item,
                        app: app(for: placement.item),
                        metrics: metrics,
                        showsLabel: true,
                        isLifted: placement.isLifted,
                        isOnScreen: placement.slot.page == currentPage,
                        darkModeIcon: darkModeIcon,
                        zoomNamespace: zoomNamespace
                    )
                    .position(position(of: placement.slot, in: shown))
                }
            }

            if coordinator.isInstalling {
                if let target = installingTargetPlacement(in: shown) {
                    // An update's progress rides on the installed
                    // app's own icon, as on iOS (2.0.0.9): no
                    // separate loading placeholder beside it.
                    HomeProgressPie(progress: installProgress, cornerRadius: metrics.iconCornerRadius)
                        .frame(width: metrics.iconSize, height: metrics.iconSize)
                        .position(iconPosition(of: target.slot, in: shown))
                        .transition(.opacity)
                } else if coordinator.installingIdentityKnown && !coordinator.installingHasInstalledCopy
                    && coordinator.installingBundleIdentifier != BundledSourceBox.bundleID {
                    // Only a genuinely new app gets the loading
                    // placeholder; an update whose target icon
                    // isn't on the pages (hidden, or in the dock
                    // where HomeDock carries its pie) never
                    // spawns a second icon (2.0.0.12).
                    HomeInstallingIcon(
                        metrics: metrics,
                        download: coordinator.downloadHelper
                    )
                    .position(position(of: shown.nextFreeSlot, in: shown))
                    .transition(.opacity)
                }
            }
        }
        .frame(width: metrics.size.width * Double(pageCount), height: metrics.size.height, alignment: .topLeading)
    }

    private var installProgress: Double {
        coordinator.downloadHelper.isDownloading
            ? Double(coordinator.downloadHelper.downloadProgress)
            : Double(coordinator.installProgress)
    }

    /// The placement whose icon carries the install progress:
    /// the app being replaced, or the folder holding it. All
    /// pages are searched, not only the built ones — a target
    /// on an unbuilt page still owns its icon, and the pie
    /// waits on it there (2.0.0.12). Nil when the install is
    /// a new app, or its target isn't on the pages (hidden,
    /// or in the dock).
    private func installingTargetPlacement(in shown: HomeLayout) -> HomePlacement? {
        // The box guest's install rides its alias
        // icon (2.0.0.114), on the pages or in the
        // folder holding the alias.
        if coordinator.installingBundleIdentifier == BundledSourceBox.bundleID {
            return model.gridPlacements.first { placement in
                switch placement.item {
                case .sourcebox:
                    true
                case .folder(let id):
                    shown.folders[id]?.items.contains(.sourcebox) ?? false
                default:
                    false
                }
            }
        }
        guard let key = coordinator.installingTargetKey else {
            return nil
        }
        return model.gridPlacements.first { placement in
            switch placement.item {
            case .app(let itemKey):
                itemKey == key
            case .folder(let id):
                shown.folders[id]?.items.contains(.app(key)) ?? false
            default:
                false
            }
        }
    }

    /// The center of an icon itself (not its cell with the
    /// label), at a slot on a page.
    private func iconPosition(of slot: HomeSlot, in shown: HomeLayout) -> CGPoint {
        let cell = position(of: slot, in: shown)
        return CGPoint(x: cell.x, y: cell.y - (metrics.cellHeight - metrics.iconSize) / 2)
    }

    private func app(for item: HomeItem) -> LCAppModel? {
        model.appModel(for: item)
    }

    /// The center of an icon with its name, at a slot on a page, in this
    /// layer's coordinates: at its place in the page's grid.
    private func position(of slot: HomeSlot, in shown: HomeLayout) -> CGPoint {
        switch slot {
        case .page(let page, let index):
            let cell = metrics.cellCenter(at: shown.place(ofPage: page, index: index, on: metrics))
            return CGPoint(x: Double(page) * metrics.size.width + cell.x, y: cell.y)
        case .pagePlace(let page, let place):
            let cell = metrics.cellCenter(at: shown.displayPlace(place, on: metrics))
            return CGPoint(x: Double(page) * metrics.size.width + cell.x, y: cell.y)
        case .dock, .folder:
            return .zero
        }
    }
}
