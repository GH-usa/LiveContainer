//
//  AppRootView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The main window's root: the Home Screen, with onboarding over it while it
/// shows. Onboarding sits in the same view tree rather than being presented,
/// so the questions and errors installs raise from the Home Screen still show
/// over it. When onboarding finishes it fades away while the Home Screen
/// fades in and its icons settle from a little closer, as after unlocking.
struct AppRootView: View {
    @Environment(OnboardingModel.self) private var onboarding
    @Environment(HomeScreenModel.self) private var home
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var sceneDelegate: SceneDelegate

    var body: some View {
        ZStack {
            HomeScreenView()
                .scaleEffect(onboarding.isPresented && !reduceMotion ? OnboardingDesign.homeArrivalScale : 1)
                .opacity(onboarding.isPresented ? 0 : 1)
                // Hidden under onboarding for touches and VoiceOver alike.
                .allowsHitTesting(!onboarding.isPresented)
                .accessibilityHidden(onboarding.isPresented)

            if onboarding.isPresented {
                OnboardingView(startsAtConnect: onboarding.startsAtConnect)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        // Edit mode's buttons take the status bar's place; hiding is
        // driven from the window root so the hosting controller
        // always sees it (2.0.0.11).
        .homeStatusBarHidden(home.isEditing || home.isFolderShown)
        .onChange(of: onboarding.isPresented, onboardingChanged)
        // The floating Home button's own window follows the
        // surface in front (2.0.0.10).
        .onChange(of: home.presentedScreen?.id) { HostHomeButtonController.shared.refreshSurface() }
        .onChange(of: home.isSearching) { HostHomeButtonController.shared.refreshSurface() }
        .onChange(of: home.isPickingSplitApp) { HostHomeButtonController.shared.refreshSurface() }
        .onChange(of: onboarding.isPresented) { HostHomeButtonController.shared.refreshSurface() }
        // Module updates surface on the Settings icon, not only
        // inside module management (2.0.0.9): show the last known
        // ones at once, then check in the background.
        .task {
            HostHomeButtonController.shared.start(model: home, onboarding: onboarding)
            // Module data consolidates under ZCModules/
            // (2.0.0.25) before anything reads the old
            // locations: StikJIT, the table, module settings
            // and ZC Droid staging move in, and the table's
            // legacy read path becomes a link.
            ZCModulesMigration.runIfNeeded()
            // First launch carries the original translator
            // module (2.0.0.12): seed the bundled bytes into
            // Tweaks when no copy exists there. An existing
            // module file — updated, replaced or disabled by
            // hand — is never overwritten.
            TranslatorModuleSeeder.seedIfAbsent()
            // The built-in JIT module seeds the same way, once:
            // deleting it sticks (ZCJITModuleSeeded tombstone).
            ZCJITModule.seedIfAbsent()
            // SideStore posts this the moment it publishes a
            // (re-)paired UDID; DeviceInfo.json refreshes then,
            // not at the next launch or Zeus query (2.0.0.10).
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), nil,
                { _, _, _, _, _ in
                    Task { @MainActor in ZeusGroup.refreshDeviceInfo() }
                },
                "com.kdt.livecontainer.udidPublished" as CFString, nil,
                .deliverImmediately)
            ModuleUpdateCenter.shared.refreshKnown()
            // The desktop prompt knows the same updates from
            // the first frame, then checks both sources.
            DesktopUpdateCenter.shared.refreshKnown()
            Task { await DesktopUpdateCenter.shared.refresh() }
            // DeviceInfo.json stays current for guests that
            // unlock sources by UDID (2.0.0.9).
            ZeusGroup.refreshDeviceInfo()
            // Guest badge counts for the desktop icons.
            HomeBadgeCenter.shared.refresh()
            await ModuleUpdateCenter.shared.checkAll()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                HomeBadgeCenter.shared.refresh()
                // SideStore may have re-paired while covered;
                // DeviceInfo.json follows without a restart.
                ZeusGroup.refreshDeviceInfo()
            }
        }
        // Where the Home button goes, on the Home Screen and every screen
        // over it: beside an iPad's Home button, as the iPad is turned.
        .environment(\.homeButtonEdge, HomeButtonEdge(sceneDelegate.interfaceOrientation))
        .appIconAppearance()
        // Zeus's pink, for switches too, as Zeus tints its own, in place of
        // iOS's green.
        .tint(AppAccent.color)
    }

    /// Closes what's open over the Home Screen, like Settings, when
    /// onboarding opens from it, since onboarding shows under presented
    /// screens.
    private func onboardingChanged() {
        if onboarding.isPresented {
            home.showHomeScreen()
        }
    }
}
