//
//  HostEdgeBackController.swift
//  LiveContainerSwiftUI
//

import UIKit

/// The 屏幕边缘返回 switch (Settings > General). It lives in the app
/// group's defaults, where the guest side can read the same key, and
/// defaults on. Every decision reads it fresh, so flipping the switch
/// takes effect on the very next swipe, with no restart and no
/// recognizers to add or remove.
enum EdgeBackSetting {
    static let key = "zc.edgeBack.enabled"

    static var isEnabled: Bool {
        (LCUtils.appGroupUserDefault.object(forKey: key) as? Bool) ?? true
    }
}

/// Screen-edge swipe back for the host's own surfaces (P1):
/// swiping in from either edge goes back one step — a pushed page
/// pops, a sheet at its root dismisses, Settings at its root closes
/// to the desktop, and on the desktop itself the Home button's
/// `goHome()` chain steps back (folder, search, edit mode, first
/// page). Guest surfaces are untouched: guest touches bypass the
/// host, and while a guest window is on stage this controller
/// claims nothing.
///
/// The mechanism follows the one MiYou's edge back proved out,
/// with its rough edges filed off:
///
/// - A dedicated pass-through window at `.alert + 1`, cloned from
///   the floating Home button's window. The recognizers never sit
///   on the key window: the multitask dock deletes the key
///   window's edge recognizers when it collapses.
/// - The window's hit test claims a touch only inside the system
///   edge zone (~20pt) and only when the surface in front has a
///   discrete back step to take. When a navigation stack in front
///   can pop, the touch passes through untouched: the left edge
///   keeps the system's own interactive pop, and the right edge
///   meets a mirror recognizer installed on that navigation
///   controller's view, wired to the controller's own transition
///   handler with its horizontal translation and velocity negated,
///   so UIKit scrubs the pop and its own completion decides.
/// - Discrete steps commit at the gesture's end when the inward
///   travel passes 15pt and stays horizontal-dominant. Dragging
///   back under the threshold cancels, as does lifting early.
/// - Exactly one action per commit, chosen conditionally: pop if
///   the stack can pop, else dismiss if a sheet is up, else the
///   surface's root step. Never pop and dismiss together.
/// - Anything doubtful — onboarding up, a guest on stage, an
///   alert, a transition in flight, a sheet that refuses
///   interactive dismissal, an icon mid-drag — claims nothing and
///   does nothing. Fail closed.
///
/// The floating Home button keeps its touches: the hit test and
/// both delegates refuse any touch that starts on the button.
@MainActor
final class HostEdgeBackController: NSObject {
    static let shared = HostEdgeBackController()

    private var window: HostEdgeBackWindow?
    private weak var model: HomeScreenModel?
    private weak var onboarding: OnboardingModel?
    private var sceneObservers: [NSObjectProtocol] = []

    /// Inward travel that commits a discrete back step.
    private static let commitDistance: CGFloat = 15
    /// The navigation controller's own interactive-pop handler,
    /// the same target the system pop recognizer drives.
    private static let transitionHandler = Selector(("handleNavigationTransition:"))

    private override init() {
        super.init()
    }

    /// Starts edge back for the host's main scene. Called once
    /// from the root view; later calls only refresh the surface.
    func start(model: HomeScreenModel, onboarding: OnboardingModel) {
        self.model = model
        self.onboarding = onboarding
        if window == nil {
            observeScenes()
        }
        refreshSurface()
    }

    /// Re-attaches the window if its scene went away and makes
    /// sure every host navigation controller carries its mirror
    /// recognizer. Safe to call on every state change; the hit
    /// test re-decides the surface for each touch regardless.
    func refreshSurface() {
        showWindow()
        installMirrors()
    }

    private func showWindow() {
        if let window {
            if window.windowScene == nil, let scene = Self.mainScene() {
                window.windowScene = scene
            }
            window.isHidden = false
            return
        }
        guard let scene = Self.mainScene() else { return }
        let controller = HostEdgeBackViewController()
        let window = HostEdgeBackWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
        controller.installRecognizers(delegate: self, target: self, action: #selector(edgePanned(_:)))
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

    private func observeScenes() {
        let center = NotificationCenter.default
        sceneObservers.append(center.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshSurface() }
        })
    }

    // MARK: - The surface in front

    /// What one committed edge swipe does on the surface in front.
    private enum Surface {
        /// Nothing: the touch belongs to whatever is below —
        /// the system's pop, a mirror pop, a guest, an alert.
        case passthrough
        /// The desktop: one `goHome()` step.
        case desktop
        /// Settings or an app's settings at its root: close it,
        /// which is the first step of `goHome()` too.
        case closePresentedScreen
        /// A sheet at its root: dismiss it.
        case dismiss(UIViewController)
        /// A stack that can pop but whose interactive pop is
        /// disabled: pop it discretely.
        case pop(UINavigationController)
    }

    /// Decides the surface from the state in front right now.
    /// Called by the hit test for every touch and again at commit
    /// time, so the action always matches the surface the finger
    /// ends on. `edge` is the edge the touch starts on: the
    /// discrete fallback for a poppable stack is right-edge
    /// only, since the left edge always belongs to the system's
    /// own pop.
    private func resolveSurface(edge: UIRectEdge) -> Surface {
        guard EdgeBackSetting.isEnabled, let model else { return .passthrough }
        if onboarding?.isPresented == true { return .passthrough }
        // A guest on stage owns its edges; the guest side handles
        // its own back, and the dock's recall recognizers keep
        // theirs.
        if #available(iOS 16.0, *), MultitaskDockManager.shared.hasVisibleWindows {
            return .passthrough
        }
        // An icon mid-drag is crossing the edges on purpose.
        if model.drag != nil { return .passthrough }
        guard let root = MainWindow.window?.rootViewController else { return .passthrough }

        var top = root
        var presented: [UIViewController] = []
        while let next = top.presentedViewController, !next.isBeingDismissed {
            presented.append(next)
            top = next
        }

        guard let topmost = presented.last else {
            // Nothing presented. A presented screen whose cover is
            // still in flight is not the desktop yet.
            return model.presentedScreen == nil ? .desktop : .passthrough
        }

        if topmost is UIAlertController { return .passthrough }
        if topmost.isBeingPresented || topmost.isBeingDismissed || topmost.transitionCoordinator != nil {
            return .passthrough
        }

        // The cover Settings and app settings arrive in is the one
        // presentation the model owns; anything above it is a sheet.
        let isPresentedScreenCover = presented.count == 1 && model.presentedScreen != nil

        if let nav = Self.poppableNavigationController(in: topmost) {
            installMirrorIfNeeded(on: nav)
            if nav.transitionCoordinator != nil { return .passthrough }
            if nav.viewControllers.count > 1 {
                // The stack can pop: hands off. The left edge is
                // the system's pop; the right edge is the mirror's
                // scrub. A disabled interactive pop leaves the
                // step to the discrete recognizer on both edges,
                // and so does a mirror that couldn't be built —
                // on the right edge only, so the system's pop
                // keeps the left (2.0.0.31).
                if nav.interactivePopGestureRecognizer?.isEnabled != true {
                    return .pop(nav)
                }
                if edge == .right && !Self.hasMirror(on: nav) {
                    return .pop(nav)
                }
                return .passthrough
            }
        }

        if isPresentedScreenCover { return .closePresentedScreen }
        if topmost.isModalInPresentation { return .passthrough }
        return .dismiss(topmost)
    }

    /// The navigation controller an edge swipe would pop inside
    /// `controller`: one that can pop if any can (the detail
    /// column on iPad), otherwise the first found.
    private static func poppableNavigationController(in controller: UIViewController) -> UINavigationController? {
        let navs = navigationControllers(in: controller)
        return navs.first { $0.viewControllers.count > 1 } ?? navs.first
    }

    private static func navigationControllers(in controller: UIViewController) -> [UINavigationController] {
        var found: [UINavigationController] = []
        var queue = [controller]
        while let current = queue.popLast() {
            if let nav = current as? UINavigationController {
                found.append(nav)
            }
            queue.append(contentsOf: current.children)
        }
        return found
    }

    // MARK: - Discrete steps

    /// Whether the edge window claims a touch starting at `point`
    /// (window coordinates): inside the edge zone, off the Home
    /// button, and on a surface with a discrete step to take.
    fileprivate func shouldClaimEdgeTouch(at point: CGPoint) -> Bool {
        guard EdgeBackSetting.isEnabled else { return false }
        if Self.homeButtonFrame()?.contains(point) == true { return false }
        let width = MainWindow.window?.bounds.width ?? 0
        let edge: UIRectEdge = point.x > width / 2 ? .right : .left
        switch resolveSurface(edge: edge) {
        case .passthrough:
            return false
        case .desktop, .closePresentedScreen, .dismiss, .pop:
            return true
        }
    }

    @objc private func edgePanned(_ recognizer: UIScreenEdgePanGestureRecognizer) {
        guard recognizer.state == .ended, EdgeBackSetting.isEnabled else { return }
        let translation = recognizer.translation(in: recognizer.view)
        let edge: UIRectEdge = recognizer.edges.contains(.right) ? .right : .left
        let inward = edge == .left ? translation.x : -translation.x
        // 15pt inward and horizontal-dominant: an edge-start
        // page swipe commits, a pull down or a drift does not.
        guard inward > Self.commitDistance, abs(translation.x) > abs(translation.y) else { return }
        let surface = resolveSurface(edge: edge)
        // One line per committed trigger (2.0.0.31), so a
        // device test can tell the edges apart — the left
        // edge's native pop masks failures the right edge
        // and root-level steps would expose.
        let surfaceLabel: String
        switch surface {
        case .passthrough: surfaceLabel = "passthrough"
        case .desktop: surfaceLabel = "desktop"
        case .closePresentedScreen: surfaceLabel = "closeScreen"
        case .dismiss: surfaceLabel = "dismiss"
        case .pop: surfaceLabel = "pop"
        }
        LCUtils.zcLog("[ZC] edge-back host \(edge == .left ? "left" : "right") commit surface=\(surfaceLabel)")
        switch surface {
        case .passthrough:
            break
        case .desktop, .closePresentedScreen:
            model?.goHome()
        case .dismiss(let controller):
            controller.dismiss(animated: true)
        case .pop(let nav):
            nav.popViewController(animated: true)
        }
    }

    // MARK: - Mirror pop

    /// Installs the right-edge mirror on every navigation
    /// controller in the main window's tree that lacks one.
    /// Sheets bring their stacks with them, so this runs on
    /// surface refreshes and again from the hit test's surface
    /// decision, which is the first moment a new sheet's edge is
    /// touched.
    private func installMirrors() {
        guard let root = MainWindow.window?.rootViewController else { return }
        var queue = [root]
        while let current = queue.popLast() {
            if let nav = current as? UINavigationController {
                installMirrorIfNeeded(on: nav)
            }
            queue.append(contentsOf: current.children)
            if let presented = current.presentedViewController {
                queue.append(presented)
            }
        }
    }

    /// Whether `nav` carries a working mirror recognizer.
    private static func hasMirror(on nav: UINavigationController) -> Bool {
        objc_getAssociatedObject(nav, &hostEdgeBackMirrorKey) != nil
    }

    /// The interactive pop's own target/action pairs, read from
    /// its private target list — the same pairs the guest side
    /// copies (2.0.0.31). Targeting the navigation controller's
    /// `handleNavigationTransition:` directly left the right
    /// edge dead on device: the handler only drives the
    /// transition for its own recognizer's targets, so the
    /// mirror must fire the transition object itself. Pairs
    /// whose receiver no longer answers are dropped.
    private static func popTargets(of nav: UINavigationController) -> [(AnyObject, Selector)] {
        guard let pop = nav.interactivePopGestureRecognizer,
              let targets = pop.value(forKey: "_targets") as? [AnyObject] else {
            return []
        }
        var pairs: [(AnyObject, Selector)] = []
        for target in targets {
            guard let targetIvar = class_getInstanceVariable(type(of: target), "_target"),
                  let actionIvar = class_getInstanceVariable(type(of: target), "_action") else {
                continue
            }
            let receiver = object_getIvar(target, targetIvar) as AnyObject?
            let actionBits = object_getIvar(target, actionIvar)
            guard let receiver, let actionBits else { continue }
            let action = unsafeBitCast(actionBits, to: Selector.self)
            if receiver.responds(to: action) {
                pairs.append((receiver, action))
            }
        }
        return pairs
    }

    private func installMirrorIfNeeded(on nav: UINavigationController) {
        guard nav.viewIfLoaded != nil, !Self.hasMirror(on: nav) else {
            return
        }
        let pairs = Self.popTargets(of: nav)
        guard let first = pairs.first else { return }
        let mirror = MirrorEdgePanGestureRecognizer(target: first.0, action: first.1)
        for pair in pairs.dropFirst() {
            mirror.addTarget(pair.0, action: pair.1)
        }
        mirror.edges = .right
        mirror.delegate = self
        mirror.name = "zc.edgeBack.mirror"
        nav.view.addGestureRecognizer(mirror)
        objc_setAssociatedObject(nav, &hostEdgeBackMirrorKey, mirror, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// The navigation controller a mirror recognizer sits on,
    /// found up its view's responder chain.
    private static func navigationController(for recognizer: UIGestureRecognizer) -> UINavigationController? {
        var responder: UIResponder? = recognizer.view
        while let current = responder {
            if let nav = current as? UINavigationController {
                return nav
            }
            responder = current.next
        }
        return nil
    }

    // MARK: - The Home button's ground

    /// The floating Home button's frame in window coordinates
    /// while it shows, padded a little for the finger. The edge
    /// window and the button's window are both full-screen in the
    /// main scene, so the coordinates line up.
    private static func homeButtonFrame() -> CGRect? {
        HostHomeButtonController.shared.visibleButtonFrame?.insetBy(dx: -4, dy: -4)
    }
}

/// The mirror's association key, one per navigation controller.
private var hostEdgeBackMirrorKey: UInt8 = 0

extension HostEdgeBackController: UIGestureRecognizerDelegate {
    nonisolated func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        MainActor.assumeIsolated {
            guard EdgeBackSetting.isEnabled else { return false }
            guard recognizer.name == "zc.edgeBack.mirror" else { return true }
            // Onboarding runs its own flow; its stack is not ours
            // to pop.
            guard onboarding?.isPresented != true else { return false }
            // The mirror scrubs only a stack that can pop, with
            // its interactive pop alive and no transition already
            // running. At the root the discrete recognizer owns
            // the step instead.
            guard let nav = Self.navigationController(for: recognizer),
                  nav.viewControllers.count > 1,
                  nav.transitionCoordinator == nil,
                  nav.interactivePopGestureRecognizer?.isEnabled == true else {
                return false
            }
            return true
        }
    }

    nonisolated func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            guard EdgeBackSetting.isEnabled else { return false }
            if let frame = Self.homeButtonFrame(), frame.contains(touch.location(in: nil)) {
                return false
            }
            return true
        }
    }
}

/// A right-edge pan that reports its horizontal travel negated,
/// so the navigation controller's transition handler — written
/// for the left edge's inward-positive travel — scrubs a mirror
/// pop from the right edge and decides finish or cancel itself.
final class MirrorEdgePanGestureRecognizer: UIScreenEdgePanGestureRecognizer {
    override func translation(in view: UIView?) -> CGPoint {
        var translation = super.translation(in: view)
        translation.x = -translation.x
        return translation
    }

    override func velocity(in view: UIView?) -> CGPoint {
        var velocity = super.velocity(in: view)
        velocity.x = -velocity.x
        return velocity
    }
}

/// The edge window: touches claim only the edge zones the
/// controller says have a discrete step; everything else goes on
/// to the windows below, exactly as the Home button's window
/// passes its misses through.
final class HostEdgeBackWindow: UIWindow {
    /// The system edge zone the hit test claims, matching
    /// `UIScreenEdgePanGestureRecognizer`'s own reach.
    private static let edgeWidth: CGFloat = 20

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let rootView = rootViewController?.view else { return nil }
        let width = bounds.width
        guard point.x <= Self.edgeWidth || point.x >= width - Self.edgeWidth else {
            return nil
        }
        let claims = MainActor.assumeIsolated {
            HostEdgeBackController.shared.shouldClaimEdgeTouch(at: point)
        }
        return claims ? rootView : nil
    }

    override var canBecomeKey: Bool { false }
}

/// The edge window's root: an empty view carrying the two
/// discrete recognizers, leaving the status bar, orientations
/// and system-gesture deferral to the app below, as the Home
/// button's root does.
final class HostEdgeBackViewController: UIViewController {
    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        self.view = view
    }

    func installRecognizers(delegate: UIGestureRecognizerDelegate, target: Any, action: Selector) {
        for edges in [UIRectEdge.left, UIRectEdge.right] {
            let recognizer = UIScreenEdgePanGestureRecognizer(target: target, action: action)
            recognizer.edges = edges
            recognizer.delegate = delegate
            recognizer.name = edges == .left ? "zc.edgeBack.left" : "zc.edgeBack.right"
            view.addGestureRecognizer(recognizer)
        }
    }

    // MARK: - Leaving the screen to the app below

    /// The main window's root view controller (or what it
    /// presents), which decides the status bar and orientations.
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
