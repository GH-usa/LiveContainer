//
//  HomeScreenModel+Opening.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Opening things from the Home Screen: apps, which zoom open from their icon
/// before zContainer turns into them, Settings and an app's settings, which
/// open over the Home Screen, and the actions in an app's long-press menu.
extension HomeScreenModel {
    /// Opens what an icon stands for, unless edit mode is on or search covers
    /// the icons: Settings, or the app, after Face ID when the app is locked.
    /// A folder opens in edit mode too, as on iOS.
    func open(_ item: HomeItem) {
        // Tapping the icon an update is landing on stops the
        // install, as tapping the loading placeholder does
        // (2.0.0.9).
        if case .app(let key) = item, coordinator.isInstalling, coordinator.installingTargetKey == key {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            coordinator.cancelInstall()
            return
        }
        guard !isSearching, drag == nil else {
            return
        }
        if case .folder(let id) = item {
            openFolder(id)
            return
        }
        guard !isEditing else {
            return
        }
        switch item {
        case .settings:
            present(.settings)
            noteOpenedBehindScreen(item)
        case .sourcebox:
            present(.sourcebox)
            noteOpenedBehindScreen(item)
        case .sidestore:
            launchSideStore(from: item)
        case .app(let key):
            guard let app = apps[key] else {
                return
            }
            launch(app, from: item)
        case .folder:
            break
        case .widget:
            // Tapping the signing widget opens SideStore
            // (2.0.0.73, Jonny): the desktop icon's own
            // path, the LiveProcess window where window
            // mode is on and the classic handoff where
            // it is off, and nothing past opening — no
            // refresh is asked for and no signing runs.
            // The Widget app keeps its own icon and the
            // refresh button on it. The standalone build
            // carries no SideStore, so there the tap
            // opens a SideStore installed beside
            // zContainer, as the update prompt's
            // SideStore button does.
            if ZCSideStoreSupport.isAvailable {
                launchSideStore(from: .sidestore)
            } else {
                openExternalSideStore()
            }
        }
    }

    /// 打开内置 SideStore：保留启动缩放动画（Jonny
    /// 2.0.0.50 定版：客体动画全删，SS 启动动画留），
    /// 进程切换进 SideStore。启动没发生时缩放卡收回，
    /// 桌面回来。
    func launchSideStore(from item: HomeItem, startingAt startFrame: CGRect? = nil) {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        let foundFrame = startFrame ?? iconFrame(of: item)
        let frame = foundFrame ?? centeredIconFrame()
        if foundFrame != nil {
            recordLaunchIconFrame(frame, for: item, containers: ["builtinSideStore"])
        } else {
            // No desktop icon on the page showing: the
            // dock is the anchor (2.0.0.96).
            MultitaskDockManager.recordAnchorIsDock(true, forContainer: "builtinSideStore")
        }
        let returnPage = page ?? 0
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        LCUtils.zcLog("[ZC] SideStore icon tapped t=\(Date.now.timeIntervalSince1970)")
        Task {
            await coordinator.openSideStore {
                HomeLayoutStorage.saveReturnPage(returnPage)
                // The desktop as it stands, before the zoom
                // covers it: the swap's covers show this
                // snapshot (2.0.0.10).
                DesktopSnapshot.capture(page: returnPage, wallpaperID: nil, force: true)
                self.noteOpened(item)
                await self.playLaunchZoom(HomeLaunchZoom(item: item, app: sideStoreApp, iconFrame: frame))
                LCUtils.zcLog("[ZC] SideStore launch zoom done t=\(Date.now.timeIntervalSince1970)")
            }
            // The zoom stays up after the await (2.0.0.10):
            // clearing it here uncovered the bare desktop for
            // the beat between the launch returning and the
            // process dying. The zoom's own watchdog takes it
            // down if the switch never happens. In window
            // mode there is no process switch (2.0.0.84):
            // the window is already over the cover, so the
            // cover comes down now instead of lingering
            // under the window until the watchdog.
            let windowMode = LCUtils.appGroupUserDefault.object(forKey: "ZCSSWindowMode") as? Bool ?? true
            if windowMode {
                self.launchZoom = nil
                self.launchZoomHandedOff = false
            }
        }
    }

    /// Opens a SideStore installed beside zContainer,
    /// for the standalone build, which carries none
    /// (2.0.0.73): the bare scheme only foregrounds
    /// it — no source is added and no refresh is
    /// asked for. Nothing answering leaves the tap
    /// without effect, logged for the standalone
    /// build's ZCSS.log.
    private func openExternalSideStore() {
        guard let url = URL(string: "sidestore://") else {
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened {
                ZCSideStoreSupport.log("signing widget tap: no SideStore answered sidestore:// (standalone build)")
            }
        }
    }

    /// Launches an app through the coordinator, with
    /// the B launch animation (2.0.0.85, Jonny: 都改
    /// B 图标放大，包括客体): the icon expands in
    /// place to the full screen, as SideStore and
    /// Settings open. The page showing is saved as
    /// zContainer quits on the way into the app and
    /// comes back to it.
    func launch(_ app: LCAppModel, from item: HomeItem? = nil, startingAt startFrame: CGRect? = nil, alreadyAuthenticated: Bool = false) {
        let returnPage = page ?? 0
        let opened = app.homeKey.map(HomeItem.app)
        // A shortcut opens its app outside zContainer, which
        // animates the switch itself: no zoom, and the page
        // is saved now for the way back.
        if app.uiIsShortcutApp {
            HomeLayoutStorage.saveReturnPage(returnPage)
            Task {
                if await coordinator.open(app, alreadyAuthenticated: alreadyAuthenticated), let opened {
                    noteOpened(opened)
                }
            }
            return
        }
        // An app that needs JIT goes to it without the zoom, so its page is
        // saved now. Any other app saves it as zContainer quits into it.
        if app.appInfo.isJITNeeded || app.appInfo.is32bit {
            HomeLayoutStorage.saveReturnPage(returnPage)
        }
        let zoomItem = opened ?? item
        let foundFrame = startFrame ?? zoomItem.flatMap { iconFrame(of: $0) }
        let frame = foundFrame ?? centeredIconFrame()
        if let zoomItem, foundFrame != nil {
            recordLaunchIconFrame(frame, for: zoomItem,
                                  containers: app.uiContainers.map(\.folderName))
        } else if item != nil {
            // Tapped on the desktop — a page, the dock
            // row, or inside a folder — so the desktop
            // icon is the anchor (2.0.0.97, Jonny),
            // even when its frame couldn't be read
            // just now: the window layer then takes
            // the icon's live frame, or the frame an
            // earlier desktop open recorded, before
            // it ever falls to the quick bar. The
            // last minimize into the quick bar must
            // not decide where a desktop tap flies
            // from.
            for container in app.uiContainers.map(\.folderName) {
                MultitaskDockManager.recordAnchorIsDock(false, forContainer: container)
            }
        } else if foundFrame == nil {
            // Opened from search, or its icon isn't on
            // the page showing: no desktop anchor, so
            // the dock is the anchor (2.0.0.96),
            // computed live when the window animates.
            for container in app.uiContainers.map(\.folderName) {
                MultitaskDockManager.recordAnchorIsDock(true, forContainer: container)
            }
        }
        Task {
            let didOpen = await coordinator.open(app, alreadyAuthenticated: alreadyAuthenticated) {
                HomeLayoutStorage.saveReturnPage(returnPage)
                DesktopSnapshot.capture(page: returnPage, wallpaperID: nil, force: true)
                if let opened {
                    self.noteOpened(opened)
                }
                // B icon zoom for guests too (2.0.0.85):
                // the same expansion SideStore and
                // Settings open with, played just before
                // the window spawns or the process
                // switches, whichever this launch is.
                if let zoomItem {
                    await self.playLaunchZoom(HomeLaunchZoom(item: zoomItem, app: app, iconFrame: frame))
                }
            }
            // Still alive here means a window launch (the
            // window is over the zoom cover) or a launch
            // that didn't happen; either way the cover
            // comes down instead of lingering under the
            // window until its watchdog (2.0.0.85).
            if self.launchZoom != nil {
                self.launchZoom = nil
                self.launchZoomHandedOff = false
            }
            if didOpen, let opened {
                noteOpened(opened)
            }
        }
    }

    /// Records where a guest opens from, so closing
    /// shrinks back into that same icon (2.0.0.91,
    /// Jonny: 哪来的回哪去). An app opened from inside
    /// a folder returns to the folder's icon, the
    /// folder being closed by then. The window layer
    /// keys the record by container folder name, with
    /// "builtinSideStore" for SideStore.
    private func recordLaunchIconFrame(_ frame: CGRect, for item: HomeItem, containers: [String]) {
        var target = frame
        if case .folder(let id, index: _) = layout.slot(of: item),
           let folderFrame = iconFrame(of: .folder(id)) {
            target = folderFrame
        }
        for container in containers {
            MultitaskDockManager.recordIconFrame(target, forContainer: container)
        }
        LCUtils.zcLog("[ZC] launch icon frame recorded item=\(item) frame=\(target) containers=\(containers)")
    }

    /// Plays the launch zoom and returns when it has filled the screen. The
    /// zoom view calls `launchZoomDidFinish()` at the end of its animation.
    private func playLaunchZoom(_ zoom: HomeLaunchZoom) async {
        launchZoomContinuation?.resume()
        launchZoomContinuation = nil
        launchZoomHandedOff = false
        launchZoom = zoom
        // The watchdog is armed before awaiting (2.0.0.6, LC bounded
        // pattern): if the zoom animation's completion is lost
        // (scene backgrounds mid-animation, view removed), the
        // launch still proceeds and the zoom never covers the Home
        // Screen forever. zContainer quits as the app opens; still
        // being here after three seconds means the launch didn't
        // happen, so the Home Screen comes back.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.launchZoom?.id == zoom.id else {
                return
            }
            self.launchZoom = nil
            self.launchZoomHandedOff = false
            self.launchZoomContinuation?.resume()
            self.launchZoomContinuation = nil
        }
        await withCheckedContinuation { continuation in
            launchZoomContinuation = continuation
        }
    }

    /// Drops a launch zoom whose scene left the foreground before
    /// the zoom handed the launch over, so returning shows the
    /// desktop, never a stuck zoom cover. The waiting launch is
    /// released to finish or fail on its own. Once the zoom has
    /// handed over it stays: the scene leaving the foreground is
    /// the process switch itself, and taking the cover down then
    /// flashes the desktop and SpringBoard behind it (2.0.0.8).
    /// The watchdog still takes a handed-over zoom down if the
    /// switch never happens.
    func cancelLaunchZoom() {
        guard launchZoom != nil, !launchZoomHandedOff else {
            return
        }
        launchZoom = nil
        launchZoomContinuation?.resume()
        launchZoomContinuation = nil
    }

    /// Lets the launch go ahead once the zoom has filled the screen.
    func launchZoomDidFinish() {
        launchZoomHandedOff = true
        launchZoomContinuation?.resume()
        launchZoomContinuation = nil
    }

    /// An icon's frame on screen, when it shows on the page in view, in the
    /// dock, or on the open folder's page showing.
    func iconFrame(of item: HomeItem) -> CGRect? {
        guard let metrics else {
            return nil
        }
        switch layout.slot(of: item) {
        case .page(let page, let index)?:
            guard page == (self.page ?? 0) else {
                return nil
            }
            return metrics.iconFrame(around: layout.center(ofPage: page, index: index, on: metrics))
        case .dock(let index)?:
            // At the size the dock draws it, which an iPad dock holding more
            // than fit across it shrinks. Elsewhere it is the pages' icon size.
            let contents = dockContents(of: layout)
            let size = metrics.dockIconSize(contents)
            let center = metrics.dockIconCenter(at: index, in: contents)
            return CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)
        case .folder(let id, let index)?:
            guard id == openFolderID, isFolderShown, index / HomeFolder.iconsPerPage == (folderPage ?? 0) else {
                return nil
            }
            return metrics.iconFrame(around: folderIconCenter(at: index, metrics: metrics))
        case .pagePlace?, nil:
            return nil
        }
    }

    private func centeredIconFrame() -> CGRect {
        guard let metrics else {
            return .zero
        }
        return metrics.iconFrame(around: CGPoint(x: metrics.size.width / 2, y: metrics.size.height / 2))
    }

    // MARK: Opening a guest from the built-in SourceBox

    /// Opens a guest the built-in SourceBox asked for
    /// (2.0.0.102): the box is a multitask window now,
    /// so it minimizes into the shortcut bar and the
    /// guest opens with the desktop B zoom, growing
    /// out of the SourceBox icon it was tapped in —
    /// never sliding up from the bottom as it did when
    /// the cover came down with no launch zoom
    /// (Jonny, 2026-12-24). Face ID and the hidden
    /// relock stay the coordinator's; cancelling lands
    /// on the desktop with the box in the shortcut
    /// bar. An already-running guest grows back out
    /// of the same anchor through its window restore.
    func openGuestFromSourceBox(_ app: LCAppModel) async -> Bool {
        let anchorFrame = iconFrame(of: .sourcebox)
            ?? MultitaskDockManager.shared.iconFrame(
                forAppUUID: MultitaskDockManager.builtinSourceBoxUUID,
                in: MultitaskDockManager.shared.windowHostingView)
        let anchor = anchorFrame.isNull || anchorFrame.isEmpty
            ? centeredIconFrame() : anchorFrame
        for container in app.uiContainers.map(\.folderName) {
            MultitaskDockManager.recordIconFrame(anchor, forContainer: container,
                                                 recordedWins: true)
        }
        await dismissSourceBoxCover()
        HomeLayoutStorage.saveReturnPage(page ?? 0)
        let returnPage = page ?? 0
        let opened = await coordinator.open(app) {
            HomeLayoutStorage.saveReturnPage(returnPage)
            DesktopSnapshot.capture(page: returnPage, wallpaperID: nil, force: true)
            await self.playLaunchZoom(HomeLaunchZoom(item: .sourcebox, app: app,
                                                     iconFrame: anchor))
        }
        if launchZoom != nil {
            launchZoom = nil
            launchZoomHandedOff = false
        }
        LCUtils.zcLog("[ZC] SourceBox open guest \(app.bundleIdentifier) opened=\(opened) anchor=\(anchor)")
        if opened {
            if MultitaskDockManager.hasWindows {
                MultitaskDockManager.shared.keepWindowsAboveHomeScreen()
            }
            if let folderName = app.uiSelectedContainer?.folderName,
               MultitaskManager.isUsing(container: folderName) {
                var brought = false
                if #available(iOS 16.1, *) {
                    brought = MultitaskWindowManager.openExistingAppWindow(dataUUID: folderName)
                }
                if !brought {
                    brought = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: folderName)
                }
                LCUtils.zcLog("[ZC] SourceBox open guest window brought forward=\(brought)")
            }
            if !app.appInfo.isHidden, !app.appInfo.isLocked, let key = app.homeKey {
                noteOpened(.app(key))
            }
        }
        return opened
    }

    /// Puts the built-in SourceBox away before a guest
    /// opens from it (2.0.0.102): its multitask window
    /// minimizes into the shortcut bar, or its cover
    /// comes down in native-window mode, and waits for
    /// the stage to be clear so the guest's zoom and
    /// window show over the Home Screen.
    func dismissSourceBoxCover() async {
        if MultitaskDockManager.shared.hostWindowIsVisible(
            MultitaskDockManager.builtinSourceBoxUUID) {
            LCUtils.zcLog("[ZC] SourceBox window minimizing for guest open")
            MultitaskDockManager.shared.minimizeHostWindow(
                MultitaskDockManager.builtinSourceBoxUUID)
            try? await Task.sleep(for: .milliseconds(200))
            return
        }
        guard case .sourcebox = presentedScreen else {
            return
        }
        LCUtils.zcLog("[ZC] SourceBox cover dismissing for guest open")
        dismissPresentedScreen()
        for _ in 0..<60 where presentedScreen != nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if presentedScreen != nil {
            finishPresentedTileShrink()
        }
        // The cover's own dismissal runs after the
        // presented screen clears; give it its beat.
        try? await Task.sleep(for: .milliseconds(300))
        LCUtils.zcLog("[ZC] SourceBox cover down presented=\(presentedScreen?.id ?? "nil")")
    }

    // MARK: Screens over the Home Screen

    /// Whether Settings and the box open as multitask
    /// windows (2.0.0.102): virtual-window mode puts
    /// them in the shortcut bar beside the guests;
    /// native-window mode has no shortcut bar, so they
    /// keep the full-screen cover there.
    var usesHostWindows: Bool {
        (MultitaskMode(rawValue: LCUtils.appGroupUserDefault.integer(
            forKey: "LCMultitaskMode")) ?? .virtualWindow) == .virtualWindow
    }

    /// Opens Settings or the box. In virtual-window
    /// mode it is a multitask window in the shortcut
    /// bar (2.0.0.102, Jonny): switchable, minimizable
    /// and closable like a guest, growing out of its
    /// desktop icon. In native-window mode, and for an
    /// app's settings always, the screen opens over
    /// the Home Screen as before — from iOS 18 it
    /// zooms out of its icon and covers the screen,
    /// and so it does on iPad on iOS 17, so the status
    /// bar follows it from then on. The cover opens
    /// and closes the C way (2.0.0.50, box 2.0.0.100):
    /// no cover animation, the tile expanding inside
    /// it from the desktop icon.
    func present(_ screen: HomePresentedScreen) {
        if let uuid = screen.hostWindowUUID {
            if usesHostWindows {
                // A cover of the same screen left from a
                // mode switch comes down first, so the
                // screen never exists twice.
                if presentedScreen?.id == screen.id {
                    presentedScreen = nil
                    presentedTileShrinkRequested = false
                }
                openHostWindow(screen, uuid: uuid)
                return
            }
            // Native-window mode: a host window left
            // from virtual mode closes before the cover
            // opens, for the same reason.
            if MultitaskDockManager.shared.hasHostWindow(uuid) {
                MultitaskDockManager.shared.closeHostWindow(uuid)
            }
        }
        if HomeScreenPresentation.coversHomeScreen {
            isCoveredByScreen = true
        }
        if let item = screen.tileSourceItem {
            presentedTileIconFrame = iconFrame(of: item) ?? centeredIconFrame()
            presentedTileShrinkRequested = false
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                presentedScreen = screen
            }
        } else {
            presentedScreen = screen
        }
    }

    /// Opens Settings' or the box's multitask window,
    /// building its screen inside the host environment
    /// the root view captured.
    private func openHostWindow(_ screen: HomePresentedScreen, uuid: String) {
        let item = screen.tileSourceItem
        let anchor = item.flatMap { iconFrame(of: $0) }
        let isDark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        let name: String
        let icon: UIImage?
        switch screen {
        case .settings:
            name = "lc.tabView.settings".loc
            HomeSystemSettingsIcon.shared.load()
            icon = HomeSystemSettingsIcon.shared.image(isDark: isDark)
        case .sourcebox:
            name = "SourceBox"
            icon = HomeSourceBoxArtwork.dockIcon(isDark: isDark)
        case .appSettings:
            return
        }
        MultitaskDockManager.shared.openHostWindow(
            uuid: uuid, name: name, icon: icon, anchorFrame: anchor
        ) { [self] in
            let content = HostWindowScreen(screen: screen, model: self)
            let controller = UIHostingController(rootView: AnyView(content))
            controller.view.backgroundColor = .systemGroupedBackground
            return controller
        }
        HostHomeButtonController.shared.validateAndRestore()
    }

    /// Closes the screen over the Home Screen, or
    /// minimizes the host window showing (2.0.0.102):
    /// Settings' root swipe and Home button, Add App
    /// closing Settings, and going home all land here,
    /// and a multitask window goes into the shortcut
    /// bar instead of closing. The cover shrinks back
    /// into its desktop icon first (the C close,
    /// 2.0.0.50); an app's settings keep their zoom.
    func dismissPresentedScreen() {
        if usesHostWindows {
            let front = MultitaskDockManager.shared.frontVisibleDockApp()
            let order = [front?.appUUID,
                         MultitaskDockManager.builtinSettingsUUID,
                         MultitaskDockManager.builtinSourceBoxUUID]
                .compactMap { $0 }
            for uuid in order
            where MultitaskDockManager.isHostWindowUUID(uuid)
                && MultitaskDockManager.shared.hostWindowIsVisible(uuid) {
                MultitaskDockManager.shared.minimizeHostWindow(uuid)
                HostHomeButtonController.shared.validateAndRestore()
                return
            }
        }
        if presentedScreen?.tileSourceItem != nil {
            if !presentedTileShrinkRequested {
                presentedTileShrinkRequested = true
            }
        } else {
            presentedScreen = nil
        }
    }

    /// Takes the cover down once its shrink into the
    /// icon has finished.
    func finishPresentedTileShrink() {
        presentedTileShrinkRequested = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentedScreen = nil
        }
    }

    /// Hands the status bar back to the Home Screen once the screen over it
    /// has closed.
    func presentedScreenDidClose() {
        isCoveredByScreen = false
        zoomsFromRecent = nil
        // These screens cover the Home Screen full screen, which
        // takes it off the window until now.
        if #available(iOS 16.0, *), MultitaskDockManager.hasWindows {
            MultitaskDockManager.shared.keepWindowsAboveHomeScreen()
        }
    }

    /// Opens an app's settings, zooming out of its icon, or out of its place
    /// among the iPad dock's recent apps when they were opened from there.
    func showSettings(for app: LCAppModel, fromRecent: Bool = false) {
        if fromRecent, let key = app.homeKey {
            zoomsFromRecent = .app(key)
        }
        present(.appSettings(app))
    }

    /// Closes an app's settings, as the app asks before it hides itself.
    func closeAppSettings() {
        if case .appSettings = presentedScreen {
            presentedScreen = nil
        }
    }

    // MARK: Long-press actions

    /// Opens Add to Home Screen's sheet for an app, as its long-press menu
    /// does, once the menu has closed, so the sheet can open over the Home
    /// Screen. `style` is its icon's.
    func addToHomeScreen(_ app: LCAppModel, style: GeneratedIconStyle) {
        Task { [weak self] in
            try? await Task.sleep(for: HomeDesign.menuCloseDuration)
            self?.shortcutRequest = AppShortcutRequest(app: app, style: style)
        }
    }

    /// Opens an app with JIT, as Open with JIT in its long-press menu does:
    /// zContainer asks the JIT tool set in Settings, Zeus unless another was
    /// chosen, to give it JIT, then turns into the app.
    func openWithJIT(_ app: LCAppModel) {
        HomeLayoutStorage.saveReturnPage(page ?? 0)
        Task {
            if await coordinator.open(app, forceJIT: true), let key = app.homeKey {
                noteOpened(.app(key))
            }
        }
    }

    /// Makes a new container for an app and opens the app in it. A locked app
    /// asks for Face ID before the container is made, so cancelling leaves the
    /// app as it was. Search closes first when the app was found there, so its
    /// zoom shows.
    func openInNewContainer(_ app: LCAppModel) {
        guard app.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked else {
            makeContainerAndLaunch(app)
            return
        }
        Task {
            do {
                guard try await LCUtils.authenticateUser() else {
                    return
                }
            } catch {
                coordinator.errorMessage = error.localizedDescription
                return
            }
            makeContainerAndLaunch(app)
        }
    }

    /// Makes the new container and opens the app in it, once a locked app has
    /// passed Face ID.
    private func makeContainerAndLaunch(_ app: LCAppModel) {
        do {
            try app.makeNewContainer(sharedModel: sharedModel)
        } catch {
            coordinator.errorMessage = error.localizedDescription
            return
        }
        let wasUnlocked = sharedModel.isHiddenAppUnlocked
        if isSearching {
            closeSearch()
        }
        launch(app, from: app.homeKey.map(HomeItem.app),
               alreadyAuthenticated: wasUnlocked && (app.appInfo.isLocked || app.appInfo.isHidden))
    }

    /// Locks an app behind Face ID, Touch ID or the passcode, after asking for
    /// it once, as iOS does. `hiding` also takes the app off the Home Screen;
    /// it then shows only in search's Hidden section.
    func requireAuthentication(for app: LCAppModel, hiding: Bool) {
        Task {
            do {
                guard try await LCUtils.authenticateUser() else {
                    return
                }
            } catch {
                coordinator.errorMessage = error.localizedDescription
                return
            }
            app.uiIsLocked = true
            await app.setLocked(newLockState: true)
            if hiding && !app.appInfo.isHidden {
                await app.toggleHidden()
            }
        }
    }

    /// Unlocks an app, after Face ID. A hidden app comes back to the Home Screen.
    func stopRequiringAuthentication(for app: LCAppModel) {
        Task {
            app.uiIsLocked = false
            await app.setLocked(newLockState: false)
        }
    }

    // MARK: Adding apps

    /// Opens Files to pick an IPA, from the add button in edit mode.
    func chooseIPA() {
        isChoosingIPA = true
    }

    /// Opens the photo picker to choose a wallpaper, from Settings'
    /// long-press menu (2.0.0.11). The picker waits for the menu to
    /// finish closing, as Add to Home Screen's sheet does.
    func chooseWallpaper() {
        Task {
            try? await Task.sleep(for: HomeDesign.menuCloseDuration)
            isChoosingWallpaper = true
        }
    }

    /// Opens Files to pick a tendies package to import as the
    /// wallpaper, from Settings' long-press menu (2.0.0.11).
    func importTendies() {
        Task {
            try? await Task.sleep(for: HomeDesign.menuCloseDuration)
            isImportingTendies = true
        }
    }

    /// Notes that Files closed.
    func filePickerDidClose() {
        isChoosingIPA = false
    }

    /// Installs the IPA picked in Files.
    /// Installs the picked files (2.0.0.50): several
    /// at once queue up and install one after
    /// another, each finishing before the next
    /// starts.
    func installPickedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else {
            return
        }
        Task {
            await coordinator.installBatch(urls)
        }
    }

    /// Asks for a link to install an app from.
    func askForInstallURL() {
        installURL = ""
        isEnteringInstallURL = true
    }

    /// Installs from the link typed in.
    func installFromEnteredURL() {
        let address = installURL.trimmingCharacters(in: .whitespacesAndNewlines)
        installURL = ""
        guard !address.isEmpty else {
            return
        }
        Task {
            await coordinator.install(fromAddress: address)
        }
    }

    // MARK: SideStore's menu (2.0.0.9)

    /// Opens Settings on the wallpaper page, from SideStore's
    /// long-press menu.
    func openWallpaperSettings() {
        settingsInitialPage = .wallpaper
        present(.settings)
        noteOpenedBehindScreen(.settings)
    }

    /// Opens Files to pick an IPA for SideStore to install.
    func chooseSideStoreIPA() {
        isChoosingSideStoreIPA = true
    }

    /// Hands the IPA picked in Files to SideStore: copied into
    /// zContainer's own tmp first, so the SideStore guest can
    /// read it after the process swap, then SideStore opens
    /// with the file and signs and installs it there.
    func installPickedFileInSideStore(_ urls: [URL]) {
        guard let url = urls.first else {
            return
        }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let copy = FileManager.default.temporaryDirectory
                .appending(path: "SideStoreInstall-\(UUID().uuidString).ipa", directoryHint: .notDirectory)
            do {
                try FileManager.default.copyItem(at: url, to: copy)
            } catch {
                coordinator.errorMessage = error.localizedDescription
                return
            }
            await coordinator.openSideStore(urlStr: copy.absoluteString)
        }
    }

    /// Asks for a link SideStore installs an app from.
    func askForSideStoreInstallURL() {
        sideStoreInstallURL = ""
        isEnteringSideStoreURL = true
    }

    /// Downloads the IPA at the link typed in and hands it to
    /// SideStore, as the picked-file route does.
    func installSideStoreFromEnteredURL() {
        let address = sideStoreInstallURL.trimmingCharacters(in: .whitespacesAndNewlines)
        sideStoreInstallURL = ""
        guard let url = URL(string: address), url.scheme == "https" || url.scheme == "http" else {
            if !address.isEmpty {
                coordinator.errorMessage = "lc.appList.urlInvalidError".loc
            }
            return
        }
        Task {
            let destination = FileManager.default.temporaryDirectory
                .appending(path: "SideStoreInstall-\(UUID().uuidString).ipa", directoryHint: .notDirectory)
            do {
                try await coordinator.downloadHelper.download(url: url, to: destination)
                if coordinator.downloadHelper.cancelled {
                    return
                }
            } catch {
                coordinator.errorMessage = error.localizedDescription
                return
            }
            await coordinator.openSideStore(urlStr: destination.absoluteString)
        }
    }
}

/// The host environment a multitask host window's
/// screen is built inside (2.0.0.102): the same
/// objects the root view injects, captured there
/// because a window in the shortcut bar is built
/// outside the root view tree. Weak throughout —
/// the app's state owns them.
@MainActor
enum HostWindowEnvironment {
    static weak var router: HomeRouter?
    static weak var onboarding: OnboardingModel?
    static weak var wallpaper: WallpaperStore?
    static weak var homeAnimation: HomeAnimationStore?
    static weak var systemAppearance: SystemAppearance?
    static weak var sceneDelegate: SceneDelegate?

    static func capture(router: HomeRouter, onboarding: OnboardingModel,
                        wallpaper: WallpaperStore, homeAnimation: HomeAnimationStore,
                        systemAppearance: SystemAppearance, sceneDelegate: SceneDelegate) {
        self.router = router
        self.onboarding = onboarding
        self.wallpaper = wallpaper
        self.homeAnimation = homeAnimation
        self.systemAppearance = systemAppearance
        self.sceneDelegate = sceneDelegate
    }
}

/// Settings or the built-in SourceBox inside its
/// multitask window (2.0.0.102), with the root
/// view's environment rebuilt around it: shared
/// model, coordinator, router, desktop model,
/// onboarding, wallpaper, animation, appearance and
/// the scene delegate, plus the accent tint and icon
/// appearance the cover inherited from the root.
struct HostWindowScreen: View {
    let screen: HomePresentedScreen
    let model: HomeScreenModel

    var body: some View {
        Group {
            switch screen {
            case .settings:
                SettingsView()
            case .sourcebox:
                ZCSourceBoxScreen()
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .environmentObject(model.sharedModel)
        .environment(model.coordinator)
        .environment(model)
        .environment(HostWindowEnvironment.router)
        .environment(HostWindowEnvironment.onboarding)
        .environment(HostWindowEnvironment.wallpaper)
        .environment(HostWindowEnvironment.homeAnimation)
        .environment(HostWindowEnvironment.systemAppearance)
        .environmentObject(HostWindowEnvironment.sceneDelegate ?? SceneDelegate())
        .appIconAppearance()
        .tint(AppAccent.color)
    }
}
