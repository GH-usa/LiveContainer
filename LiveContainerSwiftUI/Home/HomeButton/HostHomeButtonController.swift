//
//  HostHomeButtonController.swift
//  LiveContainerSwiftUI
//

import Combine
import SwiftUI
import UIKit

/// The host's floating Home button (2.0.0.10): one button in its
/// own pass-through window, the same construction the guest button
/// uses in TweakLoader — a UIKit control with pan, tap and
/// long-press recognizers in a window nothing else draws in.
///
/// The SwiftUI sites it replaces (2.0.0.6–2.0.0.9) rendered the
/// button inside the desktop's view tree and again inside every
/// presented screen, two sites taking turns for one shared state.
/// On the desktop the button went missing with the switch on and
/// turned up stuck and dead: the sites' stand-down fight and the
/// desktop tree's gesture layers left it rendered but untouchable,
/// or not rendered at all. A dedicated window has no ancestors to
/// lose touches to and no second site to fight: visibility is one
/// decision, made here, from the surface in front.
///
/// Surface rules: the desktop shows it when the Appearance switch
/// is on; presented screens (Settings, an app's settings) always
/// keep it, as SideStore does in its guest; search, onboarding,
/// the split picker and visible guest windows hide it (guests
/// draw their own). The resting place, the area it rests in and
/// the five-second dimming are the guest button's exactly —
/// placement and bottom clearance live in the app group's
/// defaults, shared with every guest process.
@MainActor
final class HostHomeButtonController {
    static let shared = HostHomeButtonController()

    private var window: HostHomeButtonWindow?
    private var buttonController: HostHomeButtonViewController?
    private weak var model: HomeScreenModel?
    private weak var onboarding: OnboardingModel?
    private var dockSubscription: AnyCancellable?
    private var toggleObservation: NSKeyValueObservation?
    private var sceneObservers: [NSObjectProtocol] = []

    private init() {}

    /// Starts the button for the host's main scene. Called once
    /// from the root view; later calls only refresh the surface.
    func start(model: HomeScreenModel, onboarding: OnboardingModel) {
        self.model = model
        self.onboarding = onboarding
        if window == nil {
            installTouchWake()
            observeDock()
            observeToggle()
            observeScenes()
        }
        refreshSurface()
    }

    /// Re-decides whether the button's window shows, from the
    /// surface in front now. Safe to call on every state change;
    /// showing re-reads the shared placement and brightens.
    func refreshSurface() {
        guard let model else { return }
        let shows = surfaceShowsButton(model: model)
        if shows {
            showWindow()
            buttonController?.showButton()
        } else {
            window?.isHidden = true
        }
    }

    /// Checks the button is really there and rebuilds it when
    /// it isn't (2.0.0.52): after a guest froze, a JIT attach
    /// failed, or a window exited through a raced close, the
    /// button could stay gone — a stale dock entry still
    /// claimed a guest window was up, or the button's window
    /// lost its scene in the churn. Returning to the desktop
    /// runs this: dead dock entries are pruned, the surface
    /// is re-decided, and a button window that is missing,
    /// sceneless, or detached from its controller is thrown
    /// away and made again.
    /// Set while a validation runs, so a dock change
    /// the validation itself causes can't re-enter
    /// it (2.0.0.53).
    private var isValidating = false

    func validateAndRestore() {
        guard !isValidating else { return }
        isValidating = true
        defer { isValidating = false }
        if #available(iOS 16.0, *) {
            MultitaskDockManager.shared.pruneDeadWindows()
        }
        refreshSurface()
        guard let model, surfaceShowsButton(model: model) else { return }
        let healthy = window != nil
            && window?.windowScene != nil
            && window?.isHidden == false
            && buttonController?.view.window === window
        if !healthy {
            LCUtils.zcLog("[ZC] recovery: floating button window unhealthy, rebuilding")
            window?.isHidden = true
            window = nil
            buttonController = nil
            showWindow()
            buttonController?.showButton()
        }
    }

    private func surfaceShowsButton(model: HomeScreenModel) -> Bool {
        // Jonny's settled rule (2.0.0.106): Settings /
        // SideStore / SourceBox in a single window always
        // show the button, multitask never does, both
        // independent of the switch. Everything else —
        // other apps, search, desktop, card switcher —
        // follows the switch.
        if onboarding?.isPresented == true {
            return false
        }
        let toggle = LCUtils.appGroupUserDefault.bool(forKey: HomeButtonSetting.key)
        if #available(iOS 16.0, *), MultitaskDockManager.shared.isTaskSwitcherOpen {
            return toggle
        }
        // Multitask window on stage (guest or host
        // Settings/SourceBox): never.
        if #available(iOS 16.0, *), MultitaskDockManager.shared.hasVisibleRunningWindows {
            return false
        }
        // Single-window Settings/SourceBox cover: always.
        // (SideStore single-window draws its own in its
        // guest process, always; multitask SideStore
        // draws none.)
        if let screen = model.presentedScreen, screen.hostWindowUUID != nil {
            return true
        }
        return toggle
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
        let controller = HostHomeButtonViewController()
        controller.pressHandler = { [weak self] in
            self?.model?.goHome()
        }
        controller.doublePressHandler = {
            if #available(iOS 16.0, *) {
                _ = MultitaskDockManager.shared.openTaskSwitcher()
            }
        }
        controller.longPressHandler = { [weak self] in
            // Land on the desktop first, then close the windows
            // behind it: terminating guests while one still
            // covers the screen flashes SpringBoard.
            self?.model?.goHome()
            if #available(iOS 16.0, *) {
                MultitaskDockManager.shared.closeAllWindows()
            }
        }
        let window = HostHomeButtonWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        window.rootViewController = controller
        window.isHidden = false
        self.buttonController = controller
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

    // MARK: - Watching the surface

    private func observeDock() {
        guard #available(iOS 16.0, *) else { return }
        dockSubscription = MultitaskDockManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // objectWillChange fires before the change lands,
                // and minimize animates; re-decide now and once
                // the windows have settled. Validation also
                // rebuilds a button window the churn broke
                // (2.0.0.52).
                self?.validateAndRestore()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    self?.validateAndRestore()
                }
            }
    }

    private func observeToggle() {
        toggleObservation = LCUtils.appGroupUserDefault.observe(
            \.lcShowHomeButtonInApps, options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor in self?.refreshSurface() }
        }
    }

    private func observeScenes() {
        let center = NotificationCenter.default
        sceneObservers.append(center.addObserver(
            forName: UIScene.didActivateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.validateAndRestore() }
        })
    }

    // MARK: - Touch wake

    /// A touch anywhere brings the dimmed button back, as in
    /// guests: the button's window passes touches through, so
    /// they are watched where the app receives them.
    private func installTouchWake() {
        struct Once { static var done = false }
        guard !Once.done else { return }
        Once.done = true
        guard let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let replacement = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.zcHostHomeButtonSendEvent(_:))) else {
            return
        }
        method_exchangeImplementations(original, replacement)
    }

    fileprivate func screenTouched() {
        guard window?.isHidden == false else { return }
        buttonController?.showButton()
    }

    /// The button's frame in its window's coordinates while it
    /// shows, so edge back can leave the button's ground to the
    /// button. Nil while the button's window is hidden or the
    /// button has dimmed itself away.
    var visibleButtonFrame: CGRect? {
        guard window?.isHidden == false else { return nil }
        return buttonController?.buttonFrameInWindow
    }
}

extension UIApplication {
    @objc func zcHostHomeButtonSendEvent(_ event: UIEvent) {
        zcHostHomeButtonSendEvent(event)
        guard event.type == .touches,
              event.allTouches?.contains(where: { $0.phase == .began }) == true else {
            return
        }
        Task { @MainActor in
            HostHomeButtonController.shared.screenTouched()
        }
    }
}

extension UserDefaults {
    /// KVO face of the floating-button switch, so the host button
    /// follows Settings' toggle the moment it flips.
    @objc dynamic var lcShowHomeButtonInApps: Bool {
        bool(forKey: HomeButtonSetting.key)
    }
}

/// The button's window: touches that land on nothing but the
/// window or its root view go on to the windows below.
final class HostHomeButtonWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit == self || hit == rootViewController?.view {
            return nil
        }
        return hit
    }

    override var canBecomeKey: Bool { false }
}

/// The button itself and its gestures, ported from the guest
/// button's view controller (TweakLoader) with the same
/// parameters: 6pt edge margin, five-second dimming, 0.12s
/// fling carry, 0.45s spring at 0.78 damping.
final class HostHomeButtonViewController: UIViewController {
    var pressHandler: (() -> Void)?
    var doublePressHandler: (() -> Void)?
    var longPressHandler: (() -> Void)?
    private var pendingPressWork: DispatchWorkItem?

    private let button = HostHomeButtonView()
    private var isDragging = false
    private var suppressNextPress = false
    private var dragOffset = CGPoint.zero
    private var dimmingGeneration: UInt = 0

    private static let edgeMargin: CGFloat = 6
    private static let hideDelay: TimeInterval = 5
    private static let flingCarry: CGFloat = 0.12

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .clear
        self.view = view
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        button.addTarget(self, action: #selector(buttonTouchedDown), for: .touchDown)
        button.addTarget(self, action: #selector(buttonPressed), for: .touchUpInside)
        button.addTarget(self, action: #selector(buttonLetGo), for: [.touchUpOutside, .touchCancel])
        button.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(buttonDragged(_:))))
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(buttonLongPressed(_:)))
        longPress.minimumPressDuration = 0.5
        button.addGestureRecognizer(longPress)
        view.addSubview(button)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A guest may have moved the button while covered; the
        // shared placement wins on every appearance.
        HomeFloatingButtonState.shared.reloadPlacement()
        view.setNeedsLayout()
        dimSoon()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !isDragging {
            button.center = HomeFloatingButtonState.shared.restingCenter(in: restingArea)
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }, completion: { _ in
            self.view.setNeedsLayout()
        })
    }

    /// The one resting area every surface computes: the button's
    /// reach inset on the sides, from the safe-area top, stopping
    /// the host-published clearance short of the bottom.
    private var restingArea: CGRect {
        let inset = HostHomeButtonView.diameter / 2 + Self.edgeMargin
        let safe = view.safeAreaInsets
        let size = view.bounds.size
        let top = safe.top + inset
        let bottom = size.height - HomeFloatingButtonState.publishedBottomClearance(safeBottom: safe.bottom)
        let area = CGRect(x: inset, y: top,
                          width: max(size.width - inset * 2, 0),
                          height: max(bottom - top, 0))
        if area.isNull || area.isEmpty {
            return CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        }
        return area
    }

    // MARK: - Touches

    @objc private func buttonTouchedDown() {
        brighten()
    }

    @objc private func buttonLetGo() {
        dimSoon()
    }

    @objc private func buttonLongPressed(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        pendingPressWork?.cancel(); pendingPressWork = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        longPressHandler?()
    }

    @objc private func buttonPressed() {
        // A drag that ends on the button must not also count as
        // a press: the pan's end sets this, the press swallows it.
        if suppressNextPress {
            suppressNextPress = false
            dimSoon()
            return
        }
        dimSoon()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // Double tap opens the card switcher (2.0.0.106),
        // as the dock home button's does; a single tap
        // waits the same 0.3s window to tell them apart.
        if let pending = pendingPressWork {
            pending.cancel(); pendingPressWork = nil
            doublePressHandler?()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingPressWork = nil
            self?.pressHandler?()
        }
        pendingPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    @objc private func buttonDragged(_ pan: UIPanGestureRecognizer) {
        let finger = pan.location(in: view)
        switch pan.state {
        case .began:
            isDragging = true
            dragOffset = CGPoint(x: button.center.x - finger.x, y: button.center.y - finger.y)
            brighten()
        case .changed:
            let radius = HostHomeButtonView.diameter / 2
            let bounds = view.bounds.insetBy(dx: radius, dy: radius)
            let x = finger.x + dragOffset.x
            let y = finger.y + dragOffset.y
            button.center = CGPoint(x: min(max(x, bounds.minX), bounds.maxX),
                                    y: min(max(y, bounds.minY), bounds.maxY))
        case .ended, .cancelled, .failed:
            isDragging = false
            suppressNextPress = true
            let velocity = pan.velocity(in: view)
            let heading = CGPoint(x: button.center.x + velocity.x * Self.flingCarry,
                                  y: button.center.y + velocity.y * Self.flingCarry)
            let area = restingArea
            let state = HomeFloatingButtonState.shared
            state.settle(near: heading, in: area)
            let target = state.restingCenter(in: area)
            UIView.animate(withDuration: 0.45, delay: 0,
                           usingSpringWithDamping: 0.78, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.button.center = target
            }
            dimSoon()
        default:
            break
        }
    }

    // MARK: - Dimming

    private func brighten() {
        dimmingGeneration += 1
        UIView.animate(withDuration: 0.15, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.button.alpha = 1
        }
    }

    private func dimSoon() {
        dimmingGeneration += 1
        let generation = dimmingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay) { [weak self] in
            guard let self, dimmingGeneration == generation, !isDragging, !button.isTracking else { return }
            UIView.animate(withDuration: 0.3, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.button.alpha = 0
            } completion: { _ in
                if self.dimmingGeneration == generation {
                    self.button.isHidden = true
                }
            }
        }
    }

    /// Brings the button back after it hid itself and restarts
    /// its countdown. Called on any screen touch and whenever
    /// the surface shows the button again.
    func showButton() {
        HomeFloatingButtonState.shared.reloadPlacement()
        view.setNeedsLayout()
        button.isHidden = false
        brighten()
        dimSoon()
    }

    /// The button's frame in window coordinates while it is on
    /// screen, for edge back's touch exclusion.
    var buttonFrameInWindow: CGRect? {
        guard !button.isHidden, button.window != nil else { return nil }
        return button.convert(button.bounds, to: nil)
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

/// The button's face: dark glass with AssistiveTouch's rings,
/// shrinking a little while pressed — the guest button's view
/// (52pt, rings 40/32/24 at 0.12/0.22/0.92 white, 0.32 tint,
/// 0.22 rim, 0.9 pressed scale).
final class HostHomeButtonView: UIControl {
    static let diameter: CGFloat = 52

    private let face = UIView()
    private static let rings: [(size: CGFloat, alpha: CGFloat)] = [(40, 0.12), (32, 0.22), (24, 0.92)]
    private static let tintAlpha: CGFloat = 0.32
    private static let rimAlpha: CGFloat = 0.22
    private static let pressedScale: CGFloat = 0.9

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: frame.origin.x, y: frame.origin.y,
                                 width: Self.diameter, height: Self.diameter))
        face.frame = bounds
        face.isUserInteractionEnabled = false
        addSubview(face)
        addGlass()
        addRings()
        isAccessibilityElement = true
        accessibilityLabel = "zc.home.homeButton".loc
        accessibilityHint = "zc.home.homeButtonHint".loc
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func addGlass() {
        var effect: UIVisualEffect?
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            let glass = UIGlassEffect(style: .regular)
            glass.tintColor = UIColor(white: 0, alpha: Self.tintAlpha)
            effect = glass
        }
        let glassView = UIVisualEffectView(effect: effect)
        glassView.frame = face.bounds
        glassView.isUserInteractionEnabled = false
        if effect != nil {
            if #available(iOS 26.0, *) {
                glassView.cornerConfiguration = .capsule()
            }
        } else {
            glassView.effect = UIBlurEffect(style: .systemThinMaterialDark)
            glassView.layer.cornerRadius = Self.diameter / 2
            glassView.clipsToBounds = true
            glassView.layer.borderWidth = 1
            glassView.layer.borderColor = UIColor(white: 1, alpha: Self.rimAlpha).cgColor
            let tint = UIView(frame: glassView.contentView.bounds)
            tint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            tint.backgroundColor = UIColor(white: 0, alpha: Self.tintAlpha)
            glassView.contentView.addSubview(tint)
            face.layer.shadowColor = UIColor.black.cgColor
            face.layer.shadowOpacity = 0.2
            face.layer.shadowRadius = 8
            face.layer.shadowOffset = CGSize(width: 0, height: 2)
            face.layer.shadowPath = UIBezierPath(ovalIn: face.bounds).cgPath
        }
        face.addSubview(glassView)
    }

    private func addRings() {
        let middle = CGPoint(x: Self.diameter / 2, y: Self.diameter / 2)
        for ring in Self.rings {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: ring.size, height: ring.size))
            view.center = middle
            view.backgroundColor = UIColor(white: 1, alpha: ring.alpha)
            view.layer.cornerRadius = ring.size / 2
            view.isUserInteractionEnabled = false
            face.addSubview(view)
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let scale = isHighlighted ? Self.pressedScale : 1
            UIView.animate(withDuration: 0.15, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.face.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }
}
