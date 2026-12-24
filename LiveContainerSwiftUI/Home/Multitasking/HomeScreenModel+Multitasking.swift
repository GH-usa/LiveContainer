//
//  HomeScreenModel+Multitasking.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// What an app picked from the multitask dock's plus does.
enum MultitaskAddMode {
    /// Opens with multitasking, on its own.
    case plain
    /// Goes into the iPhone split screen's first half, and the second half
    /// then offers the apps to open beside it.
    case splitFirst
    /// Goes into the iPhone split screen's second half, beside the app in
    /// the first, in place of the app there if there is one.
    case splitSecond
    /// Snaps into the iPad screen's first half, and the offers then pick
    /// the second half's app.
    case padSplitFirst
    /// Snaps into the iPad screen's second half, beside the app snapped
    /// into the first.
    case padSplitSecond
}

/// The apps that can run with multitasking, which the multitask dock's plus
/// offers and the split screen picks from.
extension HomeScreenModel {
    /// Whether an app can run with multitasking, in its own process: not one
    /// set to open the classic way.
    func canRunWithMultitasking(_ app: LCAppModel) -> Bool {
        app.appInfo.defaultClassicMode == 0
    }

    /// The Home Screen's apps in its order: the dock's, then each page's,
    /// with the apps in folders where the folders are.
    var appsInHomeScreenOrder: [LCAppModel] {
        var seen = Set<String>()
        var ordered: [LCAppModel] = []
        func add(_ item: HomeItem) {
            switch item {
            case .app(let key):
                if seen.insert(key).inserted, let app = apps[key] {
                    ordered.append(app)
                }
            case .folder(let id):
                layout.folders[id]?.items.forEach(add)
            case .settings, .sidestore, .sourcebox, .widget:
                break
            }
        }
        layout.dock.forEach(add)
        layout.pages.forEach { $0.forEach(add) }
        return ordered
    }

    /// The apps the multitask dock's plus offers: those that can run with
    /// multitasking and aren't in the dock already, running or not, in the
    /// Home Screen's order.
    var multitaskAddCandidates: [LCAppModel] {
        let inDock = Set(MultitaskDockManager.hasWindows ? MultitaskDockManager.shared.apps.map(\.appUUID) : [])
        return appsInHomeScreenOrder.filter { app in
            guard canRunWithMultitasking(app) else {
                return false
            }
            guard let folderName = app.uiSelectedContainer?.folderName else {
                return true
            }
            return !inDock.contains(folderName) && !MultitaskManager.isUsing(container: folderName)
        }
    }

    /// The hidden apps the dock's plus can offer once
    /// they're revealed (2.0.0.96): the same terms as
    /// the visible candidates, from the hidden list
    /// the desktop keeps off its pages.
    var hiddenMultitaskAddCandidates: [LCAppModel] {
        let inDock = Set(MultitaskDockManager.hasWindows ? MultitaskDockManager.shared.apps.map(\.appUUID) : [])
        return sharedModel.hiddenApps.filter { app in
            guard canRunWithMultitasking(app) else {
                return false
            }
            guard let folderName = app.uiSelectedContainer?.folderName else {
                return true
            }
            return !inDock.contains(folderName) && !MultitaskManager.isUsing(container: folderName)
        }
    }

    /// Shows the apps the dock's plus offers, to open one with
    /// multitasking on its own. One sheet only
    /// (2.0.0.114, Jonny's recording: two Add App
    /// sheets stacked, offset): the quick bar lives
    /// on the window above the sheet, so its plus
    /// stays tappable while the sheet is up, and a
    /// second tap re-presented over the first. A
    /// tap while the sheet shows does nothing.
    func beginAddingMultitaskApp() {
        guard !isAddingMultitaskApp else { return }
        multitaskAddMode = .plain
        isAddingMultitaskApp = true
    }

    /// Opens an app picked from the dock's plus with multitasking, whatever
    /// its setting, and it joins the dock. A plain pick opens on its own;
    /// a pick the plus's long press asked for goes into a half of the
    /// split screen instead.
    func addToMultitasking(_ app: LCAppModel) {
        isAddingMultitaskApp = false
        let mode = multitaskAddMode
        multitaskAddMode = .plain
        switch mode {
        case .plain:
            Task {
                // The box migrates before its first
                // open however it is opened
                // (2.0.0.114).
                if BundledSourceBox.isGuest(app) {
                    _ = await BundledSourceBox.ensureSeeded(
                        coordinator: coordinator, reason: .iconTap)
                }
                // The new app takes the stage and the
                // one that was in front goes into the
                // dock as it opens (2.0.0.97, Jonny):
                // a fresh window never passed through
                // the bring-to-front path that
                // minimized the others, so both stayed
                // visible with both dock icons lit.
                // Only on a plain pick — the split
                // picks below keep two windows up on
                // purpose — and only once the open
                // has actually happened, so a
                // cancelled Face ID or a failed launch
                // leaves the front app where it was.
                if await coordinator.open(app, multitask: true),
                   let container = app.uiSelectedContainer?.folderName {
                    MultitaskDockManager.shared.minimizeOtherWindows(forNewApp: container)
                }
            }
        case .splitFirst:
            openForSplitScreen(app, into: .first)
        case .splitSecond:
            openForSplitScreen(app, into: .second)
        case .padSplitFirst:
            openForPadSplitScreen(app, into: .first)
        case .padSplitSecond:
            openForPadSplitScreen(app, into: .second)
        }
    }
}
