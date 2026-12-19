//
//  AndroidNavBarController.swift
//  LiveContainerSwiftUI
//
//  The Android navigation bar (2.0.0.30): the three keys
//  every Android phone used to carry — 返回 (Back),
//  主页 (Home), 最近任务 (Recents) — drawn by the host
//  along the bottom of the ZCDroid core's window while an
//  APK is on stage. It replaces edge-swipe Back for APKs,
//  which crashed the TV app on its finish teardown and was
//  removed in core 1.0.8: a key tap is one discrete,
//  debounced dispatch, where a swipe's commit landed
//  whenever the finger lifted.
//
//  The bar lives in its own pass-through window, cloned
//  from the floating Home button's, and claims only its
//  own strip: the window's resize corner keeps its
//  touches, and everything above the bar belongs to the
//  guest. A display link follows the core window's frame
//  so the bar rides drags, resizes, rotations and
//  maximization without the window code knowing it
//  exists; the guest keeps clear of the strip through
//  the scene's bottom periphery inset, which
//  DecoratedAppSceneViewController adds for core windows
//  while the switch is on — the same inset Android
//  reports for its own navigation bar.
//
//  Keys:
//  - 返回 sends one zcdroid://back to the core window
//    (core 1.0.8+ turns it into a single KEYCODE_BACK,
//    debounced again on its side). Older cores ignore
//    the route as a same-app reload, so the key stays
//    inert rather than misbehaving; the dispatch is
//    gated on the core version anyway.
//  - 主页 is the Home button's step: goHome() puts the
//    windows back in the dock and lands on the desktop.
//  - 最近任务 brings the multitask dock out (or tucks
//    it away when it is already out): the dock is
//    zContainer's recents surface, APK and IPA windows
//    alike.
//
//  The bar shows only in the virtual-window multitask
//  mode, the one mode where the host draws around the
//  guest: a native-window or classic guest owns its
//  scene, and no host window can sit over it. Anything
//  doubtful — onboarding, a presented screen or sheet,
//  search, the split picker, an icon mid-drag, the core
//  window covered, minimized, stashed or in PiP — hides
//  it. Fail closed.
//

import Combine
import UIKit

/// The 安卓导航栏 switch (Settings > Advanced > ZCDroid).
/// It lives in the app group's defaults, where the window
/// code reads the same key for the guest's bottom inset,
/// and defaults on. Every decision reads it fresh, so
/// flipping the switch takes effect at once.
enum AndroidNavBarSetting {
    static let key = "zc.zcdroid.navBar.enabled"

    static var isEnabled: Bool {
        (LCUtils.appGroupUserDefault.object(forKey: key) as? Bool) ?? true
    }
}

/// The bar's measurements, shared with the window code's
/// inset: the keys' strip is 48pt, as Android's
/// three-button bar is 48dp.
enum AndroidNavBarMetrics {
    /// The keys' strip height. The bar grows by the
    /// screen's bottom safe area when its bottom edge is
    /// the screen's, so the keys clear the Home
    /// indicator; the guest's inset grows the same way
    /// (screen safe bottom + this).
    static let keysHeight: CGFloat = 48
    /// The window bar's height when it sits at a floating
    /// window's bottom (LCMultitaskBottomWindowBar): the
    /// nav bar rests on top of it instead of covering it.
    static let windowBarHeight: CGFloat = 44
    /// The window's resize grab square, which keeps its
    /// touches through the bar's strip.
    static let resizeCorner: CGFloat = 68
    /// The shortest gap between two Back dispatches. A
    /// second tap inside it is the same press landing
    /// twice, not a second Back.
    static let backDebounce: TimeInterval = 0.35
    /// The same for Home and Recents, which are
    /// idempotent but churn when double-fired.
    static let keyDebounce: TimeInterval = 0.3
}

@MainActor
final class AndroidNavBarController {
    static let shared = AndroidNavBarController()

    private var window: AndroidNavBarWindow?
    private var barController: AndroidNavBarViewController?
    private weak var model: HomeScreenModel?
    private weak var onboarding: OnboardingModel?
    private var displayLink: CADisplayLink?
    private var sceneObservers: [NSObjectProtocol] = []

    /// The core window the bar currently rides, by its
    /// decorated view, so an inset refresh lands once per
    /// window change instead of every frame.
    private weak var targetWindow: DecoratedAppSceneViewController?
    private var lastBarFrame: CGRect = .null
    private var lastBackDispatch: TimeInterval = 0
    private var lastHomeDispatch: TimeInterval = 0
    private var lastRecentsDispatch: TimeInterval = 0

    private init() {}

    /// Starts the bar for the host's main scene. Called
    /// once from the root view; later calls only refresh.
    func start(model: HomeScreenModel, onboarding: OnboardingModel) {
        self.model = model
        self.onboarding = onboarding
        if window == nil {
            observeScenes()
            startDisplayLink()
        }
        refreshSurface()
    }

    /// Re-decides the bar from the surface in front now,
    /// and re-asserts the core window's bottom inset for
    /// the switch's current state. Safe to call on every
    /// state change; the display link covers the rest.
    func refreshSurface() {
        refreshCoreInsets()
        updateBar()
    }

    // MARK: - The bar's place

    /// One display-link tick: resolve the core window,
    /// then show, move or hide the bar to match.
    /// The last show/hide verdict, logged on change so a
    /// device log says why the bar is or isn't there
    /// (2.0.0.32: it never appeared on device, and every
    /// gate failed silently).
    private var lastVerdict = ""

    private func noteVerdict(_ verdict: String) {
        guard verdict != lastVerdict else { return }
        lastVerdict = verdict
        LCUtils.zcLog("[ZC] android nav bar \(verdict)")
    }

    private func updateBar() {
        guard #available(iOS 16.0, *), let target = resolveTarget() else {
            noteVerdict("hidden: \(hideReason())")
            hideBar()
            return
        }
        guard let frame = barFrame(for: target) else {
            noteVerdict("hidden: no frame")
            hideBar()
            return
        }
        noteVerdict("shown")
        if target !== targetWindow {
            targetWindow = target
            target.refreshSceneInsets()
        }
        showWindow()
        if frame != lastBarFrame {
            lastBarFrame = frame
            barController?.layoutBar(frame: frame, cornerRadius: barCornerRadius(for: target, frame: frame))
            window?.resizeCornerExclusion = resizeExclusion(for: target, barFrame: frame)
        }
        window?.isHidden = false
    }

    private func hideBar() {
        window?.isHidden = true
        lastBarFrame = .null
        targetWindow = nil
    }

    /// Why resolveTarget found nothing, in gate order,
    /// for the verdict log.
    @available(iOS 16.0, *)
    private func hideReason() -> String {
        guard AndroidNavBarSetting.isEnabled else { return "switch off" }
        guard let model else { return "no model" }
        if onboarding?.isPresented == true { return "onboarding" }
        if model.presentedScreen != nil { return "presented screen" }
        if model.isSearching { return "searching" }
        if model.isPickingSplitApp { return "split picker" }
        if model.drag != nil { return "icon drag" }
        if let root = MainWindow.window?.rootViewController, root.presentedViewController != nil {
            return "sheet presented"
        }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews.reversed() {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  ZCDroidCoreManager.isCoreGuestBundleID(decorated.appSceneVC.bundleId) else {
                continue
            }
            if decorated.view.isHidden { return "core window hidden" }
            if decorated.view.alpha <= 0.1 { return "core window faded" }
            if decorated.isStashed { return "core window stashed" }
            if decorated.isAppTerminationRequested { return "core window closing" }
            if decorated.appSceneVC.pid <= 0 { return "core guest not launched" }
            return "core strip covered"
        }
        return "no core window"
    }

    /// The core window the bar rides, or nil when the bar
    /// has no business on screen: the switch is off, a
    /// host surface is in front, no core window is on
    /// stage, or another window covers the strip the bar
    /// would occupy.
    @available(iOS 16.0, *)
    private func resolveTarget() -> DecoratedAppSceneViewController? {
        guard AndroidNavBarSetting.isEnabled, let model else { return nil }
        if onboarding?.isPresented == true { return nil }
        if model.presentedScreen != nil || model.isSearching || model.isPickingSplitApp { return nil }
        if model.drag != nil { return nil }
        // A sheet, alert or cover above the desktop owns
        // the screen's bottom too.
        if let root = MainWindow.window?.rootViewController, root.presentedViewController != nil {
            return nil
        }

        let hostView = MultitaskDockManager.shared.windowHostingView
        var core: DecoratedAppSceneViewController?
        var covering: [CGRect] = []
        // Front to back: windows above the core's that
        // would cover its bottom strip veto the bar, so a
        // core window peeking out from under another never
        // wears a bar over the window in front. In split
        // screen neither half covers the other's strip,
        // and the bar rides the core's half.
        for subview in hostView.subviews.reversed() {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController else {
                continue
            }
            if ZCDroidCoreManager.isCoreGuestBundleID(decorated.appSceneVC.bundleId) {
                core = decorated
                break
            }
            if isOnStage(decorated) {
                covering.append(decorated.view.frame)
            }
        }
        guard let core, isOnStage(core) else { return nil }
        // No transform gate (2.0.0.32): a window mid-flight
        // still has a frame the bar can ride, and the
        // display link tracks it; requiring identity hid
        // the bar whenever a scale animation's last frame
        // landed a hair off.
        let strip = bottomStrip(of: core)
        // Only a window that swallows the whole strip
        // vetoes the bar (2.0.0.32): a partial overlap is
        // split screen or a floating window's corner, and
        // the bar drawing over that corner beats no bar.
        if covering.contains(where: { $0.contains(strip) }) { return nil }
        return core
    }

    /// Whether a window is on stage: visible, its guest
    /// launched, not closing, not tucked into a side.
    /// Minimized and PiP windows hide their view, so
    /// visibility covers them. Liveness is the guest's
    /// pid being set, not isAppRunning's getpgid probe
    /// (2.0.0.32): LiveProcess guests run in another
    /// session, where getpgid can fail for a live process
    /// and hid the bar for good. A dead guest's window
    /// is torn down by termination cleanup either way.
    private func isOnStage(_ decorated: DecoratedAppSceneViewController) -> Bool {
        !decorated.view.isHidden
            && decorated.view.alpha > 0.1
            && !decorated.isStashed
            && !decorated.isAppTerminationRequested
            && decorated.appSceneVC.pid > 0
    }

    /// The strip the bar occupies on the core window, in
    /// the host view's coordinates: the window's bottom
    /// `keysHeight` points, resting on the window bar
    /// when that sits at the window's bottom.
    private func bottomStrip(of decorated: DecoratedAppSceneViewController) -> CGRect {
        let frame = decorated.view.frame
        let bottom = frame.maxY - windowBarInset(for: decorated)
        return CGRect(x: frame.minX, y: bottom - AndroidNavBarMetrics.keysHeight,
                      width: frame.width, height: AndroidNavBarMetrics.keysHeight)
    }

    /// How far the bar's bottom rests above the window's
    /// bottom edge: the window bar's height while it sits
    /// there (a floating window with the bottom window
    /// bar on), else nothing. Mirrors the condition
    /// updateVerticalConstraints hides the window bar by.
    private func windowBarInset(for decorated: DecoratedAppSceneViewController) -> CGFloat {
        let bottomWindowBar = LCUtils.appGroupUserDefault.bool(forKey: "LCMultitaskBottomWindowBar")
        guard bottomWindowBar, !decorated.isMaximized, !LCWindowSnapManager.usesPhoneLayout else {
            return 0
        }
        return AndroidNavBarMetrics.windowBarHeight
    }

    /// The bar's frame in the overlay window's
    /// coordinates (the main window's, both full-screen
    /// in the main scene), or nil when the window's
    /// geometry is mid-flight and the bar should wait.
    private func barFrame(for decorated: DecoratedAppSceneViewController) -> CGRect? {
        guard let window = decorated.view.window else { return nil }
        let windowFrame = decorated.view.convert(decorated.view.bounds, to: nil)
        guard windowFrame.width > 0, windowFrame.height > AndroidNavBarMetrics.keysHeight else {
            return nil
        }
        var height = AndroidNavBarMetrics.keysHeight
        // The bar's bottom edge is the screen's: grow by
        // the bottom safe area so the keys clear the Home
        // indicator, as Android's bar pads for its own.
        if abs(windowFrame.maxY - window.bounds.height) < 1 {
            height += window.safeAreaInsets.bottom
        }
        let bottom = windowFrame.maxY - windowBarInset(for: decorated)
        return CGRect(x: windowFrame.minX, y: bottom - height,
                      width: windowFrame.width, height: height)
    }

    /// The radius the bar's bottom corners take: the
    /// window's own while the bar's bottom is the
    /// window's, square while it rests on the window bar.
    private func barCornerRadius(for decorated: DecoratedAppSceneViewController, frame: CGRect) -> CGFloat {
        guard windowBarInset(for: decorated) == 0 else { return 0 }
        return decorated.view.layer.cornerRadius
    }

    /// The resize corner the bar's window lets through,
    /// in window coordinates: the window's bottom-right
    /// grab square while the window floats. A maximized
    /// or split window has no resize corner to spare.
    private func resizeExclusion(for decorated: DecoratedAppSceneViewController, barFrame: CGRect) -> CGRect {
        guard !decorated.isMaximized, decorated.snapSlot == 0 else { return .null }
        let corner = AndroidNavBarMetrics.resizeCorner
        return CGRect(x: barFrame.maxX - corner, y: barFrame.maxY - corner,
                      width: corner, height: corner)
    }

    // MARK: - Keys

    /// 返回: one zcdroid://back to the core window,
    /// debounced here and again in the core, so a tap can
    /// never become two KEYCODE_BACKs — the double-fire
    /// class behind the edge-swipe crash.
    private func backPressed() {
        let now = CACurrentMediaTime()
        guard now - lastBackDispatch >= AndroidNavBarMetrics.backDebounce else { return }
        lastBackDispatch = now
        guard let target = targetWindow, target.appSceneVC.pid > 0 else { return }
        guard coreSupportsBackRoute else {
            LCUtils.zcLog("[ZC] android nav back ignored: core \(ZCDroidCoreManager.shared.coreVersion ?? "?") has no back route (needs 1.0.8)")
            return
        }
        LCUtils.zcLog("[ZC] android nav back -> core")
        target.appSceneVC.openURLScheme("zcdroid://back")
    }

    /// Whether the installed core answers zcdroid://back
    /// (1.0.8+). An older core reads any zcdroid:// link
    /// as a reload, which a running app shrugs off — but
    /// the key should be honestly inert, not noisy.
    private var coreSupportsBackRoute: Bool {
        guard let version = ZCDroidCoreManager.shared.coreVersion else { return false }
        return ZCDroidCoreManager.compareVersions(version, "1.0.8") >= 0
    }

    /// 主页: the Home button's step, onto the desktop.
    private func homePressed() {
        let now = CACurrentMediaTime()
        guard now - lastHomeDispatch >= AndroidNavBarMetrics.keyDebounce else { return }
        lastHomeDispatch = now
        LCUtils.zcLog("[ZC] android nav home")
        model?.goHome()
    }

    /// 最近任务: the multitask dock out, or tucked away
    /// when it is already out — the dock is where every
    /// running window, APK and IPA alike, is switched.
    private func recentsPressed() {
        let now = CACurrentMediaTime()
        guard now - lastRecentsDispatch >= AndroidNavBarMetrics.keyDebounce else { return }
        lastRecentsDispatch = now
        guard #available(iOS 16.0, *) else { return }
        let dock = MultitaskDockManager.shared
        LCUtils.zcLog("[ZC] android nav recents")
        if dock.isVisible && !dock.isDockHidden {
            dock.hideDockToSide()
        } else {
            dock.showDockFromHidden()
        }
    }

    // MARK: - Insets

    /// Re-asserts the bottom inset on the core window
    /// for the switch's current state, whether or not
    /// the bar is on screen right now: the inset follows
    /// the switch, so uncovering the window never shifts
    /// the app's layout under a bar that was already
    /// reserved for.
    private func refreshCoreInsets() {
        guard #available(iOS 16.0, *) else { return }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  ZCDroidCoreManager.isCoreGuestBundleID(decorated.appSceneVC.bundleId) else {
                continue
            }
            decorated.refreshSceneInsets()
        }
    }

    // MARK: - Window plumbing

    private func showWindow() {
        if let window {
            if window.windowScene == nil, let scene = Self.mainScene() {
                window.windowScene = scene
            }
            return
        }
        guard let scene = Self.mainScene() else { return }
        let controller = AndroidNavBarViewController()
        controller.backHandler = { [weak self] in self?.backPressed() }
        controller.homeHandler = { [weak self] in self?.homePressed() }
        controller.recentsHandler = { [weak self] in self?.recentsPressed() }
        let window = AndroidNavBarWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.isHidden = true
        self.barController = controller
        self.window = window
    }

    private static func mainScene() -> UIWindowScene? {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.session.role == .windowApplication else { continue }
            if MainWindow.isMain(windowScene) {
                return windowScene
            }
        }
        return UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication }
    }

    private func startDisplayLink() {
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayTick() {
        updateBar()
    }

    private func observeScenes() {
        let center = NotificationCenter.default
        sceneObservers.append(center.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshSurface() }
        })
    }
}

/// The bar's window: touches claim only the bar itself,
/// minus the resize corner the controller spares;
/// everything else goes on to the windows below, exactly
/// as the Home button's window passes its misses through.
final class AndroidNavBarWindow: UIWindow {
    /// The window's resize grab square, in window
    /// coordinates, let through to the window below.
    var resizeCornerExclusion: CGRect = .null

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !resizeCornerExclusion.isNull, resizeCornerExclusion.contains(point) {
            return nil
        }
        let hit = super.hitTest(point, with: event)
        if hit == self || hit == rootViewController?.view {
            return nil
        }
        return hit
    }

    override var canBecomeKey: Bool { false }
}

/// The bar's root: an empty view carrying the bar,
/// leaving the status bar, orientations and
/// system-gesture deferral to the app below, as the Home
/// button's root does.
final class AndroidNavBarViewController: UIViewController {
    var backHandler: (() -> Void)?
    var homeHandler: (() -> Void)?
    var recentsHandler: (() -> Void)?

    private let bar = AndroidNavBarView()

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        bar.backKey.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        bar.homeKey.addTarget(self, action: #selector(homeTapped), for: .touchUpInside)
        bar.recentsKey.addTarget(self, action: #selector(recentsTapped), for: .touchUpInside)
        view.addSubview(bar)
    }

    func layoutBar(frame: CGRect, cornerRadius: CGFloat) {
        bar.frame = frame
        bar.bottomCornerRadius = cornerRadius
        bar.setNeedsLayout()
    }

    @objc private func backTapped() { backHandler?() }
    @objc private func homeTapped() { homeHandler?() }
    @objc private func recentsTapped() { recentsHandler?() }

    // MARK: - Leaving the screen to the app below

    /// The main window's root view controller (or what it
    /// presents), which decides the status bar and
    /// orientations.
    private var appViewController: UIViewController? {
        guard let ownWindow = viewIfLoaded?.window else { return nil }
        var appWindow: UIWindow?
        for window in ownWindow.windowScene?.windows ?? [] {
            if window == ownWindow || window.isHidden || window.rootViewController == nil {
                continue
            }
            if window.isKeyWindow {
                appWindow = window
                break
            }
            if appWindow == nil && window.windowLevel <= .normal {
                appWindow = window
            }
        }
        var controller = appWindow?.rootViewController
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller == self ? nil : controller
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        appViewController?.supportedInterfaceOrientations ?? .all
    }

    override var childForStatusBarStyle: UIViewController? { appViewController }
    override var childForStatusBarHidden: UIViewController? { appViewController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { appViewController }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { appViewController }
}

/// The bar's face: dark glass with a hairline on top,
/// three keys in equal thirds — triangle, circle,
/// square, the outlines Android's three-button bar has
/// drawn since it had three buttons. The keys' strip is
/// the top 48pt; any height past it is safe-area room
/// the keys stand clear of.
final class AndroidNavBarView: UIView {
    let backKey = AndroidNavKey(glyph: .back, label: "zc.zcdroid.navBack".loc)
    let homeKey = AndroidNavKey(glyph: .home, label: "zc.zcdroid.navHome".loc)
    let recentsKey = AndroidNavKey(glyph: .recents, label: "zc.zcdroid.navRecents".loc)

    /// The radius the bar's bottom corners take, the
    /// window's own while the bar closes the window.
    var bottomCornerRadius: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }

    private let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let hairline = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        addSubview(glass)
        hairline.backgroundColor = UIColor(white: 1, alpha: 0.1)
        hairline.isUserInteractionEnabled = false
        addSubview(hairline)
        addSubview(backKey)
        addSubview(homeKey)
        addSubview(recentsKey)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)
        let third = bounds.width / 3
        let keysHeight = AndroidNavBarMetrics.keysHeight
        backKey.frame = CGRect(x: 0, y: 0, width: third, height: keysHeight)
        homeKey.frame = CGRect(x: third, y: 0, width: third, height: keysHeight)
        recentsKey.frame = CGRect(x: third * 2, y: 0, width: third, height: keysHeight)
        // Bottom corners round with the window's; the top
        // stays square under its hairline.
        let path = UIBezierPath(
            roundedRect: bounds,
            byRoundingCorners: [.bottomLeft, .bottomRight],
            cornerRadii: CGSize(width: bottomCornerRadius, height: bottomCornerRadius)
        )
        let mask = CAShapeLayer()
        mask.path = path.cgPath
        glass.layer.mask = mask
        layer.shadowPath = path.cgPath
    }
}

/// One key: a glyph outline centered in its third, a
/// soft highlight while pressed, a light haptic on the
/// way down. The action fires on touch-up inside, once,
/// as a button's does.
final class AndroidNavKey: UIControl {
    enum Glyph {
        case back, home, recents
    }

    private let glyphLayer = CAShapeLayer()
    private let highlight = UIView()
    private let glyph: Glyph

    init(glyph: Glyph, label: String) {
        self.glyph = glyph
        super.init(frame: .zero)
        highlight.backgroundColor = UIColor(white: 1, alpha: 0.16)
        highlight.layer.cornerRadius = 10
        highlight.alpha = 0
        highlight.isUserInteractionEnabled = false
        addSubview(highlight)
        glyphLayer.strokeColor = UIColor(white: 1, alpha: 0.92).cgColor
        glyphLayer.fillColor = UIColor.clear.cgColor
        glyphLayer.lineWidth = 1.9
        glyphLayer.lineJoin = .round
        glyphLayer.lineCap = .round
        layer.addSublayer(glyphLayer)
        isAccessibilityElement = true
        accessibilityLabel = label
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = bounds.insetBy(dx: 6, dy: 5)
        glyphLayer.frame = bounds
        glyphLayer.path = glyphPath(in: bounds).cgPath
    }

    /// The key's outline, centered: Back's triangle
    /// pointing at the way back, Home's circle, Recents'
    /// rounded square.
    private func glyphPath(in rect: CGRect) -> UIBezierPath {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        switch glyph {
        case .back:
            let path = UIBezierPath()
            path.move(to: CGPoint(x: center.x + 7, y: center.y - 9))
            path.addLine(to: CGPoint(x: center.x + 7, y: center.y + 9))
            path.addLine(to: CGPoint(x: center.x - 8, y: center.y))
            path.close()
            return path
        case .home:
            return UIBezierPath(arcCenter: center, radius: 9,
                                startAngle: 0, endAngle: .pi * 2, clockwise: true)
        case .recents:
            return UIBezierPath(roundedRect: CGRect(x: center.x - 8.5, y: center.y - 8.5,
                                                    width: 17, height: 17),
                                cornerRadius: 3.5)
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            if isHighlighted {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            UIView.animate(withDuration: 0.12, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.highlight.alpha = self.isHighlighted ? 1 : 0
                let scale: CGFloat = self.isHighlighted ? 0.92 : 1
                self.glyphLayer.transform = CATransform3DMakeScale(scale, scale, 1)
            }
        }
    }
}
