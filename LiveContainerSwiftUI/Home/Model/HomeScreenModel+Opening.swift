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
        // The box alias carries its guest's install
        // the same way (2.0.0.114): the seed, or an
        // update landing on the guest, stops on a tap.
        let isInstallTarget = coordinator.isInstalling && (
            (item == .sourcebox
                && coordinator.installingBundleIdentifier == BundledSourceBox.bundleID)
            || { if case .app(let key) = item {
                     return coordinator.installingTargetKey == key
                 }
                 return false }())
        if isInstallTarget {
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
            openSourceBox(from: item)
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

    /// 打开内置 SideStore：直接打开，无动画
    /// （2.0.0.105，Jonny：所有打开/关闭动画都删了，
    /// 直接显示/关闭）。窗口模式直接显示窗口，
    /// 经典模式直接进程切换。
    func launchSideStore(from item: HomeItem, startingAt startFrame: CGRect? = nil) {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        let returnPage = page ?? 0
        LCUtils.zcLog("[ZC] SideStore icon tapped t=\(Date.now.timeIntervalSince1970)")
        Task {
            await coordinator.openSideStore {
                HomeLayoutStorage.saveReturnPage(returnPage)
                self.captureDesktopSnapshotAfterOpen(page: returnPage)
                self.noteOpened(item)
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
        // The box guest opens from its alias icon
        // (2.0.0.114), however it was reached — the
        // alias, search, the dock's recents — so the
        // anchor and the recents name the alias,
        // never a second app item for the guest.
        let opened: HomeItem? = BundledSourceBox.isGuest(app)
            ? .sourcebox
            : app.homeKey.map(HomeItem.app)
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
        let anchorItem = opened ?? item
        let foundFrame = startFrame ?? anchorItem.flatMap { iconFrame(of: $0) }
        let frame = foundFrame ?? centeredIconFrame()
        if let anchorItem, foundFrame != nil {
            recordLaunchIconFrame(frame, for: anchorItem,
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
        // Direct open, no launch zoom (2.0.0.105):
        // the window shows as soon as it spawns, the
        // process switches as soon as it can.
        Task {
            let didOpen = await coordinator.open(app, alreadyAuthenticated: alreadyAuthenticated) {
                HomeLayoutStorage.saveReturnPage(returnPage)
                self.captureDesktopSnapshotAfterOpen(page: returnPage)
                if let opened {
                    self.noteOpened(opened)
                }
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


    /// The desktop still for the classic-swap covers,
    /// taken after the open morph instead of inside
    /// `willLaunch` (2.0.0.114): the capture is a
    /// full-screen drawHierarchy render on the main
    /// thread, and running it in the launch callback
    /// put that render right at the first frame of
    /// every open animation — a hitch before the
    /// window even moved. Deferred past the morph,
    /// a window-mode guest already covers the
    /// desktop, so the capture's own coverage guard
    /// stands it down and the still the idle desktop
    /// last saved stands; a classic swap may quit
    /// before the timer fires and likewise rides
    /// that still, whose page the return-page save
    /// beside it keeps exact.
    private func captureDesktopSnapshotAfterOpen(page: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            DesktopSnapshot.capture(page: page, wallpaperID: nil, force: true)
        }
    }

    // MARK: Opening SourceBox

    /// Opens the box guest from its alias icon
    /// (2.0.0.114): the seed installs first when
    /// the guest was uninstalled, the host data
    /// migrates before the first open, and then the
    /// guest launches as any guest does — a hidden
    /// or locked box asks Face ID in the
    /// coordinator and relocks behind the open.
    func openSourceBox(from item: HomeItem = .sourcebox,
                       startingAt startFrame: CGRect? = nil,
                       alreadyAuthenticated: Bool = false) {
        Task { @MainActor in
            guard let app = await BundledSourceBox.ensureSeeded(
                coordinator: coordinator, reason: .iconTap) else {
                return
            }
            launch(app, from: item, startingAt: startFrame,
                   alreadyAuthenticated: alreadyAuthenticated)
        }
    }

    // MARK: Screens over the Home Screen

    /// Opens Settings as a multitask window
    /// (2.0.0.105, Jonny: 设置多任务模式必须弄，
    /// 单窗口不接受): the screen mounts in the
    /// root view tree as an overlay — same hosting
    /// controller as the desktop, its own
    /// environment, no second hosting controller
    /// and no cross-controller containment, which is
    /// what crashed .102/.103 on open — and the dock
    /// manages its entry, switching, minimizing and
    /// closing. It shows directly, no animation. If
    /// the window layer refuses (native-window mode),
    /// the full-screen cover fallback shows it
    /// directly instead, also with no animation.
    /// An app's settings keep the cover, direct.
    func present(_ screen: HomePresentedScreen) {
        if let uuid = screen.hostWindowUUID {
            let name = "lc.tabView.settings".loc
            let isDark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
            HomeSystemSettingsIcon.shared.load()
            let icon = HomeSystemSettingsIcon.shared.image(isDark: isDark)
                ?? HomeSystemSettingsIcon.shared.image(isDark: !isDark)
            if MultitaskDockManager.shared.openHostWindow(uuid: uuid, name: name, icon: icon) {
                LCUtils.zcLog("[ZC] host window present \(uuid) overlay")
                if icon == nil {
                    // Settings' own icon wasn't ready at open
                    // (2.0.0.107): wait for IconServices, then
                    // put the real image in the dock entry.
                    Task { @MainActor in
                        await HomeSystemSettingsIcon.shared.loadAndWait()
                        if let ready = HomeSystemSettingsIcon.shared.image(isDark: isDark)
                            ?? HomeSystemSettingsIcon.shared.image(isDark: !isDark) {
                            MultitaskDockManager.shared.updateHostIcon(uuid: uuid, icon: ready)
                        } else {
                            // Settings' own icon unreadable:
                            // the desktop's own artwork, so
                            // the entry never spins forever
                            // (2.0.0.108).
                            let renderer = ImageRenderer(content:
                                HomeSettingsArtwork(size: 120, cornerRadius: 27))
                            renderer.scale = 3
                            if let fallback = renderer.uiImage {
                                MultitaskDockManager.shared.updateHostIcon(uuid: uuid, icon: fallback)
                            }
                            LCUtils.zcLog("[ZC] settings icon fallback artwork used")
                        }
                    }
                }
                return
            }
            LCUtils.zcLog("[ZC] host window present \(uuid) fell back to cover")
        }
        presentCover(screen)
    }

    /// The single-task cover, shown and closed
    /// directly with no animation (2.0.0.105): no
    /// cover slide, no tile expansion, no zoom.
    private func presentCover(_ screen: HomePresentedScreen) {
        if HomeScreenPresentation.coversHomeScreen {
            isCoveredByScreen = true
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentedScreen = screen
        }
        HostHomeButtonController.shared.validateAndRestore()
    }

    /// The dock's half of the host windows
    /// (2.0.0.105): show mounts (first time) and
    /// fronts the overlay screen, minimize leaves it
    /// mounted in the dock, close unmounts it. The
    /// zoom morph plays on the overlay itself;
    /// `instant` (2.0.0.113) lands the change with
    /// no morph when the card switcher already
    /// animated its card — a morph on top of the
    /// card ghosted, and on go-home it shrank under
    /// the sliding deck. Every step logs to
    /// ZCSS.log so a device run leaves the trail
    /// .102/.103 never did.
    func hostWindowAction(uuid: String, action: MultitaskDockManager.HostWindowAction,
                          instant: Bool = false) {
        guard uuid == MultitaskDockManager.builtinSettingsUUID else {
            LCUtils.zcLog("[ZC] host window action for unknown uuid \(uuid) ignored")
            return
        }
        let screen = HomePresentedScreen.settings
        // The switcher card's still (2.0.0.113): taken
        // while the screen is still front, before it
        // leaves the stage; a close drops it.
        if action != .show, frontHostScreenID == screen.id {
            captureHostCardSnapshot(uuid: uuid)
        }
        if instant {
            instantHostScreenIDs.insert(screen.id)
        } else {
            instantHostScreenIDs.remove(screen.id)
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch action {
            case .show:
                hostCloseGeneration[screen.id] =
                    (hostCloseGeneration[screen.id] ?? 0) + 1
                if !hostWindowScreens.contains(where: { $0.id == screen.id }) {
                    hostWindowScreens.append(screen)
                    LCUtils.zcLog("[ZC] host window mounted \(uuid) overlay screens=\(hostWindowScreens.map(\.id))")
                }
                frontHostScreenID = screen.id
                isCoveredByScreen = true
            case .minimize:
                if frontHostScreenID == screen.id {
                    frontHostScreenID = nil
                }
                isCoveredByScreen = frontHostScreenID != nil || presentedScreen != nil
            case .close:
                if frontHostScreenID == screen.id {
                    frontHostScreenID = nil
                }
                isCoveredByScreen = frontHostScreenID != nil || presentedScreen != nil
                hostCardSnapshots[uuid] = nil
                if instant {
                    // The card already flew out (or the
                    // window is being torn down): unmount
                    // now, no morph, no delayed ghost.
                    hostWindowScreens.removeAll { $0.id == screen.id }
                } else {
                    // iOS zoom close: leave the stage at
                    // once so the overlay springs back to
                    // its icon (response 0.30), unmount
                    // after it settles. A reopen in
                    // between bumps the generation and the
                    // delayed unmount stands down.
                    let generation = (hostCloseGeneration[screen.id] ?? 0) + 1
                    hostCloseGeneration[screen.id] = generation
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        guard self.hostCloseGeneration[screen.id] == generation,
                              self.frontHostScreenID != screen.id else { return }
                        self.hostWindowScreens.removeAll { $0.id == screen.id }
                    }
                }
            }
        }
        // 屏幕锁定 re-decides on every front
        // change (2.0.0.115): Settings leaving
        // must re-lock the desktop at once.
        KeepScreenAwake.refresh()
        if instant {
            // Clear once the change has landed, so the
            // next ordinary open morphs as usual.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                self.instantHostScreenIDs.remove(screen.id)
            }
        }
        if action != .show {
            // The keyboard belongs to the screen
            // leaving the stage; it must not float
            // over the desktop or the next window.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        LCUtils.zcLog("[ZC] host window action \(uuid) \(action) instant=\(instant) front=\(frontHostScreenID ?? "nil") mounted=\(hostWindowScreens.map(\.id))")
        HostHomeButtonController.shared.validateAndRestore()
    }

    /// A still of a host screen for its switcher card
    /// (2.0.0.113): fresh while front, the still taken
    /// as it minimized while it sits in the dock.
    func hostCardSnapshot(uuid: String) -> UIImage? {
        guard uuid == MultitaskDockManager.builtinSettingsUUID else {
            return nil
        }
        let screen = HomePresentedScreen.settings
        if frontHostScreenID == screen.id {
            captureHostCardSnapshot(uuid: uuid)
        }
        return hostCardSnapshots[uuid]
    }

    /// Stills the root view — desktop plus the front
    /// overlay, which covers it — for a host card.
    /// The root view, not the window: the guest layer
    /// and the quick bar live above it in the window
    /// and must not be baked into the card. Half
    /// scale is plenty at card size.
    private func captureHostCardSnapshot(uuid: String) {
        guard let rootView = MultitaskDockManager.shared.keyWindow?.rootViewController?.view,
              rootView.bounds.width > 1, rootView.bounds.height > 1 else {
            return
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: rootView.bounds, format: format)
            .image { _ in
                _ = rootView.drawHierarchy(in: rootView.bounds, afterScreenUpdates: false)
            }
        hostCardSnapshots[uuid] = image
        LCUtils.zcLog("[ZC] host card still captured \(uuid) size=\(image.size)")
    }

    /// Closes what's in front (2.0.0.105): a host
    /// window minimizes into the dock (Settings' root
    /// swipe, Add App closing Settings, going home);
    /// a cover comes down directly. No animation.
    func dismissPresentedScreen() {
        if let frontHostScreenID,
           let screen = hostWindowScreens.first(where: { $0.id == frontHostScreenID }),
           let uuid = screen.hostWindowUUID {
            MultitaskDockManager.shared.minimizeHostWindow(uuid)
            return
        }
        guard presentedScreen != nil else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            presentedScreen = nil
        }
        presentedScreenDidClose()
    }

    /// Hands the status bar back to the Home Screen once the screen over it
    /// has closed.
    func presentedScreenDidClose() {
        if frontHostScreenID == nil {
            isCoveredByScreen = false
        }
        zoomsFromRecent = nil
        // These screens cover the Home Screen full screen, which
        // takes it off the window until now.
        if #available(iOS 16.0, *), MultitaskDockManager.hasWindows {
            MultitaskDockManager.shared.keepWindowsAboveHomeScreen()
        }
        HostHomeButtonController.shared.validateAndRestore()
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
            dismissPresentedScreen()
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
            // The box migrates before its first open
            // however it is opened (2.0.0.114).
            if BundledSourceBox.isGuest(app) {
                _ = await BundledSourceBox.ensureSeeded(
                    coordinator: coordinator, reason: .iconTap)
            }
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
