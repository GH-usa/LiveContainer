//
//  HomeScreenModel+SplitScreen.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Split screen on iPhone, as other phones have it: an app opened from its
/// long-press menu takes the top half, or the left in landscape, and the
/// other half offers the apps to open beside it. LCWindowSnapManager lays
/// the two apps out and runs the divider between them; the Home Screen
/// follows it to show the apps on offer while it waits.
extension HomeScreenModel {
    /// Whether an app can go into the split screen: on iPhone, when it can
    /// run with multitasking.
    func canOpenInSplitScreen(_ app: LCAppModel) -> Bool {
        SharedModel.isPhone && canRunWithMultitasking(app)
    }

    /// Opens an app in the split screen's first half, or brings it there if
    /// it's running. The second half then offers the apps to open beside it.
    func openInSplitScreen(_ app: LCAppModel) {
        splitPartnerDataUUID = nil
        openForSplitScreen(app, into: .first)
    }

    /// The multitask dock's plus, long pressed: makes room beside the app
    /// that shows, and offers the apps to open there. With both halves
    /// taken, the offers replace the second half's app; with no app
    /// showing, the offers pick the first half's app, and the second half
    /// offers its apps after it.
    func beginSplitScreenFromDock() {
        // One Add App sheet only (2.0.0.114): the
        // quick bar stays tappable over the sheet,
        // and a long press there stacked a second
        // sheet over the first.
        guard !isAddingMultitaskApp else { return }
        if SharedModel.isPhone {
            beginPhoneSplitScreenFromDock()
        } else {
            beginPadSplitScreenFromDock()
        }
    }

    /// The plus long press on iPhone. An app filling the screen makes
    /// room and the second half offers its apps itself; a floating small
    /// window does the same by starting the split screen on it, keeping
    /// where it floated for when the split ends; with no app showing,
    /// the offers pick the first half's app.
    private func beginPhoneSplitScreenFromDock() {
        let manager: LCWindowSnapManager = LCWindowSnapManager.shared
        if manager.prepareToAddPhoneSplitApp(in: MultitaskDockManager.shared.windowHostingView) {
            // Room made beside the app that shows: it is the partner
            // the pick pairs with, in the first half.
            splitPartnerDataUUID = manager.firstPhoneSplitDataUUID
            LCUtils.zcLog("[ZC] split: dock long press, partner \(splitPartnerDataUUID ?? "none") awaiting=\(manager.isAwaitingSecondPhoneSplitApp)")
            // Room made: the second half offers its apps itself.
            guard !manager.isAwaitingSecondPhoneSplitApp else {
                return
            }
            multitaskAddMode = .splitSecond
        } else if let frontmost = frontmostWindow() {
            // A floating small window showing: the split screen starts
            // on it, and its second half offers its apps itself.
            splitPartnerDataUUID = frontmost.dataUUID
            LCUtils.zcLog("[ZC] split: dock long press, small-window partner \(frontmost.dataUUID)")
            manager.startPhoneSplit(withWindow: frontmost)
            return
        } else {
            splitPartnerDataUUID = nil
            LCUtils.zcLog("[ZC] split: dock long press, no app showing, pick fills first half")
            multitaskAddMode = .splitFirst
        }
        isAddingMultitaskApp = true
    }

    /// The plus long press on iPad: the app that shows snaps into the
    /// first half, and the offers pick the second half's app. With no
    /// app showing, the offers pick the first half's app first, and the
    /// second's after it.
    private func beginPadSplitScreenFromDock() {
        if let frontmost = frontmostWindow() {
            if frontmost.isMaximized {
                frontmost.maximizeWindow()
            }
            LCWindowSnapManager.shared.snapWindow(frontmost, to: .first)
            multitaskAddMode = .padSplitSecond
        } else {
            multitaskAddMode = .padSplitFirst
        }
        isAddingMultitaskApp = true
    }

    /// The frontmost app's window showing: the first visible window
    /// from the front of the windows' host view.
    private func frontmostWindow() -> DecoratedAppSceneViewController? {
        for view in MultitaskDockManager.shared.windowHostingView.subviews.reversed() {
            guard let window = view._viewDelegate() as? DecoratedAppSceneViewController,
                  !view.isHidden, view.alpha >= 0.01 else {
                continue
            }
            return window
        }
        return nil
    }

    /// Opens an app picked for a half of the iPad screen, snapping its
    /// window there as it opens or comes forward. A pick for the first
    /// half then offers the second half's app, once the first has
    /// landed; an app that doesn't open, or whose window never takes
    /// its half, leaves the screen as it was.
    func openForPadSplitScreen(_ app: LCAppModel, into slot: LCWindowSnapSlot) {
        let manager: LCWindowSnapManager = LCWindowSnapManager.shared
        manager.requestPadSnapSlot(slot)
        Task {
            // The box migrates before its first open
            // however it is opened (2.0.0.114).
            if BundledSourceBox.isGuest(app) {
                _ = await BundledSourceBox.ensureSeeded(
                    coordinator: coordinator, reason: .iconTap)
            }
            let didOpen = await coordinator.open(app, multitask: true)
            guard didOpen else {
                manager.cancelPadSnapRequest()
                return
            }
            guard slot == .first else {
                return
            }
            // The first half's app is on its way: once its window has
            // taken the half, the offers pick the second's. A window
            // that never takes it — an open that landed elsewhere —
            // ends the split here, with the app open on its own.
            for _ in 0..<25 {
                if !manager.hasPendingPadSnapRequest {
                    multitaskAddMode = .padSplitSecond
                    isAddingMultitaskApp = true
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            manager.cancelPadSnapRequest()
            LCUtils.zcLog("[ZC] pad split: first app's window never took its half, second not offered")
        }
    }

    /// Opens the app picked for the split screen's second half.
    func openBesideSplitApp(_ app: LCAppModel) {
        guard !isOpeningSplitApp else {
            return
        }
        openForSplitScreen(app, into: .second)
    }

    /// Stops waiting for a second app: the first fills the screen again.
    func cancelSplitScreenPicker() {
        splitPartnerDataUUID = nil
        LCWindowSnapManager.shared.cancelPhoneSplit()
    }

    /// Follows the split screen: whether it waits for its second app, and
    /// which app is in its first half.
    func phoneSplitDidChange() {
        let manager: LCWindowSnapManager = LCWindowSnapManager.shared
        isPickingSplitApp = manager.isAwaitingSecondPhoneSplitApp
        splitFirstDataUUID = manager.firstPhoneSplitDataUUID
    }

    /// The apps offered for the second half, in the Home Screen's order,
    /// without the app in the first half or apps that can't go there.
    var splitScreenCandidates: [LCAppModel] {
        appsInHomeScreenOrder.filter { app in
            canOpenInSplitScreen(app) && app.uiSelectedContainer?.folderName != splitFirstDataUUID
        }
    }

    /// Asks for the app's window to go into a half, and opens the app in a
    /// window whatever its setting, or brings it forward if it's running.
    /// A request no window took, as when Face ID was cancelled, is dropped.
    /// The pick pairs with the app that was showing when the split was
    /// asked for: the current foreground app takes one half and the
    /// picked app the other, made good explicitly once the picked app
    /// is open if its window didn't take its half on the way in.
    func openForSplitScreen(_ app: LCAppModel, into slot: LCWindowSnapSlot) {
        let manager: LCWindowSnapManager = LCWindowSnapManager.shared
        manager.requestPhoneSplitSlot(slot)
        isOpeningSplitApp = true
        let partnerUUID = slot == .second ? (splitPartnerDataUUID ?? manager.firstPhoneSplitDataUUID) : nil
        LCUtils.zcLog("[ZC] split: pick \(app.displayName) into \(slot == .first ? "first" : "second") half, partner \(partnerUUID ?? "none")")
        Task {
            let didOpen = await coordinator.open(app, multitask: true)
            isOpeningSplitApp = false
            if !didOpen {
                manager.cancelPhoneSplitRequest()
                LCUtils.zcLog("[ZC] split: pick \(app.displayName) did not open, request cancelled")
                return
            }
            await ensureSplitPlacement(of: app, into: slot, partnerUUID: partnerUUID)
        }
    }

    /// Puts the picked app's window in its half beside its partner if
    /// it isn't there already. The window usually claims its half on
    /// the way in; a slow launch can outlive the request, and a
    /// window can come forward without claiming it, either of which
    /// used to leave the picked app open on its own with no split.
    private func ensureSplitPlacement(of app: LCAppModel, into slot: LCWindowSnapSlot, partnerUUID: String?) async {
        let manager: LCWindowSnapManager = LCWindowSnapManager.shared
        guard let folderName = app.uiSelectedContainer?.folderName else {
            return
        }
        let windowUUIDs = [folderName]
        // The window may still be on its way in; give it a few seconds.
        for _ in 0..<25 {
            if let pickedWindow = windowUUIDs.lazy.compactMap({ self.window(forDataUUID: $0) }).first {
                if manager.phoneSplitWindow(in: slot) === pickedWindow {
                    LCUtils.zcLog("[ZC] split: \(app.displayName) took its half on the way in")
                    return
                }
                let partner = partnerUUID.flatMap { self.window(forDataUUID: $0) }
                if slot == .second, partner == nil || partner === pickedWindow {
                    // No partner to pair with: the app that showed is
                    // gone, or one guest window serves both apps.
                    manager.cancelPhoneSplitRequest()
                    LCUtils.zcLog("[ZC] split: \(app.displayName) has no partner to pair with, left as it opened")
                    return
                }
                LCUtils.zcLog("[ZC] split: \(app.displayName) opened outside its half (requestPending=\(manager.hasPendingPhoneSplitRequest)), placing it beside \(partner?.dataUUID ?? "none")")
                manager.placePhoneSplitWindow(pickedWindow, slot: slot, partner: partner)
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        manager.cancelPhoneSplitRequest()
        LCUtils.zcLog("[ZC] split: \(app.displayName)'s window never appeared, request cancelled")
    }

    /// The window of the app in the container, if it has one up.
    private func window(forDataUUID dataUUID: String) -> DecoratedAppSceneViewController? {
        for view in MultitaskDockManager.shared.windowHostingView.subviews.reversed() {
            guard let window = view._viewDelegate() as? DecoratedAppSceneViewController,
                  window.dataUUID == dataUUID else {
                continue
            }
            return window
        }
        return nil
    }
}
