//
//  HomeScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// zContainer's main screen: a Home Screen like the iPhone's, on the halo
/// wallpaper it comes with or a photo chosen for it, under the real status
/// bar. It shows the apps inside zContainer on
/// pages of icons with a dock, opens them with a tap, and opens Settings, an
/// app's settings and search over itself. It is the main window's root, so it
/// also runs HomeRouter's launch checks and links.
struct HomeScreenView: View {
    @Environment(HomeScreenModel.self) private var model
    @Environment(HomeRouter.self) private var router
    @Environment(AppLaunchCoordinator.self) private var coordinator
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(SystemAppearance.self) private var systemAppearance
    @Namespace private var zoomNamespace
    /// Desktop parallax under an opening guest window
    /// (2.0.0.112): the window layer posts this as an
    /// app grows out of / shrinks back into its icon.
    /// Guest windows only (2.0.0.114, Jonny's
    /// recording): the built-in Settings overlay
    /// no longer scales the desktop at all —
    /// 0.97 under it was plainly visible, its 0.45
    /// spring ran out of step with the overlay's
    /// 0.27 morph, and scaling the whole springboard
    /// tree (every icon, label and material layer)
    /// under a live full-screen morph is what made
    /// it stutter. The desktop now sits still
    /// under it; the morph alone moves.
    @State private var guestParallax = false

    /// Settings never scales the desktop
    /// (2.0.0.118, Jonny: 设置打开时桌面有缩放，
    /// 移除): guest windows only, as .114 had it.
    private var desktopParallax: Bool {
        guestParallax
    }

    var body: some View {
        let presence = model.searchPresence

        ZStack {
          // The whole desktop — wallpaper, particles,
          // icons — scales as one container about
          // its center (2.0.0.117, Jonny: 关闭桌面
          // 缩放仍然是左右): the springboard layer
          // alone is only safe-area tall, so scaling
          // it cropped left/right while top/bottom
          // showed unscaled wallpaper. Full-screen
          // container, four edges together.
          // ZStack, never Group (2.0.0.118): Group
          // distributes every modifier below to each
          // child — the wallpaper background landed
          // on the springboard child and covered the
          // animation, ignoresSafeArea zeroed the
          // bottom inset so the dock went flush
          // full-width, and the scale ran per child
          // instead of on the whole desktop, which
          // read as left/right only.
          ZStack {
            if !onboarding.coversHomeScreen {
                HomeAnimationOverlay(guestOnStage: desktopParallax)
            }

            // The Home Screen is laid out from the screen's top left corner,
            // as on iOS. A reader that covers the whole screen reads its safe
            // area as empty, so the outer reader stays in the safe area and
            // the insets are where the whole screen sits around it.
            GeometryReader { safeArea in
                GeometryReader { screen in
                    HomeSpringboard(
                        metrics: HomeMetrics(
                            size: screen.size,
                            safeArea: Self.insets(of: safeArea.size, within: screen.frame(in: .named(Self.safeAreaSpace))),
                            isPhone: SharedModel.isPhone
                        ),
                        zoomNamespace: zoomNamespace
                    )
                }
                .ignoresSafeArea()
            }
            .coordinateSpace(.named(Self.safeAreaSpace))
            // iOS parallax, guest windows only
            // (2.0.0.114): the desktop layer shrinks
            // to 0.985 — barely a breath, where 0.97
            // read as the whole desktop jumping —
            // on the window's own springs, 0.27/1.0
            // opening and 0.30/1.0 closing, so the
            // desktop and the window move as one
            // instead of the desktop trailing behind
            // on its old 0.45 spring. Built-in
            // overlays never engage it (above).
            // Native desktop (2.0.0.115 frame
            // study): the desktop pushes IN —
            // scale 1.07 + blur 24 — not the old
            // 0.985 shrink, which read backwards.
            // Opening rides the window spring
            // 0.42/0.86; closing settles on its
            // own slower 0.55/0.95 tail after the
            // icon lands, as native does.
            // No realtime blur (2.0.0.115, Jonny:
            // fluency first, no dropped frames):
            // blurring the whole springboard tree
            // every frame is an offscreen pass the
            // morph cannot afford at 120Hz. A dim
            // overlay gives the push-in depth for
            // one cheap composite instead.
            // Search's keyboard leaves the Home Screen where it is.
            .ignoresSafeArea(.keyboard)
            // Search covers the Home Screen for touches and for VoiceOver alike.
            .allowsHitTesting(!model.isSearching)
            .accessibilityHidden(model.isSearching)

          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background {
            HomeWallpaperImage(playsVideo: model.presentedScreen == nil
                && !model.hasFrontHostScreen
                && !model.isCoveredByScreen
                && model.searchPresence <= 0.9
                && !model.isFolderShown
                && !onboarding.coversHomeScreen)
            // Wallpaper overscan (2.0.0.117): a
            // hair past every edge so the push-in
            // never shows a seam at the border.
            .padding(-2)
          }
          .ignoresSafeArea()
          .scaleEffect(desktopParallax ? 1.07 : 1)
          .overlay {
            Color.black.opacity(desktopParallax ? 0.25 : 0)
                .ignoresSafeArea().allowsHitTesting(false)
          }
          // Closing settles on the close morph's own
          // spring (2.0.0.118, Jonny: 落点偏上): the
          // old 0.55/0.95 tail left the desktop still
          // pushed in when the window landed on the
          // unscaled icon, so the square sat above
          // the icon it was shrinking into.
          .animation(.spring(response: desktopParallax ? 0.42 : 0.48,
                             dampingFraction: desktopParallax ? 0.86 : 0.88),
                     value: desktopParallax)

            // Search's dimming covers the whole screen and only fades, so
            // it has no edge as search slides in. iPad has none.
            Color.black
                .opacity(HomeDesign.searchDimming * model.searchBackdropPresence)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            if model.isSearching || model.searchPull > 0 {
                // Search slides down and fades in with the pull, and only
                // takes touches and the keyboard once it is open.
                HomeSearchView()
                    .opacity(presence)
                    .offset(y: -HomeDesign.searchPullOffset * (1 - presence))
                    .allowsHitTesting(model.isSearching)
                    .transition(.opacity)
            }

            // Settings as a multitask window
            // (2.0.0.105): mounted here in the root view
            // tree as overlays — same hosting controller
            // as the desktop, no second controller and no
            // cross-controller containment (the .102/.103
            // crash). The front one shows directly, no
            // animation; minimized ones stay mounted
            // under it, invisible and untouchable, until
            // the dock brings them forward or closes them.
            // The desktop forces a dark color scheme; the
            // screens keep zContainer's own appearance.
            ForEach(model.hostWindowScreens) { screen in
                let isFront = model.frontHostScreenID == screen.id
                // A switcher-driven show/minimize/close
                // lands instantly (2.0.0.113): the card
                // already animated, a morph on top of it
                // read as a second, ghosting animation.
                HomePresentedScreenView(screen: screen, isFront: isFront,
                                        animated: !model.instantHostScreenIDs.contains(screen.id))
                    .environment(\.colorScheme, systemAppearance.isDark ? .dark : .light)
                    .allowsHitTesting(isFront)
                    .accessibilityHidden(!isFront)
                    .zIndex(isFront ? 20 : 19)
            }

            // On iPhone, while the split screen waits for its second app, the
            // apps to open there, in its second half, over black.
            if model.isPickingSplitApp {
                GeometryReader { safeArea in
                    GeometryReader { screen in
                        HomeSplitScreenPicker(
                            size: screen.size,
                            safeArea: Self.insets(of: safeArea.size, within: screen.frame(in: .named(Self.pickerSafeAreaSpace))),
                            metrics: model.metrics ?? .reference
                        )
                    }
                    .ignoresSafeArea()
                }
                .coordinateSpace(.named(Self.pickerSafeAreaSpace))
                .ignoresSafeArea(.keyboard)
                .transition(.opacity)
            }
        }
        .animation(HomeDesign.modeChange, value: model.isPickingSplitApp)
        .background {
            HomeWindowAppearance(isDark: !(model.isCoveredByScreen || model.isCustomizing || onboarding.coversHomeScreen))
        }
        .homePresentations(zoomNamespace: zoomNamespace)
        .homeRouting(router, onRoute: model.handle)
        .onReceive(model.appsPublisher, perform: model.syncApps)
        .onReceive(NotificationCenter.default.publisher(for: .LCPhoneSplitDidChange)) { _ in
            model.phoneSplitDidChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .multitaskDockAddApp)) { _ in
            model.beginAddingMultitaskApp()
        }
        .onReceive(NotificationCenter.default.publisher(for: .multitaskDockSplitApp)) { _ in
            model.beginSplitScreenFromDock()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name("ZCDesktopParallax"))) { note in
            guestParallax = (note.userInfo?["active"] as? Bool) ?? false
        }
        .onChange(of: coordinator.appSettingsCloseRequests) {
            model.closeAppSettings()
        }
    }

    /// The coordinate space of the safe area, which the whole screen is
    /// measured in to find the insets.
    private static let safeAreaSpace = "HomeSafeArea"
    /// The same, for the split screen's apps on offer.
    private static let pickerSafeAreaSpace = "HomeSplitPickerSafeArea"

    /// The safe area's insets, from its size and the whole screen's frame in
    /// its coordinates, which starts above and before it by the top and
    /// leading insets.
    private static func insets(of safeArea: CGSize, within screen: CGRect) -> EdgeInsets {
        EdgeInsets(
            top: max(-screen.minY, 0),
            leading: max(-screen.minX, 0),
            bottom: max(screen.maxY - safeArea.height, 0),
            trailing: max(screen.maxX - safeArea.width, 0)
        )
    }
}
