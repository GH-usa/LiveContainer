//
//  MultitaskAppWindow.swift
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
import Darwin
import SwiftUI

@available(iOS 16.1, *)
struct MultitaskAppInfo {
    var displayName: String
    var dataUUID: String
    var bundleId: String
    // The guest's pid once its scene connected; 0 until then. Window
    // reopen validates this liveness (LC's getpgid check), never the
    // iOS session's existence alone.
    var pid: Int32 = 0
    // new for every launch, so a window that goes away late changes only its own entry, never the one a newer launch of the same container made
    let launchID = UUID()
    // the window's session once iOS disconnected it; iOS can bring a disconnected window back, so the entry stays until that session is gone
    var disconnectedSessionID: String? = nil

    init(displayName: String, dataUUID: String, bundleId: String) {
        self.displayName = displayName
        self.dataUUID = dataUUID
        self.bundleId = bundleId
    }
}

@available(iOS 16.1, *)
@objc class MultitaskWindowManager: NSObject {
    @Environment(\.openWindow) static var openWindow
    static var appDict: [String: MultitaskAppInfo] = [:]
    
    @objc class func openAppWindow(displayName: String, dataUUID: String, bundleId: String, pidCallback: ((NSNumber, Error?) -> Void)?) {
        DataManager.shared.model.pidCallback = pidCallback
        appDict[dataUUID] = MultitaskAppInfo(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId)
        openWindow(id: "appView", value: dataUUID)
    }
    
    @objc class func openExistingAppWindow(dataUUID: String) -> Bool {
        guard let info = appDict[dataUUID] else { return false }
        // Validate guest liveness, not session existence (2.0.0.6,
        // LC's getpgid check): a session iOS kept while its
        // LiveProcess died must not reopen into a dead window.
        if info.pid > 0 && getpgid(info.pid) <= 0 {
            LCUtils.zcLog("[ZC] recovery: multitask guest pid \(info.pid) dead, destroying window session and relaunching")
            appDict[dataUUID] = nil
            if let sessionID = info.disconnectedSessionID,
               let session = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == sessionID }) {
                destroyingSessionIDs.insert(sessionID)
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { _ in
                    destroyingSessionIDs.remove(sessionID)
                }
            }
            return false
        }
        // the window was closed, so the app launches again the full way: signing, JIT and the launch date
        if let sessionID = info.disconnectedSessionID,
           !UIApplication.shared.openSessions.contains(where: { $0.persistentIdentifier == sessionID }) {
            appDict[dataUUID] = nil
            return false
        }
        openWindow(id: "appView", value: dataUUID)
        return true
    }

    /// Closes one app's native window by container (2.0.0.17, for
    /// handing SideStore back to the classic launch): ending the
    /// guest makes its window run the usual exit path, and a
    /// disconnected session is destroyed so it cannot come back.
    @objc class func closeAppWindow(dataUUID: String) {
        guard let info = appDict[dataUUID] else { return }
        if info.pid > 0 && getpgid(info.pid) > 0 {
            kill(info.pid, SIGKILL)
        }
        if let sessionID = info.disconnectedSessionID,
           let session = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == sessionID }) {
            destroyingSessionIDs.insert(sessionID)
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { _ in
                destroyingSessionIDs.remove(sessionID)
            }
        } else if info.disconnectedSessionID == nil {
            // Still connected: the session disconnects as the guest
            // ends, and the disconnect records its ID on an entry
            // this close is about to drop (2.0.0.22) — remember the
            // container so that session is destroyed on arrival
            // instead of surviving for the next launch to reuse.
            awaitingDisconnect.insert(dataUUID)
        }
        appDict[dataUUID] = nil
    }

    /// Sessions whose destruction was asked for and hasn't landed.
    private static var destroyingSessionIDs: Set<String> = []
    /// Containers closed while connected, whose session is still
    /// to disconnect and be destroyed.
    private static var awaitingDisconnect: Set<String> = []

    /// Whether anything of the container's native window remains:
    /// its entry, a session still disconnecting, or a session
    /// whose destruction hasn't landed. The post-update relaunch
    /// waits for this to clear so its launch can't reconnect to
    /// the replaced copy's session (2.0.0.22).
    @objc class func hasWindowRemains(dataUUID: String) -> Bool {
        if appDict[dataUUID] != nil || awaitingDisconnect.contains(dataUUID) {
            return true
        }
        return destroyingSessionIDs.contains { sessionID in
            UIApplication.shared.openSessions.contains { $0.persistentIdentifier == sessionID }
        }
    }

    // records the connected guest's pid on its launch's entry only
    class func recordPid(_ pid: Int32, for info: MultitaskAppInfo) {
        guard appDict[info.dataUUID]?.launchID == info.launchID else { return }
        appDict[info.dataUUID]?.pid = pid
    }

    // records the session of a disconnected window on the entry of that window's launch only
    class func recordDisconnectedSession(_ sessionID: String, for info: MultitaskAppInfo) {
        // A container closed while connected (2.0.0.22): its entry
        // is gone, so the session is destroyed here instead of
        // being recorded for a launch that already replaced it.
        if awaitingDisconnect.remove(info.dataUUID) != nil {
            if let session = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == sessionID }) {
                destroyingSessionIDs.insert(sessionID)
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { _ in
                    destroyingSessionIDs.remove(sessionID)
                }
            }
            return
        }
        guard appDict[info.dataUUID]?.launchID == info.launchID else { return }
        appDict[info.dataUUID]?.disconnectedSessionID = sessionID
    }

    // removes the entry of a closing window's launch only, so a newer launch of the same container keeps its own
    class func removeAppInfo(_ info: MultitaskAppInfo) {
        guard appDict[info.dataUUID]?.launchID == info.launchID else { return }
        appDict[info.dataUUID] = nil
    }
}

@available(iOS 16.1, *)
struct AppSceneViewSwiftUI: UIViewControllerRepresentable {
    @Binding var show: Bool
    let bundleId: String
    let dataUUID: String
    let initSize: CGSize
    let onAppInitialize: (Int32, Error?) -> Void
    class Coordinator: NSObject, AppSceneViewControllerDelegate {
        let onExit: () -> Void
        let onAppInitialize: (Int32, Error?) -> Void
        init(onAppInitialize: @escaping (Int32, Error?) -> Void, onExit: @escaping () -> Void) {
            self.onAppInitialize = onAppInitialize
            self.onExit = onExit
        }
        
        func appSceneVCAppDidExit(_: AppSceneViewController!) {
            onExit()
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didInitializeWithError error: (any Error)!) {
            DispatchQueue.main.async {
                (vc.view.window?.windowScene?.statusBarManager as? LCStatusBarManager)?.nativeWindowViewController = vc
            }
            onAppInitialize(vc.pid, error)
        }

        func appSceneVCWillActivateScene(_ vc: AppSceneViewController!) {
            vc.updateSettings { settings in
                guard let settings else { return }
                let defaultInsets = vc.view.window?.safeAreaInsets ?? .zero
                settings.peripheryInsets = defaultInsets
                settings.safeAreaInsetsPortrait = defaultInsets
                settings.deviceOrientation = UIDevice.current.orientation
                settings.setInterfaceOrientation(UIApplication.shared.statusBarOrientation)
                if(settings.interfaceOrientation().isLandscape) {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.height, height: vc.view.frame.size.width))
                } else {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.width, height: vc.view.frame.size.height))
                }
            }
            // fix live resize
            vc.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didUpdateFrom settings: UIMutableApplicationSceneSettings!, transitionContext context: Any!, lifecycleActionType actionType: UInt32) {
            settings.interruptionPolicy = 0
            //settings.peripheryInsets = vc.view.window?.safeAreaInsets ?? .zero
            vc.presenter.scene.updateSettings(settings, withTransitionContext: context, completion: nil)
            // Not sure what actionType 2 is, but it's only set when this scene enters foreground, so we can pass URL scheme here
            if actionType == 2, let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
                vc.openURLScheme(launchUrl)
            }
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(onAppInitialize: onAppInitialize, onExit: {
            show = false
        })
    }
    
    func makeUIViewController(context: Context) -> UIViewController {
        return AppSceneViewController(bundleId: bundleId, dataUUID: dataUUID, delegate: context.coordinator)
    }
    
    func updateUIViewController(_ vc: UIViewController, context _: Context) {
        if let vc = vc as? AppSceneViewController {
            if !show {
                vc.terminate()
            }
        }
    }
}

@available(iOS 16.1, *)
struct MultitaskAppWindow: View {
    @State var show = true
    @State var pid = 0
    @State var appInfo: MultitaskAppInfo? = nil
    @State var errorMessage: String? = nil
    @State private var hasScheduledAutoClose = false
    @State private var didRequestManualClose = false
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) var openWindow
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = true
    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    init(id: String) {
        guard let appInfo = MultitaskWindowManager.appDict[id] else {
            return
        }
        _appInfo = State(initialValue: appInfo)
    }
    
    var body: some View {
        let isVirtualWindowMode = multitaskMode == .virtualWindow
        Group {
            if show, let appInfo {
                GeometryReader { geometry in
                    AppSceneViewSwiftUI(show: $show, bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, initSize: geometry.size,
                                        onAppInitialize: { pid, error in
                        DispatchQueue.main.async {
                            if error == nil {
                                self.pid = Int(pid)
                                MultitaskWindowManager.recordPid(pid, for: appInfo)
                                // Guest scene connected: clear the
                                // relaunch cap once it has survived
                                // thirty seconds (2.0.0.33).
                                MultitaskRelaunchManager.noteGuestConnected(dataUUID: appInfo.dataUUID, pid: pid)
                            } else {
                                self.errorMessage = error?.localizedDescription
                            }
                            DataManager.shared.model.pidCallback?(NSNumber(value: pid), error)
                            DataManager.shared.model.pidCallback = nil
                        }
                    })
                    // System background, not black
                    // (2.0.0.105): before the guest's
                    // first frame this ground is what
                    // shows, and black read as a long
                    // black-screen wait on open.
                    .background(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .ignoresSafeArea(.all, edges: .all)
                .navigationTitle(Text("\(appInfo.displayName) - \(String(pid))"))
            } else if skipTerminatedScreen && isVirtualWindowMode, appInfo != nil {
                Color.clear
                    .ignoresSafeArea(.all, edges: .all)
                    .onAppear {
                        guard !didRequestManualClose else { return }
                        if let appInfo {
                            MultitaskRelaunchManager.scheduleRelaunchIfNeeded(bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, isManualTermination: false)
                        }
                        if !hasScheduledAutoClose {
                            hasScheduledAutoClose = true
                            DispatchQueue.main.async {
                                requestSceneDestruction(isManual: false)
                            }
                        }
                    }
            } else {
                VStack {
                    Text("lc.multitaskAppWindow.appTerminated".loc)
                        .font(.largeTitle)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(.body, design: .monospaced))
                        Button("lc.common.copy".loc) {
                            UIPasteboard.general.string = errorMessage
                            didRequestManualClose = true
                            requestSceneDestruction(isManual: true)
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("lc.common.close".loc) {
                        didRequestManualClose = true
                        requestSceneDestruction(isManual: true)
                    }
                    .buttonStyle(.bordered)
                }.onAppear {
                    // appInfo == nil indicates this is the first scene opened in this launch. We don't want this so we open lc's main scene and close this view
                    // however lc's main view may already be starting in another scene so we wait a bit before opening the main view
                    // also we have to keep the view open for a little bit otherwise lc will be killed by iOS
                    if appInfo == nil {
                        // Restored appView session with no live launch
                        // behind it (2.0.0.6 recovery): land on the
                        // desktop. Retry until the main window is up,
                        // then destroy this session; never sit on a
                        // dead window.
                        LCUtils.zcLog("[ZC] recovery: restored appView session without live guest, returning to desktop")
                        if DataManager.shared.model.mainWindowOpened {
                            requestSceneDestruction()
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                if !DataManager.shared.model.mainWindowOpened {
                                    openWindow(id: "Main")
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                    requestSceneDestruction()
                                }
                                // Watchdog: if the main window still
                                // isn't up, try once more rather than
                                // leaving a stuck session on screen.
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                    if !DataManager.shared.model.mainWindowOpened {
                                        LCUtils.zcLog("[ZC] recovery: main window not up after restore, retrying")
                                        openWindow(id: "Main")
                                    }
                                    requestSceneDestruction()
                                }
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            // 屏幕常亮 follows the window in front (2.0.0.58).
            if phase == .active {
                KeepScreenAwake.nativeFrontDataUUID = appInfo?.dataUUID
            } else if KeepScreenAwake.nativeFrontDataUUID == appInfo?.dataUUID {
                KeepScreenAwake.nativeFrontDataUUID = nil
            }
            KeepScreenAwake.refresh()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                // recorded on every screen, so a later launch knows this window is gone once its session is
                if let appInfo {
                    MultitaskWindowManager.recordDisconnectedSession(scene2.session.persistentIdentifier, for: appInfo)
                }
                show = false
            }
        }
        .onAppear {
            adoptCurrentLaunch()
        }
        .onChange(of: MultitaskWindowManager.appDict[appInfo?.dataUUID ?? ""]?.launchID) {
            adoptCurrentLaunch()
        }
    }
    
    /// Adopts the window manager's current entry when
    /// it is a newer launch than the one this view
    /// holds (2.0.0.27). A scene iOS reconnects after
    /// a self-update relaunch keeps this view's state:
    /// `show` stayed false from the old window's
    /// disconnect and the held entry was the replaced
    /// copy's, so the relaunched app came back as a
    /// lone window without its multitask identity —
    /// no live entry for pid, session or dock. A newer
    /// launch's entry resets the view to showing it.
    private func adoptCurrentLaunch() {
        guard let dataUUID = appInfo?.dataUUID,
              let current = MultitaskWindowManager.appDict[dataUUID],
              current.launchID != appInfo?.launchID else {
            return
        }
        LCUtils.zcLog("[ZC] multitask window adopted fresh launch \(dataUUID)")
        appInfo = current
        pid = 0
        errorMessage = nil
        hasScheduledAutoClose = false
        didRequestManualClose = false
        show = true
    }

    private func requestSceneDestruction(isManual: Bool = false) {
        // Manual-close marking happens at the Button call sites:
        // @State cannot be assigned from this non-mutating method.
        guard let session = sceneDelegate.window?.windowScene?.session else { return }
        // this window is going away, so the next launch takes the full way
        if let appInfo { MultitaskWindowManager.removeAppInfo(appInfo) }
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
            print(error)
        }
    }
}

@objcMembers
class MultitaskRelaunchManager: NSObject {
    private static var pendingKeys: Set<String> = []
    private static let pendingLock = NSLock()
    
    // Persistent relaunch cap (2.0.0.6): attempts survive process
    // death, so a guest that dies on every relaunch stops after a
    // few tries and lands on the terminated screen instead of
    // looping across launches.
    //
    // The cap counts deaths inside a five-minute window and
    // clears when a guest survives thirty seconds (2.0.0.33).
    // Before, attempts only ever accumulated: the virtual
    // window never cleared them (only the native window's
    // connect did), so two deaths at any point in the past
    // capped auto-relaunch for good — every later guest death
    // landed on the terminated screen, all night.
    private static func relaunchAttemptsKey(dataUUID: String) -> String {
        "ZCRelaunchAttempts.\(dataUUID)"
    }

    private static func relaunchWindowKey(dataUUID: String) -> String {
        "ZCRelaunchWindowStart.\(dataUUID)"
    }

    /// Deaths older than this don't accumulate toward the cap.
    private static let relaunchWindow: TimeInterval = 300
    /// Deaths inside one window that stop auto-relaunch.
    private static let relaunchCap = 3
    /// How long a guest must run before its death streak clears.
    private static let survivalClearDelay: TimeInterval = 30

    static func clearRelaunchAttempts(dataUUID: String) {
        LCUtils.appGroupUserDefault.removeObject(forKey: relaunchAttemptsKey(dataUUID: dataUUID))
        LCUtils.appGroupUserDefault.removeObject(forKey: relaunchWindowKey(dataUUID: dataUUID))
    }

    /// A guest scene connected: if that same guest is
    /// still running thirty seconds later, its death
    /// streak clears — a guest that dies at ten seconds
    /// every time keeps counting, one that runs healthily
    /// starts fresh.
    static func noteGuestConnected(dataUUID: String, pid: Int32) {
        guard pid > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(survivalClearDelay * 1_000_000_000))
            guard guestIsRunning(dataUUID: dataUUID, pid: pid) else { return }
            clearRelaunchAttempts(dataUUID: dataUUID)
            LCUtils.zcLog("[ZC] recovery: guest \(dataUUID) survived \(Int(survivalClearDelay))s, relaunch cap cleared")
        }
    }

    /// Whether the guest that connected with `pid` is
    /// still the running one, in either window mode.
    @MainActor
    private static func guestIsRunning(dataUUID: String, pid: Int32) -> Bool {
        if MultitaskWindowManager.appDict[dataUUID]?.pid == pid {
            return true
        }
        guard MultitaskDockManager.hasWindows else { return false }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  decorated.dataUUID == dataUUID,
                  decorated.appSceneVC.pid == pid else {
                continue
            }
            return true
        }
        return false
    }

    static func scheduleRelaunchIfNeeded(bundleId: String, dataUUID: String, isManualTermination: Bool) {
        let defaults = LCUtils.appGroupUserDefault
        let multitaskMode = MultitaskMode(rawValue: defaults.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        guard defaults.bool(forKey: "LCSkipTerminatedScreen"),
              defaults.bool(forKey: "LCRestartTerminatedApp"),
              multitaskMode == .virtualWindow,
              !isManualTermination else { return }

        let attemptsKey = relaunchAttemptsKey(dataUUID: dataUUID)
        let windowKey = relaunchWindowKey(dataUUID: dataUUID)
        let now = Date().timeIntervalSince1970
        var attempts = defaults.integer(forKey: attemptsKey)
        let windowStart = defaults.double(forKey: windowKey)
        if windowStart == 0 || now - windowStart > relaunchWindow {
            attempts = 0
            defaults.set(now, forKey: windowKey)
        }
        guard attempts < relaunchCap else {
            LCUtils.zcLog("[ZC] recovery: relaunch cap reached for \(bundleId), showing terminated screen")
            return
        }
        defaults.set(attempts + 1, forKey: attemptsKey)

        let key = "\(bundleId)#\(dataUUID)"
        guard markPendingIfNeeded(key: key) else { return }
        
        Task {
            defer { clearPending(key: key) }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await relaunchApp(bundleId: bundleId, dataUUID: dataUUID)
        }
    }
    
    private static func markPendingIfNeeded(key: String) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        if pendingKeys.contains(key) {
            return false
        }
        pendingKeys.insert(key)
        return true
    }
    
    private static func clearPending(key: String) {
        pendingLock.lock()
        pendingKeys.remove(key)
        pendingLock.unlock()
    }
    
    private static func relaunchApp(bundleId: String, dataUUID: String) async {
        guard let appModel = await MainActor.run(body: { lookupAppModel(bundleId: bundleId) }),
              appModel.appInfo.lastLaunched.distance(to: .now) > 2
        else {
            return
        }

        do {
            try await appModel.runApp(multitask: true, containerFolderName: dataUUID)
        } catch {
            print("Failed to restart \(bundleId): \(error)")
        }
    }
    
    @MainActor private static func lookupAppModel(bundleId: String) -> LCAppModel? {
        let sharedModel = DataManager.shared.model
        if let app = sharedModel.apps.first(where: { $0.appInfo.relativeBundlePath == bundleId }) {
            return app
        }
        return sharedModel.hiddenApps.first(where: { $0.appInfo.relativeBundlePath == bundleId })
    }
}
