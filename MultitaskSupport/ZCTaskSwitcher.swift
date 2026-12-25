//
//  ZCTaskSwitcher.swift
//  MultitaskSupport
//
//  The card switcher the dock's home button opens on a double tap, as
//  iOS's does: the running apps' windows become cards in a deck, a swipe
//  moves through them, a swipe up on a card closes its app, and a tap on
//  a card brings its app forward. The cards are the windows themselves,
//  borrowed where they stand: a window view never leaves the host view it
//  lives in, it is only scaled and moved by its center and transform, and
//  everything borrowed is saved first and put back in order — properties,
//  then stacking, then focus — when the switcher closes. That is the
//  discipline the LCFloatingMenu study found in a switcher whose cards
//  are live views, and the one zContainer's earlier switchers lacked when
//  they moved views between hierarchies and crashed. The layout numbers
//  live in ZCSwitcherGeometry; this file is the borrowing, the gestures
//  and the springs.
//

import UIKit

/// One borrowed window: what it looked like before the switcher took it,
/// and where its card is now.
private final class ZCSwitcherPlacement {
    let appUUID: String
    let appName: String
    let appInfo: LCAppInfo?
    /// Nil for a host window's card (Settings,
    /// 2.0.0.113): its view is a still of the overlay
    /// screen, not a borrowed guest window.
    let decoratedVC: DecoratedAppSceneViewController?
    let view: UIView
    /// Whether this card is a host window's still.
    let isHostWindow: Bool
    /// A host window's own icon, for its title.
    let hostIcon: UIImage?
    /// The window's identity, so a card can never close or switch to a
    /// different window that took its place.
    let token: ObjectIdentifier

    // What the window was before it was borrowed.
    var savedHidden = false
    var savedAlpha: CGFloat = 1
    var savedCenter = CGPoint.zero
    var savedTransform = CGAffineTransform.identity
    var savedClipsToBounds = false
    var savedCornerRadius: CGFloat = 0
    var savedCornerCurve: CALayerCornerCurve = .circular
    var savedMaskedCorners: CACornerMask = []
    var savedShadowOpacity: Float = 0
    var savedBackgroundColor: UIColor?
    var savedIsOpaque = false
    var savedSceneBackgroundColor: UIColor?
    var savedSceneIsOpaque = false
    var savedInteraction = true
    var savedAccessibilityHidden = false
    var savedSceneMasksToBounds = false
    var savedSceneCornerRadius: CGFloat = 0
    var savedSceneMaskedCorners: CACornerMask = []
    /// The hit-testing each layer allowed before the switcher silenced
    /// it: the window's own layer and every remote-scene layer under it,
    /// put back when the window is returned.
    var savedLayerHitTesting = NSMapTable<CALayer, NSNumber>.weakToStrongObjects()
    /// The window's decorations the switcher hid (its controls capsule,
    /// resize handle, border and the like), with the hidden state each
    /// had, to put back as they were.
    var decorations: [(view: UIView, wasHidden: Bool)] = []

    /// The card's shadow, a view of its own under the window, so the
    /// window's own shadow can rest while it is borrowed.
    var shadowView: UIView?
    /// The card's opaque backing, between its shadow and its window:
    /// a guest scene can be transparent where the app draws nothing
    /// (glass, a clear root), and without a solid back the card
    /// behind showed through it, text over text (2.0.0.114).
    var backingView: UIView?
    /// The shadow path's width as last built, so the path is rebuilt
    /// only when the card's size has really changed, not every frame
    /// of a scroll.
    var shadowPathWidth: CGFloat = 0
    /// A still of the card taken as the app resigns active, held over
    /// the card while its scene reconnects on the way back, so the
    /// card never shows black.
    var snapshotView: UIView?
    /// How many remote-scene layers the card's window held at the
    /// last count: a rise on the way back from the background means
    /// the scene reconnected, and its new layers need silencing.
    var lastRemoteLayerCount = 0
    /// The card's title in the overlay: its app's icon and name. The
    /// name sits in a clipping view at its full width, so the scroll
    /// only moves the clip and never makes the label lay its text out
    /// again.
    var titleIconView: UIImageView?
    var titleClipView: UIView?
    var titleLabel: UILabel?
    /// The name's width at the title's font, measured once.
    var titleNameWidth: CGFloat = 0
    /// The card's place in the deck, oldest first: the most recent app
    /// holds the highest index, at the deck's right, as iOS orders its
    /// switcher, so a swipe right walks back through the older apps
    /// stacked on the left.
    var index = 0
    /// The card's preview rect on screen as last laid out.
    var previewRect = CGRect.zero
    /// How far the card is pulled from its place by a drag, after the
    /// downward resistance.
    var dragOffsetY: CGFloat = 0
    /// The drag's travel when it was grabbed, for the close projection.
    var dragStartOffset: CGFloat = 0
    /// The spring bringing the card back from a drag, while it runs.
    var reboundAnimator: UIViewPropertyAnimator?
    /// Whether the card is on its way out after a closing swipe.
    var isClosing = false

    init(app: DockAppModel, decoratedVC: DecoratedAppSceneViewController?, view: UIView) {
        appUUID = app.appUUID
        appName = app.appName
        appInfo = app.appInfo
        self.decoratedVC = decoratedVC
        self.view = view
        isHostWindow = app.isHostWindow
        hostIcon = app.hostIcon
        token = ObjectIdentifier(view)
    }

    /// Whether this placement still names the window it borrowed.
    var isStillValid: Bool {
        guard view.superview != nil, ObjectIdentifier(view) == token else {
            return false
        }
        if isHostWindow {
            return true
        }
        return (view._viewDelegate() as? DecoratedAppSceneViewController) === decoratedVC
    }

    /// Whether the dock still holds this card's entry: a guest's
    /// entry must still point at the borrowed view; a host
    /// window's entry has no view, its identity is the entry.
    func isStillInDock(_ dockManager: MultitaskDockManager?) -> Bool {
        dockManager?.apps.contains {
            $0.appUUID == appUUID && (isHostWindow ? $0.isHostWindow : $0.view === view)
        } == true
    }
}

/// The switcher: presents the deck over the windows' host view, borrows
/// the windows into cards, and gives them back untouched.
@available(iOS 16.0, *)
final class ZCTaskSwitcherController: NSObject {
    /// The dock manager the switcher reads its windows from and switches
    /// through.
    weak var dockManager: MultitaskDockManager?

    /// Whether the switcher is up.
    private(set) var isOpen = false

    private var placements: [ZCSwitcherPlacement] = []
    private var layout: ZCSwitcherLayout?
    private var backdrop: UIVisualEffectView?
    private var overlay: UIView?
    private var scrollView: UIScrollView?
    private var titleContainer: UIView?
    private var presentedBounds = CGRect.zero
    private var originalSubviewOrder: [UIView] = []
    private var savedFirstResponder: UIResponder?
    private var startPage = 0
    private var isTransitioning = false
    private var watchdog: Timer?
    /// Whether the app went to the background with the deck up, and the
    /// page it was on, so the deck comes back as it was left.
    private var backgroundedWhileOpen = false
    private var savedPageFloat: CGFloat = 0
    /// The foreground recovery after a return from the background:
    /// scenes reconnect their remote layers over some moments, and
    /// until they have — or the recovery's cap passes — the deck
    /// waits under its stills and nothing is torn down or restored.
    /// A scene whose layers are still missing is reconnecting, not
    /// gone: treating it as gone restored the front window full
    /// screen over a black flash.
    private var foregroundRecoveryUntil: Date?
    private var recoveryTimer: Timer?
    private var recoveryStartedAt: Date?
    /// When each card first looked gone, so a card is restored only
    /// when it still looks gone at a second check well after the
    /// first: a window flickering out of the dock's list while its
    /// scene reconnects is not a window that left.
    private var goneFirstSeen: [ObjectIdentifier: Date] = [:]
    private var draggedPlacement: ZCSwitcherPlacement?
    private var panStartPoint = CGPoint.zero
    /// Whether the cards are showing as stills while the deck scrolls:
    /// a live card is a full-screen remote scene clipped to rounded
    /// corners, and compositing five or more of those every scroll
    /// frame dropped frames no matter how little the layout wrote.
    /// While the deck moves, each card shows a still of itself and
    /// its window rests hidden; the live card comes back, asserted
    /// whole, the moment the scroll ends.
    private var scrollStillsActive = false

    /// The springs (2.0.0.113, tightened with the
    /// open/close zoom, Jonny: .112 dragged):
    /// critically damped, no bounce, one family —
    /// cards arrive/expand/reflow on the open spring
    /// (0.27, 1.0) and leave/close/rebound on the
    /// close spring (0.30, 1.0).
    private enum Spring {
        static let entrance = (duration: 0.27, damping: 1.0)
        static let expand = (duration: 0.27, damping: 1.0)
        static let dismiss = (duration: 0.30, damping: 1.0)
        static let close = (duration: 0.30, damping: 1.0)
        static let reflow = (duration: 0.27, damping: 1.0)
        static let rebound = (duration: 0.30, damping: 1.0)
    }

    // MARK: - Presenting

    /// Opens the switcher over the running windows. Returns false when
    /// there is nothing to switch between, so the home button can fall
    /// back to going home.
    @discardableResult
    func present() -> Bool {
        guard !isOpen, let dockManager,
              let window = dockManager.keyWindow else {
            return false
        }
        let hostView = dockManager.windowHostingView
        let tasks = dockManager.switcherTasks()
        guard !tasks.isEmpty else {
            ZCSwitcherLog.write("present: no tasks, falling back home")
            return false
        }
        ZCSwitcherLog.beginSession(tasks: tasks.count, hostBounds: hostView.bounds)

        isOpen = true
        isTransitioning = true
        dockManager.isDockInUse = true
        dockManager.cancelAutoTuck()
        // The dock hides while the deck is up
        // (2.0.0.97, Jonny) and comes back as it was
        // when the deck closes, in teardown. Every
        // way into the deck — the dock home button's
        // double tap today — lands here, and every
        // way out ends in teardown, so the pair
        // covers the whole visit.
        dockManager.setDockHiddenForSwitcher(true)
        presentedBounds = hostView.bounds
        originalSubviewOrder = hostView.subviews
        savedFirstResponder = window.firstResponder(in: hostView)

        let layout = ZCSwitcherLayout(screenSize: hostView.bounds.size,
                                      safeTop: window.safeAreaInsets.top,
                                      safeBottom: window.safeAreaInsets.bottom,
                                      cardCount: tasks.count)
        self.layout = layout

        // The blurred backdrop goes under every window, in the host view,
        // so it blurs the Home Screen behind the cards and never the
        // cards themselves.
        let backdrop = UIVisualEffectView(effect: nil)
        backdrop.frame = hostView.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isUserInteractionEnabled = false
        // A light dim over the blur, so the Home Screen reads as behind
        // frosted glass even over a bright wallpaper.
        backdrop.contentView.backgroundColor = UIColor.black.withAlphaComponent(0.18)
        hostView.insertSubview(backdrop, at: 0)
        self.backdrop = backdrop
        ZCSwitcherLog.write("backdrop inserted frame=\(backdrop.frame) hostSubviews=\(hostView.subviews.count)")

        // Borrow the windows, oldest first, so the most recent app ends
        // the deck at the right, as iOS orders its switcher.
        placements = tasks.reversed().enumerated().map { index, task in
            let placement = ZCSwitcherPlacement(app: task.app, decoratedVC: task.decoratedVC, view: task.view)
            placement.index = index
            borrow(placement)
            ZCSwitcherLog.write("borrow[\(index)] \(placement.appName) bounds=\(task.view.bounds) center=\(placement.savedCenter) hidden=\(placement.savedHidden) maximized=\(task.decoratedVC?.isMaximized ?? false)")
            return placement
        }
        // Stack the cards as the deck wants them: later cards over
        // earlier ones, each over its own shadow.
        var below: UIView = backdrop
        for placement in placements {
            let shadow = makeShadowView()
            placement.shadowView = shadow
            hostView.insertSubview(shadow, aboveSubview: below)
            let backing = makeBackingView()
            placement.backingView = backing
            hostView.insertSubview(backing, aboveSubview: shadow)
            hostView.insertSubview(placement.view, aboveSubview: backing)
            below = placement.view
        }

        buildOverlay(in: window)
        // The deck opens on the most recent app, its last page.
        let initialPage = placements.count - 1
        layoutDeck(pageFloat: CGFloat(initialPage), animated: false)
        scrollView?.contentOffset.x = layout.offset(forPage: initialPage)
        startPage = initialPage
        observeAppLifecycle()

        // The two entrances are different scenes (2.0.0.116,
        // Jonny's recordings). From the foreground, the window
        // in front shrinks from where it stands into its card,
        // centered on the screen, and the cards behind it
        // unfold from under it — they start a step toward the
        // front card's center, a shade smaller, and settle out
        // into the stack as it shrinks, the way iOS reveals
        // the deck behind the shrinking app. From the desktop
        // there is no front window — every card was minimized —
        // so the whole column floats up into place instead:
        // each card starts a little below its place, a shade
        // smaller, and rises as the backdrop blurs, a step
        // later the further it is from the opening page. The
        // resting center and transform layoutDeck just placed
        // are captured first and are exactly what the animation
        // returns each card to, so the deck at rest is
        // unchanged either way.
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let front = placements.last { !$0.savedHidden }
        if let front, !reduceMotion {
            front.view.center = front.savedCenter
            front.view.transform = front.savedTransform
            front.shadowView?.alpha = 0
        }
        var arrivals: [(placement: ZCSwitcherPlacement, center: CGPoint,
                        transform: CGAffineTransform, shadowCenter: CGPoint,
                        shadowTransform: CGAffineTransform,
                        iconFrame: CGRect, clipFrame: CGRect)] = []
        for placement in placements where placement !== front {
            // Opaque for the whole arrival (2.0.0.114): the
            // fade-in left every arriving card see-through
            // over the card behind it. It slides in solid.
            placement.view.alpha = 1
            placement.shadowView?.alpha = 1
            placement.backingView?.alpha = 1
            guard !reduceMotion else { continue }
            let restingCenter = placement.view.center
            let restingTransform = placement.view.transform
            let restingShadowCenter = placement.shadowView?.center ?? restingCenter
            let restingShadowTransform = placement.shadowView?.transform ?? .identity
            arrivals.append((placement, restingCenter, restingTransform,
                             restingShadowCenter, restingShadowTransform,
                             placement.titleIconView?.frame ?? .zero,
                             placement.titleClipView?.frame ?? .zero))
            // Where the card starts from, by scene: tucked
            // toward the front card when there is one,
            // below its place when the column floats up
            // from the desktop. A shade smaller either
            // way, so the settle reads as the card coming
            // forward, never a scale pop.
            let offset = front != nil
                ? CGPoint(x: placement.previewRect.width * 0.16, y: 0)
                : CGPoint(x: 0, y: placement.previewRect.height * 0.10)
            placement.view.center = CGPoint(x: restingCenter.x + offset.x,
                                            y: restingCenter.y + offset.y)
            placement.view.transform = restingTransform.scaledBy(x: 0.96, y: 0.96)
            placement.shadowView?.center = CGPoint(x: restingShadowCenter.x + offset.x,
                                                   y: restingShadowCenter.y + offset.y)
            placement.shadowView?.transform = restingShadowTransform.scaledBy(x: 0.96, y: 0.96)
            placement.backingView?.center = placement.shadowView?.center ?? restingCenter
            placement.backingView?.transform = restingShadowTransform.scaledBy(x: 0.96, y: 0.96)
            // The title rides with its card (2.0.0.114):
            // left at its resting place it hung detached
            // over the deck while the card moved in under it.
            placement.titleIconView?.frame.origin.x += offset.x
            placement.titleIconView?.frame.origin.y += offset.y
            placement.titleClipView?.frame.origin.x += offset.x
            placement.titleClipView?.frame.origin.y += offset.y
        }
        titleContainer?.alpha = reduceMotion ? 1 : 0
        scrollView?.isScrollEnabled = false

        let entrance = UIViewPropertyAnimator(duration: Spring.entrance.duration,
                                              dampingRatio: Spring.entrance.damping) { [weak self] in
            guard let self, isOpen else { return }
            backdrop.effect = UIBlurEffect(style: .systemMaterialDark)
            if let front {
                place(front, pageFloat: CGFloat(initialPage))
                front.shadowView?.alpha = 1
            }
            titleContainer?.alpha = 1
        }
        // The entrance is finished only when every part of it
        // has landed — the backdrop/front spring and each
        // delayed arrival. The resting layoutDeck below writes
        // the same values the arrivals are heading to, but run
        // while a far card is still travelling it snaps that
        // card the last of the way (2.0.0.116), so it waits
        // for the last arrival instead of the first spring.
        var entrancePartsLeft = arrivals.count + 1
        let entrancePartDone: () -> Void = { [weak self] in
            guard let self, isOpen else { return }
            entrancePartsLeft -= 1
            guard entrancePartsLeft == 0 else { return }
            // Place the deck once more at rest, so the cards stand where
            // the layout says even if a window's own machinery moved
            // during the entrance.
            layoutDeck(pageFloat: currentPageFloat, animated: false)
            scrollView?.isScrollEnabled = true
            isTransitioning = false
            ZCSwitcherLog.write("entrance done frontFrame=\(placements.last?.view.frame ?? .zero) frontTransform=\(placements.last?.view.transform ?? .identity)")
            for placement in placements {
                let sceneFrame = placement.decoratedVC?.appSceneVC.view?.frame ?? .zero
                ZCSwitcherLog.write("card[\(placement.index)] \(placement.appName) alpha=\(placement.view.alpha) hidden=\(placement.view.isHidden) sceneFrame=\(sceneFrame) bounds=\(placement.view.bounds) preview=\(placement.previewRect)")
            }
        }
        entrance.addCompletion { _ in
            entrancePartDone()
        }
        entrance.startAnimation()
        // The non-front cards settle into the places captured above, on
        // the entrance spring's own timing so the whole deck — backdrop
        // blur, front card, titles, arrivals — moves as one.
        for arrival in arrivals {
            let placement = arrival.placement
            let delay = min(0.015 * CGFloat(abs(placement.index - initialPage)), 0.06)
            UIView.animate(withDuration: Spring.entrance.duration, delay: delay,
                           usingSpringWithDamping: Spring.entrance.damping,
                           initialSpringVelocity: 0,
                           options: []) { [weak self] in
                guard let self, isOpen else { return }
                placement.view.center = arrival.center
                placement.view.transform = arrival.transform
                placement.shadowView?.center = arrival.shadowCenter
                placement.shadowView?.transform = arrival.shadowTransform
                placement.backingView?.center = arrival.shadowCenter
                placement.backingView?.transform = arrival.shadowTransform
                placement.titleIconView?.frame = arrival.iconFrame
                placement.titleClipView?.frame = arrival.clipFrame
            } completion: { _ in
                entrancePartDone()
            }
        }

        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.validate()
        }
        return true
    }

    /// Saves a window's state and takes it over as a card: shown, still
    /// to touches, clipped to the card's corners, its decorations put
    /// away. The window itself never moves to another hierarchy.
    private func borrow(_ placement: ZCSwitcherPlacement) {
        let view = placement.view
        // The window's frame is the switcher's to place while borrowed:
        // its scene settings must not re-frame it to full screen under
        // the card's scaling (the fight that left .23's cards full
        // screen and still).
        placement.decoratedVC?.switcherBorrowed = true
        placement.savedHidden = view.isHidden
        placement.savedAlpha = view.alpha
        placement.savedCenter = view.center
        placement.savedTransform = view.transform
        placement.savedClipsToBounds = view.clipsToBounds
        placement.savedCornerRadius = view.layer.cornerRadius
        placement.savedCornerCurve = view.layer.cornerCurve
        placement.savedMaskedCorners = view.layer.maskedCorners
        placement.savedShadowOpacity = view.layer.shadowOpacity
        placement.savedBackgroundColor = view.backgroundColor
        placement.savedIsOpaque = view.isOpaque
        placement.savedInteraction = view.isUserInteractionEnabled
        placement.savedAccessibilityHidden = view.accessibilityElementsHidden
        let sceneView = placement.decoratedVC?.appSceneVC.view
        placement.savedSceneBackgroundColor = sceneView?.backgroundColor
        placement.savedSceneIsOpaque = sceneView?.isOpaque ?? false
        placement.savedSceneMasksToBounds = sceneView?.layer.masksToBounds ?? false
        placement.savedSceneCornerRadius = sceneView?.layer.cornerRadius ?? 0
        placement.savedSceneMaskedCorners = sceneView?.layer.maskedCorners ?? []

        view.layer.removeAllAnimations()
        view.isHidden = false
        view.alpha = 1
        view.isUserInteractionEnabled = false
        // A hosted scene can still receive touches at its Core Animation
        // context even with interaction off and the switcher's overlay
        // above it — the guest scrolled under the finger in 2.0.0.24
        // while the deck stood still. Silence the layers themselves:
        // the window's layer and every remote-scene (CALayerHost) layer
        // under it stop hit-testing until the window is given back.
        suppressLayerInput(placement)
        view.accessibilityElementsHidden = true
        view.clipsToBounds = true
        // A card is solid (2.0.0.114): a window or scene
        // left clear lets the card behind show through.
        if view.backgroundColor == nil || view.backgroundColor == .clear {
            view.backgroundColor = .systemBackground
        }
        view.isOpaque = true
        if let sceneView {
            if sceneView.backgroundColor == nil || sceneView.backgroundColor == .clear {
                sceneView.backgroundColor = .systemBackground
            }
            sceneView.isOpaque = true
        }
        view.layer.cornerCurve = .continuous
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                    .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        view.layer.shadowOpacity = 0
        // One mask only (2.0.0.116): the window's own clip
        // above rounds the whole card, scene included. The
        // scene used to carry the same rounded mask inside
        // it, and the two antialiased arcs together left a
        // dark fringe on the corner while the deck slid —
        // the scene's edge blending against the dark backing
        // behind it. Unmasked, the scene fills the window
        // square and the window's single arc cuts it clean.
        sceneView?.layer.masksToBounds = false
        sceneView?.layer.cornerRadius = 0

        // The window's decorations — its controls capsule, resize handle,
        // border, drag strip, stash tab, window bar — rest while the
        // window is a card: every subview but the app's scene and the
        // views holding it. The scene's holders are spared by identity,
        // not by position: a scene wrapped in a container must not lose
        // its container to the hiding, or the card goes blank. Arranged
        // subviews are hidden too, so a window bar's strip collapses and
        // the scene fills the card instead of leaving a clear band the
        // app behind shows through.
        // A host card's subviews are its face (the still
        // or its icon), not decorations: nothing hides.
        guard !placement.isHostWindow else {
            ZCSwitcherLog.write("borrow host card \(placement.appName) bounds=\(view.bounds)")
            return
        }
        var sceneHolders = Set<ObjectIdentifier>()
        var holder = sceneView
        while let current = holder, current !== view {
            sceneHolders.insert(ObjectIdentifier(current))
            holder = current.superview
        }
        for subview in view.subviews where !sceneHolders.contains(ObjectIdentifier(subview)) {
            placement.decorations.append((subview, subview.isHidden))
            subview.isHidden = true
        }
        let arrangedCount = (view as? UIStackView)?.arrangedSubviews.count ?? 0
        ZCSwitcherLog.write("borrow structure \(placement.appName): subviews=\(view.subviews.count) arranged=\(arrangedCount) sceneDepth=\(sceneHolders.count) sceneFrame=\(sceneView?.frame ?? .zero) bounds=\(view.bounds)")
    }

    // MARK: - Silencing the borrowed windows' layers

    /// Stops the borrowed window's layers from taking touches: its own
    /// layer, and every remote-scene layer beneath it. The scene's
    /// touches are delivered at the Core Animation context, under
    /// UIKit's hit testing, so only the layers' own hit-testing switch
    /// closes that door. What each layer allowed is saved for the
    /// restore.
    private func suppressLayerInput(_ placement: ZCSwitcherPlacement) {
        var silenced = 0
        var remote = 0
        if zcSetLayerAllowsHitTesting(placement.view.layer, false,
                                      savingInto: placement.savedLayerHitTesting) {
            silenced += 1
        }
        let hostClass: AnyClass? = NSClassFromString("CALayerHost")
        func walk(_ layer: CALayer) {
            for child in layer.sublayers ?? [] {
                if let hostClass, child.isKind(of: hostClass) {
                    if zcSetLayerAllowsHitTesting(child, false,
                                                  savingInto: placement.savedLayerHitTesting) {
                        silenced += 1
                        remote += 1
                    }
                }
                walk(child)
            }
        }
        walk(placement.view.layer)
        placement.lastRemoteLayerCount = remote
        ZCSwitcherLog.write("suppress \(placement.appName): layers=\(silenced) remote=\(remote)")
    }

    /// How many remote-scene layers a card's window holds now: the
    /// layers its scene renders through, which disconnect in the
    /// background and reconnect, as new layers, on the way back.
    private func remoteLayerCount(of placement: ZCSwitcherPlacement) -> Int {
        guard let hostClass: AnyClass = NSClassFromString("CALayerHost") else { return 0 }
        var count = 0
        func walk(_ layer: CALayer) {
            for child in layer.sublayers ?? [] {
                if child.isKind(of: hostClass) {
                    count += 1
                }
                walk(child)
            }
        }
        walk(placement.view.layer)
        return count
    }

    /// Whether the deck is waiting for its scenes to reconnect after
    /// a return to the foreground.
    private var isRecoveringFromBackground: Bool {
        foregroundRecoveryUntil != nil
    }

    /// Starts the foreground recovery: poll the cards' remote layers
    /// until every scene is back, silencing each scene's new layers
    /// as they appear, and only then let the stills go. The cap keeps
    /// a scene that never reconnects from holding the deck forever;
    /// what happens then is logged, and the ordinary watch takes
    /// over with its gone checks confirmed twice before any restore.
    private func beginForegroundRecovery() {
        recoveryTimer?.invalidate()
        recoveryStartedAt = Date()
        foregroundRecoveryUntil = Date().addingTimeInterval(6)
        ZCSwitcherLog.write("foreground recovery: waiting for scenes to reconnect")
        recoveryTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.recoveryTick()
        }
    }

    private func recoveryTick() {
        guard isOpen, let until = foregroundRecoveryUntil else {
            endForegroundRecovery(reason: "deck closed")
            return
        }
        var waiting: [String] = []
        for placement in placements where !placement.isHostWindow {
            let count = remoteLayerCount(of: placement)
            if count > placement.lastRemoteLayerCount {
                // The scene reconnected: its new layers take touches
                // until they are silenced like the old ones.
                suppressLayerInput(placement)
                ZCSwitcherLog.write("foreground recovery: \(placement.appName) reconnected remote=\(count)")
            } else {
                placement.lastRemoteLayerCount = count
            }
            if count == 0 {
                waiting.append(placement.appName)
            }
        }
        if waiting.isEmpty {
            endForegroundRecovery(reason: "all scenes reconnected")
        } else if Date() >= until {
            endForegroundRecovery(reason: "cap reached, still waiting: \(waiting.joined(separator: ", "))")
        }
    }

    private func endForegroundRecovery(reason: String) {
        guard foregroundRecoveryUntil != nil else { return }
        foregroundRecoveryUntil = nil
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        let elapsed = recoveryStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        recoveryStartedAt = nil
        ZCSwitcherLog.write("foreground recovery done (\(reason)) after \(String(format: "%.2f", elapsed))s")
        guard isOpen else { return }
        layoutDeck(pageFloat: currentPageFloat, animated: false)
        removeSnapshots(animated: true)
        // Anything that looked gone while the scenes were away is
        // judged afresh from here.
        goneFirstSeen = [:]
        validate()
    }

    /// Gives the borrowed window's layers their hit-testing back.
    private func restoreLayerInput(_ placement: ZCSwitcherPlacement) {
        let saved = placement.savedLayerHitTesting
        let keys = saved.keyEnumerator()
        while let layer = keys.nextObject() as? CALayer {
            guard let was = saved.object(forKey: layer) else { continue }
            zcSetLayerAllowsHitTesting(layer, was.boolValue, savingInto: nil)
        }
        placement.savedLayerHitTesting.removeAllObjects()
    }

    private func makeShadowView() -> UIView {
        let shadow = UIView()
        shadow.backgroundColor = .clear
        shadow.isUserInteractionEnabled = false
        shadow.layer.shadowColor = UIColor.black.cgColor
        shadow.layer.shadowOpacity = 0.3
        shadow.layer.shadowRadius = 16
        shadow.layer.shadowOffset = CGSize(width: 0, height: 8)
        return shadow
    }

    private func makeBackingView() -> UIView {
        let backing = UIView()
        backing.backgroundColor = .systemBackground
        backing.isOpaque = true
        backing.isUserInteractionEnabled = false
        backing.clipsToBounds = true
        backing.layer.cornerCurve = .continuous
        return backing
    }

    // MARK: - Overlay

    /// The transparent layer over the cards that takes the touches: a
    /// scroll view for the deck's sideways travel, the titles above it,
    /// and the tap and card-drag gestures.
    private func buildOverlay(in window: UIWindow) {
        let overlay = ZCSwitcherOverlayView(frame: window.bounds)
        overlay.backgroundColor = .clear
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Over the cards, under the dock's hosting view: the deck
        // takes the touches. The dock itself renders nothing while
        // the deck is up (2.0.0.113); the floating home button is
        // the deck's way home and to close-all.
        var dockIndex = -1
        if let dockView = dockManager?.hostingController?.view, dockView.superview === window {
            window.insertSubview(overlay, belowSubview: dockView)
            dockIndex = window.subviews.firstIndex(of: dockView) ?? -1
        } else {
            window.addSubview(overlay)
        }
        ZCSwitcherLog.write("overlay placed index=\(window.subviews.firstIndex(of: overlay) ?? -1) dockIndex=\(dockIndex) windowSubviews=\(window.subviews.count)")
        self.overlay = overlay

        let scrollView = UIScrollView(frame: overlay.bounds)
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.decelerationRate = .fast
        scrollView.isDirectionalLockEnabled = true
        scrollView.bounces = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        if let layout {
            scrollView.contentSize = CGSize(width: layout.contentWidth, height: overlay.bounds.height)
        }
        overlay.addSubview(scrollView)
        self.scrollView = scrollView

        let titles = UIView(frame: overlay.bounds)
        titles.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        titles.isUserInteractionEnabled = false
        overlay.addSubview(titles)
        titleContainer = titles
        for placement in placements {
            let icon = UIImageView()
            icon.contentMode = .scaleAspectFill
            icon.clipsToBounds = true
            icon.layer.cornerRadius = ZCSwitcherMetrics.titleIconCornerRadius
            icon.layer.cornerCurve = .continuous
            // A placeholder until the real icon lands, so
            // the title never shows a name with its icon
            // missing (2.0.0.114); loadIcon overwrites it.
            icon.backgroundColor = .secondarySystemFill
            icon.image = UIImage(systemName: "app.fill")
            icon.tintColor = .secondaryLabel
            titles.addSubview(icon)
            placement.titleIconView = icon
            loadIcon(for: placement)

            let label = UILabel()
            label.text = placement.appName
            label.font = .systemFont(ofSize: 15, weight: .semibold)
            label.textColor = .white
            // A name too long for its title group
            // ellipsizes inside the clip (2.0.0.116,
            // titleFrame caps the shown width) instead
            // of running into the neighbouring title;
            // the label gets headroom past the measured
            // width so rounding can't clip a fitting name.
            label.lineBreakMode = .byTruncatingTail
            label.numberOfLines = 1
            placement.titleNameWidth = (placement.appName as NSString)
                .size(withAttributes: [.font: label.font as Any]).width
            // The label keeps its full width inside a clipping view:
            // the scroll moves the clip, and the text is laid out once.
            label.frame = CGRect(x: 0, y: 0, width: placement.titleNameWidth + 2, height: 24)
            let clip = UIView()
            clip.clipsToBounds = true
            clip.isUserInteractionEnabled = false
            clip.addSubview(label)
            titles.addSubview(clip)
            placement.titleClipView = clip
            placement.titleLabel = label
        }

        let cardPan = UIPanGestureRecognizer(target: self, action: #selector(cardPanned(_:)))
        cardPan.delegate = self
        overlay.addGestureRecognizer(cardPan)
        scrollView.panGestureRecognizer.require(toFail: cardPan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(overlayTapped(_:)))
        tap.require(toFail: cardPan)
        overlay.addGestureRecognizer(tap)
    }

    private func loadIcon(for placement: ZCSwitcherPlacement) {
        if let hostIcon = placement.hostIcon {
            placement.titleIconView?.image = hostIcon
            return
        }
        let dark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        if let appInfo = placement.appInfo {
            if let icon = appInfo.cachedHomeScreenIconIsDarkIcon(dark) {
                placement.titleIconView?.image = icon
                return
            }
            appInfo.drawHomeScreenIconIsDarkIcon(dark) { [weak placement] in
                placement?.titleIconView?.image = appInfo.cachedHomeScreenIconIsDarkIcon(dark)
            }
            return
        }
        let name = placement.appName
        let uuid = placement.appUUID
        DispatchQueue.global(qos: .userInitiated).async { [weak placement] in
            let found = AppInfoProvider.shared.findAppInfo(appName: name, dataUUID: uuid)
            DispatchQueue.main.async {
                guard let placement, let found else { return }
                if let icon = found.cachedHomeScreenIconIsDarkIcon(dark) {
                    placement.titleIconView?.image = icon
                } else {
                    found.drawHomeScreenIconIsDarkIcon(dark) { [weak placement] in
                        placement?.titleIconView?.image = found.cachedHomeScreenIconIsDarkIcon(dark)
                    }
                }
            }
        }
    }

    // MARK: - Layout

    /// Puts every card where the deck's scroll position says, and its
    /// title with it. An asserting pass also holds every card to what a
    /// card is — shown, opaque, its scene filling it, the stacking as
    /// the deck wants it — because a card left at a stale place, or
    /// with its scene drifted inside its window, shows as a see-through
    /// or empty card when it scrolls in. A scrolling pass only moves
    /// the cards: asserting on every frame of a scroll cost more than
    /// the scroll could spare, and nothing the assertions guard against
    /// changes mid-scroll, so they run when the deck is placed, when a
    /// scroll ends, and whenever the watchdog finds drift.
    private func layoutDeck(pageFloat: CGFloat, animated: Bool, asserting: Bool = true) {
        guard let layout else { return }
        let frames = placements.map { placement in
            layout.cardFrame(index: placement.index, pageFloat: pageFloat,
                             aspect: aspect(of: placement))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        for (placement, frame) in zip(placements, frames) {
            placement.previewRect = frame.rect
            // A card wholly off the screen's right edge is not placed
            // while the deck scrolls: its window, shadow and title keep
            // their last state, hidden, until it scrolls back in. An
            // asserting pass places every card regardless.
            let visualMinX = frame.rect.midX - frame.rect.width * frame.scale / 2
            if !asserting, visualMinX > layout.screenSize.width + 8,
               !placement.isClosing, placement.reboundAnimator == nil {
                if placement.titleClipView?.alpha != 0 {
                    placement.titleClipView?.alpha = 0
                }
                if placement.titleIconView?.alpha != 0 {
                    placement.titleIconView?.alpha = 0
                }
                if scrollStillsActive, placement.snapshotView?.alpha != 0 {
                    placement.snapshotView?.alpha = 0
                }
                continue
            }
            // A card on its way out, or springing back from a drag, is
            // placed by its own animation until it settles.
            if !placement.isClosing && placement.reboundAnimator == nil {
                place(placement, frame: frame, asserting: asserting)
            }
            // While the deck scrolls on stills, the still stands
            // exactly where its card stands.
            if scrollStillsActive, let still = placement.snapshotView {
                let scaled = frame.rect.insetBy(dx: -frame.rect.width * (frame.scale - 1) / 2,
                                                dy: -frame.rect.height * (frame.scale - 1) / 2)
                still.frame = scaled.offsetBy(dx: 0, dy: placement.dragOffsetY)
                // The clip radius follows the card's scale
                // through the scroll (2.0.0.116), so its arc
                // stays on the snapshot's baked corner and
                // no dark band opens between them mid-slide.
                let radius = ZCSwitcherMetrics.previewCornerShare * scaled.width
                if abs(still.layer.cornerRadius - radius) > 0.01 {
                    still.layer.cornerRadius = radius
                }
                if still.alpha != 1 {
                    still.alpha = 1
                }
            }
            // A closing card's title is flying out with it:
            // layout must not pin it back to the deck.
            if !placement.isClosing {
                applyTitle(placement, frame: frame, pageFloat: pageFloat)
            }
        }
        if asserting {
            assertStackOrder()
        }
        CATransaction.commit()
    }

    /// Puts one card's title where its card is, icon and
    /// name together at one alpha (2.0.0.114): written
    /// whole on every pass, never guarded apart, so the
    /// pair can't split, lag or leave a residue behind.
    private func applyTitle(_ placement: ZCSwitcherPlacement,
                            frame: (rect: CGRect, scale: CGFloat, zIndex: Int),
                            pageFloat: CGFloat) {
        guard let layout else { return }
        let title = layout.titleFrame(cardRect: frame.rect, scale: frame.scale,
                                      rel: CGFloat(placement.index) - pageFloat,
                                      nameWidth: placement.titleNameWidth,
                                      dragOffsetY: placement.dragOffsetY)
        placement.titleIconView?.frame = title.iconFrame
        placement.titleIconView?.alpha = title.alpha
        placement.titleClipView?.frame = title.nameFrame
        placement.titleClipView?.alpha = title.alpha
        // The label takes the shown width so a capped name
        // ellipsizes; written only when it changes, which
        // a scroll never makes it do — the card's width is
        // fixed for the presentation.
        if let label = placement.titleLabel,
           abs(label.frame.width - (title.nameFrame.width + 2)) > 0.01 {
            label.frame = CGRect(x: 0, y: 0,
                                 width: title.nameFrame.width + 2, height: 24)
        }
    }

    /// Keeps the cards stacked as the deck wants them — each card over
    /// its shadow, later cards over earlier ones — putting the order
    /// back if anything disturbed it.
    private func assertStackOrder() {
        guard let hostView = dockManager?.windowHostingView, let backdrop else { return }
        var expected: [UIView] = [backdrop]
        for placement in placements {
            if let shadow = placement.shadowView {
                expected.append(shadow)
            }
            if let backing = placement.backingView {
                expected.append(backing)
            }
            expected.append(placement.view)
        }
        let present = hostView.subviews.filter { expected.contains($0) }
        guard present != expected else { return }
        ZCSwitcherLog.write("stack order repaired: was \(present.count) of \(expected.count) in place")
        var below: UIView = backdrop
        for placement in placements {
            if let shadow = placement.shadowView {
                hostView.insertSubview(shadow, aboveSubview: below)
                below = shadow
            }
            if let backing = placement.backingView {
                hostView.insertSubview(backing, aboveSubview: below)
                below = backing
            }
            hostView.insertSubview(placement.view, aboveSubview: below)
            below = placement.view
        }
    }

    /// Sets one card's window and shadow at a laid-out frame. An
    /// asserting placement also holds the card to what a card is:
    /// shown, opaque, its scene filling it — a hosted scene's rendering
    /// can lapse or its frame drift while many cards stand, and putting
    /// it back keeps every card whole. A scrolling placement only moves
    /// the card and its shadow, touching nothing else.
    private func place(_ placement: ZCSwitcherPlacement,
                       frame: (rect: CGRect, scale: CGFloat, zIndex: Int),
                       asserting: Bool = true) {
        let view = placement.view
        let bounds = view.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        if asserting {
            if view.isHidden {
                view.isHidden = false
                ZCSwitcherLog.write("repair \(placement.appName): window was hidden")
            }
            assertSceneFills(placement)
            // The card's one mask (2.0.0.116): held here,
            // since the scene no longer masks itself.
            if !view.clipsToBounds {
                view.clipsToBounds = true
            }
        }
        // Solid on every placement, scrolling included
        // (2.0.0.114): only a card on its way out may fade,
        // and it no longer does.
        if !placement.isClosing, view.alpha != 1 {
            view.alpha = 1
        }
        let fitScale = frame.rect.width / bounds.width * frame.scale
        view.center = CGPoint(x: frame.rect.midX, y: frame.rect.midY + placement.dragOffsetY)
        view.transform = CGAffineTransform(scaleX: fitScale, y: fitScale)
        // The radius in the window's own coordinates: on screen it is
        // the layout's share of the card's width, whatever the window's
        // size or the card's scale. It only changes with the window's
        // size, so it is written only when it differs.
        let radius = ZCSwitcherMetrics.previewCornerShare * bounds.width
        if view.layer.cornerRadius != radius {
            view.layer.cornerRadius = radius
        }
        if let shadow = placement.shadowView {
            // The shadow keeps the card's scale-1 size and follows by
            // center and transform alone: resizing its frame every
            // scroll frame made the render server redraw its blur
            // every frame. Its bounds and path are rebuilt only when
            // the card's own size really changes.
            if abs(frame.rect.width - placement.shadowPathWidth) > 2 || shadow.bounds.isEmpty {
                placement.shadowPathWidth = frame.rect.width
                shadow.transform = .identity
                // A hair inside the card's silhouette
                // (2.0.0.116): at exactly the card's size
                // the shadow's dark rim peeked past the
                // rounded corner's antialiased edge while
                // the deck slid, reading as a black border
                // on the mask. Inset, the blur still falls
                // where it did and the rim stays under the card.
                shadow.bounds = CGRect(origin: .zero,
                                       size: CGSize(width: frame.rect.width - 2,
                                                    height: frame.rect.height - 2))
                shadow.layer.shadowPath = UIBezierPath(
                    roundedRect: shadow.bounds,
                    cornerRadius: ZCSwitcherMetrics.previewCornerShare * shadow.bounds.width).cgPath
            }
            shadow.center = CGPoint(x: frame.rect.midX, y: frame.rect.midY + placement.dragOffsetY)
            shadow.transform = CGAffineTransform(scaleX: frame.scale, y: frame.scale)
            if shadow.alpha != 1 {
                shadow.alpha = 1
            }
        }
        if let backing = placement.backingView {
            // A hair inside the card, like the shadow
            // (2.0.0.116): the backing is a solid dark fill
            // in dark mode, and at exactly the card's size
            // its edge showed past the corner mask's
            // antialiasing as a black line while sliding.
            // Inset by a point a side it still backs every
            // transparent part of the scene and never
            // reaches the card's edge.
            let backingSize = CGSize(width: frame.rect.width - 2,
                                     height: frame.rect.height - 2)
            if backing.bounds.size != backingSize {
                backing.transform = .identity
                backing.bounds = CGRect(origin: .zero, size: backingSize)
                backing.layer.cornerRadius =
                    ZCSwitcherMetrics.previewCornerShare * backingSize.width
            }
            backing.center = CGPoint(x: frame.rect.midX,
                                     y: frame.rect.midY + placement.dragOffsetY)
            backing.transform = CGAffineTransform(scaleX: frame.scale, y: frame.scale)
            if backing.alpha != 1 {
                backing.alpha = 1
            }
        }
    }

    /// Holds the scene to filling its window, level by level from the
    /// scene up to the window: a scene left inset by a window bar's
    /// strip, or drifted by its own layout while borrowed, leaves part
    /// of the card clear for the app behind to show through.
    private func assertSceneFills(_ placement: ZCSwitcherPlacement) {
        guard let sceneView = placement.decoratedVC?.appSceneVC.view else { return }
        var child: UIView = sceneView
        while let parent = child.superview, parent !== placement.view.superview {
            if child.frame != parent.bounds {
                ZCSwitcherLog.write("repair \(placement.appName): scene level frame \(child.frame) -> \(parent.bounds)")
                child.frame = parent.bounds
            }
            if parent === placement.view {
                break
            }
            child = parent
        }
        // The scene stays unmasked while borrowed
        // (2.0.0.116): the window's clip is the card's
        // one rounded mask.
        if sceneView.layer.masksToBounds {
            sceneView.layer.masksToBounds = false
            sceneView.layer.cornerRadius = 0
        }
    }

    /// Whether a card has drifted from where the deck last put it — its
    /// window hidden or faded, its place moved, its scene no longer
    /// filling it — checked without writing anything, so the watchdog
    /// can tell a deck at rest from one that needs putting back.
    private func hasDrifted(_ placement: ZCSwitcherPlacement,
                            frame: (rect: CGRect, scale: CGFloat, zIndex: Int)) -> Bool {
        let view = placement.view
        if view.isHidden || view.alpha != 1 {
            return true
        }
        let bounds = view.bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return true }
        let fitScale = frame.rect.width / bounds.width * frame.scale
        let expectedCenter = CGPoint(x: frame.rect.midX, y: frame.rect.midY + placement.dragOffsetY)
        if abs(view.center.x - expectedCenter.x) > 0.5
            || abs(view.center.y - expectedCenter.y) > 0.5
            || abs(view.transform.a - fitScale) > 0.001
            || abs(view.transform.d - fitScale) > 0.001 {
            return true
        }
        guard let sceneView = placement.decoratedVC?.appSceneVC.view else {
            // A host card has no scene inside it to drift.
            return !placement.isHostWindow
        }
        if sceneView.layer.masksToBounds {
            return true
        }
        var child: UIView = sceneView
        while let parent = child.superview, parent !== placement.view.superview {
            if child.frame != parent.bounds {
                return true
            }
            if parent === placement.view {
                break
            }
            child = parent
        }
        return false
    }

    private func place(_ placement: ZCSwitcherPlacement, pageFloat: CGFloat, asserting: Bool = true) {
        guard let layout else { return }
        place(placement, frame: layout.cardFrame(index: placement.index,
                                                 pageFloat: pageFloat,
                                                 aspect: aspect(of: placement)),
              asserting: asserting)
    }

    private func aspect(of placement: ZCSwitcherPlacement) -> CGFloat {
        let size = placement.view.bounds.size
        return size.height > 0 ? size.width / size.height : 1
    }

    private var currentPageFloat: CGFloat {
        guard let layout, let scrollView else { return 0 }
        return layout.pageFloat(forOffset: scrollView.contentOffset.x)
    }

    // MARK: - Gestures

    @objc private func overlayTapped(_ tap: UITapGestureRecognizer) {
        guard isOpen, !isTransitioning, let overlay else { return }
        // A tap can land while the deck still coasts on its stills:
        // the card it opens must be the live window, not a snapshot.
        endScrollStills()
        let point = tap.location(in: overlay)
        if let placement = placement(at: point) {
            ZCSwitcherLog.write("tap card \(placement.appName)")
            switchTo(placement)
        } else {
            ZCSwitcherLog.write("tap empty -> home")
            dismiss(goHome: true)
        }
    }

    @objc private func cardPanned(_ pan: UIPanGestureRecognizer) {
        guard isOpen, !isTransitioning, let overlay else { return }
        switch pan.state {
        case .began:
            let point = pan.location(in: overlay)
            guard let placement = placement(at: point), !placement.isClosing else {
                // No card under the finger: fail, so the scroll view's
                // pan (waiting on this one) can take the touch.
                ZCSwitcherLog.write("card pan began: no card at \(point), failing to scroll")
                pan.isEnabled = false
                pan.isEnabled = true
                return
            }
            // A grab mid-rebound takes the card where it visually is.
            if let animator = placement.reboundAnimator {
                let restingY = placement.previewRect.midY
                let visualY = placement.view.layer.presentation()?.position.y ?? placement.view.center.y
                placement.dragStartOffset = visualY - restingY
                animator.stopAnimation(true)
                placement.reboundAnimator = nil
            } else {
                placement.dragStartOffset = placement.dragOffsetY
            }
            draggedPlacement = placement
            panStartPoint = point
            // The grabbed card must be live under the finger, not a
            // scroll still: bring the cards back before it moves.
            endScrollStills()
            ZCSwitcherLog.write("card pan began \(placement.appName)")
        case .changed:
            guard let placement = draggedPlacement else { return }
            let travel = pan.translation(in: overlay)
            let raw = placement.dragStartOffset + travel.y
            placement.dragOffsetY = raw > 0
                ? zcSwitcherResistedTravel(raw, previewHeight: placement.previewRect.height)
                : raw
            place(placement, pageFloat: currentPageFloat, asserting: false)
            if let layout {
                applyTitle(placement,
                           frame: layout.cardFrame(index: placement.index,
                                                   pageFloat: currentPageFloat,
                                                   aspect: aspect(of: placement)),
                           pageFloat: currentPageFloat)
            }
        case .ended, .cancelled:
            guard let placement = draggedPlacement else { return }
            draggedPlacement = nil
            let travel = pan.translation(in: overlay)
            let velocityY = pan.velocity(in: overlay).y
            if pan.state == .ended,
               zcSwitcherShouldClose(travel: travel, startOffset: placement.dragStartOffset,
                                     velocityY: velocityY, previewHeight: placement.previewRect.height) {
                ZCSwitcherLog.write("card pan ended -> close \(placement.appName) travel=\(travel) v=\(velocityY)")
                close(placement, velocityY: velocityY)
            } else {
                ZCSwitcherLog.write("card pan ended -> rebound \(placement.appName) travel=\(travel) v=\(velocityY)")
                rebound(placement, velocityY: velocityY)
            }
        default:
            break
        }
    }

    /// The card under a point, topmost first, its title bar included.
    private func placement(at point: CGPoint) -> ZCSwitcherPlacement? {
        guard let overlay, let dockManager else { return nil }
        let hostPoint = overlay.convert(point, to: dockManager.windowHostingView)
        return placements
            .filter { !$0.isClosing }
            .sorted { $0.index > $1.index }
            .first { placement in
                let preview = placement.previewRect.offsetBy(dx: 0, dy: placement.dragOffsetY)
                let titleRoom = ZCSwitcherMetrics.titleBarHeight + ZCSwitcherMetrics.titleLift
                let rect = CGRect(x: preview.minX,
                                  y: preview.minY - titleRoom,
                                  width: preview.width,
                                  height: preview.height + titleRoom)
                return rect.contains(hostPoint)
            }
    }

    private func rebound(_ placement: ZCSwitcherPlacement, velocityY: CGFloat) {
        let remaining = -placement.dragOffsetY
        guard abs(remaining) > 0.5, !UIAccessibility.isReduceMotionEnabled else {
            placement.dragOffsetY = 0
            place(placement, pageFloat: currentPageFloat)
            return
        }
        let initialVelocity = min(max(velocityY / remaining, -4), 4)
        let timing = UISpringTimingParameters(dampingRatio: Spring.rebound.damping,
                                              initialVelocity: CGVector(dx: 0, dy: initialVelocity))
        let animator = UIViewPropertyAnimator(duration: Spring.rebound.duration, timingParameters: timing)
        let pageFloat = currentPageFloat
        animator.addAnimations { [weak self, weak placement] in
            guard let self, let placement else { return }
            placement.dragOffsetY = 0
            self.place(placement, pageFloat: pageFloat)
            if let layout = self.layout {
                self.applyTitle(placement,
                                frame: layout.cardFrame(index: placement.index,
                                                        pageFloat: pageFloat,
                                                        aspect: self.aspect(of: placement)),
                                pageFloat: pageFloat)
            }
        }
        animator.addCompletion { [weak placement] _ in
            placement?.reboundAnimator = nil
        }
        placement.reboundAnimator = animator
        animator.startAnimation()
    }

    // MARK: - Switching, closing, dismissing

    /// Brings a card's app forward: the card grows back into its window,
    /// the rest fade, and the window is given back exactly as it was
    /// before the dock brings it forward.
    private func switchTo(_ placement: ZCSwitcherPlacement) {
        guard !isTransitioning else { return }
        isTransitioning = true
        removeSnapshots(animated: false)
        scrollView?.isScrollEnabled = false
        let uuid = placement.appUUID
        // The chosen card expands over the others, never
        // under their fade (2.0.0.114): a later card
        // fading out above it showed through onto it.
        if let hostView = dockManager?.windowHostingView {
            if let backing = placement.backingView {
                hostView.bringSubviewToFront(backing)
            }
            hostView.bringSubviewToFront(placement.view)
        }
        let animator = UIViewPropertyAnimator(duration: Spring.expand.duration,
                                              dampingRatio: Spring.expand.damping) { [self] in
            backdrop?.effect = nil
            titleContainer?.alpha = 0
            for other in placements where other !== placement {
                other.view.alpha = 0
                other.shadowView?.alpha = 0
                other.backingView?.alpha = 0
            }
            placement.view.center = placement.savedCenter
            placement.view.transform = placement.savedTransform
            placement.view.layer.cornerRadius = placement.savedCornerRadius
            placement.shadowView?.alpha = 0
            placement.backingView?.alpha = 0
        }
        animator.addCompletion { [weak self] _ in
            guard let self else { return }
            let valid = placement.isStillValid && placement.isStillInDock(dockManager)
            teardown(reason: "tap card \(placement.appName)")
            if valid {
                // The card already expanded into place:
                // no anchor animation on top of it
                // (2.0.0.97, Jonny).
                dockManager?.bringMultitaskViewToFront(uuid: uuid, fromSwitcher: true)
            }
        }
        animator.startAnimation()
    }

    /// Closes a card's app after its upward swipe, then settles the deck
    /// around the gap.
    private func close(_ placement: ZCSwitcherPlacement, velocityY: CGFloat) {
        placement.isClosing = true
        placement.snapshotView?.removeFromSuperview()
        placement.snapshotView = nil
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let travel = placement.previewRect.maxY + 60
        let initialVelocity = min(max(-velocityY / max(travel, 30), 0), 5)
        let timing = UISpringTimingParameters(dampingRatio: Spring.close.damping,
                                              initialVelocity: CGVector(dx: 0, dy: initialVelocity))
        let animator = UIViewPropertyAnimator(duration: Spring.close.duration, timingParameters: timing)
        animator.addAnimations {
            // Out solid (2.0.0.114): fading as it left made
            // it see-through over the cards behind it. The
            // travel already takes it off the screen; the
            // title rides up with its card and fades.
            placement.view.center.y -= travel
            placement.shadowView?.center.y -= travel
            placement.backingView?.center.y -= travel
            placement.titleIconView?.center.y -= travel
            placement.titleClipView?.center.y -= travel
            placement.titleIconView?.alpha = 0
            placement.titleClipView?.alpha = 0
        }
        animator.addCompletion { [weak self] _ in
            guard let self else { return }
            let valid = placement.isStillValid && placement.isStillInDock(dockManager)
            let removedIndex = placement.index
            restore(placement)
            placements.removeAll { $0 === placement }
            placement.shadowView?.removeFromSuperview()
            placement.backingView?.removeFromSuperview()
            placement.snapshotView?.removeFromSuperview()
            placement.titleIconView?.removeFromSuperview()
            placement.titleClipView?.removeFromSuperview()
            if placement.isHostWindow {
                // The still was the switcher's own view.
                placement.view.removeFromSuperview()
            }
            if valid {
                if placement.isHostWindow {
                    // The card already flew out: close
                    // instantly, no morph back to the
                    // icon under the deck (2.0.0.113).
                    dockManager?.closeHostWindow(placement.appUUID, instant: true)
                } else {
                    placement.decoratedVC?.closeWindow()
                }
            }
            reflow(removedIndices: [removedIndex])
        }
        animator.startAnimation()
    }

    /// Settles the deck after cards leave: the rest slide into their
    /// new places, the deck staying on the app it was on, or the
    /// switcher closes when none are left. `removedIndices` are the
    /// places the leaving cards held, so the focus follows its app
    /// when a card before it goes.
    private func reflow(removedIndices: [Int] = []) {
        guard let dockManager else { return }
        if placements.isEmpty {
            dismiss(goHome: true)
            return
        }
        for (index, placement) in placements.enumerated() {
            placement.index = index
        }
        let hostView = dockManager.windowHostingView
        layout = ZCSwitcherLayout(screenSize: hostView.bounds.size,
                                  safeTop: dockManager.keyWindow?.safeAreaInsets.top ?? 0,
                                  safeBottom: dockManager.keyWindow?.safeAreaInsets.bottom ?? 0,
                                  cardCount: placements.count)
        let shifted = removedIndices.count(where: { $0 < startPage })
        let page = min(max(startPage - shifted, 0), placements.count - 1)
        startPage = page
        scrollView?.contentSize = CGSize(width: layout?.contentWidth ?? 0,
                                         height: hostView.bounds.height)
        let animator = UIViewPropertyAnimator(duration: Spring.reflow.duration,
                                              dampingRatio: Spring.reflow.damping) { [self] in
            scrollView?.contentOffset.x = layout?.offset(forPage: page) ?? 0
            layoutDeck(pageFloat: CGFloat(page), animated: true)
        }
        animator.startAnimation()
    }

    /// Closes the switcher. With `goHome`, the windows go into the
    /// dock and the Home Screen shows, as tapping outside iOS's switcher
    /// does; without it, the windows stand as they did before.
    ///
    /// Go-home never restores-then-minimizes (2.0.0.113, Jonny's
    /// recording: a black, jerky shrink into the quick bar). The
    /// .112 path tore the deck down first — the front window
    /// restored full screen, opaque — then minimizeAllWindows
    /// shrank it into its dock icon over the desktop. Now the
    /// whole deck slides out to the left while the backdrop
    /// de-blurs and the desktop parallax recovers, the host
    /// overlay leaves instantly under the slide, and teardown
    /// gives every window back already minimized: nothing is
    /// ever restored to the stage, nothing shrinks into the
    /// quick bar, no black flash.
    func dismiss(goHome: Bool) {
        guard isOpen else { return }
        removeSnapshots(animated: false)
        if isTransitioning {
            teardown(reason: "dismiss while transitioning", minimized: goHome)
            if goHome {
                dockManager?.minimizeAllWindowsWithoutAnimation()
            }
            return
        }
        isTransitioning = true
        scrollView?.isScrollEnabled = false
        if goHome {
            dockManager?.minimizeVisibleHostWindowInstantly()
            NotificationCenter.default.post(
                name: Notification.Name("ZCDesktopParallax"), object: nil,
                userInfo: ["active": false])
        }
        let slide = (dockManager?.windowHostingView.bounds.width ?? 430) * 0.95
        // Go-home morphs the centered card into
        // its quick-bar circle (2.0.0.117,
        // Jonny's recording: 页面回到快捷栏
        // 圆形图标依旧为方形): the deck used
        // to slide out as tall rectangles. The
        // centered card's visible rect crops
        // square on the same spring while its
        // corner radius grows to a circle and
        // it lands on the dock icon; the rest
        // of the deck slides away as before.
        var morphPlacement: ZCSwitcherPlacement?
        var morphIconFrame = CGRect.null
        if goHome, let dockManager {
            let page = Int(currentPageFloat.rounded())
            morphPlacement = placements.min {
                abs($0.index - page) < abs($1.index - page)
            }
            if let candidate = morphPlacement {
                morphIconFrame = dockManager.iconFrame(
                    forAppUUID: candidate.appUUID,
                    in: dockManager.windowHostingView)
                if morphIconFrame.isNull || morphIconFrame.isEmpty {
                    morphPlacement = nil
                } else {
                    let view = candidate.view
                    let mask = CALayer()
                    mask.backgroundColor = UIColor.black.cgColor
                    mask.cornerCurve = .continuous
                    mask.bounds = CGRect(x: 0, y: 0,
                                         width: view.bounds.width,
                                         height: view.bounds.height)
                    mask.position = CGPoint(x: view.bounds.width / 2,
                                            y: view.bounds.height / 2)
                    view.layer.mask = mask
                    view.clipsToBounds = true
                    let spring = CASpringAnimation(keyPath: "bounds.size.height")
                    spring.fromValue = view.bounds.height
                    spring.toValue = view.bounds.width
                    spring.mass = 1
                    spring.stiffness = pow(2 * Double.pi / Spring.dismiss.duration, 2)
                    spring.damping = 4 * Double.pi * Double(Spring.dismiss.damping)
                        / Spring.dismiss.duration
                    spring.duration = spring.settlingDuration
                    spring.fillMode = .both
                    spring.isRemovedOnCompletion = false
                    mask.bounds.size.height = view.bounds.width
                    mask.add(spring, forKey: "zcGoHomeSquare")
                }
            }
        }
        let animator = UIViewPropertyAnimator(duration: Spring.dismiss.duration,
                                              dampingRatio: Spring.dismiss.damping) { [self] in
            backdrop?.effect = nil
            backdrop?.contentView.backgroundColor = .clear
            titleContainer?.alpha = 0
            titleContainer?.center.x -= slide
            for placement in placements {
                if placement === morphPlacement {
                    let view = placement.view
                    let scale = morphIconFrame.width / max(view.bounds.width, 1)
                    view.center = CGPoint(x: morphIconFrame.midX,
                                          y: morphIconFrame.midY)
                    view.transform = CGAffineTransform(scaleX: scale, y: scale)
                    view.layer.cornerRadius = view.bounds.width / 2
                    placement.shadowView?.center = view.center
                    placement.shadowView?.alpha = 0
                    placement.backingView?.center = view.center
                    placement.backingView?.alpha = 0
                } else {
                    placement.view.center.x -= slide
                    placement.shadowView?.center.x -= slide
                    placement.shadowView?.alpha = 0
                    placement.backingView?.center.x -= slide
                }
            }
        }
        animator.addCompletion { [weak self] _ in
            guard let self else { return }
            teardown(reason: "dismiss", minimized: goHome)
            if goHome {
                // Bookkeeping only (anchor, parallax,
                // tucked behind the others): every
                // window is already hidden, so no
                // shrink picture follows (2.0.0.113).
                dockManager?.minimizeAllWindowsWithoutAnimation()
            }
        }
        animator.startAnimation()
    }

    /// Closes the switcher at once, windows restored in the same breath:
    /// for the paths that act on the windows right after, like bringing
    /// one forward or closing them all.
    func dismissImmediately(reason: String = "user action") {
        guard isOpen else { return }
        teardown(reason: reason)
    }

    // MARK: - Giving the windows back

    /// Restores one window to exactly what it was before it was
    /// borrowed — or, on the go-home path, to that state already
    /// minimized (2.0.0.113), so the front window never flashes
    /// back onto the stage on its way into the dock.
    private func restore(_ placement: ZCSwitcherPlacement, minimized: Bool = false) {
        placement.reboundAnimator?.stopAnimation(true)
        placement.reboundAnimator = nil
        let view = placement.view
        view.layer.removeAllAnimations()
        view.layer.mask = nil
        view.transform = placement.savedTransform
        view.center = placement.savedCenter
        view.alpha = placement.savedAlpha
        view.isHidden = minimized ? true : placement.savedHidden
        view.clipsToBounds = placement.savedClipsToBounds
        view.layer.cornerRadius = placement.savedCornerRadius
        view.layer.cornerCurve = placement.savedCornerCurve
        view.layer.maskedCorners = placement.savedMaskedCorners
        view.layer.shadowOpacity = placement.savedShadowOpacity
        view.backgroundColor = placement.savedBackgroundColor
        view.isOpaque = placement.savedIsOpaque
        view.isUserInteractionEnabled = placement.savedInteraction
        restoreLayerInput(placement)
        view.accessibilityElementsHidden = placement.savedAccessibilityHidden
        let sceneView = placement.decoratedVC?.appSceneVC.view
        sceneView?.backgroundColor = placement.savedSceneBackgroundColor
        sceneView?.isOpaque = placement.savedSceneIsOpaque
        sceneView?.layer.masksToBounds = placement.savedSceneMasksToBounds
        sceneView?.layer.cornerRadius = placement.savedSceneCornerRadius
        sceneView?.layer.maskedCorners = placement.savedSceneMaskedCorners
        for (decoration, wasHidden) in placement.decorations {
            decoration.isHidden = wasHidden
        }
        placement.decorations = []
        placement.dragOffsetY = 0
        // Frame management resumes: the window settles at its own place.
        placement.decoratedVC?.switcherDidRestore()
        ZCSwitcherLog.write("restore \(placement.appName)")
    }

    /// Ends the switcher: every window restored, the stacking as it was,
    /// focus given back, and the switcher's own views gone. The reason
    /// is logged: a teardown nobody asked for restores the front
    /// window full screen, and the log should say whose doing it was.
    private func teardown(reason: String = "user action", minimized: Bool = false) {
        ZCSwitcherLog.write("teardown: \(reason)")
        watchdog?.invalidate()
        watchdog = nil
        recoveryTimer?.invalidate()
        recoveryTimer = nil
        foregroundRecoveryUntil = nil
        recoveryStartedAt = nil
        goneFirstSeen = [:]
        stopObservingAppLifecycle()
        backgroundedWhileOpen = false
        scrollStillsActive = false
        for placement in placements {
            restore(placement, minimized: minimized)
        }
        // The stacking as it was: the original subviews that are still
        // there, in their original order. Rebuilt by insertion, not by
        // bringing to front, which would unstash tucked-away windows.
        if let hostView = dockManager?.windowHostingView {
            var index = 0
            for view in originalSubviewOrder where view.superview === hostView {
                hostView.insertSubview(view, at: index)
                index += 1
            }
        }
        for placement in placements {
            placement.shadowView?.removeFromSuperview()
            placement.backingView?.removeFromSuperview()
            placement.snapshotView?.removeFromSuperview()
            if placement.isHostWindow {
                // The still was the switcher's own view;
                // the real screen is the root overlay.
                placement.view.removeFromSuperview()
            }
        }
        backdrop?.removeFromSuperview()
        overlay?.removeFromSuperview()
        backdrop = nil
        overlay = nil
        scrollView = nil
        titleContainer = nil
        placements = []
        layout = nil
        draggedPlacement = nil
        isOpen = false
        isTransitioning = false
        dockManager?.isDockInUse = false
        // The dock comes back as it was before the
        // deck hid it (2.0.0.97).
        dockManager?.setDockHiddenForSwitcher(false)
        dockManager?.scheduleAutoTuck()
        if let responder = savedFirstResponder, (responder as? UIView)?.window != nil {
            responder.becomeFirstResponder()
        }
        savedFirstResponder = nil
    }

    // MARK: - Watching

    /// Once a second, as the study's switcher does: a window that left,
    /// went to Picture in Picture, or a screen that changed size ends or
    /// reshapes the deck before anything can go stale. Between those, a
    /// card that drifted from its place is put back — but only then:
    /// a deck at rest is left untouched, so the watch costs a scroll
    /// nothing. While the scenes reconnect after a return from the
    /// background nothing is judged gone at all, and afterwards a
    /// card must look gone twice, well apart, before it is restored:
    /// tearing a card out on a flicker restored the front window full
    /// screen — the deck vanishing into the last app.
    private func validate() {
        guard isOpen, let dockManager else { return }
        let hostView = dockManager.windowHostingView
        if hostView.window == nil {
            if isRecoveringFromBackground {
                ZCSwitcherLog.write("validate: host window missing during foreground recovery, waiting")
                return
            }
            ZCSwitcherLog.write("validate: host window gone, teardown")
            teardown(reason: "host window gone")
            return
        }
        if hostView.bounds != presentedBounds {
            // The screen changed size under the deck, as on rotation:
            // reshape the deck for it rather than ending it.
            ZCSwitcherLog.write("validate: host bounds changed \(presentedBounds) -> \(hostView.bounds), reshaping")
            presentedBounds = hostView.bounds
            layout = ZCSwitcherLayout(screenSize: hostView.bounds.size,
                                      safeTop: dockManager.keyWindow?.safeAreaInsets.top ?? 0,
                                      safeBottom: dockManager.keyWindow?.safeAreaInsets.bottom ?? 0,
                                      cardCount: placements.count)
            scrollView?.contentSize = CGSize(width: layout?.contentWidth ?? 0,
                                             height: hostView.bounds.height)
            backdrop?.frame = hostView.bounds
            layoutDeck(pageFloat: currentPageFloat, animated: false)
            return
        }
        guard !isTransitioning else { return }
        // Mid-scroll the deck is placed every frame by the scroll
        // itself, and asserted whole when the scroll ends: the
        // watchdog only judges a deck at rest, so its drift checks
        // never fight the scroll's own placement.
        let isScrolling = scrollView?.isDragging == true || scrollView?.isDecelerating == true
        if let layout, !isScrolling {
            let pageFloat = currentPageFloat
            let frames = placements.map { placement in
                layout.cardFrame(index: placement.index, pageFloat: pageFloat,
                                 aspect: aspect(of: placement))
            }
            let drifted = placements.contains { placement in
                guard !placement.isClosing, placement.reboundAnimator == nil else {
                    return false
                }
                let frame = frames[placement.index]
                if hasDrifted(placement, frame: frame) {
                    return true
                }
                // A title left faded or misplaced by a scroll's last
                // frame is drift too: the deck at rest must show every
                // title the layout says it should.
                let title = layout.titleFrame(cardRect: frame.rect, scale: frame.scale,
                                              rel: CGFloat(placement.index) - pageFloat,
                                              nameWidth: placement.titleNameWidth,
                                              dragOffsetY: placement.dragOffsetY)
                if let icon = placement.titleIconView,
                   abs(icon.alpha - title.alpha) > 0.01 || icon.frame != title.iconFrame {
                    return true
                }
                if let clip = placement.titleClipView,
                   abs(clip.alpha - title.alpha) > 0.01 || clip.frame != title.nameFrame {
                    return true
                }
                return false
            }
            if drifted {
                ZCSwitcherLog.write("validate: drift found, re-asserting deck")
                layoutDeck(pageFloat: pageFloat, animated: false)
            } else {
                assertStackOrder()
            }
        }
        // While the scenes reconnect, a card whose window flickers out
        // of the dock's list is on its way back, not gone: no card is
        // restored until the recovery ends.
        if isRecoveringFromBackground {
            return
        }
        // A card is restored only when it still looks gone at a second
        // check well after the first, so a momentary flicker — a
        // window re-hosted, the dock's list rebuilt — never tears a
        // card out of the deck.
        let now = Date()
        var confirmedGone: [ZCSwitcherPlacement] = []
        var firstSeen: [ZCSwitcherPlacement] = []
        for placement in placements {
            let invalid = !placement.isStillValid
            let notInApps = !placement.isStillInDock(dockManager)
            let inPiP = placement.decoratedVC.map {
                PiPManager.shared?.isPiP(withDecoratedVC: $0) == true
            } ?? false
            guard invalid || notInApps || inPiP else {
                goneFirstSeen[ObjectIdentifier(placement)] = nil
                continue
            }
            if let first = goneFirstSeen[ObjectIdentifier(placement)], now.timeIntervalSince(first) >= 1.2 {
                ZCSwitcherLog.write("validate: \(placement.appName) gone confirmed (invalid=\(invalid) notInApps=\(notInApps) pip=\(inPiP))")
                confirmedGone.append(placement)
            } else {
                if goneFirstSeen[ObjectIdentifier(placement)] == nil {
                    goneFirstSeen[ObjectIdentifier(placement)] = now
                    ZCSwitcherLog.write("validate: \(placement.appName) looks gone (invalid=\(invalid) notInApps=\(notInApps) pip=\(inPiP)), confirming")
                }
                firstSeen.append(placement)
            }
        }
        if !firstSeen.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
                self?.validate()
            }
        }
        guard !confirmedGone.isEmpty else { return }
        let gone = confirmedGone
        let removedIndices = gone.map(\.index)
        for placement in gone {
            goneFirstSeen[ObjectIdentifier(placement)] = nil
            restore(placement)
            placement.shadowView?.removeFromSuperview()
            placement.backingView?.removeFromSuperview()
            placement.snapshotView?.removeFromSuperview()
            placement.titleIconView?.removeFromSuperview()
            placement.titleClipView?.removeFromSuperview()
            if placement.isHostWindow {
                placement.view.removeFromSuperview()
            }
        }
        placements.removeAll { placement in gone.contains { $0 === placement } }
        reflow(removedIndices: removedIndices)
    }

    /// A window left the dock: the deck settles at once rather than at
    /// the next watch — unless the scenes are still reconnecting, when
    /// the recovery's end judges it afresh.
    func taskDidLeave() {
        if isRecoveringFromBackground {
            ZCSwitcherLog.write("taskDidLeave during foreground recovery, deferring")
            return
        }
        validate()
    }

    // MARK: - App lifecycle

    /// Watches the app resign, background and return while the deck is
    /// up, so the deck survives the trip: stills of the cards are taken
    /// before the scenes disconnect, and the deck is put back exactly
    /// as it was left on the way in.
    private func observeAppLifecycle() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appWillResignActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    private func stopObservingAppLifecycle() {
        NotificationCenter.default.removeObserver(self)
    }

    /// The app is about to resign active: still the cards while their
    /// scenes are still connected, so a return never shows them black.
    @objc private func appWillResignActive() {
        guard isOpen, !isTransitioning else { return }
        // A still taken of a window hidden under its scroll still
        // would come back blank: bring the live cards back first,
        // then still them for the trip to the background.
        endScrollStills()
        captureSnapshots()
    }

    /// The app went to the background with the deck up: remember where
    /// the deck stood and rest the watchdog until the return.
    @objc private func appDidEnterBackground() {
        guard isOpen else { return }
        backgroundedWhileOpen = true
        savedPageFloat = currentPageFloat
        watchdog?.invalidate()
        watchdog = nil
        ZCSwitcherLog.write("backgrounded with deck open page=\(savedPageFloat)")
    }

    /// The app is coming back: put the deck back as it was left before
    /// the first frame shows — borrowed state re-asserted, scenes'
    /// layers silenced again where reconnecting made new ones, the
    /// deck on its saved page — and start the recovery that waits for
    /// the scenes' remote layers to reconnect before anything is
    /// judged gone.
    @objc private func appWillEnterForeground() {
        guard isOpen, backgroundedWhileOpen else { return }
        backgroundedWhileOpen = false
        ZCSwitcherLog.write("returning to foreground with deck open page=\(savedPageFloat)")
        for placement in placements {
            suppressLayerInput(placement)
            for (decoration, _) in placement.decorations where !decoration.isHidden {
                decoration.isHidden = true
            }
            placement.shadowPathWidth = 0
        }
        scrollView?.contentOffset.x = savedPageFloat * (layout?.stride ?? 0)
        layoutDeck(pageFloat: savedPageFloat, animated: false)
        // The stills stand where the cards now stand, not where they
        // were when the app resigned.
        if let layout {
            for placement in placements {
                guard let still = placement.snapshotView else { continue }
                let frame = layout.cardFrame(index: placement.index,
                                             pageFloat: savedPageFloat,
                                             aspect: aspect(of: placement))
                let scaled = frame.rect.insetBy(dx: -frame.rect.width * (frame.scale - 1) / 2,
                                                dy: -frame.rect.height * (frame.scale - 1) / 2)
                still.frame = scaled.offsetBy(dx: 0, dy: placement.dragOffsetY)
                still.layer.cornerRadius = ZCSwitcherMetrics.previewCornerShare * scaled.width
            }
        }
        startPage = Int(savedPageFloat.rounded())
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.validate()
        }
        beginForegroundRecovery()
    }

    /// The app is active again. The stills stay until the recovery
    /// sees the scenes' layers back — a fixed moment was too short
    /// for some scenes and too long for others — so becoming active
    /// only makes sure the recovery is running.
    @objc private func appDidBecomeActive() {
        guard isOpen, backgroundedWhileOpen == false else { return }
        if !isRecoveringFromBackground, placements.contains(where: { $0.snapshotView != nil }) {
            beginForegroundRecovery()
        }
    }

    /// Puts the cards on stills for a scroll: each card's still is
    /// captured as it stands and its window hidden under it, so the
    /// scroll composites plain snapshots instead of live remote
    /// scenes. The windows keep being placed underneath, so the live
    /// cards are already where they belong when they come back.
    private func beginScrollStills() {
        guard isOpen, !scrollStillsActive, !isRecoveringFromBackground else { return }
        captureSnapshots()
        scrollStillsActive = true
        for placement in placements where !placement.isClosing {
            if placement.snapshotView != nil {
                placement.view.isHidden = true
            }
        }
        ZCSwitcherLog.write("scroll stills on")
    }

    /// Brings the live cards back from their scroll stills: windows
    /// shown again and stills let go. The caller asserts the deck
    /// whole right after, so no card comes back stale.
    private func endScrollStills() {
        guard scrollStillsActive else { return }
        scrollStillsActive = false
        for placement in placements {
            placement.view.isHidden = false
        }
        removeSnapshots(animated: false)
        ZCSwitcherLog.write("scroll stills off")
    }

    /// Stills of the cards as they stand, laid over them: what the
    /// cards show while their scenes are away.
    private func captureSnapshots() {
        guard let hostView = dockManager?.windowHostingView, let layout else { return }
        for placement in placements where !placement.isClosing {
            placement.snapshotView?.removeFromSuperview()
            guard let still = placement.view.snapshotView(afterScreenUpdates: false) else { continue }
            let frame = layout.cardFrame(index: placement.index,
                                         pageFloat: currentPageFloat,
                                         aspect: aspect(of: placement))
            let scaled = frame.rect.insetBy(dx: -frame.rect.width * (frame.scale - 1) / 2,
                                            dy: -frame.rect.height * (frame.scale - 1) / 2)
            still.frame = scaled.offsetBy(dx: 0, dy: placement.dragOffsetY)
            // The clip's radius is the card's on-screen radius
            // at this card's own scale (2.0.0.116): the layout's
            // unscaled cornerRadius was wider than the corner
            // baked into the snapshot of a scaled-down stacked
            // card, and the band between the two arcs showed
            // the still's solid background — a black edge
            // travelling with the card as the deck slid, in
            // dark mode. Matched arcs leave no band, and the
            // still itself stays clear so its corners show
            // what a live card's corners show: the backing
            // and backdrop behind it, never a fill of its own.
            still.layer.cornerRadius = ZCSwitcherMetrics.previewCornerShare * scaled.width
            still.layer.cornerCurve = .continuous
            still.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner,
                                         .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            still.clipsToBounds = true
            still.backgroundColor = .clear
            still.isOpaque = false
            still.alpha = 1
            still.isUserInteractionEnabled = false
            hostView.insertSubview(still, aboveSubview: placement.view)
            placement.snapshotView = still
        }
        ZCSwitcherLog.write("captured card stills")
    }

    private func removeSnapshots(animated: Bool) {
        let stills = placements.compactMap(\.snapshotView)
        for placement in placements {
            placement.snapshotView = nil
        }
        guard !stills.isEmpty else { return }
        if animated {
            UIView.animate(withDuration: 0.2) {
                for still in stills {
                    still.alpha = 0
                }
            } completion: { _ in
                for still in stills {
                    still.removeFromSuperview()
                }
            }
        } else {
            for still in stills {
                still.removeFromSuperview()
            }
        }
    }
}

// MARK: - Scrolling

extension ZCTaskSwitcherController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isOpen, !isTransitioning else { return }
        layoutDeck(pageFloat: currentPageFloat, animated: false, asserting: false)
    }

    /// A scroll at rest is asserted once in full: whatever drifted
    /// while the deck moved is put back before it can be seen wrong.
    /// The live cards come back from their stills first, so the
    /// assertion holds the real windows, not the snapshots.
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard isOpen, !isTransitioning, !decelerate else { return }
        endScrollStills()
        layoutDeck(pageFloat: currentPageFloat, animated: false)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard isOpen, !isTransitioning else { return }
        endScrollStills()
        layoutDeck(pageFloat: currentPageFloat, animated: false)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        ZCSwitcherLog.write("scroll began page=\(currentPageFloat)")
        startPage = Int(currentPageFloat.rounded())
        // A scroll takes over from any card springing back.
        for placement in placements {
            placement.reboundAnimator?.stopAnimation(true)
            placement.reboundAnimator = nil
            placement.dragOffsetY = 0
        }
        beginScrollStills()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard let layout else { return }
        let page = layout.snapPage(pageFloat: currentPageFloat, velocity: velocity.x, startPage: startPage)
        startPage = page
        targetContentOffset.pointee.x = layout.offset(forPage: page)
    }
}

// MARK: - Card drag direction

extension ZCTaskSwitcherController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let overlay else {
            return true
        }
        let velocity = pan.velocity(in: overlay)
        let isCardDrag = zcSwitcherIsCardDrag(velocity: velocity)
        ZCSwitcherLog.write("cardPan shouldBegin=\(isCardDrag) velocity=\(velocity)")
        return isCardDrag
    }
}

private extension UIWindow {
    /// The first responder inside a view, found by walking it: the focus
    /// the switcher gives back when it closes.
    func firstResponder(in view: UIView) -> UIResponder? {
        if view.isFirstResponder {
            return view
        }
        for subview in view.subviews {
            if let responder = firstResponder(in: subview) {
                return responder
            }
        }
        return nil
    }
}

/// Sets a layer's own hit-testing switch (`allowsHitTesting`, the
/// switch Core Animation consults when it delivers touches to a hosted
/// scene's context), saving what it was first when asked. Returns
/// whether the layer had the switch to set.
@discardableResult
private func zcSetLayerAllowsHitTesting(_ layer: CALayer, _ allows: Bool,
                                        savingInto saved: NSMapTable<CALayer, NSNumber>?) -> Bool {
    typealias GetIMP = @convention(c) (AnyObject, Selector) -> Bool
    typealias SetIMP = @convention(c) (AnyObject, Selector, Bool) -> Void
    let get = Selector("allowsHitTesting")
    let set = Selector("setAllowsHitTesting:")
    guard layer.responds(to: get), layer.responds(to: set),
          let getIMP = layer.method(for: get),
          let setIMP = layer.method(for: set) else {
        return false
    }
    if let saved, saved.object(forKey: layer) == nil {
        saved.setObject(NSNumber(value: unsafeBitCast(getIMP, to: GetIMP.self)(layer, get)),
                        forKey: layer)
    }
    unsafeBitCast(setIMP, to: SetIMP.self)(layer, set, allows)
    return true
}

/// The switcher's touch surface. It notes where each touch lands, so
/// the log can say whether the deck or something under it took a touch
/// the deck should have had.
private final class ZCSwitcherOverlayView: UIView {
    private var lastHitName = ""

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        let name = hit.map { String(describing: type(of: $0)) } ?? "nil"
        if name != lastHitName {
            lastHitName = name
            ZCSwitcherLog.write("overlay hitTest -> \(name) at \(point)")
        }
        return hit
    }
}

/// The switcher's diagnostic log, in the app's Documents/Logs as
/// ZCSwitcher.log: what it borrowed, where it placed the cards, and what
/// the gestures did, so a switcher that misbehaves on a device can say
/// why. One session per presentation, the file kept small.
enum ZCSwitcherLog {
    private static let url: URL = {
        let logs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("ZCSwitcher.log")
    }()
    private static let queue = DispatchQueue(label: "zc.switcher.log")

    static func beginSession(tasks: Int, hostBounds: CGRect) {
        queue.async {
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
               size > 256 * 1024 {
                try? FileManager.default.removeItem(at: url)
            }
        }
        write("=== present tasks=\(tasks) hostBounds=\(hostBounds)")
    }

    static func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
