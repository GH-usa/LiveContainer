//
//  HomeSpringboard.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Everything on the Home Screen itself, laid out on the whole screen: the
/// pages, the dock, the search pill (or the Home button in its place), the
/// open folder, edit mode's buttons over it, the icon being dragged over
/// everything, and the launch zoom. Positions come
/// from HomeMetrics, in the screen's coordinate space, which the drag gesture
/// uses too.
struct HomeSpringboard: View {
    /// Where things go on this screen.
    let metrics: HomeMetrics
    /// The namespace Settings and app settings zoom out of icons in.
    let zoomNamespace: Namespace.ID

    @Environment(HomeScreenModel.self) private var model
    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(SystemAppearance.self) private var system
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.homeButtonEdge) private var homeButtonEdge
    @EnvironmentObject private var sceneDelegate: SceneDelegate
    /// Whether the iPad's dock shows recent apps, as Settings > Appearance says.
    @AppStorage(HomeDockRecents.settingKey) private var showsDockRecents = true
    /// The update banner's measured height, so its
    /// bottom edge can sit on the first row's icon
    /// midline however tall its body runs (2.0.0.47).
    @State private var updateBannerHeight: CGFloat = 62

    var body: some View {
        ZStack(alignment: .topLeading) {
            Group {
                // On iPhone the pages sink back and blur as search comes in,
                // as far as a pull down has brought it. iPad's search leaves
                // them as they are.
                HomePagesView(metrics: metrics, zoomNamespace: zoomNamespace)
                    .scaleEffect(1 - (1 - HomeDesign.searchScale) * model.searchBackdropPresence)
                    .blur(radius: HomeDesign.searchBlur * model.searchBackdropPresence)

                // The dock only fades away as search comes in on iPhone, as on
                // iOS. Blurring or shrinking glass makes it redraw unevenly
                // every frame. On iPad it stays.
                HomeDock(metrics: metrics, zoomNamespace: zoomNamespace)
                    .opacity(1 - model.searchBackdropPresence)

                // The row above the dock fades away as search comes in, on
                // iPad too, where search shows the Home button there instead.
                Group {
                    // iPadOS and iPhones with a Home button have no search pill,
                    // only the page dots.
                    HomePillRow(
                        homeButtonScale: metrics.pillButtonScale,
                        isBare: metrics.isDockFlush || !SharedModel.isPhone,
                        isOnBrightBackdrop: isPillOnBrightBackdrop
                    )
                        .position(metrics.pillCenter)

                    // An iPad turned so its Home button is beside the screen,
                    // or above it, has zContainer's Home button there instead.
                    if homeButtonEdge != .bottom {
                        HomeEdgeButton(edge: homeButtonEdge, metrics: metrics)
                    }
                }
                .opacity(1 - model.searchPresence)
            }
            .accessibilityHidden(model.isFolderShown)

            HomeFolderView(metrics: metrics, zoomNamespace: zoomNamespace)

            // The desktop update prompt (2.0.0.10): module and
            // zContainer updates announce themselves here
            // and step aside for folders, edit mode, search
            // and launches. It hangs lower than a system
            // banner's slot (2.0.0.47): its bottom edge
            // rests on the first row's icon midline,
            // covering about half of those icons, so the
            // top inset is that midline minus the banner's
            // own measured height.
            GeometryReader { _ in
                DesktopUpdateBanner()
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: UpdateBannerHeightKey.self,
                                value: proxy.size.height
                            )
                        }
                    }
                    .onPreferenceChange(UpdateBannerHeightKey.self) { height in
                        if height > 0 {
                            updateBannerHeight = height
                        }
                    }
                    // Below the status bar (2.0.0.57):
                    // the icon-midline anchor alone put
                    // the banner over the clock when its
                    // measured height ran tall.
                    .padding(.top, max(metrics.iconCenter(at: 0).y - updateBannerHeight, metrics.safeAreaTop + 8))
                    .frame(maxWidth: .infinity, alignment: .top)
            }
            .opacity(model.isFolderShown || model.isEditing || model.launchZoom != nil ? 0 : 1 - model.searchPresence)
            .allowsHitTesting(!model.isFolderShown && !model.isEditing && model.launchZoom == nil && model.searchPresence < 0.5)
            .animation(.spring(response: 0.5, dampingFraction: 0.82), value: DesktopUpdateCenter.shared.shouldShowBanner)

            if model.isEditing {
                HomeEditControls(metrics: metrics)
                    .transition(.opacity)
            }

            // The floating Home button lives in its own window
            // over everything (HostHomeButtonController), not in
            // this tree (2.0.0.10).

            HomeLiftedIcon(metrics: metrics)

            // The C launch zoom (2.0.0.57): rendered
            // over everything while an app opens —
            // the icon expands in place to the full
            // screen, then the launch proceeds
            // behind the cover.
            if let zoom = model.launchZoom {
                HomeLaunchZoomView(zoom: zoom, metrics: metrics)
                    .id(zoom.id)
            }

        }
        .frame(width: metrics.size.width, height: metrics.size.height)
        .coordinateSpace(.named(HomeDesign.coordinateSpace))
        .onAppear {
            // Every desktop appearance re-checks the Husk
            // registry (2.0.0.21): returning from a window
            // guest does not always pass through a scene
            // phase change, and a Husk-side deletion must
            // retire its icon either way. Throttled inside.
            Task { await model.coordinator.reconcileAPKRegistry() }
            // The desktop has laid out: tell the host launch
            // cover once its frame has actually presented
            // (2.0.0.10) — layout first, then two display-link
            // beats, on the main window only. Runloop turns
            // only promised a commit, and the cover could
            // leave onto an unrendered desktop.
            MainWindow.window?.layoutIfNeeded()
            DesktopSnapshot.afterPresentedFrames(2) {
                guard MainWindow.isMain(MainWindow.window?.windowScene) else { return }
                model.firstFramePresented = true
                NotificationCenter.default.post(name: Notification.Name("ZCDesktopFirstFrame"), object: nil)
            }
            // The snapshot for the next launch's cover is
            // taken once the desktop has settled (2.0.0.27):
            // at two frames it could catch icon artwork
            // still decoding, and the cover then showed a
            // desktop of plain tiles.
            DesktopSnapshot.afterPresentedFrames(10) {
                guard MainWindow.isMain(MainWindow.window?.windowScene) else { return }
                DesktopSnapshot.capture(page: model.page, wallpaperID: wallpaper.tendiesPackageID ?? (wallpaper.isCustom ? "custom" : "halo"))
            }
        }
        // Measured in the Home Screen's coordinate space, as edit mode's drag is.
        .onDrop(of: [HomeIconDropDelegate.iconType], delegate: HomeIconDropDelegate(model: model))
        .onChange(of: metrics, initial: true, publishMetrics)
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                publishMetrics()
                // Coming back to the desktop is when an update
                // prompt earns its place (2.0.0.10); the check
                // itself is throttled inside the center.
                Task { await DesktopUpdateCenter.shared.refresh() }
                // And when a Husk-side deletion shows up as a
                // desktop icon to retire (2.0.0.20).
                Task { await model.coordinator.reconcileAPKRegistry() }
            } else if scenePhase == .inactive {
                // The desktop as it was left (2.0.0.32): the
                // next cold start's cover reads this snapshot,
                // so save it while the scene still renders.
                // Capturing in .background (2.0.0.31) rendered
                // black — the scene had left the render
                // server — and overwrote the good snapshot.
                // Resign-active also fires for banners; the
                // capture throttle absorbs those.
                if MainWindow.isMain(sceneDelegate.window?.windowScene) {
                    DesktopSnapshot.capture(page: model.page, wallpaperID: wallpaper.tendiesPackageID ?? (wallpaper.isCustom ? "custom" : "halo"), force: true)
                }
            } else if scenePhase == .background {
                // Only a real departure drops a launch zoom that
                // hasn't handed over. Going inactive is transient
                // (a banner, the switch's own resign-active), and
                // dropping the cover then flashed the desktop
                // mid-launch (2.0.0.8).
                model.cancelLaunchZoom()
            }
        }
        .onChange(of: showsDockRecents) {
            model.setShowsDockRecents(showsDockRecents)
        }
        // A page turn leaves a different desktop behind
        // (2.0.0.32): refresh the snapshot once the new
        // page settles, so the next cold start's cover
        // shows the page actually left. Thirty frames
        // (~0.5s) puts the render past the settle
        // animation (2.0.0.33); the capture also defers
        // while paging.
        .onChange(of: model.page) {
            DesktopSnapshot.afterPresentedFrames(30) {
                guard MainWindow.isMain(MainWindow.window?.windowScene) else { return }
                DesktopSnapshot.capture(page: model.page, wallpaperID: wallpaper.tendiesPackageID ?? (wallpaper.isCustom ? "custom" : "halo"))
            }
        }
    }

    /// Whether the wallpaper behind the search pill is bright, where its text
    /// and dots turn dark.
    private var isPillOnBrightBackdrop: Bool {
        let pill = CGRect(
            x: metrics.pillCenter.x - HomeDesign.pillBackdropWidth / 2,
            y: metrics.pillCenter.y - HomeDesign.pillHeight / 2,
            width: HomeDesign.pillBackdropWidth,
            height: HomeDesign.pillHeight
        )
        let brightness = wallpaper.brightness(behind: pill, onScreenOf: metrics.size, isDark: system.isDark) ?? 0
        return brightness > HomeDesign.brightBackdrop
    }

    /// Hands this screen's metrics to the model, for dragging, the launch zoom
    /// and search. Only the main window's Home Screen does: on iPad, a second
    /// window that opens only to close again would leave its own size behind.
    /// The main window hands them over again whenever it comes to the front,
    /// in case another window's size got there meanwhile. On iPad they also
    /// go to `padMetrics`, which search follows as the window changes size.
    private func publishMetrics() {
        guard MainWindow.isMain(sceneDelegate.window?.windowScene) else {
            return
        }
        // The floating button's resting area stops short of the
        // dock and pill row; publish the clearance so the host
        // button and every guest compute the identical area.
        let clearance = metrics.isDockVertical
            ? (sceneDelegate.window?.safeAreaInsets.bottom ?? 0) + HomeFloatingButtonState.reach
            : metrics.size.height - (metrics.pillCenter.y - HomeFloatingButtonState.reach)
        HomeFloatingButtonState.shared.saveBottomClearance(clearance)
        guard model.metrics != metrics else {
            return
        }
        model.metrics = metrics
        if !SharedModel.isPhone {
            model.padMetrics = metrics
        }
        // The layout moved (rotation, resize): the saved
        // desktop snapshot no longer fits this scene, so
        // refresh it once the new layout settles.
        DesktopSnapshot.afterPresentedFrames(2) {
            DesktopSnapshot.capture(page: model.page, wallpaperID: wallpaper.tendiesPackageID ?? (wallpaper.isCustom ? "custom" : "halo"), force: true)
        }
    }
}

/// The update banner's height, measured where it is
/// laid out so its bottom edge can be anchored to
/// the first row's icon midline (2.0.0.47).
private struct UpdateBannerHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
