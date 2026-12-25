//
//  MultitaskDockView.swift
//  LiveContainer
//
//  Created by boa-z on 2025/6/28.
//

import Foundation
import SwiftUI
import UIKit
import Combine
import CoreMotion

// MARK: - App Info Provider
class AppInfoProvider {
    
    static let shared = AppInfoProvider()
    
    private var infoCacheByName = [String: LCAppInfo]()
    private let cacheQueue = DispatchQueue(label: "com.livecontainer.appinfoprovider.cachequeue", attributes: .concurrent)
    
    private init() {}
    
    public func findAppInfo(appName: String, dataUUID: String) -> LCAppInfo? {
        // The built-in SideStore guest is no installed
        // app: it lives in no model list and no
        // Applications folder, so both lookups below
        // miss it and its dock circle stayed empty
        // (2.0.0.49). Its own declaration answers,
        // with the desktop's icon source behind it.
        if dataUUID == "builtinSideStore", ZCSideStoreSupport.isAvailable {
            return BuiltInSideStoreAppInfo.shared
        }
        return findAppInfoFromSharedModel(appName: appName, dataUUID: dataUUID) ?? findAppInfo(byName: appName)
    }

    public func findAppInfo(byName appName: String) -> LCAppInfo? {
        if let cachedInfo = cacheQueue.sync(execute: { infoCacheByName[appName] }) {
            return cachedInfo
        }

        var searchPaths: [String] = []
        if let appGroupPath = LCSharedUtils.appGroupPath()?.path {
            searchPaths.append("\(appGroupPath)/LiveContainer/Applications")
        }
        if let docPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path {
            searchPaths.append("\(docPath)/Applications")
        }

        for appsPath in searchPaths {
            guard let appDirs = try? FileManager.default.contentsOfDirectory(atPath: appsPath) else { continue }
            
            for appDir in appDirs where appDir.hasSuffix(".app") {
                if let appInfo = LCAppInfo(bundlePath: "\(appsPath)/\(appDir)"), appInfo.displayName() == appName {
                    cacheQueue.async(flags: .barrier) { self.infoCacheByName[appName] = appInfo }
                    return appInfo
                }
            }
        }
        return nil
    }

    private func findAppInfoFromSharedModel(appName: String, dataUUID: String) -> LCAppInfo? {
        let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
        
        for appModel in allApps {
            if appModel.uiContainers.contains(where: { $0.folderName == dataUUID }) {
                return appModel.appInfo
            }
        }
        
        for appModel in allApps {
            if appModel.appInfo.displayName() == appName {
                return appModel.appInfo
            }
        }
        return nil
    }
}

// MARK: - App Model for Dock
@objc class DockAppModel: NSObject, ObservableObject, Identifiable {
    /// Stable per container (2.0.0.39): a relaunched
    /// window taking its entry over keeps the same
    /// identity, so its icon updates in place instead of
    /// leaving and re-entering with the insertion
    /// animation — the bounce on every app open.
    var id: String { appUUID }
    @objc let appName: String
    @objc let appUUID: String
    let appInfo: LCAppInfo?
    let view: UIView?
    /// A host window's own icon (2.0.0.102): Settings
    /// runs as a multitask window beside the guests,
    /// with no LCAppInfo to draw an icon from, so its
    /// entry carries the desktop icon's real image.
    var hostIcon: UIImage?

    /// Whether this entry is a host window (Settings),
    /// not a guest.
    var isHostWindow: Bool { MultitaskDockManager.isHostWindowUUID(appUUID) }

    @objc init(appName: String, appUUID: String, appInfo: LCAppInfo? = nil, view: UIView?) {
        self.appName = appName
        self.appUUID = appUUID
        self.appInfo = appInfo
        self.view = view
        self.hostIcon = nil
        super.init()
    }

    init(hostName: String, hostUUID: String, hostIcon: UIImage?, view: UIView?) {
        self.appName = hostName
        self.appUUID = hostUUID
        self.appInfo = nil
        self.view = view
        self.hostIcon = hostIcon
        super.init()
    }
}

// MARK: - MultitaskDockView Manager
@available(iOS 16.0, *)
/// Guest window animation parameters. iOS native-feel
/// zoom morph for every app (2.0.0.112; tightened
/// 2.0.0.113, Jonny: .112 dragged): open spring
/// response 0.27/damping 1.0, close 0.30/1.0 in the
/// window layer; opaque throughout, no alpha
/// crossfade over the source icon; no black-screen
/// wait anywhere.
@objc public class ZCWindowAnimationParams: NSObject {
    /// A window growing out of its anchor icon.
    @objc public static var openDuration: TimeInterval = 0.27
    /// A window shrinking back into its anchor icon,
    /// closing or minimizing.
    @objc public static var closeDuration: TimeInterval = 0.30
    /// Switching A to B: B grows faster than a plain
    /// restore, so it covers A sooner while A shrinks
    /// into the dock underneath it.
    @objc public static var switchCoverDuration: TimeInterval = 0.12
    /// Where in the shrink the picture starts fading,
    /// as a fraction of the shrink. Earlier than the
    /// old 0.4 so the picture never sits half-transparent
    /// over the anchor icon as a ghost of itself.
    @objc public static var shrinkFadeStart: Double = 0.25
    /// The alpha a restoring window starts from.
    @objc public static var restoreStartAlpha: Double = 0.35
}

@objc public class MultitaskDockManager: NSObject, ObservableObject {
    @objc public static let shared = MultitaskDockManager()
    
    @Published var apps: [DockAppModel] = []
    @Published var isVisible: Bool = false
    @Published var isDockHidden: Bool = false
    /// The card switcher is up and the quick bar must
    /// be out of sight (2.0.0.113): published, so the
    /// dock's SwiftUI body itself renders nothing
    /// while it holds — hiding only the hosting view
    /// (.97) did not hold on device, the bar floated
    /// over the cards in .112, whatever re-showed it
    /// (a hosting-view update, a queued showDock).
    @Published private(set) var isDockHiddenForSwitcher: Bool = false
    /// The hosting view's state as the switcher found
    /// it, restored exactly when the deck closes.
    private var dockStateBeforeSwitcher: (hidden: Bool, alpha: CGFloat, interaction: Bool)?
    /// Shaken fully away (2.0.0.35): the dock and its tucked
    /// tab （小耳朵） are both off screen; only another shake
    /// (or a new app showing the dock) brings them back.
    @Published var isShakeHidden: Bool = false
    /// The apps whose windows are out of sight, minimized or in Picture in
    /// Picture, by their container. The dock fades them and drops their dot.
    @Published var hiddenAppUUIDs: Set<String> = []
    @Published var settingsChanged: Bool = false

    // Shake to hide/show the dock (2.0.0.29): the
    // 快捷栏摇一摇关闭 setting, on unless turned off.
    // The motion monitor runs only while apps are in
    // the dock, and reads the setting at trigger time
    // so the toggle takes effect at once.
    private let motionManager = CMMotionManager()
    private var shakePeakTimes: [TimeInterval] = []
    private var lastShakePeakSign = 0
    private var lastShakeToggle: TimeInterval = 0

    private var shakeToHideEnabled: Bool {
        LCUtils.appGroupUserDefault.object(forKey: "ZCDockShakeToHide") as? Bool ?? true
    }

    /// Starts the shake monitor while the dock holds
    /// apps, stops it when the dock empties.
    func refreshShakeMonitor() {
        guard !apps.isEmpty, motionManager.isDeviceMotionAvailable else {
            if motionManager.isDeviceMotionActive {
                motionManager.stopDeviceMotionUpdates()
            }
            return
        }
        guard !motionManager.isDeviceMotionActive else { return }
        motionManager.deviceMotionUpdateInterval = 0.05
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.handleMotion(motion)
        }
    }

    /// A shake is three hard direction reversals inside
    /// a second and a half (2.0.0.29): peaks of user
    /// acceleration past 2.2g whose dominant axis flips
    /// sign. Toggles the dock to the side and back,
    /// with a cooldown so one shake flips it once.
    private func handleMotion(_ motion: CMDeviceMotion) {
        let a = motion.userAcceleration
        let magnitude = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
        guard magnitude > 2.2 else { return }
        let dominant = [a.x, a.y, a.z].max(by: { abs($0) < abs($1) }) ?? 0
        let sign = dominant >= 0 ? 1 : -1
        let now = ProcessInfo.processInfo.systemUptime
        if sign == lastShakePeakSign, let last = shakePeakTimes.last, now - last < 0.3 {
            return
        }
        lastShakePeakSign = sign
        shakePeakTimes.append(now)
        shakePeakTimes.removeAll { now - $0 > 1.5 }
        guard shakePeakTimes.count >= 3, now - lastShakeToggle > 1.5 else { return }
        shakePeakTimes = []
        lastShakeToggle = now
        guard shakeToHideEnabled, isVisible, !apps.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if isShakeHidden {
            showDockFromHidden()
        } else {
            shakeHideDock()
        }
    }

    /// The view the virtual windows live in, on the main window. Reading it
    /// first puts it there when it isn't yet, since the main window may not
    /// have been known when the manager was made, and brings it back above
    /// the Home Screen.
    @objc public var windowHostingView: VirtualWindowsHostView {
        attachWindowHostingView()
        return hostView
    }

    /// Puts the apps' windows back above the Home Screen, after a screen that
    /// covered it, like Settings, has closed and given the Home Screen back
    /// to the window.
    @objc public func keepWindowsAboveHomeScreen() {
        attachWindowHostingView()
    }

    /// Whether the manager was made, which reading `shared` does.
    private static var isCreated = false

    /// Whether any app's window is on screen, those of apps that ended
    /// included, without making the manager when it hasn't been.
    @objc public static var hasWindows: Bool {
        isCreated && !shared.hostView.subviews.isEmpty
    }

    /// Whether a guest window is actually on stage — a
    /// window view in the host view, shown and opaque.
    /// Minimized windows stay in the host view hidden, so
    /// they don't count (2.0.0.50: the dock's edge swipes
    /// yield to a visible guest's own edge gestures, as
    /// SideStore's swipe-back pop).
    @objc public static var hasVisibleGuestWindow: Bool {
        guard isCreated else { return false }
        return shared.hostView.subviews.contains { view in
            !view.isHidden && view.alpha > 0.01 && view._viewDelegate() is DecoratedAppSceneViewController
        }
    }

    /// Where a guest's desktop icon sits, in window
    /// coordinates, for the C open/close: windows grow
    /// out of this frame and shrink back into it
    /// (2.0.0.50). The Home Screen model registers the
    /// provider; the container's folder name keys it,
    /// with "builtinSideStore" for SideStore.
    public static var iconFrameProvider: ((String) -> CGRect?)?

    /// The host's half of the dock's Home button
    /// (2.0.0.98, Jonny): search stands over the
    /// desktop in the host, where the dock can't see
    /// it, so Home from search minimized the windows
    /// and left search up — pressing it never reached
    /// the desktop. The host registers this to close
    /// search (and lock the hidden apps behind it) on
    /// the way home; the windows still go into the
    /// dock as they always have.
    public static var goHomeHostHandler: (() -> Void)?

    /// Where each guest was opened from, recorded at
    /// launch (2.0.0.91, Jonny: 哪来的回哪去): closing
    /// shrinks back into exactly that icon. Asking the
    /// desktop again at close time failed on device —
    /// every guest fell back to the bottom-center frame
    /// and shrank toward the bottom right — so the
    /// launch frame is the truth and the provider is
    /// only a fallback for windows restored without a
    /// fresh launch.
    private static var recordedIconFrames: [String: CGRect] = [:]

    /// Containers whose recorded frame outranks the
    /// live desktop icon (2.0.0.102): a guest opened
    /// from inside the box grows out of the box icon
    /// it was tapped in, not its own desktop icon
    /// elsewhere on the page. Cleared by the next
    /// ordinary record or dock anchor.
    private static var recordedAnchorWins: Set<String> = []

    /// Records the icon frame a guest opens from.
    public static func recordIconFrame(_ frame: CGRect, forContainer container: String,
                                       recordedWins: Bool = false) {
        guard !container.isEmpty, !frame.isEmpty else { return }
        recordedIconFrames[container] = frame
        if recordedWins {
            recordedAnchorWins.insert(container)
        } else {
            recordedAnchorWins.remove(container)
        }
        // Opening from the desktop makes the desktop icon
        // the anchor again (2.0.0.96), even when the guest
        // was minimized into the dock before the tap.
        anchorIsDock[container] = false
    }

    /// Which icon a guest's window animation anchors to
    /// (2.0.0.96, Jonny): every operation records its
    /// entry anchor. Opened or restored from the desktop,
    /// the window flies out of and shrinks back into its
    /// desktop icon; minimized by the quick bar's home
    /// button, it shrinks into its dock icon, and restored
    /// from the dock it flies back out of that icon.
    /// Closing shrinks into whichever anchor the last
    /// operation left. Keyed by container folder name,
    /// with "builtinSideStore" for SideStore; a guest
    /// with no record anchors to the desktop.
    private static var anchorIsDock: [String: Bool] = [:]

    /// Records a guest's animation anchor: its dock icon
    /// when `isDock`, its desktop icon otherwise.
    @objc public static func recordAnchorIsDock(_ isDock: Bool, forContainer container: String) {
        guard !container.isEmpty else { return }
        anchorIsDock[container] = isDock
        if isDock {
            // Into the dock: the dock icon is the anchor
            // from here, whatever frame opened it.
            recordedAnchorWins.remove(container)
        }
    }

    /// Whether a guest's window animation anchors to its
    /// dock icon rather than its desktop icon.
    @objc public static func anchorIsDock(forContainer container: String) -> Bool {
        anchorIsDock[container] ?? false
    }

    /// The guest's desktop icon frame as it sits right
    /// now (2.0.0.96): the page showing, or inside the
    /// open folder, or the folder's own desktop place
    /// when the folder is closed. Nil when the icon
    /// isn't on the page showing — the anchor then
    /// falls to the dock, computed live, never a
    /// recorded coordinate.
    @objc public static func liveIconFrame(forContainer container: String) -> CGRect {
        if recordedAnchorWins.contains(container),
           let recorded = recordedIconFrames[container], !recorded.isEmpty {
            return recorded
        }
        return iconFrameProvider?(container) ?? .zero
    }

    /// The icon frame for a guest's container, or
    /// `.zero` when neither the launch record nor the
    /// provider knows it.
    @objc public static func iconFrame(forContainer container: String) -> CGRect {
        if let recorded = recordedIconFrames[container], !recorded.isEmpty {
            return recorded
        }
        return iconFrameProvider?(container) ?? .zero
    }

    /// The guest's real icon image, cached only
    /// (2.0.0.116): the window layer's cold-open
    /// placeholder expands this instead of a black
    /// guest surface when no snapshot exists yet.
    /// Never draws on the caller's thread — a miss
    /// warms the cache for next time and the
    /// placeholder falls back to its ground colour.
    @objc public static func iconImage(forContainer container: String,
                                       appName: String) -> UIImage? {
        guard let appInfo = AppInfoProvider.shared.findAppInfo(
            appName: appName, dataUUID: container) else {
            return nil
        }
        let isDark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        if let icon = appInfo.cachedHomeScreenIconIsDarkIcon(isDark)
            ?? appInfo.cachedHomeScreenIconIsDarkIcon(!isDark) {
            return icon
        }
        appInfo.drawHomeScreenIconIsDarkIcon(isDark) {}
        return nil
    }

    /// A window's quick-bar icon frame in window
    /// coordinates (2.0.0.116), or `.zero` when the
    /// bar isn't showing it. The host overlay's
    /// morph anchors here when Settings was
    /// switched to from the quick bar, instead of
    /// flying out of its desktop icon underneath.
    @objc public func dockIconFrame(forContainer container: String) -> CGRect {
        guard let window = keyWindow else { return .zero }
        let frame = iconFrame(forAppUUID: container, in: window)
        return frame.isNull ? .zero : frame
    }

    // MARK: - Host windows (Settings, 2.0.0.105)

    /// The host window's dock identity. Settings runs
    /// as a multitask window beside the guests
    /// (Jonny, 2026-12-24): a dock entry, switchable,
    /// minimizable and closable like a guest. The box
    /// is a guest itself since 2.0.0.114 and needs no
    /// host identity.
    ///
    /// The screen itself lives in the root view tree as
    /// an overlay in the same hosting controller as the
    /// desktop (2.0.0.105): the .102 window (a
    /// UIHostingController parented to the root with its
    /// view in the guest layer) crashed on open, and
    /// the .103 view-only mount with no parent crashed
    /// the same way, so no second hosting controller
    /// and no cross-controller containment is created
    /// here at all. This manager only owns the dock
    /// entry and the visibility state; the desktop
    /// model owns the mounted screen and answers
    /// `hostWindowHandler`. The overlay sits under the
    /// guest layer, so a host window coming to the
    /// front minimizes the visible guests, and a guest
    /// coming to the front minimizes the host window:
    /// one stage, switched from the dock, no animation
    /// either way (Jonny, 2026-12-24: 所有打开/关闭
    /// 动画都删了，直接显示/关闭).
    public static let builtinSettingsUUID = "builtinSettings"

    public static func isHostWindowUUID(_ uuid: String) -> Bool {
        uuid == builtinSettingsUUID
    }

    /// Posted as a host window shows or leaves the
    /// stage (minimize, restore, close), userInfo
    /// "uuid" and "visible", so the screen inside can
    /// pause its foreground work while minimized —
    /// the host scene stays active either way.
    public static let hostWindowVisibilityNotification =
        Notification.Name("ZCHostWindowVisibilityNotification")

    /// What the dock asks the desktop model to do with
    /// a host window's overlay screen.
    public enum HostWindowAction {
        case show
        case minimize
        case close
    }

    /// The desktop model's half of the host windows,
    /// registered at model init. Nil until then, and
    /// opening fails closed to the full-screen cover
    /// while it is. The third argument asks for the
    /// change to land instantly, with no zoom morph
    /// (2.0.0.113): a card-switcher show/minimize/
    /// close already animated as a card, and the
    /// morph on top of it ghosted.
    public var hostWindowHandler: ((String, HostWindowAction, Bool) -> Void)?

    /// A still of a host window's screen for its card
    /// in the switcher (2.0.0.113), registered by the
    /// desktop model, which owns the overlay: fresh
    /// while the screen is front, the last still
    /// taken as it left the stage while minimized.
    /// Nil (or a nil still) falls back to an icon
    /// card, never a blank one.
    public static var hostCardSnapshotProvider: ((String) -> UIImage?)?

    /// The host window on stage now, if any. The
    /// overlay is full-screen, so at most one shows;
    /// the other stays mounted, minimized in the dock.
    @Published public private(set) var visibleHostWindowUUID: String?

    /// Gives a host window's dock entry its real icon once it is ready
    /// (2.0.0.107): Settings' own icon is drawn by IconServices off the
    /// main thread, so an entry opened before it lands starts empty and
    /// takes the real image here — never a drawn stand-in.
    public func updateHostIcon(uuid: String, icon: UIImage) {
        guard let entry = apps.first(where: { $0.appUUID == uuid }) else { return }
        entry.hostIcon = icon
        objectWillChange.send()
        LCUtils.zcLog("[ZC] host window icon updated \(uuid)")
    }

    /// Whether a host window's entry is in the dock.
    public func hasHostWindow(_ uuid: String) -> Bool {
        apps.contains { $0.appUUID == uuid }
    }

    /// Whether a host window is on stage now.
    public func hostWindowIsVisible(_ uuid: String) -> Bool {
        visibleHostWindowUUID == uuid
    }

    /// Opens a host window, or brings its minimized
    /// window forward, showing it directly with no
    /// animation. Returns false when the window layer
    /// can't take it (native-window mode, or the
    /// desktop model hasn't registered), and the
    /// caller falls back to the full-screen cover —
    /// never a crash, never a dead tap.
    @discardableResult
    public func openHostWindow(uuid: String, name: String, icon: UIImage?) -> Bool {
        guard isDockEnabled(), hostWindowHandler != nil else {
            LCUtils.zcLog("[ZC] host window open refused \(uuid) dockEnabled=\(isDockEnabled()) handler=\(hostWindowHandler != nil), cover fallback")
            return false
        }
        // Opened from the desktop (2.0.0.116): the
        // desktop icon is the morph's source, even
        // when the last minimize left the quick bar
        // as the anchor.
        Self.recordAnchorIsDock(false, forContainer: uuid)
        if hasHostWindow(uuid) {
            if let icon, let entry = apps.first(where: { $0.appUUID == uuid }),
               entry.hostIcon == nil {
                entry.hostIcon = icon
            }
            return bringMultitaskViewToFront(uuid: uuid)
        }
        let entry = DockAppModel(hostName: name, hostUUID: uuid, hostIcon: icon, view: nil)
        lastUsedAt[uuid] = Date().timeIntervalSince1970
        withAnimation(Constants.appsAnimation) {
            apps.append(entry)
        }
        refreshShakeMonitor()
        showDock()
        showHostWindow(uuid)
        LCUtils.zcLog("[ZC] host window opened \(uuid) overlay mount, dock entries=\(apps.count)")
        return true
    }

    /// Puts a host window on stage: visible guests go
    /// into the dock first (the overlay lives under
    /// the guest layer), then the screen morphs out
    /// of its icon — or lands instantly when the card
    /// switcher already expanded its card into place
    /// (2.0.0.113).
    private func showHostWindow(_ uuid: String, instant: Bool = false) {
        for app in apps where !app.isHostWindow {
            if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
               app.view?.isHidden == false {
                vc.minimizeWindowWithoutAnimation()
            }
        }
        if let other = visibleHostWindowUUID, other != uuid {
            hostWindowHandler?(other, .minimize, instant)
            noteHostWindowVisibility(uuid: other, visible: false)
        }
        visibleHostWindowUUID = uuid
        hostWindowHandler?(uuid, .show, instant)
        // The screen's foreground note waits out
        // the morph (2.0.0.114): SourceBox answers
        // it by reconciling installed state and
        // auto-refreshing every source, and that
        // main-thread work starting 150ms into the
        // 0.27 morph is what made the box's open
        // stutter. Instant shows note at once —
        // no morph to protect.
        noteHostWindowVisibility(uuid: uuid, visible: true,
                                 after: instant ? 0 : 0.4)
        LCUtils.zcLog("[ZC] host window shown \(uuid)")
    }

    /// Minimizes a host window into the dock. The
    /// screen inside stays mounted and alive; its
    /// foreground work pauses on the visibility note.
    /// Instant when the switcher is taking the deck
    /// home (2.0.0.113), so no shrink morph plays
    /// under the sliding cards.
    public func minimizeHostWindow(_ uuid: String, instant: Bool = false) {
        guard visibleHostWindowUUID == uuid else { return }
        // Into the quick bar (2.0.0.116): the shrink
        // lands on its quick-bar icon — where it
        // will be restored from — not on the
        // desktop icon underneath the bar. A later
        // desktop tap re-anchors to the desktop in
        // openHostWindow.
        Self.recordAnchorIsDock(true, forContainer: uuid)
        visibleHostWindowUUID = nil
        hostWindowHandler?(uuid, .minimize, instant)
        noteHostWindowVisibility(uuid: uuid, visible: false)
        LCUtils.zcLog("[ZC] host window minimized \(uuid)")
    }

    /// Closes a host window: its screen unmounts and
    /// its dock entry goes with it. Instant when its
    /// card was swiped away (2.0.0.113): the card
    /// already flew out, no morph back to the icon.
    public func closeHostWindow(_ uuid: String, instant: Bool = false) {
        guard hasHostWindow(uuid) else { return }
        let wasVisible = visibleHostWindowUUID == uuid
        if wasVisible {
            visibleHostWindowUUID = nil
        }
        hostWindowHandler?(uuid, .close, instant)
        lastUsedAt[uuid] = nil
        withAnimation(Constants.appsAnimation) {
            apps.removeAll { $0.appUUID == uuid }
        }
        refreshShakeMonitor()
        noteHostWindowVisibility(uuid: uuid, visible: false)
        if apps.isEmpty {
            hideDock()
        } else if isVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + Constants.appsAnimationDuration) {
                self.updateDockFrame(animated: false)
            }
        }
        LCUtils.zcLog("[ZC] host window closed \(uuid) wasVisible=\(wasVisible)")
    }

    /// Unmounts a host window's screen without touching
    /// its dock entry (the entry's own removal paths
    /// call this).
    private func teardownHostWindow(_ uuid: String) {
        if visibleHostWindowUUID == uuid {
            visibleHostWindowUUID = nil
        }
        // Teardown is never the user's own close
        // gesture: unmount at once, no morph ghosting
        // over whatever replaces it (2.0.0.113).
        hostWindowHandler?(uuid, .close, true)
        LCUtils.zcLog("[ZC] host window torn down \(uuid)")
    }

    private func noteHostWindowVisibility(uuid: String, visible: Bool,
                                          after delay: TimeInterval = 0) {
        refreshWindowVisibility()
        let post = { [weak self] in
            // A delayed show note stands down if
            // the window left the stage meanwhile,
            // so the screen never hears "visible"
            // for a window already minimized.
            if visible, let self, self.visibleHostWindowUUID != uuid {
                return
            }
            NotificationCenter.default.post(
                name: Self.hostWindowVisibilityNotification, object: self,
                userInfo: ["uuid": uuid, "visible": visible])
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: post)
        } else {
            post()
        }
        NotificationCenter.default.post(
            name: Notification.Name("LCVirtualWindowsChangedNotification"), object: self)
        KeepScreenAwake.refresh()
        // The floating button hides while a multitask
        // window is on stage and returns over a cover:
        // re-decide on every host-window show and hide,
        // not only on dock publishes.
        Task { @MainActor in
            HostHomeButtonController.shared.validateAndRestore()
        }
    }

    private let hostView = VirtualWindowsHostView()
    internal var hostingController: UIHostingController<AnyView>?

    public struct Constants {
        // MARK: - Layout & Sizing
        static let defaultDockWidth: CGFloat = 75.0
        static let minAdaptiveDockWidth: CGFloat = 50.0
        static let minAdaptiveIconSize: CGFloat = 10.0
        static let maxIconSize: CGFloat = 100.0
        static let initialDockShowHeight: CGFloat = 120.0
        /// How much of the dock's glass stays on screen while it's tucked into
        /// its side: a tab with a chevron that brings it back.
        static let tuckedTabWidth: CGFloat = 26.0
        /// How tall that tab is: a short handle, not the whole dock.
        static let tuckedTabHeight: CGFloat = 96.0
        /// Room under the last app for its open-window dot.
        static let indicatorSpace: CGFloat = 6.0
        /// How far a finger can move on an icon and still tap it. Further,
        /// it's dragging the dock.
        static let tapSlop: CGFloat = 10.0
        /// How an app's icon comes into the dock and goes out of it, and how
        /// long that takes, after which the dock's frame catches up.
        static let appsAnimation = Animation.spring(response: 0.35, dampingFraction: 0.85)
        static let appsAnimationDuration: TimeInterval = 0.35
        /// How far a drag, or a throw, toward the dock's edge has to go to
        /// tuck it.
        static let tuckDragDistance: CGFloat = 30.0
        static let tuckThrowDistance: CGFloat = 120.0

        // MARK: - Margins & Padding
        static let adaptiveWidthVerticalMargin: CGFloat = 20.0
        static let dockVerticalMargin: CGFloat = 30.0
        static let dockContentSpacing: CGFloat = 8.0
        /// The space inside the dock's glass around its buttons and icons, and
        /// how much it grows for each point the dock is wider than the default.
        static let panelBasePadding: CGFloat = 4.0
        static let panelPaddingPerExtraWidth: CGFloat = 0.2
        
        // MARK: - Ratios & Factors
        static let iconToWidthRatio: CGFloat = 0.75
        static let maxHeightRatioOfAvailableArea: CGFloat = 0.85
        
        // MARK: - Animation & Interaction
        static var hideGestureThreshold: CGFloat {
            get {
                let ans = LCUtils.appGroupUserDefault.double(forKey: "LCDockWidth")
                if ans != 0 {
                    return ans / 5
                } else {
                    return 16
                }
            }
        }
        static let edgeSwipeThreshold: CGFloat = 30.0
        
        static let standardAnimationDuration: TimeInterval = 0.3
        static let longAnimationDuration: TimeInterval = 0.4
        static let shortAnimationDuration1: TimeInterval = 0.15
        static let shortAnimationDuration2: TimeInterval = 0.1
        
        static let standardSpringDamping: CGFloat = 0.8
        static let showHideSpringDamping: CGFloat = 0.7
        static let standardSpringVelocity: CGFloat = 0.3
        static let showHideSpringVelocity: CGFloat = 0.5
        
        static let initialScale: CGFloat = 0.8
        static let bringToFrontScale: CGFloat = 1.02
    }
    
    // Original dock width from user settings (without auto-adjustment)
    private var originalDockWidth: CGFloat {
        let storedValue = LCUtils.appGroupUserDefault.double(forKey: "LCDockWidth")
        return storedValue > 0 ? CGFloat(storedValue) : Constants.defaultDockWidth
    }
    
    // Calculate adaptive dock width (auto-adjust when exceeding safe area)
    public var dockWidth: CGFloat {
        guard !apps.isEmpty else { return originalDockWidth }
        
        let totalVerticalMargin = Constants.adaptiveWidthVerticalMargin * 2
        let availableHeight = self.safeAreaHeight - totalVerticalMargin
        
        let maxSafeHeight = availableHeight * Constants.maxHeightRatioOfAvailableArea
        
        let userWidth = originalDockWidth
        let iconSize = calculateIconSize(for: userWidth)
        let requiredHeight = expandedDockHeight(for: userWidth, iconSize: iconSize)
        
        if requiredHeight > maxSafeHeight && !apps.isEmpty {
            let baseHeight = expandedDockBaseHeight(for: userWidth)
            let availableForIcons = maxSafeHeight - baseHeight
            let maxAllowedIconSize = availableForIcons / CGFloat(apps.count)
            
            let targetIconSize = max(Constants.minAdaptiveIconSize, maxAllowedIconSize)
            
            let targetWidth = targetIconSize / Constants.iconToWidthRatio
            
            return max(Constants.minAdaptiveDockWidth, targetWidth)
        }
        
        return userWidth
    }
    
    // Calculate icon size based on dock width
    private func calculateIconSize(for width: CGFloat) -> CGFloat {
        let iconSize = width * Constants.iconToWidthRatio
        return max(Constants.minAdaptiveIconSize, min(Constants.maxIconSize, iconSize))
    }

    /// Where on its side the dock sits. Like Picture in Picture, it keeps to
    /// the corners and the middle of the sides.
    enum DockAnchor {
        case top, middle, bottom
    }

    /// Where the dock sits on its side. It stays there as it grows or shrinks
    /// with the apps open, and as the screen turns, and the panel grows and
    /// shrinks from that edge.
    @Published private(set) var dockAnchor: DockAnchor = .middle

    /// How far the dock goes past its side when it's tucked away: all of it
    /// but a tab of its glass.
    var dockHiddenOffset: CGFloat {
        let width = dockWidth
        let panelWidth = calculateIconSize(for: width) + panelPadding(for: width) * 2
        let panelInset = max(0, (width - panelWidth) / 2)
        return max(0, width - panelInset - Constants.tuckedTabWidth)
    }

    /// The space inside the dock's glass around its buttons and icons, for a
    /// dock this wide.
    func panelPadding(for width: CGFloat) -> CGFloat {
        max(Constants.panelBasePadding, Constants.panelBasePadding + (width - Constants.defaultDockWidth) * Constants.panelPaddingPerExtraWidth)
    }

    /// How many things the open dock stacks, each an icon tall: its apps,
    /// the plus button under them that adds one, and the Home button
    /// under that.
    private var dockItemCount: Int {
        self.apps.count + 2
    }

    /// How tall the dock is without its icons, as it's drawn: the spacing
    /// between them, and room for an app's dot, inside its padding.
    private func expandedDockBaseHeight(for width: CGFloat) -> CGFloat {
        let totalSpacingHeight = CGFloat(max(dockItemCount - 1, 0)) * Constants.dockContentSpacing
        return panelPadding(for: width) * 2 + totalSpacingHeight + Constants.indicatorSpace
    }

    private func expandedDockHeight(for width: CGFloat, iconSize: CGFloat) -> CGFloat {
        expandedDockBaseHeight(for: width) + CGFloat(dockItemCount) * iconSize
    }

    

    // Calculate adaptive icon size
    public var adaptiveIconSize: CGFloat {
        return calculateIconSize(for: dockWidth)
    }

    /// The main window, the one showing the Home Screen, which the virtual
    /// windows and the dock go on. On iPad other scenes can be connected too,
    /// so it isn't simply the first one. An iPhone has the one scene, whose
    /// first window it has always used.
    public var keyWindow: UIWindow? {
        if SharedModel.isPhone {
            return (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first
        }
        return MainWindow.window
    }

    public var safeAreaInsets: UIEdgeInsets {
        if #available(iOS 11.0, *) {
            return keyWindow?.safeAreaInsets ?? .zero
        }
        return .zero
    }

    private var safeAreaHeight: CGFloat {
        (keyWindow?.bounds.height ?? 0) - safeAreaInsets.top - safeAreaInsets.bottom
    }
    
    override init() {
        super.init()
        Self.isCreated = true
        attachWindowHostingView()
        setupDockView()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: LCUtils.appGroupUserDefault
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(deviceOrientationDidChange),
            name: UIDevice.orientationDidChangeNotification,
            object: nil
        )
        // The floating button in classic guests asks for every app to
        // close with a Darwin notification; the dock owns the windows.
        let darwinCenter = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            darwinCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<MultitaskDockManager>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    manager.closeAllWindows()
                }
            },
            "com.kdt.livecontainer.closeAllApps" as CFString,
            nil,
            .deliverImmediately
        )
        // A tap on the floating button in a multitasking guest asks
        // for the desktop with this notification (2.0.0.6): the dock
        // minimizes every window and acknowledges, so the guest knows
        // the tap landed instead of bouncing back after its timeout.
        CFNotificationCenterAddObserver(
            darwinCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<MultitaskDockManager>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    manager.minimizeAllWindows()
                    CFNotificationCenterPostNotification(
                        CFNotificationCenterGetDarwinNotifyCenter(),
                        CFNotificationName("com.kdt.livecontainer.goHomeAck" as CFString),
                        nil, nil, true)
                }
            },
            "com.kdt.livecontainer.goHome" as CFString,
            nil,
            .deliverImmediately
        )
        // Double tap on the floating button opens the
        // card switcher (2.0.0.106), host and guest alike.
        CFNotificationCenterAddObserver(
            darwinCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<MultitaskDockManager>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    _ = manager.openTaskSwitcher()
                }
            },
            "com.kdt.livecontainer.openTaskSwitcher" as CFString,
            nil,
            .deliverImmediately
        )
        Self.deferBottomSystemGestureWhileWindowsUp()
    }

    /// While multitasking windows are up, the bottom swipe-up is the
    /// system's Home gesture; deferring it means the first swipe only
    /// shows the Home indicator instead of leaving zContainer. The
    /// main window's root is a SwiftUI hosting controller, so its
    /// deferral answer is exchanged once, here.
    private static func deferBottomSystemGestureWhileWindowsUp() {
        guard let hostingClass = NSClassFromString("UIHostingController") else { return }
        let selector = #selector(getter: UIViewController.preferredScreenEdgesDeferringSystemGestures)
        guard let method = class_getInstanceMethod(hostingClass, selector) else { return }
        let original = method_getImplementation(method)
        typealias Getter = @convention(c) (AnyObject, Selector) -> UIRectEdge
        let originalGetter = unsafeBitCast(original, to: Getter.self)
        let block: @convention(block) (AnyObject) -> UIRectEdge = { object in
            var edges = originalGetter(object, selector)
            if MultitaskDockManager.hasWindows {
                edges.insert(.bottom)
            }
            return edges
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: UIDevice.orientationDidChangeNotification, object: nil)
    }

    /// Puts the virtual windows' host view on the main window, and waits
    /// while no main window is known.
    ///
    /// It goes just above the root view, sized to it, in the view the root
    /// view is in, and comes back there when something covered it. Not in
    /// the root view: that's SwiftUI's hosting view, whose gestures take every
    /// touch on its subviews, so a long press on a window would open the menu
    /// of the Home Screen icon or widget under it. The host view passes
    /// touches through wherever there's no window, so being on top costs the
    /// Home Screen nothing. Until the root view is on a window it goes in the
    /// root view itself.
    private func attachWindowHostingView() {
        guard let window = keyWindow, let rootView = window.rootViewController?.view else { return }
        guard let container = rootView.superview else {
            if hostView.superview == nil {
                hostView.frame = rootView.bounds
                rootView.addSubview(hostView)
            }
            return
        }
        let siblings = container.subviews
        if hostView.superview !== container {
            hostView.frame = rootView.frame
            container.insertSubview(hostView, aboveSubview: rootView)
        } else if let rootIndex = siblings.firstIndex(of: rootView), siblings.firstIndex(of: hostView) != rootIndex + 1 {
            container.insertSubview(hostView, aboveSubview: rootView)
        }
    }

    @objc private func deviceOrientationDidChange() {
        DispatchQueue.main.async {
            if self.isVisible {
                self.updateDockFrame()
            }
        }
    }
    
    @objc private func userDefaultsDidChange() {
        DispatchQueue.main.async {
            self.settingsChanged.toggle()
            if self.isVisible {
                self.updateDockFrame()
            }
        }
    }
    
    private func setupDockView() {
        // One dock, one hosting controller, ever
        // (2.0.0.114): a second setup would strand
        // the first controller's view on the window
        // as a ghost bar no state drives.
        guard hostingController == nil else { return }
        DispatchQueue.main.async {
            guard self.hostingController == nil else { return }
            let dockView = AnyView(MultitaskDockSwiftView()
                .environmentObject(self))
            
            self.hostingController = UIHostingController(rootView: dockView)
            self.hostingController?.view.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
            self.hostingController?.view.backgroundColor = .clear
            self.enforceDockHiddenForSwitcher()
        }
    }

    private func updateDockFrame(animated: Bool = true) {
        defer { enforceDockHiddenForSwitcher() }
        guard let hostingController = hostingController, let screenBounds = keyWindow?.bounds else { return }

        let currentDockWidth = self.dockWidth
        
        let dockHeight = calculateTargetDockHeight(forWidth: currentDockWidth)

        let currentFrame = hostingController.view.frame
        let isOnRightSide = (currentFrame.midX > screenBounds.width / 2) || (currentFrame.isEmpty)
        let targetX = calculateTargetX(isDockHidden: self.isDockHidden, 
                                    isOnRightSide: isOnRightSide, 
                                    dockWidth: currentDockWidth, 
                                    screenWidth: screenBounds.width)

        let targetY = targetY(for: dockAnchor, dockHeight: dockHeight, screenHeight: screenBounds.height)
        
        let newFrame = CGRect(x: targetX, y: targetY, width: currentDockWidth, height: dockHeight)
        
        applyNewFrame(newFrame, for: hostingController, animated: animated)
    }

    // MARK: - Frame Calculation Helpers

    private func calculateTargetDockHeight(forWidth width: CGFloat) -> CGFloat {
        if isDockHidden {
            return Constants.tuckedTabHeight
        }
        return expandedDockHeight(for: width, iconSize: calculateIconSize(for: width))
    }

    func calculateTargetX(isDockHidden: Bool, isOnRightSide: Bool, dockWidth: CGFloat, screenWidth: CGFloat) -> CGFloat {

        let safeInsets = self.safeAreaInsets
        var ans : CGFloat
        if isOnRightSide {
            ans = screenWidth - dockWidth
            if self.hostingController?.view.window?.windowScene?.interfaceOrientation == UIInterfaceOrientation.landscapeLeft {
                ans -= safeInsets.right
            }
            
            if isDockHidden {
                ans += self.isShakeHidden ? dockWidth + 40 : self.dockHiddenOffset
            }
        } else {
            ans = 0
            if self.hostingController?.view.window?.windowScene?.interfaceOrientation == UIInterfaceOrientation.landscapeRight {
                ans += safeInsets.left
            }
            if isDockHidden {
                ans -= self.isShakeHidden ? dockWidth + 40 : self.dockHiddenOffset
            }
        }
        
        return ans;

    }

    /// The dock's top for its place on its side: at the top, in the middle or
    /// at the bottom of the safe area, a margin in.
    private func targetY(for anchor: DockAnchor, dockHeight: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let minY = self.safeAreaInsets.top + Constants.dockVerticalMargin
        let maxY = max(minY, screenHeight - self.safeAreaInsets.bottom - dockHeight - Constants.dockVerticalMargin)
        switch anchor {
        case .top:
            return minY
        case .middle:
            return (minY + maxY) / 2
        case .bottom:
            return maxY
        }
    }

    /// Where the dock goes when it's let go, as Picture in Picture goes: to
    /// the side, and the corner or middle of it, nearest where the throw was
    /// headed. Returns its new origin, and keeps to that place from then on.
    func snapOrigin(forProjected projected: CGRect) -> CGPoint {
        guard let screen = keyWindow?.bounds else { return projected.origin }
        let width = dockWidth
        let height = calculateTargetDockHeight(forWidth: width)
        let top = self.safeAreaInsets.top
        let third = (screen.height - self.safeAreaInsets.bottom - top) / 3
        if projected.midY < top + third {
            dockAnchor = .top
        } else if projected.midY > top + third * 2 {
            dockAnchor = .bottom
        } else {
            dockAnchor = .middle
        }
        let x = calculateTargetX(isDockHidden: false, isOnRightSide: projected.midX > screen.width / 2, dockWidth: width, screenWidth: screen.width)
        return CGPoint(x: x, y: targetY(for: dockAnchor, dockHeight: height, screenHeight: screen.height))
    }

    /// Whether a drag tucks the dock into its side, on the left as on the
    /// right: one that's mostly sideways, toward the edge the dock is on,
    /// a little way or flung.
    func dragTucksDock(from frame: CGRect, translation: CGSize, predicted: CGSize) -> Bool {
        guard let screen = keyWindow?.bounds else { return false }
        let isOnRightSide = frame.midX > screen.width / 2
        let isSideways = abs(translation.width) > abs(translation.height) * 1.2
            || abs(predicted.width) > abs(predicted.height) * 1.2
        let toward = isOnRightSide ? translation.width : -translation.width
        let predictedToward = isOnRightSide ? predicted.width : -predicted.width
        return isSideways && (toward > Constants.tuckDragDistance || predictedToward > Constants.tuckThrowDistance)
    }

    /// Whether a drag on the tucked dock pulls it back onto the screen.
    func pullBringsDockOut(from frame: CGRect, translation: CGSize) -> Bool {
        guard let screen = keyWindow?.bounds else { return false }
        let inward = frame.midX > screen.width / 2 ? -translation.width : translation.width
        return inward > Constants.hideGestureThreshold
    }

    private func applyNewFrame(_ newFrame: CGRect, for hostingController: UIHostingController<AnyView>, animated: Bool) {
        if animated {
            UIView.animate(
                withDuration: Constants.standardAnimationDuration,
                delay: 0,
                usingSpringWithDamping: Constants.standardSpringDamping,
                initialSpringVelocity: Constants.standardSpringVelocity,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                hostingController.view.frame = newFrame
            }
        } else {
            hostingController.view.frame = newFrame
        }
    }
    
    /// The visible window in front, for 屏幕常亮
    /// (2.0.0.58): the most recently used dock app
    /// whose window is showing.
    func frontVisibleDockApp() -> DockAppModel? {
        apps
            .filter { app in
                if app.isHostWindow {
                    return visibleHostWindowUUID == app.appUUID
                }
                // A window mid-close is faded out
                // before it is hidden (2.0.0.117):
                // counting it as front kept the
                // desktop following the system
                // after the app had gone home.
                return app.view != nil && !app.view!.isHidden
                    && app.view!.alpha > 0.1
            }
            .max { (lastUsedAt[$0.appUUID] ?? 0) < (lastUsedAt[$1.appUUID] ?? 0) }
    }

    @objc public func addRunningApp(_ appName: String, appUUID: String, view: UIView?) {
        let appInfo = AppInfoProvider.shared.findAppInfo(appName: appName, dataUUID: appUUID)
        addRunningAppWithInfo(appInfo, appUUID: appUUID, view: view)
    }
    
    @objc public func removeRunningApp(_ appUUID: String) {
        removeRunningApp(appUUID, view: nil)
    }

    /// Removes a window's dock entry, but only for the window that
    /// owns it (2.0.0.27): entries are keyed by container, and a
    /// replaced copy's late exit used to drop the relaunched
    /// window's entry for the same container, hiding the dock
    /// under the new window and leaving its presentation to be
    /// rebuilt by the next show. A nil view (the legacy call)
    /// and entries without a view (native windows) remove as
    /// before.
    @objc public func removeRunningApp(_ appUUID: String, view: UIView?) {
        guard isDockEnabled() else { return }

        DispatchQueue.main.async {
            guard let entry = self.apps.first(where: { $0.appUUID == appUUID }),
                  entry.view == nil || view == nil || entry.view === view else {
                return
            }
            if entry.isHostWindow {
                self.teardownHostWindow(appUUID)
                self.noteHostWindowVisibility(uuid: appUUID, visible: false)
            }
            self.lastUsedAt[appUUID] = nil
            // 屏幕常亮 follows the window in front (2.0.0.58).
            KeepScreenAwake.refresh()
            self.taskSwitcher.taskDidLeave()
            withAnimation(Constants.appsAnimation) {
                self.apps.removeAll { $0.appUUID == appUUID }
                self.refreshShakeMonitor()
            }
            self.refreshDeathWatchdog()
            
            if self.apps.isEmpty {
                self.hideDock()
            } else if self.isVisible {
                // The panel shrinks toward the edge the dock keeps to as the
                // icon goes, inside the frame it has, which then catches up,
                // so nothing jumps.
                DispatchQueue.main.asyncAfter(deadline: .now() + Constants.appsAnimationDuration) {
                    self.updateDockFrame(animated: false)
                }
            }
        }
    }
    
    /// Which show or hide the dock's presentation belongs to
    /// (2.0.0.27). Show and hide both animate asynchronously and
    /// flip `isVisible` in completions, so a relaunch that showed
    /// the dock while a hide was still in flight could end with
    /// the hide's completion flipping visibility back off under a
    /// dock the show had put on screen — the bar rendered at the
    /// entrance scale (0.8, so 75 wide showed as ~60) instead of
    /// the configured width. Every show and hide takes the next
    /// generation; a completion that no longer holds it leaves
    /// the presentation alone.
    private var presentationGeneration = 0

    @objc public func showDock() {
        refreshShakeMonitor()
        noteDockInteraction()
        guard isDockEnabled() else { return }
        for app in apps {
            preloadIcon(for: app.appInfo)
        }
        guard let hostingController = hostingController else { return }

        guard let keyWindow = self.keyWindow else { return }

        DispatchQueue.main.async {
            // A show queued before the deck opened must
            // not float the bar over the cards
            // (2.0.0.113): state updates, sight doesn't.
            defer { self.enforceDockHiddenForSwitcher() }
            self.presentationGeneration += 1
            let generation = self.presentationGeneration
            let wasVisible = self.isVisible
            self.isVisible = true
            // Showing the dock (a new app, a relaunch) also
            // ends a shake-hide: the dock comes back whole.
            self.isShakeHidden = false
            self.isDockHidden = false
            // A hide still in flight loses its completion here:
            // its animation is cancelled and its generation stale.
            hostingController.view.layer.removeAllAnimations()

            let screenBounds = keyWindow.bounds
            let currentDockWidth = self.dockWidth
            let initialHeight = Constants.initialDockShowHeight

            // If not already in view hierarchy, add it
            if hostingController.view.superview == nil {
                keyWindow.addSubview(hostingController.view)
                hostingController.view.frame = CGRect(
                    x: screenBounds.width - currentDockWidth,
                    y: (screenBounds.height - initialHeight) / 2,
                    width: currentDockWidth,
                    height: initialHeight
                )
            }

            self.updateDockFrame(animated: false)

            self.setupEdgeGestureRecognizers()

            // Already on screen: reuse the presentation as it is,
            // at the configured width, instead of replaying the
            // entrance (a relaunch reuses the host's bar).
            if wasVisible {
                hostingController.view.isHidden = false
                hostingController.view.alpha = 1
                hostingController.view.transform = .identity
                return
            }

            hostingController.view.isHidden = false
            hostingController.view.alpha = 0
            let initialScale = Constants.initialScale
            hostingController.view.transform = CGAffineTransform(scaleX: initialScale, y: initialScale)

            UIView.animate(
                withDuration: Constants.standardAnimationDuration,
                delay: 0,
                usingSpringWithDamping: Constants.showHideSpringDamping,
                initialSpringVelocity: Constants.showHideSpringVelocity,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                hostingController.view.alpha = 1
                hostingController.view.transform = .identity
            } completion: { _ in
                guard self.presentationGeneration == generation else { return }
                // Exact landing (2.0.0.114): no
                // residual alpha or scale rests on
                // the bar after the entrance.
                hostingController.view.isHidden = false
                hostingController.view.alpha = 1
                hostingController.view.transform = .identity
                // The deck may have opened over the
                // entrance; its hiding wins.
                self.enforceDockHiddenForSwitcher()
            }
        }
    }

    @objc public func hideDock() {
        guard isVisible, let hostingController = hostingController else { return }

        DispatchQueue.main.async {
            self.presentationGeneration += 1
            let generation = self.presentationGeneration
            UIView.animate(
                withDuration: Constants.standardAnimationDuration,
                delay: 0,
                usingSpringWithDamping: Constants.showHideSpringDamping,
                initialSpringVelocity: Constants.showHideSpringVelocity,
                options: [.curveEaseOut, .beginFromCurrentState]
            ) {
                hostingController.view.alpha = 0
                let finalScale = Constants.initialScale
                hostingController.view.transform = CGAffineTransform(scaleX: finalScale, y: finalScale)
                // Move off-screen to hide, but keep in view hierarchy
                guard let screenBounds = self.keyWindow?.bounds else { return }
                let currentDockWidth = self.dockWidth
                let targetX = self.calculateTargetX(isDockHidden: true, isOnRightSide: hostingController.view.frame.midX > screenBounds.width / 2, dockWidth: currentDockWidth, screenWidth: screenBounds.width)
                let targetY = hostingController.view.frame.origin.y // Keep current Y
                hostingController.view.frame.origin = CGPoint(x: targetX, y: targetY)
            } completion: { _ in
                guard self.presentationGeneration == generation else { return }
                // Exact landing (2.0.0.114): hidden,
                // faded and unscaled together, so no
                // translucent half-bar rests on the
                // desktop after going home.
                self.isVisible = false
                hostingController.view.isHidden = true
                hostingController.view.alpha = 0
                hostingController.view.transform = .identity
                self.enforceDockHiddenForSwitcher()
            }
        }
    }

    /// Re-asserts the dock's presentation for the windows now
    /// open (2.0.0.27): the post-update relaunch calls this so
    /// the relaunched window reuses the host's bar at its
    /// configured width, whatever show/hide churn the purge
    /// left behind.
    @objc public func refreshPresentation() {
        DispatchQueue.main.async {
            if self.apps.isEmpty {
                self.hideDock()
            } else {
                self.showDock()
            }
        }
    }

    @objc public func updateFrameAfterAnimation(finalOffset: CGSize) {
        guard let hostingController = self.hostingController else { return }
        
        let newFrame = hostingController.view.frame.offsetBy(dx: finalOffset.width, dy: finalOffset.height)
        
        hostingController.view.frame = newFrame
    }

    
    
    // Find and bring corresponding multitask view to front.
    // `fromSwitcher` is the card switcher switching apps:
    // the card already expanded into the window's place, so
    // no anchor animation stacks on it (2.0.0.97, Jonny).
    func bringMultitaskViewToFront(uuid: String, from center: CGPoint? = nil, fromSwitcher: Bool = false) -> Bool {
        // The switcher gives its windows back before one comes forward,
        // so it comes forward from the state it was in, not from a card.
        if taskSwitcher.isOpen {
            taskSwitcher.dismissImmediately(reason: "bring window to front")
        }
        // A host window (2.0.0.105): its screen is the
        // root-tree overlay, with no view in the guest
        // layer. Already on stage, a dock tap does
        // nothing; otherwise it shows directly, no
        // animation, and the visible guests go into
        // the dock (the overlay lives under them).
        if Self.isHostWindowUUID(uuid) {
            guard hasHostWindow(uuid), hostWindowHandler != nil else {
                LCUtils.zcLog("[ZC] host window bring refused \(uuid) entry=\(hasHostWindow(uuid))")
                return false
            }
            // Tapped in the quick bar (2.0.0.116):
            // the morph flies out of the quick-bar
            // icon it was tapped in, as a guest's
            // does — it used to ignore the tap's
            // source and grow out of the desktop
            // icon below. Brought forward any other
            // way, the last anchor stands.
            if center != nil {
                Self.recordAnchorIsDock(true, forContainer: uuid)
            }
            lastUsedAt[uuid] = Date().timeIntervalSince1970
            scheduleAutoTuck()
            if visibleHostWindowUUID == uuid {
                return true
            }
            // From the switcher the card already
            // expanded into place: land instantly, no
            // second morph out of the icon (2.0.0.113).
            showHostWindow(uuid, instant: fromSwitcher)
            return true
        }
        guard let windowScene = keyWindow?.windowScene else {
            return false
        }
        attachWindowHostingView()

        guard let targetView = apps.first(where: { $0.appUUID == uuid })?.view,
              let window = windowScene.windows.first else {
            return false
        }
        // Recovery validation (2.0.0.6): never raise a dead guest
        // window. If the guest process is gone, clean the window up
        // and let the caller take the full launch path instead of
        // showing an unresponsive frame. A window whose close was
        // already asked for counts as dead even while its guest
        // still answers (2.0.0.22): raising it raced the exit path
        // and the post-update relaunch landed on the closing
        // window instead of a fresh guest window.
        if let decoratedVC = targetView._viewDelegate() as? DecoratedAppSceneViewController,
           decoratedVC.isAppTerminationRequested || !decoratedVC.appSceneVC.isAppRunning {
            LCUtils.zcLog("[ZC] recovery: dead multitask window \(uuid) cleaned up instead of raised")
            decoratedVC.appSceneVC.appTerminationCleanUp()
            return false
        }
        // The app already in front, tapped in the dock:
        // only its window controls show (2.0.0.97,
        // Jonny) — no anchor change, no minimize of
        // the others, no animation of any kind. The
        // front window is the topmost visible one in
        // the host view.
        if center != nil, !targetView.isHidden, targetView.alpha >= 0.1,
           let decoratedVC = targetView._viewDelegate() as? DecoratedAppSceneViewController,
           hostView.subviews.last(where: {
               !$0.isHidden && $0.alpha >= 0.1
                   && $0._viewDelegate() is DecoratedAppSceneViewController
           }) === targetView {
            passURLSchemeToView(targetView)
            lastUsedAt[uuid] = Date().timeIntervalSince1970
            scheduleAutoTuck()
            decoratedVC.revealWindowControls()
            return true
        }
        // Tapped in the dock, the window flies out of its
        // dock icon (2.0.0.96); brought forward any other
        // way — desktop tap, switcher — the anchor the
        // last operation left stands, the desktop tap
        // having just recorded its own.
        if center != nil {
            Self.recordAnchorIsDock(true, forContainer: uuid)
        }
        passURLSchemeToView(targetView)
        lastUsedAt[uuid] = Date().timeIntervalSince1970
        scheduleAutoTuck()
        // On iPhone it may be coming forward into a half of the split screen.
        if let decoratedVC = targetView._viewDelegate() as? DecoratedAppSceneViewController,
           LCWindowSnapManager.shared.claimPhoneSplitRequest(forWindow: decoratedVC) {
            return true
        }
        // A guest taking the stage puts the host
        // window into the dock (2.0.0.105): the
        // overlay would otherwise sit over the
        // desktop behind the guest and keep the
        // floating button stood down.
        if let hostUUID = visibleHostWindowUUID {
            // Under the opaque guest window the morph
            // would be invisible anyway; land instantly
            // so no ghost waits behind it (2.0.0.113).
            minimizeHostWindow(hostUUID, instant: true)
        }
        showWindowDirectly(targetView, in: window, fromSwitcher: fromSwitcher)
        // 屏幕常亮 follows the window in front (2.0.0.58).
        KeepScreenAwake.refresh()
        // On iPad the dock's split-screen long press may have asked for
        // it in a half of the screen: it snaps there once it is back on
        // screen, so a window coming out of the dock snaps from where
        // it landed, not from inside its icon.
        if let decoratedVC = targetView._viewDelegate() as? DecoratedAppSceneViewController {
            LCWindowSnapManager.shared.claimPadSnapRequest(forWindow: decoratedVC)
        }
        return true
    }

    private func passURLSchemeToView(_ view: UIView) {
        if let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
            UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
            if let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController {
                decoratedVC.appSceneVC.openURLScheme(launchUrl)
            }
        }
    }

    /// Shows a guest window with the iOS zoom morph
    /// (2.0.0.112): spring out of
    /// the entry icon, whatever brought it
    /// forward — dock tap or desktop tap. From the
    /// card switcher the card already expanded into
    /// place, so no second animation stacks on it.
    /// The others go into the dock under the
    /// one-app-on-stage setting, directly.
    private func showWindowDirectly(_ view: UIView, in window: UIWindow, fromSwitcher: Bool = false) {
        let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController
        let isMaximized = decoratedVC?.isMaximized ?? false
        if UserDefaults.lcShared().bool(forKey: "LCMaxOneAppOnStage") && isMaximized {
            minimizeAllWindowsWithoutAnimation(except: decoratedVC)
        }
        if let decoratedVC, PiPManager.shared?.isPiP(withDecoratedVC: decoratedVC) == true {
            PiPManager.shared?.stopPiP()
        }
        bringViewToFront(view, in: window)
        if let decoratedVC {
            if fromSwitcher {
                decoratedVC.restoreWithoutAnimation()
            } else {
                decoratedVC.restoreFromDock()
            }
            decoratedVC.revealWindowControls()
        } else {
            view.layer.removeAllAnimations()
            view.transform = .identity
            view.alpha = 1
            view.isHidden = false
        }
    }

    private func bringViewToFront(_ view: UIView, in window: UIWindow) {
        if let superview = view.superview {
            superview.bringSubviewToFront(view)
        }
        if let windowSuperview = window.superview {
            windowSuperview.bringSubviewToFront(window)
        }
    }

    /// Warms an app's dock icon ahead of its view
    /// (2.0.0.39): the draw runs as the window opens, so
    /// the icon is cached by the time the dock lays it
    /// out and lands in the first frame instead of
    /// popping in after the layout settled.
    private func preloadIcon(for appInfo: LCAppInfo?) {
        guard let appInfo else { return }
        let isDark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        if appInfo.cachedHomeScreenIconIsDarkIcon(isDark) == nil {
            appInfo.drawHomeScreenIconIsDarkIcon(isDark) {}
        }
    }

    @objc public func addRunningAppWithInfo(_ appInfo: LCAppInfo?, appUUID: String, view: UIView?) {
        guard isDockEnabled() else { return }

        preloadIcon(for: appInfo)
        let appName = appInfo?.displayName() ?? "Unknown App"
        let appModel = DockAppModel(appName: appName, appUUID: appUUID, appInfo: appInfo, view: view)
        lastUsedAt[appUUID] = Date().timeIntervalSince1970

        DispatchQueue.main.async {
            // A guest window taking the stage puts the
            // host window into the dock (2.0.0.105),
            // as bringing a guest forward does.
            if let hostUUID = self.visibleHostWindowUUID {
                self.minimizeHostWindow(hostUUID, instant: true)
            }
            // A relaunched window for a container whose entry
            // survived takes the entry over (2.0.0.27): the entry
            // must point at the window now on screen, or raising
            // and closing act on the replaced copy's dead view
            // and the dock's presentation belongs to no window.
            if let index = self.apps.firstIndex(where: { $0.appUUID == appUUID }) {
                if self.apps[index].view !== view {
                    self.apps[index] = appModel
                }
                self.showDock()
                return
            }

            withAnimation(Constants.appsAnimation) {
                self.apps.append(appModel)
            }
            self.refreshDeathWatchdog()

            if self.apps.count == 1 {
                self.showDock()
            } else if self.isVisible {
                // The frame grows with the content, away
                // from the edge the dock keeps to
                // (2.0.0.39): an instant frame under
                // spring-animated content left the new
                // icon displaced until the layout settled.
                self.updateDockFrame(animated: true)
            }
        }
    }
    
    /// Closes one app's multitasking window by its container, for
    /// an update that replaces the running copy (2.0.0.9).
    /// Returns whether a window was there to close.
    @discardableResult
    @objc public func closeWindow(container: String) -> Bool {
        guard let app = apps.first(where: { $0.appUUID == container }) else {
            return false
        }
        DispatchQueue.main.async {
            if Self.isHostWindowUUID(container) {
                self.closeHostWindow(container)
            } else {
                (app.view?._viewDelegate() as? DecoratedAppSceneViewController)?.closeWindow()
            }
        }
        return true
    }

    /// Whether the dock still holds a window for the container.
    @objc public func hasWindow(container: String) -> Bool {
        apps.contains { $0.appUUID == container }
    }

    /// Closes one app's window now, on this thread, and drops its
    /// dock entry at once (2.0.0.22): the post-update relaunch
    /// purges the replaced copy's window before launching, and
    /// the asynchronous close left the entry — and its closing
    /// window — in place long enough for the relaunch to raise
    /// it instead of opening a fresh guest window.
    @objc public func forceCloseWindow(container: String) {
        guard let app = apps.first(where: { $0.appUUID == container }) else {
            return
        }
        if Self.isHostWindowUUID(container) {
            teardownHostWindow(container)
            noteHostWindowVisibility(uuid: container, visible: false)
        } else if let decoratedVC = app.view?._viewDelegate() as? DecoratedAppSceneViewController {
            decoratedVC.closeWindow()
            decoratedVC.appSceneVC.appTerminationCleanUp()
        }
        lastUsedAt[container] = nil
        taskSwitcher.taskDidLeave()
        apps.removeAll { $0.appUUID == container }
        refreshShakeMonitor()
        if apps.isEmpty {
            hideDock()
        }
    }

    /// Closes every multitasking window, leaving the desktop. The
    /// floating button's long-press in a guest asks for this over a
    /// Darwin notification.
    @objc public func closeAllWindows() {
        DispatchQueue.main.async {
            // Bring the host scene forward before any guest is
            // terminated (2.0.0.7): killing guests while one still
            // covers the screen flashes SpringBoard on the way to
            // the desktop.
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.activationState == .foregroundActive ||
                      windowScene.activationState == .foregroundInactive else { continue }
                for window in windowScene.windows where !window.isHidden {
                    window.makeKeyAndVisible()
                }
            }
            // Host windows (Settings, 2.0.0.106)
            // have no guest view, so closeWindow never
            // reached them: long-press Home flashed and
            // left them running. Close them explicitly.
            for app in self.apps where app.isHostWindow {
                self.closeHostWindow(app.appUUID)
            }
            // Only the front window morphs home
            // (2.0.0.120, Jonny: 退出所有应用闪黑):
            // every window morphing, snapshotting
            // and fading together left a black
            // frame over the desktop. Background
            // windows leave instantly underneath.
            let guestApps = self.apps.filter { !$0.isHostWindow }
            let front = guestApps.max { a, b in
                let av = a.view, bv = b.view
                guard let av, let bv, av.superview === bv.superview,
                      let sibs = av.superview?.subviews else { return false }
                return (sibs.firstIndex(of: av) ?? 0) < (sibs.firstIndex(of: bv) ?? 0)
            }
            for app in guestApps {
                guard let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController else { continue }
                if app.appUUID == front?.appUUID, app.view?.isHidden == false {
                    vc.closeWindow()
                } else {
                    vc.closeWindowInstant()
                }
            }
            // Tell a classic guest waiting on this that the windows
            // are closed and it may relaunch to the desktop.
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName("com.kdt.livecontainer.closeAllAck" as CFString),
                nil, nil, true)
        }
    }

    // Foreground liveness patrol (2.0.0.6): when the host returns to
    // the foreground, any multitask window whose guest process died
    // while backgrounded is cleaned up immediately instead of sitting
    // on a stale, unresponsive presenter.
    @objc public func patrolDeadWindows() {
        refreshDeathWatchdog()
        var reclaimed = 0
        for app in apps {
            guard let view = app.view,
                  let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController else { continue }
            if !decoratedVC.appSceneVC.isAppRunning {
                reclaimDeadWindow(app, decoratedVC: decoratedVC, reason: "patrol")
                reclaimed += 1
            }
        }
        if reclaimed > 0 {
            desktopSelfCheck()
        }
    }

    // Foreground death watchdog (2.0.0.69): a guest that
    // dies in the foreground used to be reclaimed only
    // if the extension interruption callback arrived —
    // when it did not, the dead window stayed on stage
    // swallowing every desktop touch and the desktop
    // froze after a crash. While windows are up and
    // the host is active, probe once a second; two
    // consecutive dead probes reclaim (a launch race
    // must never reclaim a live window), at most two
    // windows a tick, snapshot traversal, no re-entry.
    private var deathWatchdogTimer: Timer?
    private var deathVotes: [String: Int] = [:]
    private var deathSweepRunning = false

    func refreshDeathWatchdog() {
        if apps.isEmpty {
            deathWatchdogTimer?.invalidate()
            deathWatchdogTimer = nil
            deathVotes = [:]
            return
        }
        guard deathWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.deathWatchdogTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        deathWatchdogTimer = timer
    }

    private func deathWatchdogTick() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard !deathSweepRunning else { return }
        deathSweepRunning = true
        defer { deathSweepRunning = false }
        var reclaimed = 0
        for app in apps {
            guard reclaimed < 2 else { break }
            guard let view = app.view,
                  let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController else { continue }
            // A window still launching (no pid yet) or
            // already closing is not the watchdog's to
            // reclaim.
            guard decoratedVC.appSceneVC.pid > 0, !decoratedVC.isAppTerminationRequested else {
                deathVotes[app.appUUID] = nil
                continue
            }
            if decoratedVC.appSceneVC.isAppRunning {
                deathVotes[app.appUUID] = nil
                continue
            }
            let votes = (deathVotes[app.appUUID] ?? 0) + 1
            deathVotes[app.appUUID] = votes
            guard votes >= 2 else { continue }
            deathVotes[app.appUUID] = nil
            reclaimDeadWindow(app, decoratedVC: decoratedVC, reason: "watchdog")
            reclaimed += 1
        }
        if reclaimed > 0 {
            desktopSelfCheck()
        }
    }

    private func reclaimDeadWindow(_ app: DockAppModel, decoratedVC: DecoratedAppSceneViewController, reason: String) {
        let pid = decoratedVC.appSceneVC.pid
        decoratedVC.appSceneVC.appTerminationCleanUp()
        LCUtils.zcLog("[ZC] window death reclaimed \(app.appUUID) pid=\(pid) reason=\(reason) desktop-check ok")
    }

    /// One bounded pass after a reclaim (2.0.0.69):
    /// no dead entries left, the desktop window key
    /// again when nothing runs, the floating button
    /// revalidated, and surfaces told the window set
    /// changed so bars reset. Never reclaims further.
    private func desktopSelfCheck() {
        pruneDeadWindows()
        if !hasVisibleRunningWindows,
           let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
           let keyWindow = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
            keyWindow.makeKeyAndVisible()
        }
        // The sweep runs on the main run loop (timer
        // and patrol alike), so the main-actor
        // revalidation can assume isolation.
        MainActor.assumeIsolated {
            HostHomeButtonController.shared.validateAndRestore()
        }
        NotificationCenter.default.post(name: Notification.Name("LCVirtualWindowsChangedNotification"), object: self)
    }

    /// Whether any multitask window is on stage now (not minimized
    /// into the dock, not closed).
    @objc public var hasVisibleWindows: Bool {
        if visibleHostWindowUUID != nil {
            return true
        }
        return apps.contains { app in
            guard let view = app.view else { return false }
            return !view.isHidden && view.alpha > 0.1
        }
    }

    /// Whether any window on stage holds a guest that is still
    /// running (2.0.0.52). A window whose guest froze and died
    /// stays on stage with its terminated label, but the dead
    /// guest draws no floating button of its own — surfaces
    /// that stand down for a guest's button (the host's
    /// floating button) must count only running guests, or
    /// the button never comes back after a freeze.
    @objc public var hasVisibleRunningWindows: Bool {
        // A host window on stage counts (2.0.0.105):
        // multitask hides the floating button, as a
        // guest window does; the single-task cover
        // shows it.
        if visibleHostWindowUUID != nil {
            return true
        }
        return apps.contains { app in
            guard let view = app.view, !view.isHidden, view.alpha > 0.1 else { return false }
            guard let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController else { return true }
            return decoratedVC.appSceneVC.isAppRunning
        }
    }

    /// Drops dock entries whose window view is gone (2.0.0.52):
    /// a freeze or a raced close can leave an entry pointing
    /// at nothing, and every "is a window up" answer after it
    /// reads stale. Returns whether anything was dropped.
    @discardableResult
    @objc public func pruneDeadWindows() -> Bool {
        // Touch the published list only when a dead
        // entry really goes (2.0.0.53): removeAll on
        // the @Published array fires objectWillChange
        // even when nothing matches, and the floating
        // button's dock observer answers every change
        // by validating — which prunes again. That
        // loop spun the main thread from launch and
        // froze the desktop in 2.0.0.52.
        guard apps.contains(where: { $0.view == nil && !$0.isHostWindow }) else {
            return false
        }
        let before = apps.count
        apps.removeAll { $0.view == nil && !$0.isHostWindow }
        if apps.count != before {
            LCUtils.zcLog("[ZC] recovery: pruned \(before - apps.count) dead window entries")
            refreshShakeMonitor()
            if apps.isEmpty {
                hideDock()
            }
            return true
        }
        return false
    }

    @objc public func minimizeAllWindows(except: DecoratedAppSceneViewController? = nil) {
        DispatchQueue.main.async {
            self.minimizeAllWindowsNow(exceptVC: except)
        }
    }

    /// Every window into the dock at once, host
    /// windows included (2.0.0.102): the home button
    /// and one-app-on-stage switching treat Settings
    /// and SourceBox as windows like any guest.
    func minimizeAllWindowsNow(exceptVC: DecoratedAppSceneViewController? = nil,
                               exceptUUID: String? = nil) {
        for app in apps where app.appUUID != exceptUUID {
            if app.isHostWindow {
                minimizeHostWindow(app.appUUID)
            } else if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
                      vc != exceptVC {
                app.view?.layer.removeAllAnimations()
                vc.minimizeWindow()
            }
        }
    }

    /// The same, with no shrink picture after each
    /// window (2.0.0.97): the card switcher switching
    /// apps has already animated the cards.
    func minimizeAllWindowsWithoutAnimation(except: DecoratedAppSceneViewController? = nil) {
        apps.forEach { app in
            if app.isHostWindow {
                minimizeHostWindow(app.appUUID, instant: true)
            } else if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
                      vc != except {
                vc.minimizeWindowWithoutAnimation()
            }
        }
    }

    /// A new app opened from the dock's plus takes the
    /// stage (2.0.0.97, Jonny): the app that was in
    /// front goes into the dock at that moment, under
    /// the same one-app-on-stage setting a dock tap
    /// obeys, instead of staying visible under the
    /// new window with both dock icons lit until a
    /// dock tap minimized it. The new window's entry
    /// is looked up inside the async block, after the
    /// entry its opening queued has landed.
    func minimizeOtherWindows(forNewApp container: String) {
        guard UserDefaults.lcShared().bool(forKey: "LCMaxOneAppOnStage") else {
            return
        }
        DispatchQueue.main.async {
            guard let newApp = self.apps.first(where: { $0.appUUID == container }),
                  let newVC = newApp.view?._viewDelegate() as? DecoratedAppSceneViewController,
                  newVC.isMaximized else {
                return
            }
            self.apps.forEach { app in
                if app.isHostWindow {
                    self.minimizeHostWindow(app.appUUID)
                } else if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
                          vc != newVC {
                    app.view?.layer.removeAllAnimations()
                    vc.minimizeWindow()
                }
            }
        }
    }

    /// While the card switcher is up the dock is out
    /// of sight (2.0.0.97, Jonny), and it comes back
    /// as it was when the switcher closes. Hiding
    /// only the hosting view did not hold (2.0.0.113,
    /// Jonny's recording: the bar floated over the
    /// cards), so the state is a published flag the
    /// dock's body obeys, the hosting view is hidden,
    /// faded and untouchable under it, and every
    /// show/frame path re-asserts it while the deck
    /// is up. The dock's own visible, tucked and
    /// shake-hidden state is untouched throughout.
    func setDockHiddenForSwitcher(_ hidden: Bool) {
        guard hidden != isDockHiddenForSwitcher else {
            enforceDockHiddenForSwitcher()
            return
        }
        isDockHiddenForSwitcher = hidden
        guard let view = hostingController?.view else { return }
        if hidden {
            dockStateBeforeSwitcher = (view.isHidden, view.alpha, view.isUserInteractionEnabled)
            enforceDockHiddenForSwitcher()
        } else {
            let saved = dockStateBeforeSwitcher
            dockStateBeforeSwitcher = nil
            view.isUserInteractionEnabled = saved?.interaction ?? true
            if isVisible {
                view.isHidden = false
                view.alpha = 1
            } else {
                view.isHidden = saved?.hidden ?? true
                view.alpha = saved?.alpha ?? 0
            }
        }
        LCUtils.zcLog("[ZC] dock hidden for switcher=\(hidden) visible=\(isVisible) tucked=\(isDockHidden)")
    }

    /// Re-asserts the switcher hiding on the hosting
    /// view, for the paths that show or reframe the
    /// dock while the deck is up.
    private func enforceDockHiddenForSwitcher() {
        guard isDockHiddenForSwitcher, let view = hostingController?.view else { return }
        view.layer.removeAllAnimations()
        view.isHidden = true
        view.alpha = 0
        view.isUserInteractionEnabled = false
    }

    // MARK: - Home Button Actions

    /// The card switcher a double tap on the home button opens.
    private(set) lazy var taskSwitcher: ZCTaskSwitcherController = {
        let switcher = ZCTaskSwitcherController()
        switcher.dockManager = self
        return switcher
    }()

    /// Whether the card switcher is up.
    var isTaskSwitcherOpen: Bool {
        taskSwitcher.isOpen
    }

    /// When each app's window last came forward, so the switcher can
    /// order its cards most recent first.
    private var lastUsedAt: [String: TimeInterval] = [:]

    /// Whether a finger is on the dock — holding a button, or the card
    /// switcher is up — which holds the auto-hide off until it lifts.
    var isDockInUse: Bool = false

    /// Starts the five seconds after which the open dock tucks itself
    /// back into its side: called whenever the dock comes out or is
    /// used, so the count restarts. While the dock is in use the tuck
    /// waits, as the countdown's own guard now says.
    func scheduleAutoTuck() {
        noteDockInteraction()
    }

    /// Holds the auto-tuck off, while a finger is on the dock or the
    /// card switcher is up.
    func cancelAutoTuck() {
        autoHideWork?.cancel()
        autoHideWork = nil
    }

    /// Opens the card switcher. Returns false when there are no windows
    /// to switch between, or the windows are native scenes the switcher
    /// doesn't borrow, so the home button can go home instead.
    @discardableResult
    func openTaskSwitcher() -> Bool {
        guard isDockEnabled() else { return false }
        // Native-window mode gives each app its own scene; the switcher
        // borrows virtual windows, so it stays out of that mode.
        guard UserDefaults.lcShared().integer(forKey: "LCMultitaskMode") != 1 else { return false }
        let presented = taskSwitcher.present()
        if presented {
            // Card switcher follows the switch (2.0.0.106).
            Task { @MainActor in
                HostHomeButtonController.shared.validateAndRestore()
            }
        }
        return presented
    }

    /// The switcher's cards: the running windows it can borrow, most
    /// recent first. A window in Picture in Picture keeps its picture and
    /// stays out of the deck. Host windows (Settings) are
    /// cards too (2.0.0.113, Jonny: they never showed): their screen
    /// is the root-tree overlay, which must not be reparented into
    /// the guest layer (the .102/.103 crash), so the card is a
    /// full-screen still of it — fresh while front, the still taken
    /// as it left the stage while minimized, an icon card if no
    /// still exists yet — borrowed, tapped, swiped and closed
    /// exactly as a guest card. The proxy view is the switcher's
    /// to remove when the deck closes; `decoratedVC` is nil for it.
    func switcherTasks() -> [(app: DockAppModel, decoratedVC: DecoratedAppSceneViewController?, view: UIView)] {
        let hostView = windowHostingView
        let candidates: [(app: DockAppModel, decoratedVC: DecoratedAppSceneViewController?, view: UIView)] =
            apps.compactMap { app in
                if app.isHostWindow {
                    return (app, nil, hostCardView(for: app, in: hostView))
                }
                guard let view = app.view, view.superview === hostView,
                      let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController,
                      PiPManager.shared?.isPiP(withDecoratedVC: decoratedVC) != true else {
                    return nil
                }
                return (app, decoratedVC, view)
            }
        return candidates.sorted { a, b in
            let aTime = lastUsedAt[a.app.appUUID] ?? 0
            let bTime = lastUsedAt[b.app.appUUID] ?? 0
            if aTime != bTime {
                return aTime > bTime
            }
            let aIndex = apps.firstIndex { $0.appUUID == a.app.appUUID } ?? 0
            let bIndex = apps.firstIndex { $0.appUUID == b.app.appUUID } ?? 0
            return aIndex > bIndex
        }
    }

    /// A host window's card: a full-screen still of its overlay
    /// screen, or its icon on the grouped background when no still
    /// has been taken yet. Hidden while the window is minimized,
    /// shown while it is front, so the deck's entrance treats it
    /// as it treats a guest window in the same state.
    private func hostCardView(for app: DockAppModel, in hostView: UIView) -> UIView {
        let bounds = hostView.bounds
        let card: UIView
        let still = Self.hostCardSnapshotProvider?(app.appUUID)
        if let still {
            let imageView = UIImageView(image: still)
            imageView.contentMode = .scaleToFill
            card = imageView
        } else {
            let fallback = UIView()
            fallback.backgroundColor = .systemGroupedBackground
            if let icon = app.hostIcon {
                let iconView = UIImageView(image: icon)
                iconView.contentMode = .scaleAspectFit
                iconView.frame = CGRect(x: bounds.midX - 40, y: bounds.midY - 40,
                                        width: 80, height: 80)
                iconView.layer.cornerRadius = 18
                iconView.layer.cornerCurve = .continuous
                iconView.clipsToBounds = true
                fallback.addSubview(iconView)
            }
            card = fallback
        }
        card.frame = bounds
        card.backgroundColor = card.backgroundColor ?? .systemGroupedBackground
        card.isHidden = visibleHostWindowUUID != app.appUUID
        card.isUserInteractionEnabled = false
        LCUtils.zcLog("[ZC] host card \(app.appUUID) still=\(still != nil) front=\(!card.isHidden)")
        return card
    }

    /// Minimizes the front host window instantly, for the
    /// switcher's go-home (2.0.0.113): the overlay leaves
    /// under the sliding cards with no morph, and the
    /// desktop's parallax can recover with the slide.
    func minimizeVisibleHostWindowInstantly() {
        if let uuid = visibleHostWindowUUID {
            minimizeHostWindow(uuid, instant: true)
        }
    }

    /// When Home last acted, so a stray extra tap in the same moment
    /// doesn't minimize the windows twice.
    private var lastGoHomeTime: TimeInterval = 0

    /// The home button's tap: every window goes into the dock and the Home
    /// Screen shows, the apps still running, as pressing Home does.
    func goHome() {
        let now = Date().timeIntervalSince1970
        guard now - lastGoHomeTime > 0.35 else {
            return
        }
        lastGoHomeTime = now
        // Home from the switcher gives the windows back first, then puts
        // them in the dock as usual.
        if taskSwitcher.isOpen {
            taskSwitcher.dismiss(goHome: true)
            return
        }
        // Search closes first (2.0.0.98), so Home from
        // search lands on the desktop.
        Self.goHomeHostHandler?()
        minimizeAllWindows()
        scheduleAutoTuck()
    }

    /// The home button's long press: every running app closes. The card
    /// switcher gives its windows back first, so none closes under a
    /// card; the closing itself is closeAllWindows, as it was.
    func closeAllApps() {
        if taskSwitcher.isOpen {
            taskSwitcher.dismissImmediately(reason: "close all apps")
        }
        closeAllWindows()
    }
    
    
    
    /// Where an app's icon sits in the dock, in `view`'s coordinates, for a
    /// window going into it or coming back out of it, as a Mac window goes
    /// into the Dock. While the dock is tucked away, the tab it's tucked
    /// into. Null when the dock isn't showing.
    @objc public func iconFrame(forAppUUID appUUID: String, in view: UIView) -> CGRect {
        guard isVisible, !isShakeHidden,
              let hostingView = hostingController?.view,
              let container = hostingView.superview,
              let index = apps.firstIndex(where: { $0.appUUID == appUUID }) else {
            return .null
        }
        let frame = hostingView.frame
        let rect: CGRect
        if isDockHidden {
            let visible = frame.intersection(container.bounds)
            guard !visible.isNull, !visible.isEmpty else { return .null }
            rect = CGRect(x: visible.midX - 12, y: visible.midY - 12, width: 24, height: 24)
        } else {
            // The panel fills the frame's height, with its icons centered
            // across it, one under another.
            let iconSize = adaptiveIconSize
            let y = frame.minY + panelPadding(for: dockWidth) + CGFloat(index) * (iconSize + Constants.dockContentSpacing)
            rect = CGRect(x: frame.midX - iconSize / 2, y: y, width: iconSize, height: iconSize)
        }
        return container.convert(rect, to: view)
    }

    /// Reads again which apps' windows are out of sight, as one is minimized
    /// or comes back.
    @objc public func refreshWindowVisibility() {
        DispatchQueue.main.async {
            let hidden = Set(self.apps.compactMap { app -> String? in
                if app.isHostWindow {
                    return self.visibleHostWindowUUID == app.appUUID ? nil : app.appUUID
                }
                guard let view = app.view else { return nil }
                return view.isHidden || view.alpha < 0.1 ? app.appUUID : nil
            })
            if hidden != self.hiddenAppUUIDs {
                self.hiddenAppUUIDs = hidden
            }
        }
    }

    /// The dock tucks itself into its edge after this long without a
    /// touch on it, leaving its tab; a tap on the tab brings it back.
    private static let autoHideDelay: TimeInterval = 5
    private var autoHideWork: DispatchWorkItem?

    /// Restarts the auto-hide countdown. Called whenever the dock is
    /// shown or touched.
    @objc public func noteDockInteraction() {
        autoHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isVisible, !self.isDockHidden, !self.apps.isEmpty, !self.isDockInUse else { return }
            self.hideDockToSide()
        }
        autoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoHideDelay, execute: work)
    }

    @objc public func showDockFromHidden() {
        DispatchQueue.main.async {
            self.isShakeHidden = false
            self.isDockHidden = false
            self.noteDockInteraction()
            self.updateDockFrame()
            self.setupEdgeGestureRecognizers()
        }
    }
    
    @objc public func hideDockToSide() {
        DispatchQueue.main.async {
            self.isDockHidden = true
            self.updateDockFrame()
            self.setupEdgeGestureRecognizers()
        }
    }

    /// A shake puts the whole dock away, tab and all
    /// (2.0.0.35): fully off screen, no edge tab left
    /// behind and no edge swipe to recall it — another
    /// shake brings it back.
    func shakeHideDock() {
        DispatchQueue.main.async {
            self.isShakeHidden = true
            self.isDockHidden = true
            self.autoHideWork?.cancel()
            self.updateDockFrame()
            self.setupEdgeGestureRecognizers()
        }
    }
    
    // Add edge gesture recognition areas when dock is hidden
    private func setupEdgeGestureRecognizers() {
        guard let keyWindow = self.keyWindow else { return }
        
        keyWindow.gestureRecognizers?.removeAll { gesture in
            return gesture is UITapGestureRecognizer || gesture is UIScreenEdgePanGestureRecognizer
        }
        
        if isDockHidden && !isShakeHidden {
            // The dock's edge swipes must not steal a guest
            // window's own edge gestures (2.0.0.50): with
            // touches left uncancelled, SideStore's native
            // swipe-back pop still receives its pan while a
            // window is up, and handleEdgeSwipe only recalls
            // the dock when no guest window is on stage.
            let leftEdgeGesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgeSwipe(_:)))
            leftEdgeGesture.edges = .left
            leftEdgeGesture.cancelsTouchesInView = false
            keyWindow.addGestureRecognizer(leftEdgeGesture)

            let rightEdgeGesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgeSwipe(_:)))
            rightEdgeGesture.edges = .right
            rightEdgeGesture.cancelsTouchesInView = false
            keyWindow.addGestureRecognizer(rightEdgeGesture)
        }
    }
    
    @objc private func handleEdgeSwipe(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard isDockHidden, gesture.state == .began || gesture.state == .changed else {
            return
        }
        // While a guest window is on stage the edge belongs
        // to the guest (2.0.0.50): SideStore's native
        // swipe-back pop gets its pan, and the dock stays
        // put. The dock's own edge recall works on the
        // desktop, where no window is up.
        guard !MultitaskDockManager.hasVisibleGuestWindow else {
            return
        }
        
        let translation = gesture.translation(in: gesture.view)
        let swipeDistance = abs(translation.x)
        
        if swipeDistance > Constants.edgeSwipeThreshold {
            showDockFromHidden()
        }
    }
    
    // MARK: - Multitask Mode Check
    private func isDockEnabled() -> Bool {
        let multitaskMode = MultitaskMode(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        return multitaskMode == .virtualWindow
    }
}

// MARK: - SwiftUI Dock View
@available(iOS 16.0, *)
public struct MultitaskDockSwiftView: View {
    @EnvironmentObject var dockManager: MultitaskDockManager
    /// How solid the dock's glass is, from Settings; the icons on it
    /// stay full strength.
    @AppStorage("LCDockOpacity", store: LCUtils.appGroupUserDefault) private var dockOpacity: Double = 0.5
    @State private var dragOffset = CGSize.zero
    @State private var isMoving: Bool = false
    /// The snap's settle step, cancellable
    /// (2.0.0.114): the snap settles by moving the
    /// hosting frame 0.4s after the finger lifts,
    /// and a new drag inside that window used to
    /// have the stale timer shove the frame out
    /// from under it — the bar resting half off
    /// its edge with the panel still showing. A
    /// new drag cancels the timer and lands the
    /// pending frame move at once instead, so
    /// frame and offset never disagree.
    @State private var settleWork: DispatchWorkItem?
    @State private var pendingFrameOffset: CGSize?

    /// The space inside the glass, the same the manager sizes the dock with.
    private var dynamicPadding: CGFloat {
        dockManager.panelPadding(for: dockManager.dockWidth)
    }

    /// The panel's corner radius: half a round icon plus the padding around
    /// it, so the panel is a pill whose ends run around the icons.
    private var panelCornerRadius: CGFloat {
        dockManager.adaptiveIconSize / 2 + dynamicPadding
    }

    /// The panel's width: one icon and the padding at its sides.
    private var panelWidth: CGFloat {
        dockManager.adaptiveIconSize + dynamicPadding * 2
    }

    /// Where the panel sits in the dock's frame: against the edge the dock
    /// keeps to, so it grows and shrinks from there as apps come and go.
    private var panelAlignment: Alignment {
        switch dockManager.dockAnchor {
        case .top:
            return .top
        case .middle:
            return .center
        case .bottom:
            return .bottom
        }
    }

    /// Whether the dock is on the screen's right edge, worked out as the
    /// manager does when it places the dock.
    private var isOnRightEdge: Bool {
        guard let frame = dockManager.hostingController?.view.frame, !frame.isEmpty,
              let screenWidth = dockManager.keyWindow?.bounds.width else {
            return true
        }
        return frame.midX > screenWidth / 2
    }

    /// How much of the panel stays on screen while the dock is tucked into
    /// the edge. The chevron is centered in it.
    private var tuckedVisibleWidth: CGFloat {
        guard let frame = dockManager.hostingController?.view.frame,
              let screen = dockManager.keyWindow?.bounds else {
            return 0
        }
        let visibleFrameWidth = isOnRightEdge ? screen.maxX - frame.minX : frame.maxX - screen.minX
        let panelInset = (frame.width - panelWidth) / 2
        return min(max(visibleFrameWidth - panelInset, 0), panelWidth)
    }

    /// The open dock: the apps, each with the dot the Mac's dock puts under
    /// an app whose window shows, and a plus under them that adds an app.
    private var panel: some View {
        VStack(spacing: MultitaskDockManager.Constants.dockContentSpacing) {
            ForEach(dockManager.apps) { app in
                AppIconView(app: app)
                    // Opacity only (2.0.0.39): the scale
                    // insertion grew the icon inside a
                    // re-flowing stack and read as a bounce
                    // on every app open.
                    .transition(.opacity)
            }
            DockAddAppButton()
            DockHomeButton()
        }
        .padding(dynamicPadding)
        // Room under the last app for its dot.
        .padding(.bottom, MultitaskDockManager.Constants.indicatorSpace)
        // The whole panel takes drags.
        .contentShape(.rect(cornerRadius: panelCornerRadius))
        // No opacity transition (2.0.0.114): panel
        // and tucked tab cross-fading while the
        // hosting frame slid read as two bars, one
        // ghosting at the edge. The frame slide is
        // the animation; the swap itself is instant,
        // so exactly one of them ever renders.
    }

    /// The dock tucked into its side, like a Picture in Picture window
    /// tucked away: a short tab of its glass with a chevron pointing back
    /// onto the screen. A tap or a pull brings the dock back.
    private var tuckedTab: some View {
        Image(systemName: isOnRightEdge ? "chevron.compact.left" : "chevron.compact.right")
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: tuckedVisibleWidth)
            .frame(width: panelWidth, height: MultitaskDockManager.Constants.tuckedTabHeight, alignment: isOnRightEdge ? .leading : .trailing)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("zc.multitask.showDock".loc))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                dockManager.showDockFromHidden()
            }
    }

    public var body: some View {
        // Card mode hides the quick bar in the body
        // itself (2.0.0.113), not only on the hosting
        // view: whatever re-showed the hosting view
        // over the cards in .112, there is nothing
        // rendered to float. Exiting the deck
        // restores the panel as it was.
        if dockManager.isDockHiddenForSwitcher {
            Color.clear
        } else {
            dockBody
        }
    }

    private var dockBody: some View {
        GeometryReader { g in
            Group {
                if dockManager.isDockHidden {
                    tuckedTab
                } else {
                    panel
                }
            }
            .background {
                Group {
                    if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
                        RoundedRectangle(cornerRadius: panelCornerRadius)
                            .fill(.clear)
                            .glassEffect(.regular, in: .rect(cornerRadius: panelCornerRadius))
                    } else {
                        RoundedRectangle(cornerRadius: panelCornerRadius)
                            .fill(.ultraThinMaterial)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                            .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
                    }
                }
                .opacity(dockOpacity)
            }
            // The dock stays dark over any wallpaper or app. It sits on a
            // physical edge of the screen, so it lays out left to right in
            // every language, which keeps the chevron on the visible side.
            .environment(\.colorScheme, .dark)
            .environment(\.layoutDirection, .leftToRight)
            // No scale keyed on visibility (2.0.0.27): the hosting
            // view's transform already runs the entrance, and a
            // second scale left the bar at 0.8 of its configured
            // width whenever visibility and presentation disagreed.
            .offset(dragOffset)
            .frame(width: g.size.width, height: g.size.height, alignment: panelAlignment)
        }
        // Tucked away, a tap anywhere on what shows of the dock brings it back.
        .overlay {
            if dockManager.isDockHidden {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture {
                        dockManager.showDockFromHidden()
                    }
                    .accessibilityHidden(true)
            }
        }



        .ignoresSafeArea()
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
            .onChanged { value in
                if let work = self.settleWork {
                    work.cancel()
                    self.settleWork = nil
                    if let pending = self.pendingFrameOffset {
                        dockManager.updateFrameAfterAnimation(finalOffset: pending)
                        self.pendingFrameOffset = nil
                    }
                }
                self.isMoving = true
                self.dragOffset = value.translation
            }
            .onEnded { value in
                dockManager.noteDockInteraction()
                self.isMoving = true
                let frame = dockManager.hostingController?.view.frame ?? .zero
                let settle = Animation.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping)
                let duration = MultitaskDockManager.Constants.longAnimationDuration

                // Tucked away, a pull back onto the screen brings it out.
                // Anything else leaves it where it is.
                if dockManager.isDockHidden {
                    if dockManager.pullBringsDockOut(from: frame, translation: value.translation) {
                        dockManager.showDockFromHidden()
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    withAnimation(settle) {
                        self.dragOffset = .zero
                    }
                    let work = DispatchWorkItem { self.isMoving = false }
                    self.settleWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
                    return
                }

                // Pushed toward the edge it's on, it tucks into it, as Picture
                // in Picture does.
                if dockManager.dragTucksDock(from: frame, translation: value.translation, predicted: value.predictedEndTranslation) {
                    dockManager.hideDockToSide()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    withAnimation(settle) {
                        self.dragOffset = .zero
                    }
                    let work = DispatchWorkItem { self.isMoving = false }
                    self.settleWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
                    return
                }

                // Otherwise it goes to the corner, or the middle of a side,
                // nearest where the throw was headed.
                let projected = frame.offsetBy(dx: value.predictedEndTranslation.width, dy: value.predictedEndTranslation.height)
                let origin = dockManager.snapOrigin(forProjected: projected)
                let newOffset = CGSize(width: origin.x - frame.origin.x, height: origin.y - frame.origin.y)
                withAnimation(settle) {
                    self.dragOffset = newOffset
                }
                UISelectionFeedbackGenerator().selectionChanged()
                self.pendingFrameOffset = newOffset
                let work = DispatchWorkItem {
                    dockManager.updateFrameAfterAnimation(finalOffset: newOffset)
                    self.pendingFrameOffset = nil
                    self.settleWork = nil
                    self.dragOffset = .zero
                    self.isMoving = false
                }
                self.settleWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
            }
        )
        .animation(.spring(response: MultitaskDockManager.Constants.standardAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.isDockHidden)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.dockWidth)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.settingsChanged)
        .onAppear {
            dockManager.noteDockInteraction()
        }
    }

    public init() {}
}

extension Notification.Name {
    /// Posted as the multitask dock's plus button is tapped, for the Home
    /// Screen to offer the apps to open with multitasking.
    static let multitaskDockAddApp = Notification.Name("LCMultitaskDockAddApp")
    /// Posted as the plus button is long pressed, for the Home Screen to
    /// make room beside the app that shows and offer the apps for the
    /// split screen's other half.
    static let multitaskDockSplitApp = Notification.Name("LCMultitaskDockSplitApp")
}

// MARK: - Add App Button
/// The plus under the dock's apps. A tap has the Home Screen offer the
/// apps to open with multitasking on their own; a long press offers them
/// for the split screen's other half instead. A circle the size of the
/// apps' icons, as their placeholder is. A finger that moves is dragging
/// the dock, so the press lets go instead.
@available(iOS 16.0, *)
struct DockAddAppButton: View {
    @EnvironmentObject var dockManager: MultitaskDockManager
    @State private var isPressed = false
    /// Whether the finger whose long press offered the split screen is
    /// still down, so lifting it isn't taken for a tap.
    @State private var isHoldingAfterLongPress = false

    var body: some View {
        let iconSize = dockManager.adaptiveIconSize
        Image(systemName: "plus")
            .font(.system(size: iconSize * 0.4, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: iconSize, height: iconSize)
            .background(Circle().fill(Color.white.opacity(isPressed ? 0.24 : 0.14)))
            .scaleEffect(isPressed ? 0.92 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: isPressed)
            .contentShape(.circle)
            .onPressGesture(
                onPress: {
                    isPressed = true
                },
                onCancel: {
                    isPressed = false
                    isHoldingAfterLongPress = false
                },
                onRelease: { _ in
                    release()
                }
            )
            .simultaneousGesture(longPress)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("zc.multitask.addApp".loc)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                offerApps()
            }
            .accessibilityAction(named: Text(verbatim: "zc.multitask.addAppSplit".loc)) {
                offerSplitApps()
            }
    }

    private var longPress: some Gesture {
        LongPressGesture(minimumDuration: 0.5, maximumDistance: 5)
            .onEnded { _ in
                isPressed = false
                isHoldingAfterLongPress = true
                dockManager.noteDockInteraction()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                offerSplitApps()
            }
    }

    private func release() {
        isPressed = false
        dockManager.noteDockInteraction()
        if isHoldingAfterLongPress {
            isHoldingAfterLongPress = false
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        offerApps()
    }

    private func offerApps() {
        NotificationCenter.default.post(name: .multitaskDockAddApp, object: nil)
    }

    private func offerSplitApps() {
        NotificationCenter.default.post(name: .multitaskDockSplitApp, object: nil)
    }
}

// MARK: - Home Button
/// The home button under the plus, as a phone's home button behaves: a tap
/// goes back to the Home Screen with the apps still running, a double tap
/// opens the card switcher, and a long press closes every app. A finger
/// that moves is dragging the dock, so the press lets go instead.
@available(iOS 16.0, *)
struct DockHomeButton: View {
    @EnvironmentObject var dockManager: MultitaskDockManager
    @State private var isPressed = false
    @State private var isHoldingAfterLongPress = false
    /// A tap waiting to see whether a second one follows it, as a phone's
    /// home button waits before it acts on a single press.
    @State private var pendingTapWorkItem: DispatchWorkItem?

    /// How long a tap waits for a second tap to make it a double one.
    private let doubleTapWindow: TimeInterval = 0.3

    private var iconSize: CGFloat {
        dockManager.adaptiveIconSize
    }

    private var icon: some View {
        Image(systemName: "house.fill")
            .font(.system(size: iconSize * 0.38, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: iconSize, height: iconSize)
            .background(Circle().fill(Color.white.opacity(isPressed ? 0.24 : 0.14)))
            .scaleEffect(isPressed ? 0.92 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: isPressed)
            .contentShape(.circle)
    }

    var body: some View {
        icon
            .onPressGesture(
                onPress: {
                    isPressed = true
                },
                onCancel: {
                    isPressed = false
                    isHoldingAfterLongPress = false
                },
                onRelease: { _ in
                    release()
                }
            )
            .simultaneousGesture(longPress)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("zc.home.homeButton".loc)
            .accessibilityHint("zc.home.homeButtonHint".loc)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                dockManager.goHome()
            }
            .accessibilityAction(named: Text(verbatim: "zc.multitask.appSwitcher".loc)) {
                dockManager.openTaskSwitcher()
            }
            .accessibilityAction(named: Text(verbatim: "zc.multitask.closeAllApps".loc)) {
                dockManager.closeAllApps()
            }
            .onDisappear {
                pendingTapWorkItem?.cancel()
                pendingTapWorkItem = nil
            }
    }

    private var longPress: some Gesture {
        LongPressGesture(minimumDuration: 0.5, maximumDistance: 5)
            .onEnded { _ in
                isPressed = false
                isHoldingAfterLongPress = true
                pendingTapWorkItem?.cancel()
                pendingTapWorkItem = nil
                dockManager.noteDockInteraction()
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                dockManager.closeAllApps()
            }
    }

    private func release() {
        isPressed = false
        dockManager.noteDockInteraction()
        if isHoldingAfterLongPress {
            isHoldingAfterLongPress = false
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // The second tap of a pair opens the switcher; the first waits a
        // moment to see whether it is one of a pair, and goes home when
        // no second tap comes. With the switcher up, a tap goes home.
        if dockManager.isTaskSwitcherOpen {
            pendingTapWorkItem?.cancel()
            pendingTapWorkItem = nil
            dockManager.goHome()
        } else if pendingTapWorkItem != nil {
            pendingTapWorkItem?.cancel()
            pendingTapWorkItem = nil
            if !dockManager.openTaskSwitcher() {
                dockManager.goHome()
            }
        } else {
            let workItem = DispatchWorkItem { [self] in
                pendingTapWorkItem = nil
                dockManager.goHome()
            }
            pendingTapWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: workItem)
        }
    }
}

// MARK: - App Icon View
@available(iOS 16.0, *)
struct AppIconView: View {
    let app: DockAppModel
    @State private var isPressed = false
    @State private var appIcon: UIImage?
    @State private var isLoading = true
    /// Whether the finger whose long press closed the app is still
    /// down, so lifting it isn't taken for a tap.
    @State private var isHoldingAfterLongPress = false
    @EnvironmentObject var dockManager: MultitaskDockManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false

    /// The icon is seeded synchronously (2.0.0.39): a
    /// cached icon is in the first frame, not swapped
    /// in after an async load. The dock warms the
    /// cache as windows open, so the seed is the
    /// common case and the loading state is the
    /// exception.
    init(app: DockAppModel) {
        self.app = app
        let seeded = Self.seededIcon(for: app)
        _appIcon = State(initialValue: seeded)
        _isLoading = State(initialValue: seeded == nil)
    }

    /// Whether icons show in their dark version right
    /// now (2.0.0.114): the answer AppIconAppearance
    /// saves as darkModeIcon — the system's appearance,
    /// or the theme chosen in Settings — read fresh
    /// from the defaults on every render instead of
    /// trusting the @AppStorage copy, whose change
    /// notice for the app-group suite is not the only
    /// path in: the manager's settingsChanged, toggled
    /// on every app-group defaults change, re-renders
    /// this view, and the fresh read picks the flip up
    /// with it.
    private var prefersDarkIcons: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
    }

    private static func seededIcon(for app: DockAppModel) -> UIImage? {
        // Host windows render the desktop's own artwork
        // in the body, light or dark as it stands
        // (2.0.0.114); the entry's hostIcon is the
        // variant from when the window opened, and
        // seeding from it kept the light Settings gear
        // on screen after a flip to dark.
        if app.isHostWindow { return nil }
        guard let appInfo = app.appInfo else { return nil }
        let isDark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        return appInfo.cachedHomeScreenIconIsDarkIcon(isDark)
            ?? appInfo.cachedHomeScreenIconIsDarkIcon(!isDark)
    }

    private var iconSize: CGFloat {
        return dockManager.adaptiveIconSize
    }

    /// Whether the app's window is out of sight, minimized or in Picture in
    /// Picture.
    private var isWindowHidden: Bool {
        dockManager.hiddenAppUUIDs.contains(app.appUUID)
    }

    var body: some View {
        Group {
            // Settings draws the desktop's
            // own artwork (2.0.0.114), handed the current
            // dark-icon answer the way the desktop hands
            // it to its icons, so a light/dark flip swaps
            // the variant in place. The entry's hostIcon
            // is a snapshot from when the window opened
            // and never followed the flip — the light
            // Settings gear stayed white in dark mode.
            // The artwork itself loads Settings' real
            // icon and draws the desktop's stand-in until
            // it lands, so no loading state spins here.
            if app.appUUID == MultitaskDockManager.builtinSettingsUUID {
                HomeSettingsArtwork(size: iconSize, cornerRadius: iconSize / 2)
                    .environment(\.prefersDarkAppIcons, prefersDarkIcons)
            } else if let icon = appIcon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
            } else if isLoading {
                LoadingIconView()
            } else {
                Color.white.opacity(0.12)
            }
        }
        .frame(width: iconSize, height: iconSize)
        .clipShape(.circle)
        // Faded while the window is out of sight; the dot below marks one
        // that shows, as on the Mac's dock.
        .opacity(isWindowHidden ? 0.5 : 1)
        .overlay(alignment: .bottom) {
            Circle()
                .fill(.white.opacity(0.9))
                .frame(width: 4, height: 4)
                .offset(y: 7)
                .opacity(isWindowHidden ? 0 : 1)
                .accessibilityHidden(true)
        }
        .animation(.easeInOut(duration: 0.2), value: isWindowHidden)
        .brightness(isPressed ? -0.08 : 0)
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
        .scaleEffect(isPressed ? 0.92 : 1.0)
        .animation(.easeInOut(duration: 0.1), value: isPressed)
        .animation(.easeInOut(duration: MultitaskDockManager.Constants.standardAnimationDuration), value: dockManager.settingsChanged)
        .onAppear {
            loadAppIcon()
        }
        .onChange(of: darkModeIcon) {
            loadAppIcon()
        }
        // The flip also arrives as an app-group
        // defaults change (2.0.0.114), which the
        // manager republishes as settingsChanged:
        // reload on that too, so a guest or SideStore
        // icon swaps variant at once even if the
        // @AppStorage notice above never fires for
        // the suite. Host artwork re-renders from the
        // same publish, reading the fresh answer.
        .onChange(of: dockManager.settingsChanged) {
            loadAppIcon()
        }
        // A relaunched window takes the entry over with a
        // new model under the same identity (2.0.0.39):
        // reload its icon.
        .onChange(of: app) {
            loadAppIcon()
        }
        .onPressGesture(
            onPress: {
                isPressed = true
            },
            onCancel: {
                // The finger moved: it's dragging the dock.
                isPressed = false
                isHoldingAfterLongPress = false
            },
            onRelease: { location in
                release(at: location)
            }
        )
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5, maximumDistance: 5)
                .onEnded { _ in
                    closeFromLongPress()
                }
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(app.appName)
        .accessibilityValue(Text(isWindowHidden ? "zc.multitask.minimized".loc : "zc.multitask.open".loc))
        .accessibilityAddTraits(.isButton)
    }

    /// Lifting the finger off the icon brings the app's window forward.
    private func release(at location: CGPoint) {
        isPressed = false
        dockManager.noteDockInteraction()
        if isHoldingAfterLongPress {
            isHoldingAfterLongPress = false
            return
        }
        let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
        impactFeedback.impactOccurred()
        let _ = dockManager.bringMultitaskViewToFront(uuid: app.appUUID, from: location)
    }

    /// A long press on the icon closes its app outright, while the
    /// finger is still down.
    private func closeFromLongPress() {
        isPressed = false
        isHoldingAfterLongPress = true
        dockManager.noteDockInteraction()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        closeAppWindow()
    }

    /// Closes the app's window, as its red dot does, which also takes the
    /// app out of the dock.
    private func closeAppWindow() {
        if app.isHostWindow {
            dockManager.closeHostWindow(app.appUUID)
        } else {
            (app.view?._viewDelegate() as? DecoratedAppSceneViewController)?.closeWindow()
        }
    }

    /// Shows the app's Home Screen icon: the app's own image, unmasked, so
    /// the dock rounds it as the Home Screen does, rather than the icon with
    /// IconServices' mask and rim. One not drawn yet is drawn off the main
    /// thread.
    private func loadAppIcon() {
        if app.isHostWindow {
            // The body draws the desktop's artwork for
            // Settings (2.0.0.114), in the
            // current light or dark variant; nothing to
            // load here, and the entry's snapshot
            // hostIcon must not come back over it.
            appIcon = nil
            isLoading = false
            return
        }
        if let appInfo = app.appInfo {
            showIcon(of: appInfo)
            return
        }
        let appName = app.appName
        let appUUID = app.appUUID
        // Finding the app can read the disk, so it's done off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let found = AppInfoProvider.shared.findAppInfo(appName: appName, dataUUID: appUUID)
            DispatchQueue.main.async {
                if let found {
                    showIcon(of: found)
                } else {
                    isLoading = false
                }
            }
        }
    }

    private func showIcon(of appInfo: LCAppInfo) {
        // Fresh from the defaults (2.0.0.114), as the
        // body reads it: the @AppStorage copy can lag
        // the flip that triggered this reload.
        let isDark = prefersDarkIcons
        if let icon = appInfo.cachedHomeScreenIconIsDarkIcon(isDark) {
            appIcon = icon
            isLoading = false
            return
        }
        appInfo.drawHomeScreenIconIsDarkIcon(isDark) {
            // A flip back while this variant drew must
            // not land the stale one over the current.
            guard isDark == prefersDarkIcons else { return }
            appIcon = appInfo.cachedHomeScreenIconIsDarkIcon(isDark)
            isLoading = false
        }
    }
}

// MARK: - Press Gesture Helper
extension View {
    /// A press that lights up as the finger lands and acts as it lifts, but
    /// only for a tap. A finger that moves is dragging the dock, so the press
    /// lets go instead.
    func onPressGesture(onPress: @escaping () -> Void, onCancel: @escaping () -> Void, onRelease: @escaping (_ location: CGPoint) -> Void) -> some View {
        self.simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if value.translation == CGSize.zero {
                        onPress()
                    } else if hypot(value.translation.width, value.translation.height) > MultitaskDockManager.Constants.tapSlop {
                        onCancel()
                    }
                }
                .onEnded { value in
                    if hypot(value.translation.width, value.translation.height) > MultitaskDockManager.Constants.tapSlop {
                        onCancel()
                    } else {
                        onRelease(value.startLocation)
                    }
                }
        )
    }
}

// MARK: - Loading Icon View
struct LoadingIconView: View {
    var body: some View {
        Circle()
            .fill(.white.opacity(0.12))
            .overlay {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            }
    }
}
