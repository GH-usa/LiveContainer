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
        // The opening cover (2.0.0.45) is a UIKit view
        // on the window, installed at scene connect.
        // It lifts the moment the desktop is on
        // screen (2.0.0.47): this signal goes out at
        // once, and icon preparation warms up behind
        // the desktop at utility priority — it never
        // holds the cover, and never blocks the
        // zoom-through's frames.
        .onAppear {
            NotificationCenter.default.post(name: ZCLaunchCover.rootReadyNotification, object: nil)
            Task(priority: .utility) { @MainActor in
                await home.prepareLaunchIcons()
            }
        }
        // Edit mode's buttons take the status bar's place; hiding is
        // driven from the window root so the hosting controller
        // always sees it (2.0.0.11).
        .homeStatusBarHidden(home.isEditing || home.isFolderShown)
        .onChange(of: onboarding.isPresented, onboardingChanged)
        // The floating Home button's own window and the
        // Android navigation bar follow the surface in
        // front (2.0.0.10, 2.0.0.30):
        // one refresh per surface change, fanned out here so
        // the modifier chain stays type-checkable.
        .onChange(of: home.presentedScreen?.id) { refreshSurfaces() }
        .onChange(of: home.isSearching) { refreshSurfaces() }
        .onChange(of: home.isPickingSplitApp) { refreshSurfaces() }
        .onChange(of: onboarding.isPresented) { refreshSurfaces() }
        // Module updates surface on the Settings icon, not only
        // inside module management (2.0.0.9): show the last known
        // ones at once, then check in the background.
        .task {
            HostHomeButtonController.shared.start(model: home, onboarding: onboarding)
            AndroidNavBarController.shared.start(model: home, onboarding: onboarding)
            // Module data consolidates under ZCModules/
            // (2.0.0.25) before anything reads the old
            // locations: StikJIT, the table, module settings
            // and ZC Droid staging move in, and the table's
            // legacy read path becomes a link.
            ZCModulesMigration.runIfNeeded()
            // The translator is built in (2.0.0.29): the
            // host assist loads the bundled payload into
            // SideStore, so the seeded Tweaks copy from
            // earlier builds is retired here — a disabled
            // copy keeps it off through the settings
            // toggle.
            TranslatorBuiltIn.migrateShellIfNeeded()
        TranslatorBuiltIn.syncLogToHostLogs()
            // The built-in JIT payload seeds into its
            // ZCModules home the same way, once: deleting
            // it sticks (ZCJITModuleSeeded tombstone), and
            // a Tweaks copy from earlier builds migrates
            // there first.
            ZCJITModule.seedIfAbsent()
            // An app-switch the core asked for before
            // zContainer went away (2.0.0.48, core
            // 1.0.29) lands first; the watcher then
            // carries switches for the rest of the run.
            await ZCDroidCoreManager.shared.consumeLaunchRequestIfPending()
            ZCDroidCoreManager.shared.startLaunchRequestWatcher()
            // Cold start lands on the desktop
            // (2.0.0.49): the last APK is not reopened
            // here, even when its guest died — a failed
            // start would otherwise greet every cold
            // start with the same failing window. The
            // death relaunch lives on in-session only,
            // where the guest dies under the person in
            // its window (MultitaskAppWindow).
            // SourceBox gets its update check at cold
            // start too (2.0.0.48), a few seconds in so
            // the launch settles first; its badge lands
            // on the box icon through the live badge
            // watch.
            // Staggered behind the opening (2.0.0.49):
            // the cold start used to fire the box's
            // guest launch, both update checks and the
            // icon warming into the same first seconds,
            // and the desktop stuttered under the pile.
            // Each check now waits its turn; the known
            // badges and prompts already showed.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                await SourceBoxColdCheck.runIfNeeded()
            }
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
            // the first frame, then checks both sources —
            // a few seconds in (2.0.0.49), so its network
            // work doesn't share the opening's frames.
            DesktopUpdateCenter.shared.refreshKnown()
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await DesktopUpdateCenter.shared.refresh()
            }
            // DeviceInfo.json stays current for guests that
            // unlock sources by UDID (2.0.0.9).
            ZeusGroup.refreshDeviceInfo()
            // Guest badge counts for the desktop icons.
            HomeBadgeCenter.shared.refresh()
            Task {
                try? await Task.sleep(nanoseconds: 9_000_000_000)
                await ModuleUpdateCenter.shared.checkAll()
            }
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

    /// Every host overlay that tracks the front surface
    /// re-reads it: the floating Home button and the
    /// Android navigation bar.
    private func refreshSurfaces() {
        HostHomeButtonController.shared.refreshSurface()
        AndroidNavBarController.shared.refreshSurface()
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
