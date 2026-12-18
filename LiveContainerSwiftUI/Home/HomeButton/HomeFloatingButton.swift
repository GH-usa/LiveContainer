//
//  HomeFloatingButton.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// The "show the Home button in apps" switch, shared by Settings, the Home
/// Screen and TweakLoader. It lives in the app group's defaults, the one
/// store guests can read; builds before it moved there wrote the host's
/// standard defaults, which `migrateIfNeeded()` copies over once.
enum HomeButtonSetting {
    /// The defaults key, which TweakLoader reads as the same string.
    static let key = "LCShowHomeButtonInApps"

    /// Copies the switch from the standard defaults into the app group's,
    /// once, when the group's has no value yet. Settings calls this when it
    /// appears, so a switch turned on before the move stays on.
    static func migrateIfNeeded() {
        let shared = LCUtils.appGroupUserDefault
        guard shared.object(forKey: key) == nil,
              let legacy = UserDefaults.standard.object(forKey: key) else {
            return
        }
        shared.set(legacy, forKey: key)
    }
}

/// The one floating Home button's shared state (2.0.0.6 single
/// authority): visibility, hide countdown and resting place live here,
/// not in each render site. The desktop and presented-screen sites
/// render the same button from this state, and only one site renders
/// at a time, so there is never a second button with its own state.
///
/// One button, one place, everywhere (2.0.0.9): the resting place
/// lives in the app group's defaults (`ZCHomeButtonPlacement`,
/// edge + fraction), the one store the host and every guest process
/// read and write. Before, the host kept it in its standard
/// defaults and each guest in its own container's copy, so the
/// desktop, Settings, SideStore and other apps each rested the
/// button somewhere else. The resting area is computed the same
/// way on every surface too — screen bounds, safe-area top, and a
/// bottom clearance the host publishes from its dock geometry —
/// so the same edge and fraction land on the same point of the
/// screen in the host and in guests. Dragging anywhere saves the
/// one placement; every surface reloads it when it appears.
@MainActor
final class HomeFloatingButtonState: ObservableObject {
    static let shared = HomeFloatingButtonState()

    /// Whether the button is on screen now, before its five seconds run out.
    @Published var isShown = true
    /// Set by the rendering site each pass: whether the button may show
    /// at all (the switch on, and not searching).
    var isAvailable = false
    /// The resting edge (0 left, 1 right, 2 top, 3 bottom, matching
    /// LCHomeButtonEdge) and how far along it the button rests.
    @Published var edge: Int
    @Published var fraction: CGFloat
    /// Live center while dragging; nil when resting.
    @Published var dragCenter: CGPoint?
    /// Center where the current drag began, captured once so the
    /// button follows the finger from a fixed origin instead of
    /// re-deriving its start from the resting place on every
    /// gesture report (2.0.0.7: the host button jittered and left
    /// ghost circles on the desktop and in Settings).
    var dragStartCenter: CGPoint?
    /// Where the finger was when the current drag began, in global
    /// coordinates (2.0.0.8): the drag reports the finger in global
    /// space and the center is start center plus the finger's travel
    /// from here, as the guest button's pan does with its fixed
    /// offset from the finger. Measuring in the button's own local
    /// space fed the button's own movement back into the next
    /// report, which is what made it tremble and run around.
    var dragStartLocation: CGPoint?
    /// The last drag report's finger place and time, and the
    /// finger's speed from the reports so far (points per second,
    /// smoothed between reports), for the settle's fling.
    var lastDragLocation: CGPoint?
    var lastDragTime: Date?
    var dragVelocity = CGVector.zero
    /// Set when a long press closes every app, so the press that follows
    /// it doesn't also step Home a second time.
    var didCloseAll = false
    /// Set when a drag moved the button, so the press ending the drag
    /// doesn't also step Home.
    var didDrag = false
    /// Counts long presses, so each one plays a medium tap.
    @Published var longPresses = 0

    private var hideTask: Task<Void, Never>?
    private static let hideDelay: Duration = .seconds(5)
    private static let placementKey = "ZCHomeButtonPlacement"
    private static let bottomClearanceKey = "ZCHomeButtonBottomClearance"

    /// The button's reach from a screen edge at rest: its radius
    /// plus the 6pt margin, the guest button's inset exactly, so
    /// host and guest areas agree to the point.
    static let reach: CGFloat = 32
    /// How close the center may come to a screen edge mid-drag:
    /// the radius alone, as the guest pan clamps.
    static let dragInset: CGFloat = 26

    private init() {
        if let saved = Self.savedPlacement() {
            self.edge = saved.edge
            self.fraction = saved.fraction
        } else {
            // First place, as the guest button's: right edge, 62% down.
            self.edge = 1
            self.fraction = 0.62
        }
        Self.installTouchWake()
    }

    /// The saved placement from the app group's defaults, falling
    /// back to the pre-2.0.0.9 standard-defaults entry (and
    /// migrating it into the group) so an existing resting place
    /// survives the move.
    private static func savedPlacement() -> (edge: Int, fraction: CGFloat)? {
        let group = LCUtils.appGroupUserDefault
        var saved = group.dictionary(forKey: placementKey)
        if saved == nil, let legacy = UserDefaults.standard.dictionary(forKey: placementKey) {
            group.set(legacy, forKey: placementKey)
            saved = legacy
        }
        guard let edge = saved?["edge"] as? NSNumber, let fraction = saved?["fraction"] as? NSNumber,
              (0...3).contains(edge.intValue) else {
            return nil
        }
        return (edge.intValue, min(max(CGFloat(fraction.doubleValue), 0), 1))
    }

    /// Re-reads the shared placement: a guest may have moved the
    /// button while the host was covered.
    func reloadPlacement() {
        guard dragStartCenter == nil, let saved = Self.savedPlacement() else {
            return
        }
        if saved.edge != edge || abs(saved.fraction - fraction) > 0.0001 {
            edge = saved.edge
            fraction = saved.fraction
        }
    }

    /// Publishes how far the resting area stops short of the
    /// screen's bottom (the host's dock and pill row live there),
    /// so guests compute the identical area.
    func saveBottomClearance(_ clearance: CGFloat) {
        let group = LCUtils.appGroupUserDefault
        if abs(group.double(forKey: Self.bottomClearanceKey) - clearance) > 0.5 {
            group.set(Double(clearance), forKey: Self.bottomClearanceKey)
        }
    }

    /// The key window's safe-area insets, for the canonical area.
    static func windowSafeInsets() -> UIEdgeInsets {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if let window = windowScene.keyWindow ?? windowScene.windows.first {
                return window.safeAreaInsets
            }
        }
        return .zero
    }

    /// The one resting area, in screen coordinates: inset by the
    /// reach on the sides, from the safe-area top, and stopping
    /// the published clearance short of the bottom. The guest
    /// button computes this same rect from its window.
    static func canonicalArea(size: CGSize, safeTop: CGFloat, bottomClearance: CGFloat) -> CGRect {
        let top = safeTop + reach
        let bottom = size.height - bottomClearance
        return CGRect(x: reach, y: top,
                      width: max(size.width - reach * 2, 0),
                      height: max(bottom - top, 0))
    }

    /// Where the center may go mid-drag, in screen coordinates.
    static func dragBounds(size: CGSize) -> CGRect {
        CGRect(x: dragInset, y: dragInset,
               width: max(size.width - dragInset * 2, 0),
               height: max(size.height - dragInset * 2, 0))
    }

    /// Brings the button back and starts its five seconds again.
    func poke() {
        isShown = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: Self.hideDelay)
            guard !Task.isCancelled else { return }
            // Never fade out from under a finger mid-drag; the
            // release pokes again and starts a fresh countdown.
            guard dragStartCenter == nil else { return }
            isShown = false
        }
    }

    func savePlacement() {
        let placement: [String: Any] = ["edge": edge, "fraction": Double(fraction)]
        LCUtils.appGroupUserDefault.set(placement, forKey: Self.placementKey)
        // The standard copy stays as the downgrade fallback.
        UserDefaults.standard.set(placement, forKey: Self.placementKey)
    }

    /// The button's center for its resting place within `area` (the
    /// rect its center may move in), as the guest placement computes.
    func restingCenter(in area: CGRect) -> CGPoint {
        let x = area.minX + area.width * fraction
        let y = area.minY + area.height * fraction
        switch edge {
        case 0: return CGPoint(x: area.minX, y: y)
        case 2: return CGPoint(x: x, y: area.minY)
        case 3: return CGPoint(x: x, y: area.maxY)
        default: return CGPoint(x: area.maxX, y: y)
        }
    }

    /// The place on the edge nearest to `point`, sides winning over
    /// top/bottom unless much closer, as the guest placement decides
    /// (side preference 3).
    func settle(near point: CGPoint, in area: CGRect) {
        let x = min(max(point.x, area.minX), area.maxX)
        let y = min(max(point.y, area.minY), area.maxY)
        let alongSide = area.height > 0 ? (y - area.minY) / area.height : 0.5
        let alongTop = area.width > 0 ? (x - area.minX) / area.width : 0.5
        let toLeft = x - area.minX
        let toRight = area.maxX - x
        let toTop = (y - area.minY) * 3
        let toBottom = (area.maxY - y) * 3
        let nearest = min(min(toLeft, toRight), min(toTop, toBottom))
        if nearest == toLeft {
            edge = 0; fraction = alongSide
        } else if nearest == toRight {
            edge = 1; fraction = alongSide
        } else if nearest == toTop {
            edge = 2; fraction = alongTop
        } else {
            edge = 3; fraction = alongTop
        }
        savePlacement()
    }

    /// Tap anywhere wakes the hidden button, as in guests: the guest
    /// button hears every touch through sendEvent, so the host does
    /// the same. Installed once; the original implementation always
    /// runs first and untouched.
    private static func installTouchWake() {
        struct Once { static var done = false }
        guard !Once.done else { return }
        Once.done = true
        guard let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let replacement = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.zcHomeButtonSendEvent(_:))) else {
            return
        }
        method_exchangeImplementations(original, replacement)
    }
}

extension UIApplication {
    @objc func zcHomeButtonSendEvent(_ event: UIEvent) {
        zcHomeButtonSendEvent(event)
        guard event.type == .touches,
              event.allTouches?.contains(where: { $0.phase == .began }) == true else {
            return
        }
        Task { @MainActor in
            let state = HomeFloatingButtonState.shared
            if state.isAvailable && !state.isShown {
                state.poke()
            }
        }
    }
}

/// The floating Home button: one button, rendered by whichever site is
/// frontmost (the desktop, or a screen presented over it). Pressing it
/// does what Home does; holding it closes every app; dragging it moves
/// it to another edge, as in guests. It hides after five seconds
/// without a touch; tapping anywhere brings it back. The Settings
/// switch governs everywhere, zContainer's own Settings screen
/// included (2.0.0.8: it showed there whatever the switch said).
/// Search keeps its own Home button, so the floating one stays out
/// of search.
struct HomeFloatingButton: View {
    /// Where things go on this screen, for the button's resting area.
    let metrics: HomeMetrics
    /// Whether this site is the one rendering the button now. The
    /// desktop site stands down while a screen is presented, so the
    /// button exists exactly once.
    var rendersButton = true
    /// Whether this site keeps the button regardless of the
    /// Appearance switch. Presented screens (Settings and the
    /// rest) always keep it — the switch governs the desktop
    /// and apps, and Settings needs the exit path exactly as
    /// SideStore does (2.0.0.9).
    var alwaysShows = false

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether Settings > Appearance has the button on.
    @AppStorage(HomeButtonSetting.key, store: LCUtils.appGroupUserDefault) private var showsButton = false
    @ObservedObject private var state = HomeFloatingButtonState.shared

    var body: some View {
        let isAvailable = rendersButton && (alwaysShows || showsButton) && !model.isSearching

        // Positioned in screen coordinates (2.0.0.9): the desktop
        // and presented-screen sites sit in different SwiftUI
        // coordinate spaces (safe-area handling differs), so the
        // shared center is converted from global space into this
        // site's space — the button lands on the same screen
        // point on the desktop and in Settings.
        GeometryReader { geo in
            let globalCenter = state.dragCenter ?? state.restingCenter(in: restingArea)
            let origin = geo.frame(in: .global).origin
            ZStack {
                if isAvailable {
                    if state.isShown || state.dragCenter != nil {
                        HomeButton(action: pressed)
                            .simultaneousGesture(longPress)
                            .simultaneousGesture(drag)
                            .sensoryFeedback(.impact(weight: .medium), trigger: state.longPresses)
                            .transition(transition)
                    } else {
                        // The resting place stays tappable while hidden, as
                        // a second way back besides tapping anywhere.
                        Color.clear
                            .frame(width: HomeDesign.homeButtonSize, height: HomeDesign.homeButtonSize)
                            .contentShape(.circle)
                            .onTapGesture { state.poke() }
                            .accessibilityHidden(true)
                    }
                }
            }
            .position(x: globalCenter.x - origin.x, y: globalCenter.y - origin.y)
        }
        // While dragging, position changes land in the same frame
        // the finger reports them: an animated position trails the
        // finger and paints ghost circles along the path (2.0.0.7).
        .transaction { transaction in
            if state.dragCenter != nil {
                transaction.animation = nil
            }
        }
        .animation(HomeDesign.modeChange, value: isAvailable)
        .animation(HomeDesign.modeChange, value: state.isShown)
        .onAppear {
            // Only the rendering site speaks for the shared state;
            // the stood-down site must not fight it (2.0.0.7).
            guard rendersButton else { return }
            state.isAvailable = isAvailable
            // A guest may have moved the button while covered;
            // the shared placement wins on every appearance.
            state.reloadPlacement()
            state.saveBottomClearance(bottomClearance)
            state.poke()
        }
        .onChange(of: metrics.size) {
            state.saveBottomClearance(bottomClearance)
        }
        .onChange(of: metrics.pillCenter) {
            state.saveBottomClearance(bottomClearance)
        }
        .onDisappear {
            // A drag cancelled by the view going away (screen
            // switch, scene change) never reaches onEnded; settle
            // from wherever the finger left it instead of leaving
            // the button stranded mid-screen.
            guard state.dragStartCenter != nil else { return }
            if let center = state.dragCenter {
                state.settle(near: center, in: restingArea)
            }
            state.dragCenter = nil
            state.dragStartCenter = nil
            state.dragStartLocation = nil
            state.lastDragLocation = nil
            state.lastDragTime = nil
            state.dragVelocity = .zero
            state.savePlacement()
        }
        .onChange(of: isAvailable) {
            guard rendersButton else { return }
            state.isAvailable = isAvailable
            state.poke()
        }
        .onChange(of: model.openFolderID) { state.poke() }
        .onChange(of: model.isSearching) { state.poke() }
        .onChange(of: model.isEditing) { state.poke() }
        .onChange(of: model.page) { state.poke() }
        // A drag reports its position at gesture rate; poking on every
        // report would cancel and rebuild the hide countdown just as
        // often. The drag's start and end are what bring the button back.
        .onChange(of: model.drag == nil) { state.poke() }
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                state.reloadPlacement()
                state.poke()
            }
        }
    }

    /// How far the resting area stops short of the screen's
    /// bottom on this surface: clear of the pill row and dock
    /// when the dock is horizontal, the safe area when it is
    /// vertical. Published to the shared defaults so guests
    /// compute the identical area (2.0.0.9).
    private var bottomClearance: CGFloat {
        if metrics.isDockVertical {
            return HomeFloatingButtonState.windowSafeInsets().bottom + HomeFloatingButtonState.reach
        }
        return metrics.size.height - (metrics.pillCenter.y - HomeFloatingButtonState.reach)
    }

    /// The one resting area in screen coordinates, computed
    /// exactly as the guest button computes it from its window:
    /// reach-inset sides, safe-area top, published bottom
    /// clearance. The desktop's edit controls no longer shrink
    /// it — one area on every surface is what keeps the button
    /// in one place.
    private var restingArea: CGRect {
        HomeFloatingButtonState.canonicalArea(
            size: metrics.size,
            safeTop: HomeFloatingButtonState.windowSafeInsets().top,
            bottomClearance: bottomClearance)
    }

    /// Where the center may go while the finger is down: the whole
    /// screen, as the guest button's pan allows — the resting area
    /// only decides where it settles on release, so a drag can pass
    /// over the dock and pill row instead of grinding along them.
    private var dragArea: CGRect {
        HomeFloatingButtonState.dragBounds(size: metrics.size)
    }

    /// Dragging follows the finger freely from where it began;
    /// only on release does the button settle against the nearest
    /// edge. No snap or edge logic runs while the finger is down.
    ///
    /// The gesture measures in global coordinates and the center is
    /// the drag's start center plus the finger's travel from its
    /// start place — absolute positioning, as the guest button's
    /// pan does (finger plus a fixed offset). Measuring in the
    /// button's local space (2.0.0.7) fed the button's own movement
    /// back into the next report: each move shifted the space the
    /// translation was measured in, so the button trembled and ran
    /// around under the finger on the desktop and in Settings,
    /// while the guest button, measuring in its window, stayed put.
    ///
    /// On release the button settles against the edge nearest to
    /// where the finger was heading — its center carried 0.18
    /// seconds along its speed — and springs there over 0.5
    /// seconds at 0.75 damping, starting at the finger's speed
    /// along the way, as a fraction of the distance (the UIKit
    /// spring's normalized initial velocity).
    private var drag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { value in
                let area = restingArea
                if state.dragStartCenter == nil {
                    state.dragStartCenter = state.dragCenter ?? state.restingCenter(in: area)
                    state.dragStartLocation = value.startLocation
                    state.lastDragLocation = value.location
                    state.lastDragTime = value.time
                    state.dragVelocity = .zero
                    state.didDrag = true
                    state.poke()
                }
                guard let start = state.dragStartCenter,
                      let startLocation = state.dragStartLocation else { return }
                if let lastLocation = state.lastDragLocation,
                   let lastTime = state.lastDragTime {
                    let elapsed = value.time.timeIntervalSince(lastTime)
                    if elapsed > 0.001 {
                        let segment = CGVector(dx: (value.location.x - lastLocation.x) / elapsed,
                                               dy: (value.location.y - lastLocation.y) / elapsed)
                        // Smoothed between reports, as a pan
                        // recognizer's velocity is, so one jittery
                        // report can't fling the button.
                        state.dragVelocity = CGVector(
                            dx: state.dragVelocity.dx * 0.5 + segment.dx * 0.5,
                            dy: state.dragVelocity.dy * 0.5 + segment.dy * 0.5)
                    }
                }
                state.lastDragLocation = value.location
                state.lastDragTime = value.time
                let proposed = CGPoint(x: start.x + value.location.x - startLocation.x,
                                       y: start.y + value.location.y - startLocation.y)
                let bounds = dragArea
                state.dragCenter = CGPoint(
                    x: min(max(proposed.x, bounds.minX), bounds.maxX),
                    y: min(max(proposed.y, bounds.minY), bounds.maxY))
            }
            .onEnded { _ in
                let velocity = state.dragVelocity
                state.dragStartCenter = nil
                state.dragStartLocation = nil
                state.lastDragLocation = nil
                state.lastDragTime = nil
                state.dragVelocity = .zero
                guard let center = state.dragCenter else {
                    return
                }
                let area = restingArea
                let heading = CGPoint(x: center.x + velocity.dx * 0.18,
                                      y: center.y + velocity.dy * 0.18)
                state.settle(near: heading, in: area)
                let target = state.restingCenter(in: area)
                if reduceMotion {
                    withAnimation(.easeOut(duration: 0.2)) {
                        state.dragCenter = nil
                    }
                } else {
                    // The spring's starting speed: the finger's
                    // speed toward the resting place, as a fraction
                    // of the distance there per second.
                    let way = CGVector(dx: target.x - center.x, dy: target.y - center.y)
                    let distance = hypot(way.dx, way.dy)
                    let initialVelocity = distance > 0.5
                        ? min(max((velocity.dx * way.dx + velocity.dy * way.dy) / (distance * distance), -4), 4)
                        : 0.0
                    // 0.5 second response at 0.75 damping, as
                    // stiffness and damping: (2π/0.5)² and
                    // 2 · 0.75 · (2π/0.5).
                    withAnimation(.interpolatingSpring(mass: 1, stiffness: 157.91, damping: 18.85, initialVelocity: initialVelocity)) {
                        state.dragCenter = nil
                    }
                }
                state.poke()
            }
    }

    /// A press: what Home does on the desktop, unless the press is the
    /// tail of a long press or a drag.
    private func pressed() {
        if state.didCloseAll {
            state.didCloseAll = false
        } else if state.didDrag {
            state.didDrag = false
        } else {
            model.goHome()
        }
        state.poke()
    }

    /// Holding the button closes every app's window, as holding the
    /// guest button does, and steps Home once besides.
    private var longPress: some Gesture {
        LongPressGesture(minimumDuration: 0.5)
            .onEnded { _ in
                state.didCloseAll = true
                state.longPresses += 1
                // Land on the desktop first, then close the windows
                // behind it (2.0.0.7): terminating guests while a
                // guest still covers the screen flashes SpringBoard.
                model.goHome()
                if #available(iOS 16.0, *) {
                    MultitaskDockManager.shared.closeAllWindows()
                }
                state.poke()
            }
    }

    /// The button grows in and out, or only fades with Reduce Motion on.
    private var transition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8))
    }
}
