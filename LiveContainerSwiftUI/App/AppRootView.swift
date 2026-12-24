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
    @Environment(HomeRouter.self) private var router
    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(HomeAnimationStore.self) private var homeAnimation
    @Environment(SystemAppearance.self) private var systemAppearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var sceneDelegate: SceneDelegate
    @EnvironmentObject private var sharedModel: SharedModel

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
        // Icon preparation warms up behind the
        // desktop at utility priority on appear.
        .onAppear {
            Task(priority: .utility) { @MainActor in
                await home.prepareLaunchIcons()
            }
        }
        // Edit mode's buttons take the status bar's place; hiding is
        // driven from the window root so the hosting controller
        // always sees it (2.0.0.11).
        .homeStatusBarHidden(home.isEditing || home.isFolderShown)
        .onChange(of: onboarding.isPresented, onboardingChanged)
        // The floating Home button's own window follows
        // the surface in front (2.0.0.10):
        // one refresh per surface change, fanned out here so
        // the modifier chain stays type-checkable.
        .onChange(of: home.presentedScreen?.id) { refreshSurfaces() }
        .onChange(of: home.frontHostScreenID) { refreshSurfaces() }
        .onChange(of: home.isSearching) { refreshSurfaces() }
        .onChange(of: home.isPickingSplitApp) { refreshSurfaces() }
        .onChange(of: onboarding.isPresented) { refreshSurfaces() }
        // Module updates surface on the Settings icon, not only
        // inside module management (2.0.0.9): show the last known
        // ones at once, then check in the background.
        .task {
            // Settings runs as a multitask window
            // inside this tree (2.0.0.105): an overlay
            // screen in the same hosting controller,
            // this environment as-is.
            HostHomeButtonController.shared.start(model: home, onboarding: onboarding)
            // The desktop organizer's channel (2.0.0.50):
            // the standalone organizer app asks through
            // the Zeus group or a link, and the host
            // tidies the desktop here.
            DesktopOrganizeChannel.shared.start(model: home)
            // The Widget app's channel (2.0.0.51): the
            // signing widget is its own app, and the
            // host serves its data, refresh and desktop
            // places through the Zeus group.
            SigningWidgetChannel.shared.start(model: home)
            // Module data consolidates under ZCModules/
            // (2.0.0.25) before anything reads the old
            // locations: StikJIT, the table and module
            // settings move in, and the table's legacy
            // read path becomes a link.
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
            // Cold start lands on the desktop (2.0.0.49).
            // The box guest seeds from the bundled IPA
            // on first launch (2.0.0.114), once
            // onboarding is out of the way and the
            // desktop has settled; a tap on its icon
            // meanwhile waits on the same run. Its
            // update check follows at cold start too
            // (2.0.0.48), a few seconds in so the
            // launch settles first; its badge lands on
            // the box icon through the live badge
            // watch.
            // Staggered behind the opening (2.0.0.49):
            // the cold start used to fire the box's
            // guest launch, both update checks and the
            // icon warming into the same first seconds,
            // and the desktop stuttered under the pile.
            // Each check now waits its turn; the known
            // badges and prompts already showed.
            Task { @MainActor in
                while onboarding.isPresented {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await BundledSourceBox.ensureSeeded(
                    coordinator: home.coordinator, reason: .launch)
            }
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
            // Idle-heat sampling (2.0.0.64): a minute
            // cadence frame/thermal log line so a hot
            // phone leaves evidence in ZCSS.log.
            ZCHeatSampler.shared.start()
            // The desktop prompt knows the same updates from
            // the first frame. A few seconds in (2.0.0.49
            // stagger), the automatic round runs first —
            // 汉化词表 and StikJIT 载荷 check, download
            // and install themselves (2.0.0.50) — then
            // the desktop refresh reads
            // what is still pending and checks zContainer
            // itself.
            DesktopUpdateCenter.shared.refreshKnown()
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                await AutoUpdateCenter.shared.run()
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
            // Going to the background locks the hidden
            // apps again (2.0.0.98, Jonny): whoever
            // picks the phone up next finds them hidden,
            // not still showing from the last unlock.
            // Only the showing locks — a hidden guest
            // in front keeps running.
            if phase == .background {
                sharedModel.relockHiddenApps(reason: "entered background")
            }
            if phase == .active {
                HomeBadgeCenter.shared.refresh()
                // SideStore may have re-paired while covered;
                // DeviceInfo.json follows without a restart.
                ZeusGroup.refreshDeviceInfo()
                // Coming back to the front counts as
                // opening zContainer for the automatic
                // updates (2.0.0.50): a stale round
                // runs again.
                AutoUpdateCenter.shared.runIfStale()
                // An organizer request left while the
                // organizer held the screen runs now
                // (2.0.0.50).
                DesktopOrganizeChannel.shared.start(model: home)
                // A Widget app request left while it held
                // the screen runs now, and the signed
                // apps re-read (2.0.0.51).
                SigningWidgetChannel.shared.start(model: home)
            }
        }
        // Locking the phone locks the hidden apps too
        // (2.0.0.98): protected data going unavailable
        // is the lock itself, which can land before the
        // scene reaches the background.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            sharedModel.relockHiddenApps(reason: "device locked")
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
    /// re-reads it: the floating Home button.
    private func refreshSurfaces() {
        // Validation, not just a re-decision (2.0.0.52):
        // surface changes are where a lost floating
        // button gets rebuilt.
        HostHomeButtonController.shared.validateAndRestore()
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
