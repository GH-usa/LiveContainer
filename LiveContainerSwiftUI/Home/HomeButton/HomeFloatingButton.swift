//
//  HomeFloatingButton.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The "show the Home button in apps" switch, shared by Settings, the Home
/// Screen and TweakLoader. It lives in the app group's defaults, the one
/// store guests can read; builds before it moved there wrote the host's
/// standard defaults, which `migrateIfNeeded()` copies over once.
enum HomeButtonSetting {
    /// The defaults key, which TweakLoader reads as the same string.
    static let key = "LCShowHomeButtonInApps"

    /// Copies the switch from the standard defaults into the app group's,
    /// once, when the group's has no value yet. Settings calls this when it
    /// appears, so a switch turned on before the move stays on.
    static func migrateIfNeeded() {
        let shared = LCUtils.appGroupUserDefault
        guard shared.object(forKey: key) == nil,
              let legacy = UserDefaults.standard.object(forKey: key) else {
            return
        }
        shared.set(legacy, forKey: key)
    }
}

/// The floating Home button on the Home Screen itself, shown while Settings
/// > Appearance has the button on for apps: the same button guests get,
/// resting where a guest's button first rests, so the button is in the same
/// place on the desktop as in an app. It hides itself after five seconds
/// without a touch, as the guest button does; moving between pages, folders
/// and modes brings it back, and so does tapping the place where it rests.
/// Pressing it does what Home does on the desktop; holding it closes every
/// app, as holding the guest button does. The same button also rides over
/// screens presented above the desktop (Settings, an app's settings):
/// pressing it there dismisses the screen back to the desktop. On
/// zContainer's own Settings screen it shows by default even with the
/// switch off (Jonny, 2026-12-18); elsewhere the switch governs. Search
/// keeps its own Home button, so the floating one stays out of search.
/// With the switch off (and not on Settings) it isn't there at all, and
/// the pill row and edge button behave as they always have.
struct HomeFloatingButton: View {
    /// Where things go on this screen, for the button's resting place.
    let metrics: HomeMetrics
    /// Show even when the Settings switch is off (zContainer's own
    /// Settings screen).
    var showsByDefault = false

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.homeButtonEdge) private var homeButtonEdge
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether Settings > Appearance has the button on.
    @AppStorage(HomeButtonSetting.key, store: LCUtils.appGroupUserDefault) private var showsButton = false

    /// Whether the button is on screen now, before its five seconds run out.
    @State private var isShown = true
    /// The countdown to hiding, restarted whenever the button is poked.
    @State private var hideTask: Task<Void, Never>?
    /// Set when a long press closes every app, so the press that follows it
    /// doesn't also step Home a second time.
    @State private var didCloseAll = false
    /// Counts long presses, so each one plays a medium tap.
    @State private var longPresses = 0

    /// How long the button stays after the last touch, as in guests.
    private static let hideDelay: Duration = .seconds(5)

    var body: some View {
        let isAvailable = (showsButton || showsByDefault) && !model.isSearching

        ZStack {
            if isAvailable {
                if isShown {
                    HomeButton(action: pressed)
                        .simultaneousGesture(longPress)
                        .sensoryFeedback(.impact(weight: .medium), trigger: longPresses)
                        .transition(transition)
                } else {
                    // The place where the button rests stays tappable while
                    // it is hidden, so a tap there brings it back without
                    // taking taps from the icons around it.
                    Color.clear
                        .frame(width: HomeDesign.homeButtonSize, height: HomeDesign.homeButtonSize)
                        .contentShape(.circle)
                        .onTapGesture(perform: poke)
                        .accessibilityHidden(true)
                }
            }
        }
        .position(center)
        .animation(HomeDesign.modeChange, value: isAvailable)
        .animation(HomeDesign.modeChange, value: isShown)
        .onAppear(perform: poke)
        .onDisappear { hideTask?.cancel() }
        .onChange(of: showsButton) { poke() }
        .onChange(of: model.presentedScreen == nil) { poke() }
        .onChange(of: model.openFolderID) { poke() }
        .onChange(of: model.isSearching) { poke() }
        .onChange(of: model.isEditing) { poke() }
        .onChange(of: model.page) { poke() }
        // A drag reports its position at gesture rate;
        // poking on every report would cancel and
        // rebuild the hide countdown just as often.
        // The drag's start and end are what bring the
        // button back.
        .onChange(of: model.drag == nil) { poke() }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                poke()
            }
        }
    }

    /// Brings the button back and starts its five seconds again.
    private func poke() {
        isShown = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else {
                return
            }
            isShown = false
        }
    }

    /// A press: what Home does on the desktop, unless the press is the tail
    /// of a long press that already closed every app.
    private func pressed() {
        if didCloseAll {
            didCloseAll = false
        } else {
            model.goHome()
        }
        poke()
    }

    /// Holding the button closes every app's window, as holding the guest
    /// button does, and steps Home once besides.
    private var longPress: some Gesture {
        LongPressGesture(minimumDuration: 0.5)
            .onEnded { _ in
                didCloseAll = true
                longPresses += 1
                if #available(iOS 16.0, *) {
                    MultitaskDockManager.shared.closeAllWindows()
                }
                model.goHome()
                poke()
            }
    }

    /// The button grows in and out, or only fades with Reduce Motion on.
    private var transition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8))
    }

    /// Where the button rests: where a guest's button first rests. On an
    /// iPhone, the right edge, 62% of the way down the area clear of the
    /// dock and the pill row — clear of the vertical dock in landscape too.
    /// On an iPad, beside the iPad's Home button: halfway along that side,
    /// or at the top in line with edit mode's buttons; when the Home button
    /// is below the screen the bottom belongs to the dock, so the button
    /// rests on the right as an iPhone's does.
    private var center: CGPoint {
        let reach = HomeDesign.homeButtonPadding + HomeDesign.homeButtonSize / 2
        if !SharedModel.isPhone {
            switch homeButtonEdge {
            case .left:
                return CGPoint(x: reach, y: metrics.size.height / 2)
            case .right:
                return CGPoint(x: metrics.size.width - reach, y: metrics.size.height / 2)
            case .top:
                return CGPoint(x: metrics.size.width / 2, y: metrics.editControlsCenterY)
            case .bottom:
                break
            }
        }
        let right = metrics.isDockVertical ? metrics.dockFrame.minX - reach : metrics.size.width - reach
        let top = metrics.editControlsCenterY + metrics.editButtonSize / 2 + reach
        let bottom = metrics.isDockVertical
            ? metrics.size.height - reach
            : metrics.pillCenter.y - reach
        let y = top + max(bottom - top, 0) * 0.62
        return CGPoint(x: right, y: y)
    }
}
