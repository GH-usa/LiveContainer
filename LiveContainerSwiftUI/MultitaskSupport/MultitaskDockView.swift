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
    
    private var infoCacheByUUID = [String: LCAppInfo]()
    private var infoCacheByName = [String: LCAppInfo]()
    private let cacheQueue = DispatchQueue(label: "com.livecontainer.appinfoprovider.cachequeue", attributes: .concurrent)
    
    private init() {}
    
    public func findAppInfo(appName: String, dataUUID: String) -> LCAppInfo? {
        if let appInfo = findAppInfoFromSharedModel(appName: appName, dataUUID: dataUUID) {
            return appInfo
        }
        if let appInfo = findAppInfo(byUUID: dataUUID) {
            return appInfo
        }
        return findAppInfo(byName: appName)
    }
    
    public func findAppInfo(byUUID dataUUID: String) -> LCAppInfo? {
        if let cachedInfo = cacheQueue.sync(execute: { infoCacheByUUID[dataUUID] }) {
            return cachedInfo
        }
        
        guard let appGroupPath = LCSharedUtils.appGroupPath()?.path else { return nil }
        
        let searchPaths = [
            "\(appGroupPath)/LiveContainer/Data/Application/\(dataUUID)/LCAppInfo.plist",
            "\(appGroupPath)/Containers/\(dataUUID)/LCAppInfo.plist",
            "\(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? "")/Data/Application/\(dataUUID)/LCAppInfo.plist"
        ]
        
        for path in searchPaths {
            if FileManager.default.fileExists(atPath: path),
               let appInfoDict = NSDictionary(contentsOfFile: path),
               let bundlePath = appInfoDict["bundlePath"] as? String,
               let appInfo = LCAppInfo(bundlePath: bundlePath) {
                
                cacheQueue.async(flags: .barrier) { self.infoCacheByUUID[dataUUID] = appInfo }
                return appInfo
            }
        }
        return nil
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
            if appModel.appInfo.containers.contains(where: { $0.folderName == dataUUID }) {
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
    
    public func clearCache() {
        cacheQueue.async(flags: .barrier) {
            self.infoCacheByUUID.removeAll()
            self.infoCacheByName.removeAll()
        }
    }
}

// MARK: - App Model for Dock
@objc class DockAppModel: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    @objc let appName: String
    @objc let appUUID: String
    let appInfo: LCAppInfo?
    let view: UIView?
    
    @objc init(appName: String, appUUID: String, appInfo: LCAppInfo? = nil, view: UIView?) {
        self.appName = appName
        self.appUUID = appUUID
        self.appInfo = appInfo
        self.view = view
        super.init()
    }
}

// MARK: - MultitaskDockView Manager
@available(iOS 16.0, *)
@objc public class MultitaskDockManager: NSObject, ObservableObject {
    @objc public static let shared = MultitaskDockManager()
    
    @Published var apps: [DockAppModel] = []
    @Published var isVisible: Bool = false
    /// The dock's resting state is the collapsed button; expanding is a
    /// deliberate double-tap, so a fresh multitask session never opens
    /// with the dock already expanded.
    @Published @objc var isCollapsed: Bool = true
    @Published var settingsChanged: Bool = false

    /// Whether the dock is currently parked off-screen with
    /// only its handle on the edge (hide-to-side). Since the
    /// handle became the dock's only collapsed form (Ann
    /// 2026-11-25, later: the orb is deleted), collapsed and
    /// hidden are the same resting state: isCollapsed says
    /// "not expanded", isDockHidden says the pill itself is
    /// off-screen and the handle is showing. 微珠's multitask
    /// takeover probes the @objc methods that drive this
    /// state (showDockFromHidden, toggleDockVisibility,
    /// hideDockToSide) by name.
    @Published var isDockHidden: Bool = false

    /// Status bar fix state: whether the host status bar override is
    /// currently applied.
    private var statusBarFixApplied = false

    /// The app currently in front in multitask (nil when every window
    /// is minimized, i.e. the user is on the LC home screen). The dock
    /// marks its icon with a breathing green dot. Maintained by
    /// updateStatusBarFix(), which already runs on every front-app
    /// change.
    @Published var frontAppUUID: String?
    /// The app that was in front before the current one — or
    /// the last one before everything went home: the handle's
    /// long press jumps back to it.
    var previousAppUUID: String?
    /// App UUIDs ordered by most recent fronting,
    /// newest first: the quick-switch ribbon's order
    /// (Ann 2026-12-06). Maintained beside
    /// previousAppUUID in updateStatusBarFix();
    /// entries for closed apps are pruned when the
    /// ribbon is built.
    var appRecencyOrder: [String] = []

    @objc public var windowHostingView = VirtualWindowsHostView()

    /// Tap-outside scrim （挡板）, second placement: the scrim lives
    /// inside each visible guest window's container (DecoratedApp-
    /// SceneViewController), above the scene and below the window bar
    /// and resize handle — the one spot proven to receive touches
    /// over a scene (the window bar does). The first attempt put the
    /// scrim in the key window above the app windows; on device the
    /// scene's remote layer still claimed those touches, so it never
    /// fired. Still pure host-side hit-testing: no cross-process
    /// machinery, no sendEvent hooks (both bisect-proven dead ends).
    /// Synced from updateDockFrame and hideDock; the per-window
    /// scrim carries a black 0.20 tint (a clear view claims
    /// no touches in this stack). A matching full-screen backdrop
    /// inside the hosting view covers the non-window areas.
    internal var hostingController: UIHostingController<AnyView>?
    private var tapOutsideBackdrop: UIView?

    public struct Constants {
        // MARK: - Layout & Sizing
        static let defaultDockWidth: CGFloat = 90.0
        static let minAdaptiveDockWidth: CGFloat = 50.0
        static let minAdaptiveIconSize: CGFloat = 10.0
        static let maxIconSize: CGFloat = 100.0
        static let initialDockShowHeight: CGFloat = 120.0

        // MARK: - Margins & Padding
        static let adaptiveWidthVerticalMargin: CGFloat = 20.0
        static let dockVerticalMargin: CGFloat = 30.0
        static let dockContentSpacing: CGFloat = 8.0
        static let dockVerticalPadding: CGFloat = 30.0
        // Extra padding is derived from dockVerticalPadding to match the SwiftUI layout exactly
        
        // MARK: - Ratios & Factors
        // 0.68 (Ann 2026-11-23, recalculated): at the old 0.75 the
        // icons filled the pill — 11.25 pt of side glass at width 90
        // read as oversized and cramped. 0.68 leaves a side margin of
        // ~24% of the icon size, ~1.8x the 8 pt inter-icon spacing:
        // icons 61.2, margins 14.4 at the default width.
        static let iconToWidthRatio: CGFloat = 0.68
        static let maxHeightRatioOfAvailableArea: CGFloat = 0.85
        
        // MARK: - Animation & Interaction


        static let standardAnimationDuration: TimeInterval = 0.3
        static let longAnimationDuration: TimeInterval = 0.4
        
        static let standardSpringDamping: CGFloat = 0.8
        static let standardSpringVelocity: CGFloat = 0.3

        // Hide (Ann 2026-11-23): a calm dematerialize, not a
        // performance — the exit fades in place at a small
        // scale on a plain ease curve. (The matching entrance
        // animation is gone: a session now starts on the
        // handle, whose own fadeIn is the entrance.)
        static let showHideScale: CGFloat = 0.92
        static let hideAnimationDuration: TimeInterval = 0.18

        // Collapse/expand morph (Ann 2026-11-24): ONE physical
        // spring drives the UIKit frame, the SwiftUI morph
        // progress and the root fades, so the dock stretches into
        // the capsule as a single motion. She first picked the
        // jelly tuning (response 0.6, damping 0.60) from the
        // demos, then found it wobbled too much on device and
        // asked for the calm unified spring instead — response
        // 0.55, damping 0.86: essentially no overshoot, just a
        // fluid settle. Before all this, the frame ran a 0.3 s
        // duration spring, the layout a response-0.3 spring
        // (different curve, same-looking numbers) and each icon
        // had its own delayed pop-in — three clocks, and the
        // expansion read as disjointed no matter how they were
        // tuned.
        static let morphSpringResponse: Double = 0.35
        static let morphSpringDamping: Double = 1.0
        // The expand/collapse slide (Ann 2026-12-01, Weizhu's
        // drawer values): the formed dock travels in or out
        // as one piece on this spring.
        static let slideAnimationDuration: TimeInterval = 0.36
        static let slideSpringDamping: CGFloat = 0.86
        static let slideSpringVelocity: CGFloat = 0.3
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
            let baseHeight = expandedDockBaseHeight(for: userWidth, iconSize: iconSize)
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

    /// Extra end inset the pill shape needs beyond the side
    /// padding. A capsule's end is a semicircle of radius width/2;
    /// a square icon of the adaptive size only fits under that
    /// curve once its top edge clears
    /// width/2 - sqrt(width² - icon²)/2 — with the plain side
    /// padding the first icon's corners cross the glass outline
    /// (Ann 2026-11-22). Two points of air on top of the bare
    /// geometric minimum.
    func dockEndExtra(for width: CGFloat) -> CGFloat {
        let iconSize = calculateIconSize(for: width)
        let needed = width / 2 - (width * width - iconSize * iconSize).squareRoot() / 2
        // The +2 is the original snug fit; the extra +7 is
        // breathing room (Ann 2026-11-23: with the end icons
        // grazing the arc — a couple of points of glass at their
        // corners against ~17 at the tip — the pill's ends read
        // as pointy; more glass around the end icons makes the
        // caps read round instead).
        return max(0, needed - 4) + 9
    }

    private func expandedDockBaseHeight(for width: CGFloat, iconSize: CGFloat) -> CGFloat {
        // Expanded dock contents: (apps.count + 1) equal tiles —
        // the app icons and the home tile at the bottom, which is
        // icon-sized like the rest — with apps.count gaps between
        // them. The pill's curved ends add their own allowance on
        // top of the vertical padding, mirrored by the layout's
        // vertical padding. (Until 2026-11-26 the home tile's
        // allowance used the deleted collapse button's size
        // formula — 0.7 ratio, 44–80 clamp — leaving up to ~10pt
        // of phantom height at narrow dock widths.)
        let spacingCount = max(self.apps.count, 0)
        let totalSpacingHeight = CGFloat(spacingCount) * Constants.dockContentSpacing
        return Constants.dockVerticalPadding + iconSize + totalSpacingHeight + 2 * dockEndExtra(for: width)
    }

    private func expandedDockHeight(for width: CGFloat, iconSize: CGFloat) -> CGFloat {
        let baseHeight = expandedDockBaseHeight(for: width, iconSize: iconSize)
        let iconHeight = CGFloat(self.apps.count) * iconSize
        return baseHeight + iconHeight
    }

    private func collapsedDockHeight(for width: CGFloat) -> CGFloat {
        // 收起帧高直接等于宽（Ann 2026-11-23 定）：收起帧是个
        // 正方形——把手取这个高度，展开/收起的压扁也以它为
        // 纵向目标。旧公式（留白 30 + 按钮尺寸）是收起态还有
        // 按钮瓷砖时代的遗留。
        return width
    }
    

    // Calculate adaptive icon size
    public var adaptiveIconSize: CGFloat {
        return calculateIconSize(for: dockWidth)
    }

    public var keyWindow: UIWindow? {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first
    }

    public var safeAreaInsets: UIEdgeInsets {
        if #available(iOS 11.0, *) {
            return keyWindow?.safeAreaInsets ?? .zero
        }
        return .zero
    }

    private var safeAreaHeight: CGFloat {
        keyWindow!.bounds.height - safeAreaInsets.top - safeAreaInsets.bottom
    }
    
    override init() {
        super.init()
        keyWindow!.rootViewController!.view.subviews.first!.addSubview(self.windowHostingView)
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
        // A shake-hidden handle from a previous launch
        // stays hidden (the flag is persisted), and if
        // the switch is already on, start listening now.
        syncShakeListening()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: UIDevice.orientationDidChangeNotification, object: nil)
        shakeMotionManager.stopDeviceMotionUpdates()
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
            // The shake switch lands on the listener at
            // once: on starts listening, off stops it.
            self.syncShakeListening()
            // A breathing-light color picked in Settings
            // lands on the handle at once (Ann 2026-11-27):
            // it used to keep the old color until the dock
            // next collapsed, because the grip style was
            // only re-read as the handle appeared.
            self.hiddenHandle?.refreshGripColor()
            // The side-swipe switch lands on the live
            // handle at once, like the grip color.
            self.hiddenHandle?.sideSwipeEnabled = self.sideSwipeQuickSwitchEnabled
            if self.isVisible {
                self.updateDockFrame()
            }
        }
    }
    
    private func setupDockView() {
        DispatchQueue.main.async {
            let dockView = AnyView(MultitaskDockSwiftView()
                .environmentObject(self))
            
            self.hostingController = UIHostingController(rootView: dockView)
            self.hostingController?.view.autoresizingMask = [.flexibleTopMargin, .flexibleLeftMargin, .flexibleRightMargin, .flexibleBottomMargin]
            self.hostingController?.view.backgroundColor = .clear
            // An external multitask takeover （微珠） suppresses
            // the native dock by hiding THIS surface — it finds
            // the one hosting view in the window and sets it
            // hidden. Upstream's collapsed form (the orb) lived
            // inside that surface, so hiding it hid everything;
            // our handle is a sibling in the window instead
            // (it must stay on screen while the surface is
            // parked off-screen), so the takeover left it
            // behind (Ann 2026-11-27). Follow the surface: when
            // it is hidden from outside, the handle goes too;
            // when it comes back, the frame pass re-syncs it.
            // Nothing in LC ever hides this view, so a hidden
            // surface can only mean a takeover.
            if let surface = self.hostingController?.view {
                self.dockSurfaceObservation = surface.observe(\.isHidden, options: [.new]) { [weak self] _, change in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if change.newValue == true {
                            self.removeHiddenHandle()
                        } else if self.isVisible {
                            self.updateDockFrame(animated: false)
                        }
                    }
                }
            }
        }
    }

    /// The frame the dock belongs in for its current
    /// flags — the frame pass's target, and the expand
    /// slide's starting point (see expandDockFromHidden).
    private func targetDockFrame() -> CGRect {
        let screenBounds = keyWindow!.bounds
        let currentDockWidth = self.dockWidth
        let dockHeight = calculateTargetDockHeight(forWidth: currentDockWidth)
        let currentFrame = hostingController?.view.frame ?? .zero
        let isOnRightSide = (currentFrame.midX > screenBounds.width / 2) || (currentFrame.isEmpty)
        let targetX = calculateTargetX(
                                    isDockHidden: self.isDockHidden, isOnRightSide: isOnRightSide,
                                    dockWidth: currentDockWidth,
                                    screenWidth: screenBounds.width)
        let targetY = calculateTargetY(for: currentFrame,
                                    dockHeight: dockHeight,
                                    screenHeight: screenBounds.height)
        return CGRect(x: targetX, y: targetY, width: currentDockWidth, height: dockHeight)
    }

    private func updateDockFrame(animated: Bool = true) {
        guard let hostingController = hostingController else { return }

        let newFrame = targetDockFrame()
        let currentFrame = hostingController.view.frame
        let screenBounds = keyWindow!.bounds
        let isOnRightSide = (currentFrame.midX > screenBounds.width / 2) || (currentFrame.isEmpty)

        applyNewFrame(newFrame, for: hostingController, animated: animated)
        updateStatusBarFix()
        syncTapOutsideScrim()
        syncHiddenHandle(dockFrame: newFrame, isOnRightSide: isOnRightSide)
    }

    /// The signed x distance the formed dock travels to
    /// leave the screen past its own edge: its width plus
    /// the same 2pt the hidden frame parks beyond the
    /// edge (see calculateTargetX) — outward, so positive
    /// on the right side, negative on the left.
    private func slideOutwardOffset(for frame: CGRect) -> CGFloat {
        let screenWidth = keyWindow?.bounds.width ?? frame.maxX * 2
        let travel = frame.width + 2
        return frame.midX > screenWidth / 2 ? travel : -travel
    }

    // MARK: - Hidden handle

    private var hiddenHandle: LCHiddenDockHandleView?
    private var dockSurfaceObservation: NSKeyValueObservation?

    /// The handle is the only thing a hidden dock leaves on
    /// screen (Ann 2026-11-25): it lives in the same superview as
    /// the dock itself (the top layer, above every guest window),
    /// on the dock's own edge, centered on the dock's height.
    /// Synced from updateDockFrame so every path that moves or
    /// hides the dock keeps it correct.
    /// Take the handle off the window at once — no fade
    /// (Ann 2026-12-05): the recall path (the dock is
    /// coming back) and the external takeover path (the
    /// dock surface was hidden from outside) both end here.
    private func removeHiddenHandle() {
        // A quick-switch session cannot outlive its
        // handle either: the ribbon and its veil go
        // with it (the dismiss also clears any
        // pre-pull veil still on stage).
        dismissQuickSwitch()
        // A live pull cannot outlive its handle: if
        // the handle goes (the dock recalls, an
        // external takeover hides the surface), the
        // pull and its backdrop go with it.
        if pullBackdrop != nil {
            pullPeeking = false
            dockPullPeeking = false
            removePullBackdrop(animated: false)
        }
        if let handle = hiddenHandle {
            hiddenHandle = nil
            handle.removeFromSuperview()
        }
    }

    // MARK: - The handle's pull

    /// The handle's pieces (Ann 2026-11-30): the
    /// handle opens the floating dock — by tap, or by
    /// an inward pull whose expansion rides the finger.
    /// (A card-grid switcher shared this section until
    /// she removed it the same day: one form is
    /// enough. A slide-to-select scrub after the pull
    /// shared it too, until she removed that on
    /// 2026-12-01: it never worked on device — the
    /// commit's frame pass takes the handle off the
    /// window mid-touch, so the drag's remainder had
    /// nothing left to land on.)
    /// The pull's backdrop (see makePullBackdrop).
    private var pullBackdrop: UIView?
    /// True between a pull's first lean and its commit
    /// or retract: the backdrop is on stage following
    /// the finger, not yet open.
    private var pullPeeking = false
    /// A dock-form pull is peeking: the dock's surface
    /// rides the finger (see applyDockPullProgress), and
    /// a retract must hide it again.
    private var dockPullPeeking = false
    /// Incremented whenever an opening starts (a handle
    /// tap, or a pull's first lean): the dock view answers
    /// by popping its icons in (see
    /// MultitaskDockSwiftView.runIconPop). The manager's
    /// flags stay at rest for the whole pull — the frame
    /// is driven directly — so the handle keeps its
    /// gesture, and the commit and the retract land on
    /// the ordinary paths.
    @Published var dockPopGeneration: Int = 0
    /// True while an expand's frame pass should run on
    /// the slide spring instead of the standard one (see
    /// expandDockFromHidden / applyNewFrame).
    private var slideSpringActive = false
    /// True while a collapse's slide-out is still
    /// travelling: a second collapse call landing in
    /// that window is a no-op.
    private var slideOutInFlight = false
    /// How far in (pt) a pull on the handle must reach
    /// to open the dock: the pull's whole travel — the
    /// reveal progress is measured over it, and
    /// reaching the end is what commits the open.
    private var handlePullTravel: CGFloat { 48 }

    /// The handle's tap: the dock slides in over it.
    private func handleHandleTap() {
        expandDockFromHidden()
    }

    /// The handle's pull, in its beats: the lean and
    /// the locked pull both report .changed with the
    /// inward travel (the stage answers from the first
    /// millimetre), reaching the full travel reports
    /// .ended and opens, and a pull that dies short or
    /// converts to a move reports .cancelled and
    /// retracts. The pull never selects anything.
    private func handlePullOpen(phase: LCHandlePullPhase, inward: CGFloat) {
        switch phase {
        case .began:
            // The lock itself changes nothing on stage;
            // the .changed reports drive the reveal.
            break
        case .changed:
            updatePull(progress: min(max(inward / handlePullTravel, 0), 1))
        case .ended:
            commitPull()
        case .cancelled:
            retractPull()
        }
    }

    private func updatePull(progress: CGFloat) {
        guard !apps.isEmpty else { return }
        if !pullPeeking {
            pullPeeking = true
            // The dock answers the pull itself (Ann
            // 2026-11-30): its surface rides the
            // finger over the scrubbing backdrop —
            // the progress tail below drives it — and
            // a retract hides it again. The commit
            // swaps the backdrop for the dock's own
            // scrim, as before.
            guard let handle = hiddenHandle, let parent = handle.superview else { return }
            buildPullBackdropIfNeeded(in: parent)
            dockPullPeeking = true
            // The icons pop in as the dock starts to
            // travel, on the same beat as a tap's slide
            // (see dockPopGeneration).
            dockPopGeneration += 1
        }
        scrubPullBackdrop(progress: progress)
        if dockPullPeeking {
            applyDockPullProgress(progress)
        }
        // The handle is simply GONE while a pull is under
        // way (Ann 2026-12-05, replacing the 2026-12-01
        // progress-scrubbed fade): scrubbing its alpha with
        // the finger left it half-transparent over the
        // incoming dock on a slow pull — an overlap smudge.
        // Any progress at all switches it off; pushing all
        // the way back switches it straight back on.
        hiddenHandle?.alpha = progress > 0 ? 0 : 0.85
    }

    /// The dock surface's side of a live pull: the
    /// formed dock slides in with the finger — full
    /// height, icons seated the whole way — its x
    /// travelling from just off its edge to its resting
    /// spot as the pull's fraction goes 0 to 1, centred
    /// on the dock's resting mid-height, set directly —
    /// no spring, no frame pass (a frame pass would
    /// sync the handle away mid-gesture). Where the
    /// pull lets go is exactly where the commit and
    /// the retract start.
    private func applyDockPullProgress(_ progress: CGFloat) {
        guard let hostingController, let keyWindow else { return }
        let screenBounds = keyWindow.bounds
        let width = dockWidth
        let height = expandedDockHeight(for: width, iconSize: calculateIconSize(for: width))
        let currentFrame = hostingController.view.frame
        let isOnRightSide = (currentFrame.midX > screenBounds.width / 2) || currentFrame.isEmpty
        let restX = calculateTargetX(isDockHidden: false, isOnRightSide: isOnRightSide, dockWidth: width, screenWidth: screenBounds.width)
        let travel = width + 2
        let outX = isOnRightSide ? restX + travel : restX - travel
        let x = outX + (restX - outX) * progress
        let y = calculateTargetY(for: currentFrame, dockHeight: height, screenHeight: screenBounds.height)
        hostingController.view.frame = CGRect(x: x, y: y, width: width, height: height)
    }

    private func commitPull() {
        guard pullPeeking else {
            // A pull that crossed in a single event,
            // with no lean reported first: open from
            // rest, the same as a tap.
            handleHandleTap()
            return
        }
        pullPeeking = false
        removePullBackdrop(animated: true)
        // The pull rode the surface to fully open —
        // progress 1 IS the expanded frame — so settle
        // the logical state in step and let the frame
        // pass land on a dock already where it belongs.
        isDockHidden = false
        isCollapsed = false
        updateDockFrame()
        dockPullPeeking = false
    }

    private func retractPull() {
        guard pullPeeking else { return }
        pullPeeking = false
        if dockPullPeeking {
            // The dock peeked by riding the finger; a
            // retract puts it away again — hideDockToSide
            // slides it back out from the ridden frame.
            dockPullPeeking = false
            hideDockToSide()
        }
        removePullBackdrop(animated: true)
    }

    // MARK: - Pull backdrop

    /// The pull's one backdrop: the same 0.20 black
    /// dim the open dock's scrim uses (Ann 2026-12-01:
    /// the frosted glass of 2026-11-30 is gone again —
    /// one dim everywhere, so a committed pull hands
    /// over to the scrim without the background
    /// changing character mid-gesture). Its alpha
    /// follows the finger, so a full pull lands
    /// exactly on the scrim's strength. The backdrop
    /// takes no touches.
    private func makePullBackdrop(in parent: UIView) -> UIView {
        let veil = UIView(frame: parent.bounds)
        veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        veil.backgroundColor = UIColor(white: 0, alpha: 0.20)
        veil.alpha = 0
        veil.isUserInteractionEnabled = false
        parent.addSubview(veil)
        return veil
    }

    private func buildPullBackdropIfNeeded(in parent: UIView) {
        guard pullBackdrop == nil else { return }
        pullBackdrop = makePullBackdrop(in: parent)
        if let handle = hiddenHandle {
            parent.bringSubviewToFront(handle)
        }
    }

    /// Drive the backdrop to a pull progress: the dim
    /// fades in with the finger.
    private func scrubPullBackdrop(progress: CGFloat) {
        pullBackdrop?.alpha = progress
    }

    private func removePullBackdrop(animated: Bool) {
        guard let backdrop = pullBackdrop else { return }
        pullBackdrop = nil
        if animated {
            UIView.animate(withDuration: 0.18, animations: {
                backdrop.alpha = 0
            }, completion: { _ in
                backdrop.removeFromSuperview()
            })
        } else {
            backdrop.removeFromSuperview()
        }
    }

    // MARK: - Handle quick switcher

    /// The quick switcher session's pieces (Ann
    /// 2026-11-30, her design end to end): with the
    /// side-swipe switch on, an inward pull on the
    /// handle draws a three-icon ribbon out of the edge
    /// under the finger, on a shallow arc, while the
    /// whole stage veils over (a fifth-dark dim, or
    /// frosted glass while her slider is above zero); sliding
    /// steps the
    /// highlight through the ribbon's own order —
    /// Home at the top, then the apps by recency
    /// (Ann 2026-12-06; it stepped through the dock's
    /// open order with Home last before that);
    /// releasing fully pulled-in switches to the
    /// highlighted stop. The long-press
    /// summon it first shipped with was hers to cancel
    /// an hour later — press-and-hold read unfluent
    /// next to one unbroken slide.
    private var quickSwitchView: LCDockQuickSwitchView?
    /// The session's stage veil and, when it is the
    /// frosted-glass kind, the animator that scrubs
    /// its blur (see makeQuickSwitchVeil).
    private var quickSwitchDim: UIView?
    private var quickSwitchDimAnimator: UIViewPropertyAnimator?
    /// The pre-pull veil (Ann 2026-11-30): before the
    /// direction lock, an inward lean already veils
    /// the stage on the session's own curve, so the
    /// finger has an answer from its first travel — a
    /// slow diagonal entry can sit undecided for a
    /// long stretch, and without this that whole
    /// stretch is dead. If the pull locks,
    /// beginQuickSwitch adopts this very view as the
    /// session veil; if the drag becomes a move or
    /// dies undecided, it fades back out.
    private var quickSwitchPreDim: UIView?
    private var quickSwitchPreDimAnimator: UIViewPropertyAnimator?
    /// How far toward full blur a pull may scrub,
    /// fixed when a veil is made: 1 − the transparency
    /// she picked. Meaningless for the plain dim.
    private var quickSwitchVeilStrength: CGFloat = 1
    /// (uuid, name) per stop; a nil uuid is Home.
    private var quickSwitchStops: [(uuid: String?, name: String)] = []
    private var quickSwitchStartIndex = 0
    private var quickSwitchLastStep = 0
    /// The fractional highlight position, kept for
    /// the release's flick projection.
    private var quickSwitchPosition: Double = 0
    /// Unclamped position, overshoot past either end
    /// included, so re-unlocking after a retreat
    /// keeps a home-bound overshoot too.
    private var quickSwitchRawPosition: Double = 0
    /// Once-per-arrival flags for the wall ticks at
    /// either end of the column (see updateQuickSwitch).
    private var quickSwitchPastStart = false
    private var quickSwitchPastEnd = false
    /// A home route is armed (Ann 2026-12-06): the
    /// drag has crossed one of the three arm lines —
    /// past the column's top end, past its bottom
    /// end, or in past half the screen — and releasing
    /// now goes home instead of switching.
    private var quickSwitchHomeArmed = false
    private var quickSwitchSelectionFrozen = false
    /// Selection unlocks only once the ribbon is
    /// fully out (Ann 2026-12-15): while it is still
    /// sliding in, vertical travel neither selects
    /// nor drags the handle. Unlock one tolerance
    /// short of the expand distance, re-lock one
    /// tolerance further back (Ann 2026-12-15).
    /// Re-unlock keeps the selected stop (Ann:
    /// while the finger stays down, expanding and
    /// retreating never changes the selection). The finger's vertical
    /// position at unlock becomes the zero point.
    private var quickSwitchSelectionUnlocked = false
    private var quickSwitchSelectionBaseY: CGFloat = 0
    private var quickSwitchPastInward = false
    /// The slide's haptics (Ann 2026-12-07): a
    /// selection tick when - and only when - the
    /// selection steps. The tick IS the release
    /// target changing under the finger; it is how
    /// she judges whether to let go. The crown's
    /// ratchet teeth ticked without a selection
    /// change and broke that one-to-one reading, so
    /// they are gone. The wall ticks at the two ends
    /// she asked back the same day, pushed a third
    /// of a stop past the end so they land as their
    /// own signal, not stacked on the step tick.
    private var quickSwitchSelectionFeedback: UISelectionFeedbackGenerator?

    /// The side-swipe switch, read live from the same
    /// app-group key the Settings toggle writes. Absent
    /// reads as ON (Ann 2026-12-05): the ribbon IS the
    /// pull now — it replaced pull-to-expand when she
    /// brought the design back — so the switch turns
    /// it off, not on. (In its first life the switch
    /// defaulted off, the ribbon being an extra then.)
    private var sideSwipeQuickSwitchEnabled: Bool {
        let defaults = LCUtils.appGroupUserDefault
        guard defaults.object(forKey: "LCSideSwipeQuickSwitch") != nil else { return true }
        return defaults.bool(forKey: "LCSideSwipeQuickSwitch")
    }

    // MARK: - Shake to hide the handle (Ann 2026-12-07)

    /// The Settings switch. Off by default; while it is off
    /// the motion listener is not even started.
    private var shakeToHideHandleEnabled: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: "LCShakeToHideHandle")
    }

    /// Whether the handle is currently hidden by a shake.
    /// Persisted (Ann's word: a hidden handle stays hidden
    /// across restarts), so the frame pass reads it too —
    /// see syncHiddenHandle's guard.
    private var shakeHandleHidden: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: "LCShakeHandleHidden") }
        set { LCUtils.appGroupUserDefault.set(newValue, forKey: "LCShakeHandleHidden") }
    }

    /// The shake listener. System motion events (motionEnded)
    /// do not reach the host while a guest app is in front,
    /// so the shake is read straight off the accelerometer:
    /// device motion's userAcceleration is gravity-free, and
    /// a shake is two hard spikes (> 2.2 g) inside 0.6 s.
    /// One spike — a bump, a drop onto the table — is not
    /// enough, and a 1.2 s cooldown keeps one shake from
    /// toggling twice.
    private let shakeMotionManager = CMMotionManager()
    private var shakeSpikeTimes: [TimeInterval] = []
    private var shakeCooldownUntil: TimeInterval = 0

    /// A flip waiting for the hand to settle: set when a
    /// shake is confirmed, fired 0.3 s after the last spike.
    /// A new spike cancels it and starts a fresh window.
    private var shakeSettleWorkItem: DispatchWorkItem?

    /// The flip's haptic, kept resident and warmed up
    /// (Weizhu's tap generator): a fresh generator each
    /// time waits tens of ms for the Taptic Engine to
    /// start, which is why the shake tick felt late or
    /// faint. Prepared when a spike lands (a shake is
    /// building) and again right after firing, so the
    /// next flip is immediate.
    private let shakeHapticGenerator = UIImpactFeedbackGenerator(style: .rigid)

    private func syncShakeListening() {
        if shakeToHideHandleEnabled {
            guard shakeMotionManager.isDeviceMotionAvailable,
                  !shakeMotionManager.isDeviceMotionActive else { return }
            shakeMotionManager.deviceMotionUpdateInterval = 1.0 / 50.0
            shakeMotionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                self.noteShakeSample(motion.userAcceleration, at: motion.timestamp)
            }
        } else if shakeMotionManager.isDeviceMotionActive {
            shakeMotionManager.stopDeviceMotionUpdates()
            shakeSpikeTimes.removeAll()
            shakeSettleWorkItem?.cancel()
            shakeSettleWorkItem = nil
        }
    }

    private func noteShakeSample(_ acceleration: CMAcceleration, at timestamp: TimeInterval) {
        let magnitude = (acceleration.x * acceleration.x
            + acceleration.y * acceleration.y
            + acceleration.z * acceleration.z).squareRoot()
        guard magnitude > 2.2 else { return }
        // A spike while a flip is already waiting for the
        // hand to settle means she is still shaking: push
        // the flip later (reset the quiet window) instead
        // of flipping mid-shake.
        if shakeSettleWorkItem != nil {
            scheduleShakeSettle()
            return
        }
        guard timestamp > shakeCooldownUntil else { return }
        // A spike means a shake is building: warm the
        // haptic engine now so the flip's tick is immediate.
        shakeHapticGenerator.prepare()
        shakeSpikeTimes.append(timestamp)
        shakeSpikeTimes.removeAll { timestamp - $0 > 0.6 }
        guard shakeSpikeTimes.count >= 2 else { return }
        shakeSpikeTimes.removeAll()
        shakeCooldownUntil = timestamp + 1.0
        // Shake confirmed — but do not flip yet. Wait for a
        // quiet window (no spike for 0.3 s) so the flip and
        // its tick land after her hand stops, like Weizhu's
        // motionEnded. Flipping on the second spike fires
        // mid-shake, when the hand's own motion masks the
        // tick and it feels small / in the middle.
        scheduleShakeSettle()
    }

    /// Wait for the hand to settle, then flip. A new spike
    /// before the timer fires cancels it and starts a fresh
    /// 0.3 s window (see noteShakeSample), so one long shake
    /// still flips exactly once, after it ends.
    private func scheduleShakeSettle() {
        shakeSettleWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.shakeSettleWorkItem = nil
            self.toggleShakeHandleHidden()
        }
        shakeSettleWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    /// One shake flips the handle: hide it at once (the
    /// same instant disappearance as a recall — Ann
    /// 2026-12-05), or bring it back with the frame pass.
    /// A rigid haptic (0.8 — Ann 2026-12-08: 0.7 still
    /// felt small, bumped to 0.8; rigid for the crisp
    /// keyboard-tick feel) marks the flip so the
    /// shake is felt even when the handle is out of sight.
    /// Only the resting handle can be shaken: while the
    /// dock is expanded the handle is not on screen, and
    /// while the dock is not up there is nothing to hide —
    /// a shake then does nothing at all, not even a tick.
    private func toggleShakeHandleHidden() {
        guard isVisible, isCollapsed else { return }
        let hidden = !shakeHandleHidden
        shakeHandleHidden = hidden
        shakeHapticGenerator.impactOccurred(intensity: 1.0)
        shakeHapticGenerator.prepare()
        if hidden {
            removeHiddenHandle()
        } else {
            updateDockFrame(animated: false)
        }
    }

    /// The expanded band's blur strength, from her
    /// slider (Ann 2026-12-07): 0–1, default 0.7 —
    /// today's look. This one value replaces the old
    /// LCQuickSwitchBlur on/off switch and the
    /// LCQuickSwitchBlurTransparency key: both lost
    /// their Settings rows on 2026-11-30 and never got
    /// them back, so whatever they still hold is
    /// ignored — above zero the veil is frosted, at
    /// zero it is the plain dim.
    private var quickSwitchBlurStrength: CGFloat {
        let defaults = LCUtils.appGroupUserDefault
        let stored = defaults.object(forKey: "LCQuickSwitchBlurStrength") as? Double
        return CGFloat(min(max(stored ?? 0.7, 0), 1))
    }

    /// How far in (pt) a pull must reach to count as
    /// fully summoned: the release gate, and the travel
    /// the reveal progress is measured over. Her slider
    /// (Ann 2026-12-15): 25–85 step 5, default 45 — today's
    /// feel; read live, clamped on read.
    private var quickSwitchPullTravel: CGFloat {
        let defaults = LCUtils.appGroupUserDefault
        let stored = defaults.object(forKey: "LCQuickSwitchPullTravel") as? Double
        return CGFloat(min(max(stored ?? 45, 25), 85))
    }

    /// One tolerance for three places (Ann 2026-12-15):
    /// selection unlocks this far short of full, locks
    /// again this far further back, and the inward
    /// fade starts this far past its fixed stretch.
    /// Her slider: 0–15, default 5 — today's feel.
    private var quickSwitchTolerance: CGFloat {
        let defaults = LCUtils.appGroupUserDefault
        let stored = defaults.object(forKey: "LCQuickSwitchTolerance") as? Double
        return CGFloat(min(max(stored ?? 5, 0), 15))
    }

    /// The haptics switch (Ann 2026-12-15): on by
    /// default; off silences every quick-switch tick —
    /// step, wall, home arm, flick home. The shake-to-
    /// hide handle's own haptic is not governed by it.
    private var quickSwitchHapticsEnabled: Bool {
        let defaults = LCUtils.appGroupUserDefault
        guard defaults.object(forKey: "LCQuickSwitchHaptics") != nil else { return true }
        return defaults.bool(forKey: "LCQuickSwitchHaptics")
    }

    private func quickSwitchImpact(_ intensity: CGFloat) {
        guard quickSwitchHapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: intensity)
    }

    private func handleQuickSwitch(phase: LCQuickSwitchPhase, travel: CGPoint, velocity: CGPoint) {
        let onRight = hiddenHandle?.isOnRightSide ?? true
        let inward = onRight ? -travel.x : travel.x
        let progress = min(max(inward / quickSwitchPullTravel, 0), 1)
        switch phase {
        case .prePull:
            updateQuickSwitchPreDim(progress: progress)
        case .prePullCancel:
            clearQuickSwitchPreDim()
        case .began:
            beginQuickSwitch()
            // The same event's travel already counts
            // (Ann 2026-11-30: no jump at the lock — the
            // ribbon picks up from the distance the
            // finger has already covered).
            updateQuickSwitch(travel: travel, progress: progress, velocity: velocity)
        case .changed:
            updateQuickSwitch(travel: travel, progress: progress, velocity: velocity)
        case .ended:
            guard quickSwitchView != nil else { return }
            // Released short of fully pulled in: the
            // pull never committed — the ribbon settles
            // back with the finger's own speed and
            // nothing switches.
            guard progress >= 1 else {
                settleQuickSwitch(inwardVelocity: onRight ? -velocity.x : velocity.x)
                return
            }
            // Released while a home route is armed (Ann
            // 2026-12-06): the release goes home, the
            // same minimize the old Home stop did —
            // never a switch, whatever the flick was
            // heading for.
            if quickSwitchHomeArmed {
                dismissQuickSwitch()
                if frontAppUUID != nil {
                    minimizeAllWindows()
                }
                return
            }
            // Flick projection (Ann 2026-11-30): a fast
            // release commits the stop the slide was
            // heading to, not just the one under the
            // highlight at lift-off. The finger's
            // remaining momentum is converted at the
            // slide's own gearing over 0.18s and capped
            // at two stops, so a wild flick cannot skip
            // the list; below the speed threshold the
            // release is deliberate and the nearest
            // stop rules, exactly as before.
            if abs(velocity.y) > 250 {
                let pitch = Double(quickSwitchView?.slotPitch ?? 80)
                let momentum = Double(velocity.y) / pitch * 0.18
                let projected = quickSwitchPosition + min(max(momentum, -2), 2)
                let target = Int(projected.rounded())
                // Ann (2026-12-06): a flick whose target
                // lands past either end goes home instead
                // of clamping onto the end stop. Her fast
                // slides are almost always "get me back
                // to LC", and the distance-armed fade
                // route above rarely completes inside a
                // flick - the finger lifts first. One
                // arm-strength tick stands in for the
                // fade completing (a fast slide itself is
                // silent; see updateQuickSwitch).
                if target < 0 || target > quickSwitchStops.count - 1 {
                    quickSwitchImpact(0.85)
                    dismissQuickSwitch()
                    if frontAppUUID != nil {
                        minimizeAllWindows()
                    }
                    return
                }
                quickSwitchLastStep = target
            }
            let stop = quickSwitchStops[quickSwitchLastStep]
            // The switched-to window grows out of the
            // glass block, like dock switches grow out of
            // their icon.
            let from = quickSwitchView?.highlightRect
            dismissQuickSwitch()
            if let uuid = stop.uuid, uuid != frontAppUUID {
                // Releasing on the app already in front
                // is a no-op by design.
                _ = bringMultitaskViewToFront(uuid: uuid, from: from)
            }
        case .cancelled:
            settleQuickSwitch(inwardVelocity: 0)
        }
    }

    private func updateQuickSwitch(travel: CGPoint, progress: CGFloat, velocity: CGPoint) {
        guard let strip = quickSwitchView else { return }
        // The reveal follows the finger exactly: veil
        // and ribbon both scale with the pull, so
        // pulling back out retracts them the same way.
        strip.setReveal(progress)
        scrubQuickSwitchVeil(quickSwitchDim, animator: quickSwitchDimAnimator, progress: progress)
        // The handle fades with the pull (Ann
        // 2026-12-06): out as the ribbon comes in,
        // back as it retreats — the same progress
        // drives both, in both directions.
        hiddenHandle?.alpha = 0.85 * (1 - progress)
        // The glass now travels with the finger over
        // the fixed icons (Ann 2026-12-05), so the
        // gearing is the ribbon's own pitch: one stop
        // per pitch of finger travel, counted on the
        // TOTAL drag — the finger may wander well off
        // the ribbon and the steps keep counting. When
        // a long column compresses its pitch, the
        // gearing compresses with it, so one full
        // sweep of the finger always spans the list.
        // (The old 80pt gearing belonged to the walking
        // column, where the ribbon moved less than the
        // finger on purpose.)
        // The sign is the finger's own (Ann 2026-12-05,
        // correcting the first fixed-icon build): the
        // walking column carried a minus here so the
        // list scrolled under a fixed glass, but with
        // the glass glued to the finger the position
        // must grow the way the finger moves — up is
        // up, and the stop under the glass is the stop
        // the finger is physically over.
        let inwardTravel = strip.isOnRightSide ? -travel.x : travel.x
        let tolerance = quickSwitchTolerance
        if !quickSwitchSelectionUnlocked, inwardTravel >= quickSwitchPullTravel - tolerance {
            quickSwitchSelectionUnlocked = true
            quickSwitchSelectionBaseY = travel.y - CGFloat(quickSwitchRawPosition - Double(quickSwitchStartIndex)) * strip.slotPitch
        } else if quickSwitchSelectionUnlocked, inwardTravel < quickSwitchPullTravel - 2 * tolerance {
            quickSwitchSelectionUnlocked = false
        }
        guard quickSwitchSelectionUnlocked else { return }
        let raw = Double(quickSwitchStartIndex) + Double(travel.y - quickSwitchSelectionBaseY) / Double(strip.slotPitch)
        let clamped = min(max(raw, 0), Double(quickSwitchStops.count - 1))
        // The home routes' arming (Ann 2026-12-06;
        // distances and timing reworked the same day
        // after device feel): three lines, one
        // mechanism. Past either end of the column by
        // over half a stop, or dragged inward past the
        // fixed stretch, the whole column starts fading
        // toward gone — but crossing a line only starts
        // the fade. The route arms (and ticks, one
        // firmer impact) only where the fade completes:
        // slide until it's gone, feel the tick, let go
        // to go home. Retreating back short of fully
        // faded disarms again. (The first cut armed and
        // ticked at the line itself, which fired the
        // confirmation a whole fade-depth before the
        // state it confirmed; and the inward line sat at
        // half the strip view's width — the strip spans
        // the whole screen, so that read as half a
        // screen of drag.) Only once the ribbon is
        // fully in — the same gate the haptics use.
        let lastIndex = Double(quickSwitchStops.count - 1)
        let overTop = max(0, -raw - 0.6)
        let overBottom = max(0, raw - lastIndex - 0.6)
        let inwardX = strip.isOnRightSide ? -Double(travel.x) : Double(travel.x)
        // Fade starts a fixed stretch past the
        // expand point (Ann 2026-12-15), not past
        // the dock width: expand 48 + 32 + tolerance
        // 5 = 85, today's feel, and the order can
        // never invert however the sliders are set.
        let overIn = max(0, inwardX - Double(quickSwitchPullTravel + 32 + quickSwitchTolerance))
        let endFade = min(max(overTop, overBottom) / 0.9, 1)
        let inFade = min(overIn / (0.9 * Double(strip.slotPitch)), 1)
        // Inward wall tick (Ann 2026-12-09): crossing
        // into the fade starts the home route;
        // tick once per trip, same as the end walls.
        if progress >= 1 {
            if overIn > 0 {
                if !quickSwitchPastInward {
                    quickSwitchPastInward = true
                    quickSwitchImpact(0.6)
                }
            } else {
                quickSwitchPastInward = false
            }
        }
        let fade = max(endFade, inFade)
        let armed = progress >= 1 && fade >= 1
        if armed, !quickSwitchHomeArmed {
            quickSwitchImpact(0.85)
        }
        quickSwitchHomeArmed = armed
        strip.setHomeFade(progress >= 1 ? CGFloat(fade) : 0)
        // Ann's fork (2026-12-07): while the column is
        // faded to gone (a home route armed), the
        // selection channel freezes. The fade used to be
        // visual only - the position, the step and the
        // ticks kept tracking the finger underneath the
        // invisibility, so a vertical wander while
        // hidden silently re-selected, and retreating
        // back into view made the blind pick the
        // release's real target (Ann's device report,
        // 2026-12-07). Frozen means the position and
        // step stay where they were when the fade
        // completed; retreating into view resumes from
        // there.
        // Freeze with hysteresis (Ann 2026-12-09):
        // locking the instant the fade started caught
        // ordinary diagonal drift. Lock once the fade
        // passes 35% (clearly heading home), unlock
        // only back under 15%.
        let wasFrozen = quickSwitchSelectionFrozen
        if progress >= 1 {
            if fade > 0.35 { quickSwitchSelectionFrozen = true }
            else if fade < 0.15 { quickSwitchSelectionFrozen = false }
        }
        if !wasFrozen { quickSwitchRawPosition = raw }
        if quickSwitchSelectionFrozen {
            return
        }
        quickSwitchPosition = clamped
        strip.layoutItems(position: clamped)
        let step = Int(clamped.rounded())
        // The tick (Ann 2026-12-07, her rule): vibrate
        // when the selection steps - one tick per
        // step - because the tick is how the finger
        // knows the release target just changed, and
        // that reading is how she judges whether to
        // let go. The ratchet teeth (a tick every
        // ~12pt with no step) broke the rule and are
        // removed. Haptics start only once the pull
        // is fully in (Ann 2026-11-30: summoning must
        // not vibrate — a diagonal pull's vertical
        // drift must not tick before the ribbon is
        // even out). The step is still tracked
        // silently below that gate: it is the
        // release's commit target, haptic or not. A
        // fast slide stays silent (Ann 2026-12-06):
        // past the flick threshold the steps change
        // faster than ticks can render, they only
        // queue up in the Taptic engine and buzz on
        // after the finger stops — a buzz cannot be
        // read as a target, so a flick keeps only
        // the home-arm tick above, or the flick-home
        // tick at release.
        if progress >= 1 {
            let slidingFast = abs(velocity.y) > 250
            if step != quickSwitchLastStep, !slidingFast, quickSwitchHapticsEnabled {
                quickSwitchSelectionFeedback?.selectionChanged()
            }
            // The wall tick (Ann 2026-12-07, restored
            // at her word an hour after the strict
            // rule removed it): pushing past either
            // end by a third of a stop ticks once,
            // firmer than a step — "no more this way".
            // It used to fire the moment the finger
            // crossed the end stop's centre, half a
            // step after the step tick into that stop,
            // and the pair read as one icon ticking
            // twice; the third of a stop separates
            // the two signals. The flag re-arms only
            // once the finger is back inside the end
            // stop, so worrying the wall does not
            // re-tick. A fast slide sets the flags
            // silently, like the steps.
            if raw < -0.35 {
                if !quickSwitchPastStart {
                    quickSwitchPastStart = true
                    if !slidingFast {
                        quickSwitchImpact(0.6)
                    }
                }
            } else if raw >= 0 { quickSwitchPastStart = false }
            if raw > Double(quickSwitchStops.count - 1) + 0.35 {
                if !quickSwitchPastEnd {
                    quickSwitchPastEnd = true
                    if !slidingFast {
                        quickSwitchImpact(0.6)
                    }
                }
            } else if raw <= Double(quickSwitchStops.count - 1) { quickSwitchPastEnd = false }
        }
        quickSwitchLastStep = step
    }

    private func beginQuickSwitch() {
        guard quickSwitchView == nil,
              let handle = hiddenHandle,
              let parent = handle.superview,
              !apps.isEmpty else { return }
        // The ribbon's order (Ann 2026-12-06): the
        // apps in most-recently-used order, the app in
        // front first. Recency is tracked on every front
        // change; apps that have never been in front
        // keep their array order at the tail, and
        // entries for closed apps drop out here. (The
        // expanded dock keeps its own open order —
        // only the ribbon sorts by recency.) There is
        // no Home stop any more (Ann 2026-12-06, later
        // that day): home is a gesture now — push past
        // either end of the column, or drag in past
        // half the screen, and release (see
        // updateQuickSwitch's arming).
        let byUUID = Dictionary(uniqueKeysWithValues: apps.map { ($0.appUUID, $0) })
        var orderedApps = appRecencyOrder.compactMap { byUUID[$0] }
        let seen = Set(orderedApps.map { $0.appUUID })
        orderedApps += apps.filter { !seen.contains($0.appUUID) }
        let stops: [(uuid: String?, name: String)] = orderedApps.map { ($0.appUUID, $0.appName) }
        quickSwitchStops = stops
        // The starting stop: the app in front; from
        // Home, the one most recently in front (the
        // tracked previous app); else the first app.
        let startApp = frontAppUUID ?? previousAppUUID
        let start = startApp.flatMap { uuid in orderedApps.firstIndex { $0.appUUID == uuid } } ?? 0
        quickSwitchStartIndex = start
        quickSwitchPosition = Double(start)
        quickSwitchRawPosition = Double(start)
        quickSwitchLastStep = start
        quickSwitchPastStart = false
        quickSwitchPastEnd = false
        quickSwitchHomeArmed = false
        quickSwitchSelectionFrozen = false
        quickSwitchSelectionUnlocked = false
        quickSwitchSelectionBaseY = 0
        quickSwitchPastInward = false

        // The whole stage veils over under the ribbon
        // (Ann 2026-11-30: a full veil, no plate or
        // panel behind the icons — she found the
        // fading plate ugly). It takes no touches; the
        // session's one finger is already on the handle.
        // A pre-pull veil already on stage is adopted
        // as this session's veil — it is already
        // showing exactly this progress's worth.
        let dim: UIView
        if let preDim = quickSwitchPreDim {
            quickSwitchPreDim = nil
            dim = preDim
            quickSwitchDimAnimator = quickSwitchPreDimAnimator
            quickSwitchPreDimAnimator = nil
        } else {
            let veil = makeQuickSwitchVeil(in: parent)
            dim = veil.view
            quickSwitchDimAnimator = veil.animator
        }
        quickSwitchDim = dim

        let strip = LCDockQuickSwitchView(frame: parent.bounds)
        strip.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        strip.iconSize = adaptiveIconSize
        strip.isOnRightSide = handle.isOnRightSide
        strip.items = stops.map { LCDockQuickSwitchView.Item(name: $0.name, icon: nil) }
        // The ribbon rides 30pt above the handle,
        // clamped so the whole column always fits on
        // screen even when the handle is parked near a
        // corner. The rise is the loupe's trick (Ann
        // 2026-11-30: the selected icon sat under her
        // thumb and she could not see it) — one half
        // of her A+B fix; the other half is the
        // column's inward rest inside the strip. The
        // half-span is the full column's now that every
        // stop shows (Ann 2026-12-05), so a long ribbon
        // centres itself instead of running off an end,
        // while a short one still rides near the handle.
        let halfSpan = strip.slotPitch * CGFloat(stops.count - 1) / 2
        strip.centerY = min(max(handle.center.y - 30, parent.safeAreaInsets.top + halfSpan),
                            parent.bounds.height - parent.safeAreaInsets.bottom - halfSpan)
        // Icons: the dock's cache first (a running app
        // has almost always rendered in the dock
        // already); misses load the way the dock loads
        // them and land when they land.
        let darkIcon = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        for (index, app) in orderedApps.enumerated() {
            let cacheKey = "\(app.appName)_\(app.appUUID)"
            if let icon = IconCacheManager.shared.getIcon(for: cacheKey) {
                strip.setIcon(icon, at: index)
            } else if let info = app.appInfo {
                DispatchQueue.global(qos: .userInitiated).async {
                    let icon = info.iconIsDarkIcon(darkIcon)
                    if let icon { IconCacheManager.shared.setIcon(icon, for: cacheKey) }
                    DispatchQueue.main.async { [weak strip] in
                        strip?.setIcon(icon, at: index)
                    }
                }
            }
        }
        parent.addSubview(strip)
        parent.bringSubviewToFront(handle)
        quickSwitchView = strip
        strip.layoutItems(position: Double(start))
        // No summon animation: the pull that follows
        // drives the reveal from its own travel, in the
        // same event that created the session.
        strip.setReveal(0)
        let selection = UISelectionFeedbackGenerator()
        selection.prepare()
        quickSwitchSelectionFeedback = selection
    }

    /// One stage veil, in whichever material her
    /// slider picks. Frosted glass (slider above
    /// zero): a dark material blur whose strength
    /// lives in an animator's fraction, so the pull
    /// scrubs the blur itself, capped at her slider's
    /// strength — the stage keeps its colours but
    /// loses every detail that fought the icons, the
    /// way iOS blurs the whole stage for Spotlight and
    /// long-press menus. Plain (slider at zero): the
    /// black dim at a fifth, as it always was. Either
    /// kind only lives for the length of a gesture, so
    /// it costs nothing at rest.

    private func makeQuickSwitchVeil(in parent: UIView)
        -> (view: UIView, animator: UIViewPropertyAnimator?) {
        if quickSwitchBlurStrength > 0 {
            let veil = UIVisualEffectView(effect: nil)
            veil.frame = parent.bounds
            veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            veil.isUserInteractionEnabled = false
            parent.addSubview(veil)
            let animator = UIViewPropertyAnimator(duration: 1, curve: .linear) {
                veil.effect = UIBlurEffect(style: .systemThinMaterialDark)
            }
            animator.pausesOnCompletion = true
            animator.fractionComplete = 0
            quickSwitchVeilStrength = quickSwitchBlurStrength
            return (veil, animator)
        }
        let dim = UIView(frame: parent.bounds)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = .black
        dim.alpha = 0
        dim.isUserInteractionEnabled = false
        parent.addSubview(dim)
        return (dim, nil)
    }

    /// Drive one veil to a pull progress: the blur
    /// scrubs its animator (scaled by her strength
    /// cap), the plain dim fades its alpha.
    private func scrubQuickSwitchVeil(_ dim: UIView?, animator: UIViewPropertyAnimator?, progress: CGFloat) {
        if let animator {
            animator.fractionComplete = progress * quickSwitchVeilStrength
        } else {
            dim?.alpha = 0.20 * progress
        }
    }

    private func updateQuickSwitchPreDim(progress: CGFloat) {
        guard let handle = hiddenHandle, let parent = handle.superview else { return }
        if quickSwitchPreDim == nil {
            let veil = makeQuickSwitchVeil(in: parent)
            quickSwitchPreDim = veil.view
            quickSwitchPreDimAnimator = veil.animator
            parent.bringSubviewToFront(handle)
        }
        scrubQuickSwitchVeil(quickSwitchPreDim, animator: quickSwitchPreDimAnimator, progress: progress)
        // The handle starts fading with the pre-pull
        // too (Ann 2026-12-06) — the same formula
        // updateQuickSwitch continues with, so the
        // handoff between the two has no jump.
        handle.alpha = 0.85 * (1 - progress)
    }

    private func clearQuickSwitchPreDim() {
        guard let dim = quickSwitchPreDim else { return }
        quickSwitchPreDim = nil
        let animator = quickSwitchPreDimAnimator
        quickSwitchPreDimAnimator = nil
        let handle = hiddenHandle
        UIView.animate(withDuration: 0.15, animations: {
            dim.alpha = 0
            handle?.alpha = 0.85
        }, completion: { _ in
            animator?.stopAnimation(true)
            dim.removeFromSuperview()
        })
    }

    private func dismissQuickSwitch() {
        clearQuickSwitchPreDim()
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        let dim = quickSwitchDim
        quickSwitchDim = nil
        let dimAnimator = quickSwitchDimAnimator
        quickSwitchDimAnimator = nil
        quickSwitchStops = []
        quickSwitchHomeArmed = false
        quickSwitchSelectionFrozen = false
        quickSwitchPastInward = false
        quickSwitchSelectionFeedback = nil
        let handle = hiddenHandle
        UIView.animate(withDuration: 0.18, animations: {
            strip.setReveal(0)
            dim?.alpha = 0
            // The handle fades back in as the ribbon
            // retreats (Ann 2026-12-06).
            handle?.alpha = 0.85
        }, completion: { _ in
            strip.removeFromSuperview()
            dimAnimator?.stopAnimation(true)
            dim?.removeFromSuperview()
        })
    }

    /// The uncommitted end of a pull (released short, or
    /// the drag converted to a move): the ribbon springs
    /// back into the edge carrying the finger's own
    /// speed, so the retreat continues the motion
    /// instead of restarting from a standstill (Ann
    /// 2026-11-30: the joins must be smooth).
    private func settleQuickSwitch(inwardVelocity: CGFloat) {
        guard let strip = quickSwitchView else { return }
        quickSwitchView = nil
        let dim = quickSwitchDim
        quickSwitchDim = nil
        let dimAnimator = quickSwitchDimAnimator
        quickSwitchDimAnimator = nil
        quickSwitchStops = []
        quickSwitchHomeArmed = false
        quickSwitchSelectionFrozen = false
        quickSwitchPastInward = false
        quickSwitchSelectionFeedback = nil
        let progress = strip.revealProgress
        guard progress > 0.01 else {
            strip.removeFromSuperview()
            dimAnimator?.stopAnimation(true)
            dim?.removeFromSuperview()
            return
        }
        // Spring velocity in the animator's units (full
        // distance per second): the finger's progress
        // speed, signed toward closing, over the
        // distance left to close.
        let closingSpeed = -inwardVelocity / quickSwitchPullTravel
        let springVelocity = min(max(closingSpeed / progress, -3), 3)
        let handle = hiddenHandle
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85,
                       initialSpringVelocity: springVelocity,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: {
            strip.setReveal(0)
            dim?.alpha = 0
            // The handle fades back in with the
            // retreat (Ann 2026-12-06).
            handle?.alpha = 0.85
        }, completion: { _ in
            strip.removeFromSuperview()
            dimAnimator?.stopAnimation(true)
            dim?.removeFromSuperview()
        })
    }

    private func syncHiddenHandle(dockFrame: CGRect, isOnRightSide: Bool) {
        // The last condition is the takeover guard: while an
        // external multitask UI （微珠） has the dock surface
        // hidden, no frame pass may resurrect the handle.
        guard isDockHidden, isVisible, !shakeHandleHidden, let parent = hostingController?.view.superview,
              hostingController?.view.isHidden == false else {
            // Recall (or dismissal): the handle goes at once
            // (Ann 2026-12-05) — no fade as the dock springs
            // back in.
            removeHiddenHandle()
            return
        }
        let handle = makeHiddenHandleIfNeeded()
        if handle.superview !== parent {
            parent.addSubview(handle)
            handle.fadeIn()
        } else if handle.alpha < 0.85 {
            // Still attached but below strength — a pull
            // that was pushed back left it at zero, or a
            // slide-out's crossfade is still running: bring
            // it back to its resting strength with a short
            // fade (appearance fades; only the handle's
            // disappearance is instant — Ann 2026-12-05).
            UIView.animate(withDuration: 0.15) {
                handle.alpha = 0.85
            }
        }
        positionHiddenHandle(handle, dockFrame: dockFrame, isOnRightSide: isOnRightSide)
    }

    /// The handle, created and wired on first use.
    private func makeHiddenHandleIfNeeded() -> LCHiddenDockHandleView {
        if let existing = hiddenHandle {
            return existing
        }
        let handle = LCHiddenDockHandleView()
        handle.onExpand = { [weak self] in self?.handleHandleTap() }
        handle.onPullOpen = { [weak self] phase, inward in
            self?.handlePullOpen(phase: phase, inward: inward)
        }
        handle.onQuickSwitch = { [weak self] phase, travel, velocity in
            self?.handleQuickSwitch(phase: phase, travel: travel, velocity: velocity)
        }
        handle.onMoveEnd = { [weak self] centerY, isOnRightSide in self?.moveHiddenDock(centerY: centerY, isOnRightSide: isOnRightSide) }
        hiddenHandle = handle
        return handle
    }

    /// Plant the handle at its edge spot for a frame:
    /// the handle is the collapsed dock (Ann 2026-11-25) —
    /// the collapsed height, only the width is squeezed —
    /// and it follows the dock's size when that is resized.
    private func positionHiddenHandle(_ handle: LCHiddenDockHandleView, dockFrame: CGRect, isOnRightSide: Bool) {
        handle.isOnRightSide = isOnRightSide
        handle.dragVerticalMargin = Constants.dockVerticalMargin
        handle.useLiquidGlass = SharedModel.isLiquidGlassEnabled
        handle.pullOpenTravel = handlePullTravel
        handle.sideSwipeEnabled = sideSwipeQuickSwitchEnabled
        let handleHeight = collapsedDockHeight(for: dockWidth)
        let handleWidth = LCHiddenDockHandleView.handleWidth(forDockWidth: dockWidth)
        handle.pillWidth = handleWidth
        // The frame is the body plus the flare space at
        // both ends; the body stays centered on the dock's
        // mid-height. The clamp is on the BODY (same as the
        // drag's), so the sync after a snap leaves the
        // handle exactly where it landed.
        let flare = LCHiddenDockHandleView.flareLength(forPillWidth: handleWidth)
        let frameHeight = handleHeight + 2 * flare
        let screenBounds = keyWindow?.bounds ?? dockFrame
        let minY = safeAreaInsets.top + Constants.dockVerticalMargin - flare
        let maxY = screenBounds.height - safeAreaInsets.bottom - Constants.dockVerticalMargin - frameHeight + flare
        let y = min(max(dockFrame.midY - frameHeight / 2, minY), maxY)
        let x = isOnRightSide ? screenBounds.width - handleWidth : 0
        handle.frame = CGRect(x: x, y: y, width: handleWidth, height: frameHeight)
        handle.setNeedsLayout()
    }

    /// Plant the handle BEFORE a slide-out runs (Ann
    /// 2026-12-01): the collapse used to flip its flags
    /// only once the dock was off screen and let the sync
    /// fade the handle in afterwards — its own 0.25s fade
    /// starting from zero — so the edge sat empty for a
    /// beat after the dock parked. Planting the handle up
    /// front (invisible when fresh, at its switched-off
    /// alpha when a pull is retracting) lets hideDockToSide
    /// crossfade it inside the slide's own animation:
    /// the dock leaves as the handle arrives, one motion.
    /// The completion's frame pass then finds the handle
    /// already planted at full strength and just re-frames
    /// it, so nothing about the settled state changes.
    /// (Deleted in the morning's no-fade pass and restored
    /// the same day at Ann's word after she tested the
    /// instant swap in 336: appearance fades, only the
    /// disappearance is instant.)
    private func plantHiddenHandleForSlideOut(currentFrame: CGRect, isOnRightSide: Bool) -> LCHiddenDockHandleView? {
        guard isVisible, let parent = hostingController?.view.superview else { return nil }
        let handle = makeHiddenHandleIfNeeded()
        if handle.superview !== parent {
            handle.alpha = 0
            parent.addSubview(handle)
            handle.refreshGripColor()
        }
        positionHiddenHandle(handle, dockFrame: currentFrame, isOnRightSide: isOnRightSide)
        return handle
    }

    /// The handle was dropped and snapped to an edge: plant
    /// the hidden dock at the dropped height on the dropped
    /// side. updateDockFrame reads the side from the current
    /// frame, so the frame is first planted on the target
    /// half; it then normalizes x to that side's hidden
    /// position and clamps y with the same margins the
    /// handle dragged within, so the sync that follows
    /// leaves the handle exactly where its snap landed it.
    /// The plant must use the PARKED x, never the on-screen
    /// one: the hosting view stays at alpha 1 while hidden,
    /// so planting it on-screen flashed the collapsed
    /// content — a horizontal glass bar — at the handle's
    /// landing spot for the beat it took updateDockFrame
    /// to spring it back out (Ann 2026-11-26).
    private func moveHiddenDock(centerY: CGFloat, isOnRightSide: Bool) {
        guard isDockHidden, let hostingController else { return }
        let frame = hostingController.view.frame
        let screenWidth = keyWindow?.bounds.width ?? frame.width
        let plantedX = calculateTargetX(isDockHidden: true, isOnRightSide: isOnRightSide, dockWidth: frame.width, screenWidth: screenWidth)
        hostingController.view.frame = CGRect(x: plantedX, y: centerY - frame.height / 2,
                                              width: frame.width, height: frame.height)
        updateDockFrame()
    }

    /// Keep the tap-outside scrim in step with the dock: present on
    /// every visible guest window only while the dock is visible,
    /// expanded and not hidden to the side.
    private func syncTapOutsideScrim() {
        // slideOutInFlight counts as already gone (Ann
        // 2026-12-05): hideDockToSide syncs the scrims the
        // moment its slide starts, so the dim fades out WITH
        // the departing dock instead of only starting once
        // the slide's completion flips the flags — the wait
        // read as a delay, and the late, short fade as a
        // sudden brightening.
        let shouldShow = isVisible && !isCollapsed && !isDockHidden && !slideOutInFlight
        for app in apps {
            guard let view = app.view,
                  let vc = view._viewDelegate() as? DecoratedAppSceneViewController else { continue }
            // Turning scrims OFF must reach every window, visible
            // or not: a window minimized while its scrim was on
            // used to be skipped by the visibility check, kept the
            // scrim, and brought it back when reopened — the first
            // tap on it then toggled the dock (the orb "expanded
            // by itself") instead of reaching the app (Ann
            // 2026-11-24, reproduced on device: two apps open,
            // back to LC home, reopen one). Turning them ON still
            // only concerns visible windows; a window that appears
            // later re-syncs as it comes to the front (see
            // bringMultitaskViewToFront).
            if !shouldShow {
                vc.setTapOutsideScrimVisible(false)
            } else if !view.isHidden, view.alpha >= 0.1 {
                vc.setTapOutsideScrimVisible(true)
            }
        }
        // The per-window scrims only cover the window areas; the
        // rest of the screen (LC's home interface around and
        // between windows) gets a matching backdrop inside the
        // hosting view, below every window, so the dim is uniform
        // and a tap on a blank area collapses the dock too
        // (Ann 2026-11-22).
        if shouldShow {
            if let backdrop = tapOutsideBackdrop {
                // Re-shown while a fade-out was still running:
                // just fade back in.
                UIView.animate(withDuration: 0.3) { backdrop.alpha = 1 }
            } else {
                let backdrop = UIView(frame: windowHostingView.bounds)
                backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                // Same 0.20 black as the per-window scrims — and
                // the tint is load-bearing: clear views do not
                // claim touches in this window stack.
                backdrop.backgroundColor = UIColor(white: 0, alpha: 0.20)
                backdrop.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapOutsideBackdropTapped)))
                // Fade in with the dock's expansion instead of
                // snapping on: an instant full-screen dim reads
                // as a black flash (Ann 2026-11-22).
                backdrop.alpha = 0
                windowHostingView.insertSubview(backdrop, at: 0)
                tapOutsideBackdrop = backdrop
                UIView.animate(withDuration: 0.3) { backdrop.alpha = 1 }
            }
        } else if let backdrop = tapOutsideBackdrop {
            tapOutsideBackdrop = nil
            UIView.animate(withDuration: 0.25, animations: {
                backdrop.alpha = 0
            }, completion: { _ in
                backdrop.removeFromSuperview()
            })
        }
    }

    @objc private func tapOutsideBackdropTapped() {
        toggleDockCollapse()
    }

    // MARK: - Frame Calculation Helpers

    private func calculateTargetDockHeight(forWidth width: CGFloat) -> CGFloat {
        if isCollapsed {
            // No height floor here: one would break the perfect
            // circle at narrow widths (see collapsedDockHeight).
            return collapsedDockHeight(for: width)
        } else {
            let currentIconSize = calculateIconSize(for: width)
            return expandedDockHeight(for: width, iconSize: currentIconSize)
        }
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
                // Fully out (Ann 2026-11-25): a hidden dock no
                // longer leaves a sliver of itself behind — the
                // handle (see LCHiddenDockHandleView) is what
                // stays on the edge instead.
                ans += dockWidth + 2
            }
        } else {
            ans = 0
            if self.hostingController?.view.window?.windowScene?.interfaceOrientation == UIInterfaceOrientation.landscapeRight {
                ans += safeInsets.left
            }
            if isDockHidden {
                ans -= dockWidth + 2
            }
        }

        return ans;

    }

    private func calculateTargetY(for currentFrame: CGRect, dockHeight: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let safeAreaMinY = self.safeAreaInsets.top + Constants.dockVerticalMargin
        let safeAreaMaxY = screenHeight - self.safeAreaInsets.bottom - dockHeight - Constants.dockVerticalMargin
        
        if currentFrame.height > 0 {
            let desiredY = currentFrame.midY - dockHeight / 2
            return max(safeAreaMinY, min(safeAreaMaxY, desiredY))
        } else {
            let safeAreaCenterY = safeAreaMinY + (safeAreaMaxY - safeAreaMinY) / 2
            return max(safeAreaMinY, min(safeAreaMaxY, safeAreaCenterY - dockHeight / 2))
        }
    }

    private func applyNewFrame(_ newFrame: CGRect, for hostingController: UIHostingController<AnyView>, animated: Bool) {
        if animated {
            if hostingController.view.frame.size != newFrame.size {
                // A size change is an icon arriving/leaving
                // (or a direct expand that did not come
                // through the slide): run the frame on the
                // morph spring — UIKit's duration + damping
                // ratio is the same physical spring SwiftUI's
                // response + dampingFraction describes — so
                // the glass and the content it carries stay
                // in step (Ann 2026-11-24).
                UIView.animate(
                    withDuration: Constants.morphSpringResponse,
                    delay: 0,
                    usingSpringWithDamping: CGFloat(Constants.morphSpringDamping),
                    initialSpringVelocity: 0,
                    options: [.beginFromCurrentState, .curveEaseOut]
                ) {
                    hostingController.view.frame = newFrame
                }
            } else if slideSpringActive {
                // A same-size move while the slide flag is
                // up is the expand's entrance: the formed
                // dock travelling in from off its edge, on
                // the slide spring (Ann 2026-12-01).
                UIView.animate(
                    withDuration: Constants.slideAnimationDuration,
                    delay: 0,
                    usingSpringWithDamping: Constants.slideSpringDamping,
                    initialSpringVelocity: Constants.slideSpringVelocity,
                    options: [.beginFromCurrentState, .curveEaseOut]
                ) {
                    hostingController.view.frame = newFrame
                } completion: { _ in
                    self.slideSpringActive = false
                }
            } else {
                UIView.animate(
                    withDuration: Constants.standardAnimationDuration,
                    delay: 0,
                    usingSpringWithDamping: Constants.standardSpringDamping,
                    initialSpringVelocity: Constants.standardSpringVelocity,
                    options: .curveEaseOut
                ) {
                    hostingController.view.frame = newFrame
                }
            }
        } else {
            hostingController.view.frame = newFrame
        }
    }
    
    @objc public func addRunningApp(_ appName: String, appUUID: String, view: UIView?) {
        let appInfo = AppInfoProvider.shared.findAppInfo(appName: appName, dataUUID: appUUID)
        addRunningAppWithInfo(appInfo, appUUID: appUUID, view: view)
    }
    
    @objc public func removeRunningApp(_ appUUID: String) {
        guard isDockEnabled() else { return }
        
        DispatchQueue.main.async {
            self.apps.removeAll { $0.appUUID == appUUID }

            if self.apps.isEmpty {
                self.hideDock()
            } else if self.isVisible {
                self.updateDockFrame()
            }
            self.updateStatusBarFix()
        }
    }
    
    @objc public func showDock() {
        guard isDockEnabled() else { return }
        guard !isVisible, let hostingController = hostingController else { return }
        
        guard let keyWindow = self.keyWindow else { return }
        
        DispatchQueue.main.async {
            self.isVisible = true
            // The multitask session takes the screen over:
            // the single-task handle (if this run has one)
            // stands down until the session ends.
            LCSingleTaskHandleKeeper.shared.suspend()
            // A fresh multitask session always starts collapsed,
            // even if the previous session ended expanded — and
            // collapsed means the handle now (the orb is gone):
            // the dock starts parked off-screen and the handle
            // fades in at the edge.
            self.isCollapsed = true
            self.isDockHidden = true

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

            // No entrance animation on the hosting view: it is
            // parked off-screen, and the handle's own fadeIn is
            // the entrance.
            hostingController.view.alpha = 1
            hostingController.view.transform = .identity
        }
    }
    
    @objc public func hideDock() {
        guard isVisible, let hostingController = hostingController else { return }

        DispatchQueue.main.async {
            // Fade out in place (Ann 2026-11-23): the old exit also
            // shrank to 0.8 and slid the dock off-screen mid-fade —
            // motion nobody could see, plus a frame jump to undo on
            // the next show. At alpha 0 the view takes no touches,
            // and showDock re-frames before fading back in anyway.
            UIView.animate(
                withDuration: Constants.hideAnimationDuration,
                delay: 0,
                options: .curveEaseIn
            ) {
                hostingController.view.alpha = 0
                hostingController.view.transform = CGAffineTransform(scaleX: Constants.showHideScale, y: Constants.showHideScale)
            } completion: { _ in
                self.isVisible = false
                // The next session starts collapsed again (see showDock).
                self.isCollapsed = true
                self.isDockHidden = false
                hostingController.view.transform = .identity
                self.syncTapOutsideScrim()
                // A dismissed dock leaves no handle behind either.
                self.hiddenHandle?.removeFromSuperview()
                self.hiddenHandle = nil
                // The multitask session is over: a suspended
                // single-task handle may come back.
                LCSingleTaskHandleKeeper.shared.resume()
            }
        }
    }

    private func dockIsOnRightSide(_ view: UIView) -> Bool {
        let screenWidth = view.superview?.bounds.width ?? view.frame.maxX * 2
        return view.frame.midX > screenWidth / 2
    }

    /// The edge the dock currently sits on, from its live
    /// frame: the dock view's icon pop shoves its icons
    /// toward it.
    var dockOnRightSide: Bool {
        guard let view = hostingController?.view else { return true }
        return dockIsOnRightSide(view)
    }

    // Toggle dock hide/show state (hide-to-side). 微珠's multitask
    // takeover probes these @objc methods by name and hooks them;
    // their signatures must stay exactly as they are.
    @objc public func toggleDockVisibility() {
        DispatchQueue.main.async {
            if self.isCollapsed {
                if self.isDockHidden {
                    self.expandDockFromHidden()
                } else {
                    self.isCollapsed = false
                    self.updateDockFrame()
                }
            } else {
                self.hideDockToSide()
            }
        }
    }

    /// Probed compat entry: "show the dock from hidden" used
    /// to restore the orb; with the orb gone it slides the
    /// dock in from the edge instead — the same motion as
    /// tapping the handle.
    @objc public func showDockFromHidden() {
        expandDockFromHidden()
    }

    /// Tapping the handle expands the dock directly (Ann
    /// 2026-11-25): the handle is the dock's collapsed form.
    /// The motion is Weizhu's drawer slide (Ann 2026-12-01):
    /// the dock is already fully formed — final height,
    /// icons seated — so it is parked just off its own
    /// edge and the frame pass carries it in as one piece
    /// on the slide spring, the icons popping on the same
    /// beat. (The morph this replaces grew the icons out
    /// of the handle first and the capsule around them
    /// second, which read as two motions.)
    @objc public func expandDockFromHidden() {
        DispatchQueue.main.async {
            guard self.isDockHidden, self.isVisible,
                  let view = self.hostingController?.view else { return }
            self.isDockHidden = false
            self.isCollapsed = false
            // The handle leaves the moment the dock starts
            // travelling in (Ann 2026-12-05, replacing the
            // 2026-12-01 slide-spring fade): no fade — a
            // half-transparent handle overlapping the
            // incoming dock reads as a smudge. It leaves
            // the bookkeeping first (removeHiddenHandle
            // clears it), so the frame pass below finds
            // nothing to resurrect.
            self.removeHiddenHandle()
            let target = self.targetDockFrame()
            view.frame = target.offsetBy(dx: self.slideOutwardOffset(for: target), dy: 0)
            self.slideSpringActive = true
            self.updateDockFrame()
            self.dockPopGeneration += 1
        }
    }

    @objc public func hideDockToSide() {
        DispatchQueue.main.async {
            // Collapsing IS hiding (Ann 2026-11-25, later):
            // the handle is the dock's only collapsed form.
            // The motion is the expand's slide run backwards
            // (Ann 2026-12-01): the formed dock travels out
            // past its edge as one piece on the slide spring,
            // and only once it is off screen do the flags
            // flip and the frame settle into the hidden
            // parked frame the handle sync hangs off.
            if self.slideOutInFlight { return }
            guard let view = self.hostingController?.view else {
                self.isCollapsed = true
                self.isDockHidden = true
                self.syncTapOutsideScrim()
                return
            }
            self.slideOutInFlight = true
            // The scrims start fading now, with the slide
            // (Ann 2026-12-05) — see syncTapOutsideScrim.
            self.syncTapOutsideScrim()
            let outFrame = view.frame.offsetBy(dx: self.slideOutwardOffset(for: view.frame), dy: 0)
            // The handle crossfades in inside the same
            // animation (Ann 2026-12-01, restored 2026-12-05
            // after she tested the instant swap in 336):
            // planted up front, it reaches full strength
            // exactly as the dock leaves. The split she
            // settled on: the handle's APPEARANCE fades,
            // its DISAPPEARANCE (pull, expand) stays instant.
            let handle = self.plantHiddenHandleForSlideOut(currentFrame: view.frame, isOnRightSide: self.slideOutwardOffset(for: view.frame) > 0)
            UIView.animate(
                withDuration: Constants.slideAnimationDuration,
                delay: 0,
                usingSpringWithDamping: Constants.slideSpringDamping,
                initialSpringVelocity: Constants.slideSpringVelocity,
                options: [.beginFromCurrentState, .curveEaseOut]
            ) {
                view.frame = outFrame
                handle?.alpha = 0.85
            } completion: { _ in
                self.slideOutInFlight = false
                self.isCollapsed = true
                self.isDockHidden = true
                self.updateDockFrame(animated: false)
            }
        }
    }

    @objc public func animateFrame(to finalFrame: CGRect) {
        guard let hostingController = self.hostingController else { return }
        
        UIView.animate(
            withDuration: Constants.standardAnimationDuration,
            delay: 0,
            usingSpringWithDamping: Constants.standardSpringDamping,
            initialSpringVelocity: Constants.standardSpringVelocity,
            options: .curveEaseOut
        ) {
            hostingController.view.frame = finalFrame
        }
    }

    @objc public func updateFrameAfterAnimation(finalOffset: CGSize) {
        guard let hostingController = self.hostingController else { return }
        
        let newFrame = hostingController.view.frame.offsetBy(dx: finalOffset.width, dy: finalOffset.height)
        
        hostingController.view.frame = newFrame
    }

    // Check if gesture is for cross-screen movement (left to right or vice versa)
    func isPositionChangeGesture(for originalFrame: CGRect, translation: CGSize) -> Bool {
        let horizontalDistance = abs(translation.width)
        let verticalDistance = abs(translation.height)

        guard !self.isDockHidden, horizontalDistance > verticalDistance else {
            return false
        }
        
        let screenWidth = keyWindow!.bounds.width
        let isOnRightSide = originalFrame.origin.x > screenWidth / 2
        
        let isMovingToOtherSide = (isOnRightSide && translation.width < 0) || (!isOnRightSide && translation.width > 0)
        guard isMovingToOtherSide else { return false }
        
        let draggedX = originalFrame.origin.x + translation.width
        let screenCenter = screenWidth / 2
        
        if isOnRightSide {
            return draggedX < screenCenter
        } else {
            return (draggedX + originalFrame.width) > screenCenter
        }
    }
    
    // Find and bring corresponding multitask view to front. When the
    // caller knows which icon was tapped (dock icon, banner),
    // it passes that icon's frame in window coordinates and the window
    // grows out of it, iOS-style (Ann 2026-11-23).
    func bringMultitaskViewToFront(uuid: String, from sourceRect: CGRect? = nil) -> Bool {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            return false
        }

        for window in windowScene.windows {
            if let targetView = findMultitaskView(in: window, withUUID: uuid) {
                passURLSchemeToView(targetView)
                animateViewAppearance(targetView, from: sourceRect, in: window)
                // Every reopen path funnels through here (home
                // grid, banner, dock icon, previous-app jump):
                // re-derive the window's scrim from the dock's
                // current state at the moment it appears, so a
                // scrim left over from an earlier expanded phase
                // can never ride back in with it (Ann 2026-11-24).
                syncTapOutsideScrim()
                updateStatusBarFix()
                return true
            }
        }

        return false
    }

    private func passURLSchemeToView(_ view: UIView) {
        if let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
            UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
            if let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController {
                decoratedVC.appSceneVC.openURLScheme(launchUrl)
            }
        }
    }

    private func animateViewAppearance(_ view: UIView, from sourceRect: CGRect?, in window: UIWindow) {
        let isHidden = view.isHidden || view.alpha < 0.1
        let decoratedVC = view._viewDelegate() as? DecoratedAppSceneViewController
        let isMaximized = decoratedVC?.isMaximized ?? false
        
        // when a fullscreen multitask app is brought to front, optionally hide other windows
        if UserDefaults.lcShared().bool(forKey: "LCMaxOneAppOnStage") && isMaximized {
            MultitaskDockManager.shared.minimizeAllWindows(except: decoratedVC)
        }
        
        if isHidden {
            view.layer.removeAllAnimations()
            view.isHidden = true
            view.transform = .identity
            let origFrame = view.frame
            let origCornerRadius = view.layer.cornerRadius
            let pipManager = PiPManager.shared!
            // iOS 式入场（Ann 2026-11-23 定）：窗口从一个方框里长
            // 出来——起点的位置和大小与方框一致、圆角先取图标圆
            // 角，弹簧放大到最终帧的同时把圆角收回窗口自己的。
            // 方框的来源按顺序：调用方带的被点图标；没带时退到悬
            // 浮坞的位置（URL 启动、模型层等没有图标可点的路径
            // ——正在运行的多任务 App 必然在坞里，从坞长出来位置
            // 上说得通，也免了原版压方块的别扭缩放）；坞不在场时
            // 才沿用原来的方块入场。
            let dockRect = dockHomeRect()
            let effectiveRect = sourceRect ?? (dockRect == .zero ? nil : dockRect)
            var zoomsFromRect = false
            if let decoratedVC = view._viewDelegate(), pipManager.isPiP(withDecoratedVC: decoratedVC) {
                pipManager.stopPiP()
            } else if let effectiveRect, let superview = view.superview {
                zoomsFromRect = true
                let startRect = superview.convert(effectiveRect, from: window)
                view.frame = startRect
                // 起点圆角和被点的图标一致：图标圆角的
                // 0.22×高（Ann 2026-11-30）。
                view.layer.cornerRadius = startRect.height * 0.22
                view.alpha = 1.0
                view.isHidden = false
            } else {
                view.transform = CGAffineTransform(scaleX: 0.1, y: 0.1)
                view.isHidden = false
                let smaller = min(view.frame.size.width, view.frame.size.height)
                view.frame.size = CGSize(width: smaller, height: smaller)
            }
            
            self.bringViewToFront(view, in: window)
            UIView.animate(
                withDuration: zoomsFromRect ? 0.45 : Constants.standardAnimationDuration,
                delay: 0,
                usingSpringWithDamping: zoomsFromRect ? 0.85 : 1.0,
                initialSpringVelocity: 0,
                options: .curveEaseInOut,
                animations: {
                    view.alpha = 1.0
                    view.transform = .identity
                    view.frame = origFrame
                    view.layer.cornerRadius = origCornerRadius
                }
            )
        } else {
            // 已经在台上的窗口切到前台不做任何缩放（Ann 2026-11-23
            // 定）：原来有个 1.02 倍的放大脉冲，iOS 切换 App 时没
            // 有这种缩放，看着别扭。直接置前，和系统一致。
            bringViewToFront(view, in: window)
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
    
    // Recursively find multitask view
    private func findMultitaskView(in view: UIView, withUUID uuid: String) -> UIView? {
        apps.first { $0.appUUID == uuid }?.view
    }
    
    // Get view's dataUUID property through reflection
    private func getDataUUID(from view: UIView) -> String? {
        let mirror = Mirror(reflecting: view)
        
        if let child = (mirror.children.first { $0.label == "dataUUID" })?.value as? String {
            return child
        }
        
        if view.responds(to: NSSelectorFromString("dataUUID")) {
            return view.value(forKey: "dataUUID") as? String
        }
        
        return nil
    }
    
    @objc public func addRunningAppWithInfo(_ appInfo: LCAppInfo?, appUUID: String, view: UIView?) {
        guard isDockEnabled() else { return }
        
        if apps.contains(where: { $0.appUUID == appUUID }) {
            return
        }
        
        let appName = appInfo?.displayName() ?? "Unknown App"
        let appModel = DockAppModel(appName: appName, appUUID: appUUID, appInfo: appInfo, view: view)
        
        DispatchQueue.main.async {
            self.apps.append(appModel)

            // Warm the icon cache while the app is
            // starting anyway: a dock that finds every
            // icon already cached never flashes a
            // blank stop (Ann 2026-11-30). Same key
            // and recipe the dock itself uses.
            let cacheKey = "\(appName)_\(appUUID)"
            if IconCacheManager.shared.getIcon(for: cacheKey) == nil, let appInfo {
                let darkIcon = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
                DispatchQueue.global(qos: .userInitiated).async {
                    if let icon = appInfo.iconIsDarkIcon(darkIcon) {
                        IconCacheManager.shared.setIcon(icon, for: cacheKey)
                    }
                }
            }

            if self.apps.count == 1 {
                self.showDock()
            } else if self.isVisible {
                self.updateDockFrame()
            }
            self.updateStatusBarFix()
        }
    }
    
    /// The dock's home rect in window coordinates: where a
    /// minimizing window flies to (Ann 2026-11-23: the exit mirrors
    /// the iOS-style entrance and shrinks into the dock), and where
    /// a window with no icon source — a previous-app jump, a
    /// model-level launch — grows out of.
    /// Collapsed, that square IS the dock's frame. Expanded, aim
    /// at the square at the capsule's center — where the collapsed
    /// dock sits. Zero when the dock isn't up, so minimize
    /// falls back to the old shrink-in-place animation.
    @objc func dockHomeRect() -> CGRect {
        guard isVisible, let dockView = hostingController?.view, keyWindow != nil else {
            return .zero
        }
        let frame = dockView.frame
        if isCollapsed {
            return frame
        }
        let side = min(frame.width, frame.height)
        return CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
    }
    
    @objc public func minimizeAllWindows(except: DecoratedAppSceneViewController? = nil) {
        DispatchQueue.main.async {
            self.apps.forEach { app in
                if let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController,
                   vc != except {
                    app.view?.layer.removeAllAnimations()
                    vc.minimizeWindow()
                }
            }
        }
    }
    
    @objc public func toggleDockCollapse() {
        DispatchQueue.main.async {
            if self.isCollapsed {
                // Collapsed rests on the handle: expanding
                // grows out of it. (A collapsed-but-visible
                // dock is only a mid-animation state now; a
                // call landing there simply expands in place.)
                if self.isDockHidden {
                    self.expandDockFromHidden()
                } else {
                    self.isCollapsed = false
                    self.updateDockFrame()
                }
            } else {
                self.hideDockToSide()
            }
        }
    }

    // MARK: - Front app & cycle

    /// The app currently in front: among the dock's app windows, the
    /// visible one with the highest z-order in their shared host view.
    /// Nil when every window is minimized (the user is on the LC home
    /// screen, or all apps are in the background).
    private func frontAppIndex() -> Int? {
        var best: (index: Int, zOrder: Int)?
        for (index, app) in apps.enumerated() {
            guard let view = app.view, !view.isHidden, view.alpha >= 0.1,
                  let superview = view.superview,
                  let zOrder = superview.subviews.firstIndex(of: view) else { continue }
            if best == nil || zOrder > best!.zOrder {
                best = (index, zOrder)
            }
        }
        return best?.index
    }

    /// Status bar fix (状态栏修复): while the front multitask app has
    /// the per-app fix enabled and its window is maximized, hide the
    /// host status bar so it cannot cover the app's top controls. A
    /// windowed window needs no fix: its own window bar sits above the
    /// app content, so the status bar never reaches the app's controls.
    /// The guest already lays out edge-to-edge (LC sends
    /// statusBarDisabled with zero metrics), so hiding the host bar is
    /// the only missing piece; this mirrors the compatibility switch in
    /// 微珠. Flip-only: the private override is applied solely when the
    /// desired state changes, and it is restored as soon as another app
    /// comes to front, everything minimizes to the LC home screen, or
    /// the window closes.
    @objc public func updateStatusBarFix() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.updateStatusBarFix() }
            return
        }
        var hide = false
        var frontUUID: String? = nil
        if let index = frontAppIndex() {
            let app = apps[index]
            frontUUID = app.appUUID
            if let info = app.appInfo, info.statusBarFix,
               let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController {
                hide = vc.isMaximized
            }
        }
        if frontAppUUID != frontUUID {
            // Whoever just left the front becomes the
            // "previous app" — including going home: the
            // app just left is where a long press on the
            // handle jumps back to when nothing is in
            // front.
            if let leaving = frontAppUUID {
                previousAppUUID = leaving
            }
            if let frontUUID {
                // Recency for the ribbon's order: the
                // app coming to the front becomes the
                // most recently used one.
                appRecencyOrder.removeAll { $0 == frontUUID }
                appRecencyOrder.insert(frontUUID, at: 0)
            }
            frontAppUUID = frontUUID
        }
        if hide != statusBarFixApplied,
           LCStatusBarManager.lc_setOverridingStatusBarHidden(hide) {
            statusBarFixApplied = hide
        }
    }

    /// Toggle a window between maximized and windowed, through the
    /// very same action as the window bar's maximize button. Used by
    /// the double-tap on the front app's dock icon.
    @objc public func toggleMaximized(uuid: String) {
        guard let app = apps.first(where: { $0.appUUID == uuid }),
              let vc = app.view?._viewDelegate() as? DecoratedAppSceneViewController else { return }
        vc.maximizeWindow()
    }

    /// Close every multitask app, through the same per-app path as
    /// the red X. The dock empties and hides itself through the
    /// usual running-apps notifications.
    @objc public func closeAllApps() {
        for app in apps {
            _ = MultitaskManager.terminateApp(container: app.appUUID)
        }
    }

    // MARK: - Multitask Mode Check
    private func isDockEnabled() -> Bool {
        let multitaskMode = MultitaskMode(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        return multitaskMode == .virtualWindow
    }
}

// MARK: - Single-task handle (classic guests)

/// A passthrough window for the single-task handle: it may
/// only ever catch a touch that lands on the handle itself;
/// everything else falls through to the app below. This is
/// the Weizhu recipe (Ann 2026-12-05): the orb lives in its
/// OWN window above the guest's, never as a subview inside
/// the guest's window — two attempts at the inside route
/// (2026-11-29) silently never appeared, because trigger
/// and layering were both hostage to the guest's window.
private final class LCSingleTaskHandleWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        var view: UIView? = hit
        while let current = view {
            if current is LCHiddenDockHandleView { return hit }
            view = current.superview
        }
        return nil
    }
}

/// The single-task handle window's root controller: a clear
/// shell that only reports size changes, so the keeper can
/// keep the handle's spot proportionally across rotations.
/// The window never becomes key, so it never takes the
/// guest's keyboard or status bar over.
private final class LCSingleTaskHandleRootController: UIViewController {
    var onSizeChange: (() -> Void)?
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { _ in
            self.onSizeChange?()
        }
    }
    /// Layout is the first moment the window's real bounds
    /// are certain; the keeper re-plants on it (its first
    /// placement can otherwise race a not-yet-sized window
    /// and park the handle off-screen for good — one of the
    /// suspects for 338's silent no-show).
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onSizeChange?()
    }
}

/// The keeper of the handle shown while a classic
/// single-task guest is on screen (Ann 2026-12-05) — the
/// built-in SideStore in takeover, or any app launched
/// classic from the home list. It is the SAME handle view
/// as the multitask dock's — same look, breathing grip,
/// idle dim, drag and edge snap — but living in its own
/// window (see LCSingleTaskHandleWindow) and carrying ONE
/// job, because single-task has no multitask to summon: a
/// tap goes back to the LC home (the same process
/// relaunch the escape button uses). The pull stays
/// unwired (a pull has nothing to open) and there is no
/// long press. Its spot follows the dock handle's memory
/// rule: it starts at the right edge, centered, and a
/// dragged spot is kept for the rest of the run. It
/// carries the dock manager's iOS 16 availability because
/// placeHandle reads the manager's metrics — the same
/// boundary the handle view itself predates, which is why
/// the manager feeds the handle its values instead of the
/// other way round. Triggers: the SideStore hooks call
/// bootstrap when SS's Apps page loads, and LCBootstrap
/// calls it when a classic guest's first window becomes
/// key; both are idempotent. Multitask and service guests
/// never reach it — they run in the LiveProcess extension
/// process, where this class does not exist.
@objc(LCSingleTaskHandleKeeper)
@available(iOS 16.0, *)
final class LCSingleTaskHandleKeeper: NSObject {
    /// Entry point for the triggers (SideStoreHooks when
    /// SS's Apps page loads; LCBootstrap when a classic
    /// guest's first window becomes key). The callers
    /// soft-link this by class name; a missing class is a
    /// silent no-op there.
    @objc static func bootstrapSingleTaskHandle() {
        shared.bootstrap()
    }

    static let shared = LCSingleTaskHandleKeeper()

    private var handleWindow: LCSingleTaskHandleWindow?
    private var handle: LCHiddenDockHandleView?
    private var retryCount = 0
    /// The handle's spot, kept as a ratio of the window's
    /// height plus a side, so a rotation re-plants it at
    /// the same relative height.
    private var centerYRatio: CGFloat = 0.5
    private var isOnRightSide = true
    /// A multitask session is on stage: the handle stands
    /// down (hidden, or not yet attached) until it ends.
    private var isSuspended = false
    /// Terminal: the handle was tapped home. This process
    /// run is ending anyway; never raise it again.
    private var isDismissed = false

    /// The shake switch and the shared hidden flag, both
    /// in the App Group defaults so host and guest read
    /// the same values. The flag is the single source of
    /// truth (Ann 2026-12-08): the multitask dock and
    /// this handle both obey it.
    private var shakeToggleEnabled: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: "LCShakeToHideHandle")
    }
    private var isShakeHidden: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: "LCShakeHandleHidden") }
        set { LCUtils.appGroupUserDefault.set(newValue, forKey: "LCShakeHandleHidden") }
    }

    /// The flip's haptic, kept resident and warmed up —
    /// same reason as the dock's (a fresh generator each
    /// time waits tens of ms for the Taptic Engine).
    private let shakeHapticGenerator = UIImpactFeedbackGenerator(style: .rigid)

    /// The guest-side shake listener: the same two-spike
    /// detector as the host dock (two > 2.2 g spikes in
    /// 0.6 s, 1.2 s cooldown). The host's listener cannot
    /// cover this handle — it lives in the guest process
    /// and the host is suspended while a guest is in
    /// front — so the keeper listens for itself. It runs
    /// only while the handle is attached and not stood
    /// down for a multitask session; the dock's listener
    /// owns shakes while suspended, so one shake flips
    /// once.
    private let shakeMotionManager = CMMotionManager()
    private var shakeSpikeTimes: [TimeInterval] = []
    private var shakeCooldownUntil: TimeInterval = 0

    /// A flip waiting for the hand to settle: set when a
    /// shake is confirmed, fired 0.3 s after the last spike.
    /// A new spike cancels it and starts a fresh window.
    private var shakeSettleWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(userDefaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: LCUtils.appGroupUserDefault
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        shakeMotionManager.stopDeviceMotionUpdates()
    }

    @objc private func userDefaultsDidChange() {
        DispatchQueue.main.async { [weak self] in
            self?.syncShakeListening()
        }
    }


    private func bootstrap() {
        DispatchQueue.main.async { [weak self] in
            self?.tryAttach()
        }
    }

    private func tryAttach() {
        guard handleWindow == nil, !isSuspended, !isDismissed else {
            return
        }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else {
            // The scene is not connected yet: retry on a
            // short timer (the Weizhu recipe) instead of
            // depending on any of the guest's own window
            // notifications.
            retryCount += 1
            if retryCount > 40 {
                NSLog("[SingleTaskHandle] tryAttach gave up: no foreground-active scene after 40 retries")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.tryAttach()
            }
            return
        }

        let window = LCSingleTaskHandleWindow(windowScene: scene)
        // Above everything the app itself puts up (the
        // takeover surface and its windows), below system
        // alerts: .normal + 1 lost to whatever the takeover
        // stacks above normal — one of the suspects for
        // 338's silent no-show.
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue - 1)
        window.backgroundColor = .clear
        let root = LCSingleTaskHandleRootController()
        root.view.backgroundColor = .clear
        root.onSizeChange = { [weak self] in self?.placeHandle() }
        window.rootViewController = root

        let handle = LCHiddenDockHandleView()
        handle.onExpand = { [weak self] in self?.goHome() }
        handle.onMoveEnd = { [weak self] centerY, isOnRightSide in
            guard let self, let window = self.handleWindow, window.bounds.height > 0 else { return }
            self.isOnRightSide = isOnRightSide
            self.centerYRatio = centerY / window.bounds.height
        }
        // No pull wiring (Ann 2026-12-05, superseding the
        // same day's swipe home): the single-task handle
        // is tap-only — the pull phases land on a nil
        // callback and the handle simply stays. (The move
        // drag is untouched by this: it is the shared
        // view's own dragMode, not the pull.)
        root.view.addSubview(handle)
        handleWindow = window
        self.handle = handle
        placeHandle()
        // The shared flag is the single source of truth
        // (Ann 2026-12-08): a handle hidden by a shake in
        // multitask stays hidden when a guest opens. The
        // listener still starts below, so a shake can
        // bring it back.
        if !isShakeHidden {
            window.isHidden = false
            handle.fadeIn()
        }
        syncShakeListening()
    }

    /// Plant the handle at its remembered spot, mirroring
    /// the dock manager's own placement math for the hidden
    /// handle (same size, same clamps).
    private func placeHandle() {
        guard let window = handleWindow, let handle else { return }
        let dockWidth = MultitaskDockManager.shared.dockWidth
        let handleWidth = LCHiddenDockHandleView.handleWidth(forDockWidth: dockWidth)
        // The collapsed height equals the width, exactly as
        // with the dock's handle (the handle IS the dock
        // squashed flat).
        let handleHeight = dockWidth
        let flare = LCHiddenDockHandleView.flareLength(forPillWidth: handleWidth)
        let frameHeight = handleHeight + 2 * flare
        handle.isOnRightSide = isOnRightSide
        handle.dragVerticalMargin = MultitaskDockManager.Constants.dockVerticalMargin
        handle.useLiquidGlass = SharedModel.isLiquidGlassEnabled

        handle.pillWidth = handleWidth
        let bounds = window.bounds
        let insets = window.windowScene?.windows.first(where: { $0.isKeyWindow })?.safeAreaInsets ?? window.safeAreaInsets
        let margin = MultitaskDockManager.Constants.dockVerticalMargin
        let minY = insets.top + margin - flare
        let maxY = bounds.height - insets.bottom - margin - frameHeight + flare
        let y = min(max(centerYRatio * bounds.height - frameHeight / 2, minY), maxY)
        let x = isOnRightSide ? bounds.width - handleWidth : 0
        handle.frame = CGRect(x: x, y: y, width: handleWidth, height: frameHeight)
        handle.setNeedsLayout()
        if !bounds.intersects(handle.frame) && bounds.width > 0 {
            NSLog("[SingleTaskHandle] placeHandle parked the handle fully outside the window: frame %@ in bounds %@",
                  NSCoder.string(for: handle.frame), NSCoder.string(for: bounds))
        }
    }

    /// The tap's one job: back to the LC home — the same
    /// call the escape button in SideStore's Apps page
    /// makes. The window hides first, so the handle is
    /// never seen sitting over the home it returns to.
    private func goHome() {
        dismiss()
        _ = LCSharedUtils.launchToGuestApp(withClassicMode: 0)
    }

    /// A multitask session is taking the stage (the dock
    /// manager calls this as it shows): stand down. The
    /// two handles never share the screen.
    func suspend() {
        isSuspended = true
        syncShakeListening()
        handleWindow?.isHidden = true
    }

    /// The multitask session ended: come back, if this
    /// run ever had the handle.
    func resume() {
        isSuspended = false
        guard !isDismissed else { return }
        if handleWindow != nil {
            placeHandle()
            // A handle hidden by a shake stays hidden when
            // the multitask session ends (Ann 2026-12-08).
            if !isShakeHidden {
                handleWindow?.isHidden = false
            }
            syncShakeListening()
        }
        // Ann's fork (2026-12-06): no else-branch
        // tryAttach here anymore. This used to conjure
        // the handle in runs that never had one — e.g.
        // the LC host itself: launch a multitask app,
        // close it from the home screen, and the ended
        // session "resumed" an escape handle onto LC's
        // own home, where tapping it relaunched LC.
        // The handle belongs to a guest stage (SS, a
        // classic guest); those stages attach it through
        // bootstrapSingleTaskHandle when they arrive.
    }

    private func dismiss() {
        isDismissed = true
        syncShakeListening()
        handle?.removeFromSuperview()
        handle = nil
        handleWindow?.isHidden = true
        handleWindow = nil
    }

    // MARK: - Shake to hide (guest side)

    private func syncShakeListening() {
        // handleWindow != nil keeps this listener out of
        // the host process (the keeper exists there too,
        // but its window is never attached — starting a
        // motion listener there would burn battery for a
        // toggle whose guard could never pass).
        if shakeToggleEnabled, !isSuspended, !isDismissed, handleWindow != nil {
            guard shakeMotionManager.isDeviceMotionAvailable,
                  !shakeMotionManager.isDeviceMotionActive else { return }
            shakeMotionManager.deviceMotionUpdateInterval = 1.0 / 50.0
            shakeMotionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                self.noteShakeSample(motion.userAcceleration, at: motion.timestamp)
            }
        } else if shakeMotionManager.isDeviceMotionActive {
            shakeMotionManager.stopDeviceMotionUpdates()
            shakeSpikeTimes.removeAll()
            shakeSettleWorkItem?.cancel()
            shakeSettleWorkItem = nil
        }
    }

    private func noteShakeSample(_ acceleration: CMAcceleration, at timestamp: TimeInterval) {
        let magnitude = (acceleration.x * acceleration.x
            + acceleration.y * acceleration.y
            + acceleration.z * acceleration.z).squareRoot()
        guard magnitude > 2.2 else { return }
        // A spike while a flip is already waiting for the
        // hand to settle means she is still shaking: push
        // the flip later (reset the quiet window) instead
        // of flipping mid-shake.
        if shakeSettleWorkItem != nil {
            scheduleShakeSettle()
            return
        }
        guard timestamp > shakeCooldownUntil else { return }
        shakeHapticGenerator.prepare()
        shakeSpikeTimes.append(timestamp)
        shakeSpikeTimes.removeAll { timestamp - $0 > 0.6 }
        guard shakeSpikeTimes.count >= 2 else { return }
        shakeSpikeTimes.removeAll()
        shakeCooldownUntil = timestamp + 1.0
        // Shake confirmed — but do not flip yet. Wait for a
        // quiet window (no spike for 0.3 s) so the flip and
        // its tick land after her hand stops, like Weizhu's
        // motionEnded. Flipping on the second spike fires
        // mid-shake, when the hand's own motion masks the
        // tick and it feels small / in the middle.
        scheduleShakeSettle()
    }

    /// Wait for the hand to settle, then flip. A new spike
    /// before the timer fires cancels it and starts a fresh
    /// 0.3 s window (see noteShakeSample), so one long shake
    /// still flips exactly once, after it ends.
    private func scheduleShakeSettle() {
        shakeSettleWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.shakeSettleWorkItem = nil
            self.toggleShakeHandleHidden()
        }
        shakeSettleWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    /// One shake flips this handle, same as the dock's:
    /// hide it at once, or bring it back. Only this
    /// handle's own flips — the window must exist and
    /// the handle must not be stood down for a multitask
    /// session (the dock's listener owns shakes then).
    private func toggleShakeHandleHidden() {
        guard handleWindow != nil, !isSuspended, !isDismissed else { return }
        let hidden = !isShakeHidden
        isShakeHidden = hidden
        shakeHapticGenerator.impactOccurred(intensity: 1.0)
        shakeHapticGenerator.prepare()
        if hidden {
            handleWindow?.isHidden = true
        } else {
            placeHandle()
            handleWindow?.isHidden = false
            handle?.fadeIn()
        }
    }
}

// MARK: - SwiftUI Dock View
@available(iOS 16.0, *)
public struct MultitaskDockSwiftView: View {
    @EnvironmentObject var dockManager: MultitaskDockManager
    @State private var dragOffset = CGSize.zero
    @State private var isMoving: Bool = false
    @State private var homeLongPressTriggered = false
    @State private var showCloseAllConfirm = false

    /// The icons' pop state (Ann 2026-12-01, Weizhu's pop
    /// ported): seated (true) at rest. An opening dock
    /// snaps it off and springs it back on, which is what
    /// runs the pop (see runIconPop); the per-icon
    /// .animation in the stack carries each icon's delay.
    @State private var popShown = true

    /// How the icons pop in when the dock opens: 0 one
    /// after another from the bottom slot up, 1 all
    /// together, 2 off (the icons just ride the slide).
    @AppStorage("LCDockIconPopMode", store: LCUtils.appGroupUserDefault) private var iconPopMode = 0

    /// The pop's hidden-state x offset: toward the dock's
    /// own edge, by the icon's height (capped, as Weizhu
    /// caps it) plus a margin.
    private var popHiddenOffsetX: CGFloat {
        let magnitude = min(dockManager.adaptiveIconSize, 56) + 16
        return dockManager.dockOnRightSide ? magnitude : -magnitude
    }

    /// One slot's pop spring (Weizhu's values: response
    /// 0.42, damping 0.62), delayed by the mode: together
    /// mode starts every slot at once; staggered mode
    /// starts the bottom slot first and walks up, the
    /// step capped so a full dock's cascade spans at
    /// most 0.3s.
    private func popAnimation(forSlot slot: Int, total: Int) -> Animation {
        let spring = Animation.spring(response: 0.42, dampingFraction: 0.62)
        if iconPopMode == 1 {
            return spring.delay(0.02)
        }
        let step = min(0.05, 0.3 / Double(max(1, total - 1)))
        let fromBottom = Double(total - 1 - slot)
        return spring.delay(0.02 + fromBottom * step)
    }

    /// Runs the icon pop for the opening the manager just
    /// announced: snap the icons to their hidden state
    /// with animations off (the dock is still off screen
    /// or just starting to travel), then let them spring
    /// home on the next tick, each on its own delay.
    private func runIconPop() {
        guard iconPopMode != 2 else { return }
        let generation = dockManager.dockPopGeneration
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { popShown = false }
        DispatchQueue.main.async {
            guard dockManager.dockPopGeneration == generation else { return }
            popShown = true
        }
    }

    /// The stack's layout height fully expanded: one
    /// icon per app plus the Home tile, a gap between
    /// each pair.
    private var stackFullHeight: CGFloat {
        let slots = CGFloat(dockManager.apps.count + 1)
        let icons = slots * dockManager.adaptiveIconSize
        let gaps = CGFloat(dockManager.apps.count) * 8
        return icons + gaps
    }

    // Calculate dynamic padding based on user settings
    private var dynamicPadding: CGFloat {
        let basePadding: CGFloat = 4
        let extraPadding = (dockManager.dockWidth - MultitaskDockManager.Constants.defaultDockWidth) * 0.2
        return max(basePadding, basePadding + extraPadding)
    }

    
    /// The dock's stack — the icons and the Home
    /// tile. Its own function:
    /// written inline in the body, the whole
    /// expression outran the type checker (its error
    /// named the stack's .frame line; its advice was
    /// to break the expression up).
    @ViewBuilder
    private func dockStack() -> some View {
        ZStack {
            VStack(spacing: 8) {
                ForEach(Array(dockManager.apps.enumerated()), id: \.element.id) { pair in
                    AppIconView(app: pair.element)
                        .opacity(popShown || iconPopMode == 2 ? 1 : 0)
                        .scaleEffect(popShown || iconPopMode == 2 ? 1 : 0.6)
                        .offset(x: popShown || iconPopMode == 2 ? 0 : popHiddenOffsetX)
                        .animation(popAnimation(forSlot: pair.offset, total: dockManager.apps.count + 1), value: popShown)
                }

                // Home button (Ann 2026-11-23, replacing
                // the cycle button — with every icon
                // visible, blind flipping was dead weight):
                // tap goes home (minimize every window and
                // collapse the dock); long-press asks to
                // close every app instead (with a
                // confirmation, like Weizhu's close-all).
                HomeButtonView()
                    .onTapGesture {
                        // A long-press already fired; the
                        // release must not also go home.
                        if homeLongPressTriggered {
                            homeLongPressTriggered = false
                            return
                        }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        dockManager.minimizeAllWindows()
                        if !dockManager.isCollapsed {
                            dockManager.toggleDockCollapse()
                        }
                    }
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.5)
                            .onEnded { _ in
                                homeLongPressTriggered = true
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                showCloseAllConfirm = true
                            }
                    )
                    .opacity(popShown || iconPopMode == 2 ? 1 : 0)
                    .scaleEffect(popShown || iconPopMode == 2 ? 1 : 0.6)
                    .offset(x: popShown || iconPopMode == 2 ? 0 : popHiddenOffsetX)
                    .animation(popAnimation(forSlot: dockManager.apps.count, total: dockManager.apps.count + 1), value: popShown)
            }
            // The stack always lays out at its full
            // height: the dock is formed at every moment
            // now — openings slide the whole capsule in
            // rather than growing it (Ann 2026-12-01) —
            // and the only frames smaller than this are
            // off screen, where the overflow cannot be
            // seen.
            .frame(height: stackFullHeight)
            .allowsHitTesting(!dockManager.isCollapsed)
        }
    }

    public var body: some View {
        GeometryReader { g in
            // One stack, always in the tree (Ann 2026-11-24):
            // the dock is always fully formed — openings
            // slide it in whole (the manager's slide) and
            // the icons pop on the same beat.
            dockStack()
            .onChange(of: dockManager.dockPopGeneration) { _ in
                runIconPop()
            }
            .padding(.horizontal, dynamicPadding)
            // The pill's curved ends need extra room at
            // the top and bottom so the end icons stay
            // inside the glass (see dockEndExtra).
            .padding(.vertical, dynamicPadding + dockManager.dockEndExtra(for: dockManager.dockWidth))
            .alert("lc.multitask.closeAllTitle".loc, isPresented: $showCloseAllConfirm) {
                Button("lc.common.no".loc, role: .cancel) {}
                Button("lc.multitask.closeAllConfirm".loc, role: .destructive) {
                    dockManager.closeAllApps()
                }
            }
            // Pill-shaped dock (Ann 2026-11-22): a capsule reads as
            // one floating control, not a panel. (The collapsed
            // resting visual is the handle.)
            .modifier { content in
                if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
                    content.glassEffect(.regular, in: .capsule)
                } else {
                    content.background(
                        Capsule()
                            .fill(Color.black.opacity(dockManager.isDockHidden ? 0.3 : 0.7))
                            .overlay(
                                Capsule()
                                    .stroke(Color.white.opacity(dockManager.isDockHidden ? 0.1 : 0.3), lineWidth: 1)
                            )
                    )
                }
            }
            // Clip everything to the pill, so nothing can
            // poke out of the glass (Ann 2026-11-23).
            .clipShape(Capsule())
            .scaleEffect(dockManager.isVisible ? 1.0 : 0.8)
            .offset(dragOffset)
            .position(x: g.size.width / 2, y: g.size.height / 2)
        }



        .ignoresSafeArea()
        .gesture(
            DragGesture(minimumDistance: 8)
            .onChanged { value in
                self.isMoving = true
                // The drag only moves the dock (Ann 2026-11-25,
                // later: the finger-scrubbed squeeze that shared
                // this drag is deleted). The first 8pt belong
                // to the tap: at minimumDistance 0 this drag
                // recognized on the first jitter and cancelled
                // the icons' UIKit touch tracking mid-tap, so
                // switching apps from the expanded dock only
                // landed after several tries (Ann 2026-11-26) —
                // the same theft killed the orb's tap and long
                // press on 2026-11-25. The dead zone is
                // subtracted from the translation, so once the
                // drag does engage the dock tracks the finger
                // 1:1 with no lump, and the release snaps it
                // back to its edge (the Weizhu bead's model).
                let translation = value.translation
                let distance = hypot(translation.width, translation.height)
                if distance > 8 {
                    let scale = (distance - 8) / distance
                    self.dragOffset = CGSize(width: translation.width * scale, height: translation.height * scale)
                } else {
                    self.dragOffset = .zero
                }
            }
            .onEnded { value in
                self.isMoving = true

                let hcFrame = dockManager.hostingController?.view.frame ?? .zero
                
                let currentPhysicalFrame = hcFrame.offsetBy(dx: self.dragOffset.width, dy: self.dragOffset.height)
                
                if dockManager.isPositionChangeGesture(for: hcFrame, translation: value.translation) {
                    let screenBounds = dockManager.keyWindow!.bounds
                    let targetX = dockManager.calculateTargetX(isDockHidden: dockManager.isDockHidden, isOnRightSide: currentPhysicalFrame.midX > screenBounds.width / 2, dockWidth: dockManager.dockWidth, screenWidth: screenBounds.width)
                    
                    let safeAreaInsets = dockManager.safeAreaInsets
                    let dockVerticalMargin = MultitaskDockManager.Constants.dockVerticalMargin
                    let minY = safeAreaInsets.top + dockVerticalMargin
                    let maxY = screenBounds.height - safeAreaInsets.bottom - currentPhysicalFrame.height - dockVerticalMargin
                    let targetY = max(minY, min(maxY, currentPhysicalFrame.origin.y))
                    
                    let finalPhysicalPosition = CGPoint(x: targetX, y: targetY)
                    
                    let newOffset = CGSize(
                        width: finalPhysicalPosition.x - hcFrame.origin.x,
                        height: finalPhysicalPosition.y - hcFrame.origin.y
                    )
                    
                    let animationDuration = MultitaskDockManager.Constants.longAnimationDuration

                    // The magnetic snap (Ann 2026-11-25: clean
                    // and crisp, Weizhu's orb snap as the
                    // reference — its 0.34s / 0.78 damping,
                    // taken a touch firmer): a short, nearly
                    // critically damped spring, no float, no
                    // wobble. The frame bake below keeps the
                    // old longer deadline so it lands after
                    // the spring's visible life.
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                        self.dragOffset = newOffset
                    }
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + animationDuration) {
                        dockManager.updateFrameAfterAnimation(finalOffset: newOffset)
                        
                        self.dragOffset = .zero
                        
                        self.isMoving = false
                    }
                    return
                }
                
                let screenBounds = dockManager.keyWindow!.bounds
                let safeAreaInsets = dockManager.safeAreaInsets
                let dockVerticalMargin = MultitaskDockManager.Constants.dockVerticalMargin
                let minY = safeAreaInsets.top + dockVerticalMargin
                let maxY = screenBounds.height - safeAreaInsets.bottom - currentPhysicalFrame.height - dockVerticalMargin
                let targetY = max(minY, min(maxY, currentPhysicalFrame.origin.y))
                
                let targetX: CGFloat

                let isOnRightSide = hcFrame.origin.x > screenBounds.width / 2
                targetX = dockManager.calculateTargetX(isDockHidden: dockManager.isDockHidden, isOnRightSide: isOnRightSide, dockWidth: currentPhysicalFrame.width, screenWidth: screenBounds.width)
                
                let finalPhysicalPosition = CGPoint(x: targetX, y: targetY)
                
                let newOffset = CGSize(
                    width: finalPhysicalPosition.x - hcFrame.origin.x,
                    height: finalPhysicalPosition.y - hcFrame.origin.y
                )
                
                let animationDuration = MultitaskDockManager.Constants.longAnimationDuration

                // Same magnetic snap as the position-change
                // branch above.
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    self.dragOffset = newOffset
                }
                
                DispatchQueue.main.asyncAfter(deadline: .now() + animationDuration) {
                    dockManager.updateFrameAfterAnimation(finalOffset: newOffset)
                    
                    self.dragOffset = .zero
                    
                    self.isMoving = false
                }
            }
        )
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.dockWidth)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.settingsChanged)
    }
    
    public init() {}
}


// MARK: - Home Button View
@available(iOS 16.0, *)
struct HomeButtonView: View {
    @EnvironmentObject var dockManager: MultitaskDockManager

    var body: some View {
        ZStack {
            // A tile like the app icons' (Ann 2026-11-23, reversing
            // the 2026-11-22 bare-glyph call): the bare glyph filled
            // under half its slot, so the visible gaps around it
            // (26 pt above, ~43 below) broke the column's rhythm —
            // the bottom read as an empty tray holding a small
            // glyph. Same corner ratio as IconImageView's clip.
            RoundedRectangle(cornerRadius: dockManager.adaptiveIconSize * 0.2667)
                .fill(Color.primary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: dockManager.adaptiveIconSize * 0.2667)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
            Image(systemName: "house.fill")
                .foregroundColor(.primary)
                .font(.system(size: dockManager.adaptiveIconSize * 0.5, weight: .semibold))
        }
        .frame(width: dockManager.adaptiveIconSize, height: dockManager.adaptiveIconSize)
        .animation(.spring(response: MultitaskDockManager.Constants.longAnimationDuration, dampingFraction: MultitaskDockManager.Constants.standardSpringDamping), value: dockManager.adaptiveIconSize)
    }
}

// MARK: - Icon Cache Manager
class IconCacheManager {
    static let shared = IconCacheManager()
    private var cache: [String: UIImage] = [:]
    private let cacheQueue = DispatchQueue(label: "icon.cache.queue", attributes: .concurrent)
    
    private init() {}
    
    func getIcon(for key: String) -> UIImage? {
        return cacheQueue.sync {
            return cache[key]
        }
    }
    
    func setIcon(_ icon: UIImage, for key: String) {
        cacheQueue.async(flags: .barrier) {
            self.cache[key] = icon
        }
    }
    
    func clearCache() {
        cacheQueue.async(flags: .barrier) {
            self.cache.removeAll()
        }
    }
}
// MARK: - Front App Marker
/// Breathing green dot on the icon of the app currently in front,
/// ported from Weizhu's running light (FMMakeRunningLight): a solid
/// core over a soft halo whose opacity pulses 0.18 -> 0.78 over
/// 1.85s.
@available(iOS 16.0, *)
private struct FrontAppMarkerView: View {
    @State private var breathing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green)
                .frame(width: 13, height: 13)
                .blur(radius: 2)
                .opacity(breathing ? 0.78 : 0.18)
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
                .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1))
        }
        .animation(.easeInOut(duration: 1.85).repeatForever(autoreverses: true), value: breathing)
        .onAppear { breathing = true }
    }
}

// MARK: - App Icon View
@available(iOS 16.0, *)
struct AppIconView: View {
    let app: DockAppModel
    @State private var isPressed = false
    @State private var closeTriggered = false
    /// 上次点当前 App 图标的时间：双击切最大化靠它判定（单击
    /// 不做任何事，见 handleFrontAppTap）。
    @State private var lastFrontTapTime: Date?
    @State private var appIcon: UIImage?
    @State private var isLoading = true
    @EnvironmentObject var dockManager: MultitaskDockManager
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false
    
    private var iconSize: CGFloat {
        return dockManager.adaptiveIconSize
    }
    
    var body: some View {
        Group {
            if isLoading && appIcon == nil {
                LoadingIconView()
            } else if let icon = appIcon {
                IconImageView(icon: icon)
            } else {
                RoundedRectangle(cornerRadius: 16)
                .fill(Color.gray.opacity(0.3))
            }
        }
        .frame(width: iconSize, height: iconSize)
        .overlay {
            DockIconTouchObserver(
                onBegan: {
                    isPressed = true
                },
                onMoved: { inside in
                    if isPressed != inside {
                        isPressed = inside
                    }
                },
                onEnded: { inside, iconRect, movedDistance in
                    isPressed = false
                    // A long-press already closed this app; the
                    // release must not also bring it to the front.
                    if closeTriggered {
                        closeTriggered = false
                        return
                    }
                    // Released off the icon after sliding across the
                    // dock, or the touch turned into a dock drag:
                    // cancelled, like a home-screen icon.
                    guard inside, movedDistance < 12 else { return }
                    // Tapping the front app's own icon is not a
                    // switch: re-presenting its scene replays a
                    // bring-to-front animation and shifts the app's
                    // UI down for a moment (Ann 2026-11-22). It has
                    // its own handling: single tap does nothing,
                    // double tap toggles maximized/windowed. The
                    // tap haptic lives with the actions themselves:
                    // it used to fire here for every tap, so the
                    // front icon buzzed even when nothing happened
                    // (and twice on a double tap) — Ann noticed
                    // (2026-11-23). Only a real action buzzes now.
                    if app.appUUID == dockManager.frontAppUUID {
                        handleFrontAppTap()
                        return
                    }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let brought = dockManager.bringMultitaskViewToFront(uuid: app.appUUID, from: iconRect)
                    // Switching to an app finishes the dock's job:
                    // collapse it (Ann's 保底 collapse — covers the
                    // case where tap-outside never fires). The cycle
                    // button deliberately stays expanded for repeated
                    // flipping; a direct icon tap does not.
                    if brought && !dockManager.isCollapsed {
                        dockManager.toggleDockCollapse()
                    }
                },
                onCancelled: {
                    isPressed = false
                }
            )
        }
        .overlay(alignment: .bottomTrailing) {
            if dockManager.frontAppUUID == app.appUUID {
                FrontAppMarkerView()
                    .offset(x: 3, y: 3)
            }
        }
        .shadow(color: .black.opacity(0.3), radius: 4, x: 0, y: 3)
        .scaleEffect(isPressed ? 1.15 : 1.0)
        .animation(.easeInOut(duration: 0.1), value: isPressed)
        .animation(.easeInOut(duration: MultitaskDockManager.Constants.standardAnimationDuration), value: dockManager.settingsChanged)
        .onAppear {
            loadAppIcon()
        }
        // Long-press closes the app, through the very same path as the
        // red X (terminateApp closes the window without the exit
        // animation), with a medium haptic when it fires. Simultaneous,
        // so it only observes alongside the press tracking above.
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5)
                .onEnded { _ in
                    closeTriggered = true
                    let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
                    impactFeedback.impactOccurred()
                    _ = MultitaskManager.terminateApp(container: app.appUUID)
                }
        )
        .contentShape(Rectangle())
    }
    
    /// Taps on the front app's own icon (never a switch — see
    /// onEnded). Single tap collapses the dock, delayed 0.3s so a
    /// second tap can preempt it: a double-tap toggles the window
    /// between maximized and windowed instead (Ann 2026-11-22).
    /// Only the front app's icon behaves this way; other icons
    /// switch on the first tap, which collapses the dock before
    /// any second tap could land.
    private func handleFrontAppTap() {
        // 单击当前 App 的图标什么都不做（Ann 2026-11-23 定）：
        // 收起悬浮坞已经有点外收起承担，不必让单击再背一个——
        // 之前它背着的时候，点当前图标要等 0.3 秒的双击判定窗
        // 口才收起，显得肉。双击保留：切最大化/窗口化，然后
        // 收起坞。
        let now = Date()
        if let last = lastFrontTapTime, now.timeIntervalSince(last) < 0.3 {
            lastFrontTapTime = nil
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            dockManager.toggleMaximized(uuid: app.appUUID)
            if !dockManager.isCollapsed {
                dockManager.toggleDockCollapse()
            }
            return
        }
        lastFrontTapTime = now
    }

    private func loadAppIcon() {
        let cacheKey = "\(app.appName)_\(app.appUUID)"
        
        if let cachedIcon = IconCacheManager.shared.getIcon(for: cacheKey) {
            self.appIcon = cachedIcon
            self.isLoading = false
            return
        }
        
        DispatchQueue.global(qos: .userInitiated).async {
            var finalIcon: UIImage?
            
            if let appInfo = self.app.appInfo {
                finalIcon = appInfo.iconIsDarkIcon(darkModeIcon)
            } else {
                if let foundAppInfo = AppInfoProvider.shared.findAppInfo(appName: self.app.appName, dataUUID: self.app.appUUID) {
                    finalIcon = foundAppInfo.iconIsDarkIcon(darkModeIcon)
                }
            }
            
            DispatchQueue.main.async {
                self.isLoading = false
                if let icon = finalIcon {
                    self.appIcon = icon
                    IconCacheManager.shared.setIcon(icon, for: cacheKey)
                }
            }
        }
    }
}

// MARK: - Dock Icon Touch Tracking
/// UIKit touch tracking for a dock icon, following the finger:
/// sliding off the icon cancels the press (and the release), exactly
/// like a home-screen icon. The previous implementation observed a
/// DragGesture and acted on the release wherever the finger ended
/// up, so sliding across icons still activated the first one
/// touched. This layer installs no gesture recognizers and does not
/// override hit testing, so the dock's own drag and the long-press
/// close keep working as before; it only observes (the same pattern
/// as the app grid icon host's press tracking).
private final class DockIconTouchView: UIView {
    var onBegan: (() -> Void)?
    var onMoved: ((Bool) -> Void)?
    var onEnded: ((Bool, CGRect, CGFloat) -> Void)?
    var onCancelled: (() -> Void)?
    private var startLocation: CGPoint = .zero

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            startLocation = touch.location(in: self)
        }
        onBegan?()
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            onMoved?(bounds.contains(touch.location(in: self)))
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first {
            let location = touch.location(in: self)
            let inside = bounds.contains(location)
            // The switch animation grows out of the icon's own rect,
            // in window coordinates.
            let iconRect = convert(bounds, to: nil)
            let moved = hypot(location.x - startLocation.x, location.y - startLocation.y)
            onEnded?(inside, iconRect, moved)
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        onCancelled?()
        super.touchesCancelled(touches, with: event)
    }
}

private struct DockIconTouchObserver: UIViewRepresentable {
    var onBegan: () -> Void
    var onMoved: (Bool) -> Void
    var onEnded: (Bool, CGRect, CGFloat) -> Void
    var onCancelled: () -> Void

    func makeUIView(context: Context) -> DockIconTouchView {
        let view = DockIconTouchView()
        wire(view)
        return view
    }

    func updateUIView(_ uiView: DockIconTouchView, context: Context) {
        wire(uiView)
    }

    private func wire(_ view: DockIconTouchView) {
        view.onBegan = onBegan
        view.onMoved = onMoved
        view.onEnded = onEnded
        view.onCancelled = onCancelled
    }
}

// MARK: - Loading Icon View
struct LoadingIconView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.gray.opacity(0.3))
            
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                .scaleEffect(1.2)
        }
    }
}

/// Breathing-light color presets (Ann 2026-11-25): one setting
/// tints the dock's breathing light — the hidden handle's
/// grip, its "I am here" signal while the dock rests on the
/// handle — in a color picked from a few presets chosen to
/// stay distinguishable on any background. Stored by raw
/// value under LCBreathingLightColor in the app-group
/// defaults.
enum LCBreathingLightColor: String, CaseIterable {
    // Declaration order is the picker's grid order.
    // Fifteen presets (Ann 2026-11-27, expanded from the
    // original seven at her word — she also renamed what
    // used to be "pink" by eye: .systemPink reads as red
    // on the thin breathing grip, so it lives on as
    // .rose, and .pink is a true hot pink now; white was
    // drawn in the mock and swapped for gray before it
    // ever shipped — and later the same day gray and the
    // custom mint retired for stock Apple teal and
    // brown, again at her word; a stored mint/gray value
    // simply falls back to standard). Later that morning
    // teal, rose and yellow retired too, again at her
    // word — teal duplicated cyan and sat too close to
    // green, rose duplicated red — replaced by lime,
    // lavender and matcha (custom hexes below, seated
    // in hue order); stored values of retired cases
    // fall back to standard the same way.)
    case standard, red, orange, matcha, lime, green, cyan, blue, indigo, purple, lavender, pink, lightPink, brown, gold

    static var current: LCBreathingLightColor {
        LCBreathingLightColor(rawValue: LCUtils.appGroupUserDefault.string(forKey: "LCBreathingLightColor") ?? "") ?? .standard
    }

    /// nil for the standard preset: the grip then keeps its
    /// platform default (the dark line drawn for its light bar).
    var uiColor: UIColor? {
        switch self {
        case .standard: return nil
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .matcha: return UIColor(red: 0.663, green: 0.741, blue: 0.478, alpha: 1) // #A9BD7A
        case .lime: return UIColor(red: 0.659, green: 0.851, blue: 0.118, alpha: 1) // #A8D91E
        case .green: return .systemGreen
        case .cyan: return UIColor(red: 0.196, green: 0.678, blue: 0.902, alpha: 1) // #32ADE6
        case .blue: return .systemBlue
        case .indigo: return .systemIndigo
        case .purple: return .systemPurple
        case .lavender: return UIColor(red: 0.718, green: 0.651, blue: 0.949, alpha: 1) // #B7A6F2
        case .pink: return UIColor(red: 1.0, green: 0.412, blue: 0.706, alpha: 1) // #FF69B4
        case .lightPink: return UIColor(red: 1.0, green: 0.561, blue: 0.671, alpha: 1) // #FF8FAB
        case .brown: return .systemBrown
        case .gold: return UIColor(red: 0.890, green: 0.702, blue: 0.255, alpha: 1) // #E3B341
        }
    }

    var color: Color {
        uiColor.map { Color($0) } ?? .primary
    }

    var labelKey: String {
        "lc.settings.breathingLightColor.\(rawValue)"
    }
}

/// The handle a hidden dock leaves on the screen edge (Ann
/// 2026-11-25, replacing the slid-out sliver and the window-level
/// edge-swipe recognizers): a thin glass bar in the dock's own
/// top layer, so it stays touchable even while a guest app fills
/// the screen — guest touches are routed straight to the guest
/// process and never reached the old window recognizers anywhere
/// except on the sliver itself. Since later the same day it is
/// the dock's only collapsed form (the orb is deleted): the
/// dock squashes flat into it (collapsed height, squeezed
/// width), a tap expands the dock directly, a long press jumps
/// back to the previous app, and a drag moves it freely — on
/// release it snaps to the nearest screen edge, taking the
/// hidden dock with it. It dims when idle and brightens under
/// the finger. Its material matches the expanded dock's:
/// liquid glass where the dock uses it, the frosted blur
/// otherwise (Ann 2026-11-25, later: the two read as different
/// materials side by side).
/// The beats of the handle's pull-to-open, fed from
/// its pan recognizer to the manager. The pull only
/// ever opens the handle's form — it selects nothing
/// (Ann 2026-11-30: slide-to-open yes, hold-to-select
/// no).
enum LCHandlePullPhase {
    /// The drag locked to an inward pull.
    case began
    /// The lean and the locked pull reporting their
    /// inward travel: the manager's stage answers from
    /// the first millimetre, before the lock included.
    case changed
    /// The pull reached its full travel: open now.
    case ended
    /// The pull died short, or converted to a move:
    /// retract whatever the lean had shown.
    case cancelled
}

/// The phases of the handle's quick-switch session,
/// fed from its pan recognizer to the manager.
enum LCQuickSwitchPhase {
    case began, changed, ended, cancelled
    /// Before the direction lock: the drag is leaning
    /// inward but is not a pull yet. The manager answers
    /// with the pre-pull veil, so the finger is never
    /// moving over a dead stage.
    case prePull
    /// A pre-pull that will never become a pull (the
    /// drag locked to a move, or ended undecided): the
    /// pre-veil goes away.
    case prePullCancel
}

private final class LCHiddenDockHandleView: UIView, UIGestureRecognizerDelegate {
    /// The handle's width is a fixed share of the dock's width
    /// (Ann 2026-11-25): resize the dock and the handle follows
    /// — and the collapse squash, which compresses the dock to
    /// exactly this width, lands on it at any dock size.
    static let handleWidthRatio: CGFloat = 16.0 / 90.0
    static func handleWidth(forDockWidth dockWidth: CGFloat) -> CGFloat {
        min(max(dockWidth * handleWidthRatio, 12), 26)
    }
    // No fixed height: the manager sizes the handle to the
    // dock's collapsed height — the handle IS the dock squashed
    // flat (Ann 2026-11-25), so the two states share one
    // height and one center line.

    /// A tap: the manager opens the dock.
    var onExpand: (() -> Void)?
    /// The pull-to-open session, driven by the pan
    /// once it leans or locks inward: the beats carry
    /// the drag's inward travel in points, for the
    /// manager to measure progress with.
    var onPullOpen: ((LCHandlePullPhase, CGFloat) -> Void)?
    /// The quick switcher's session, driven by the pan
    /// once it locks to an inward pull: began / changed /
    /// ended / cancelled, carrying the finger's travel
    /// from its drag start and, at the end, its velocity.
    var onQuickSwitch: ((LCQuickSwitchPhase, CGPoint, CGPoint) -> Void)?
    /// Side-swipe quick switch (Ann 2026-11-30, revived
    /// 2026-12-05), fed by the manager from the Settings
    /// switch: on, an inward drag on the handle is a
    /// quick-switch pull instead of a pull-to-open; off,
    /// the pull opens as it does today. The single-task
    /// keeper never sets it: its handle stays tap-and-drag.
    var sideSwipeEnabled = false
    /// The handle was dropped and snapped: it rests at this
    /// center Y, on this side of the screen.
    var onMoveEnd: ((CGFloat, Bool) -> Void)?

    /// The vertical margin the drag is clamped to, mirroring
    /// the dock's own clamp. The manager feeds it in: this
    /// view predates the multitask availability boundary and
    /// cannot read the manager's constants directly.
    var dragVerticalMargin: CGFloat = 30

    var isOnRightSide = true {
        didSet { setNeedsLayout() }
    }

    /// Whether the dock renders in liquid glass, fed by the
    /// manager (this view predates the multitask availability
    /// boundary — same arrangement as dragVerticalMargin).
    var useLiquidGlass = false {
        didSet { if useLiquidGlass != oldValue { applyMaterial() } }
    }

    /// True while a drag has the handle off its edge: the
    /// outline is the plain pill then; the root flares grow
    /// back as the snap lands it on an edge.
    private var isFloating = false {
        didSet { if isFloating != oldValue { setNeedsLayout() } }
    }

    private let blurView = UIVisualEffectView()
    private let tintView = UIView()

    /// The plain wrapper the outline mask sits on (the
    /// Weizhu handle's structure): the mask goes on THIS
    /// view's layer, never on the effect view's own — a
    /// mask set directly on the glass effect view was
    /// ignored on device and the handle rendered as a
    /// plain rectangle (Ann 2026-11-26).
    private let clipView = UIView()
    private let shapeMask = CAShapeLayer()
    /// A hairline tracing the outline: native glass puts
    /// its own edge highlight on a rectangular boundary,
    /// so a custom silhouette draws its own rim. The rim
    /// runs as an OPEN path that stops at the wall: the
    /// wall-side segment is not drawn, so against the
    /// screen edge — above all in dark mode, against the
    /// black bezel — the handle melts into the edge
    /// instead of ending in a bright seam (Ann
    /// 2026-11-26).
    private let rimLayer = CAShapeLayer()
    /// The rim's wall-side segment as its OWN layer:
    /// docked, that side IS the screen edge and draws
    /// nothing (above); floating, the pill's outer edge
    /// is a real edge over the content and needs its line
    /// (Ann 2026-11-27: the segment was simply absent
    /// from the rim's open path in both states, so the
    /// dragged pill was missing the line on that side
    /// too). It cannot just join the rim's path — open
    /// and closed variants differ in segment structure,
    /// and path morphs need matching structures — so it
    /// rides as a two-point path whose endpoints follow
    /// the same flare interpolation, fading out as the
    /// handle docks and in as it leaves the edge.
    private let wallRimLayer = CAShapeLayer()

    /// The pill's width (the frame's width), fed by the
    /// manager like the other values it owns. Every outline
    /// proportion derives from it: the dome radius is half
    /// of it, the root flares run three quarters of it
    /// along the wall.
    var pillWidth: CGFloat = 16 {
        didSet { if pillWidth != oldValue { setNeedsLayout() } }
    }

    /// How far the docked outline's root flares reach along
    /// the wall, above and below the body. The frame always
    /// reserves this much room at both ends; the flares
    /// grow into it as the handle docks.
    static func flareLength(forPillWidth width: CGFloat) -> CGFloat { width * 0.75 }
    private var flareLength: CGFloat { Self.flareLength(forPillWidth: pillWidth) }

    /// The handle's material: the expanded dock's recipe,
    /// exactly (Ann 2026-11-26) — where the dock uses liquid
    /// glass it is plain .regular with NO tint; a black 0.3
    /// tint borrowed from the grid ribbon made the handle
    /// visibly darker than the dock and not like glass at
    /// all. The frosted blur below is only the pre-glass
    /// fallback.
    private func applyMaterial() {
        if #available(iOS 26.0, *), useLiquidGlass {
            blurView.effect = UIGlassEffect(style: .regular)
            tintView.backgroundColor = .clear
        } else {
            blurView.effect = UIBlurEffect(style: .systemUltraThinMaterialLight)
            tintView.backgroundColor = UIColor.white.withAlphaComponent(0.35)
        }
    }
    /// The handle's outline: ONE closed path of fixed
    /// structure (M C C L C C Z, cubics only, so any two
    /// states interpolate cleanly under CABasicAnimation).
    /// A pill body whose wall-side corners, when docked,
    /// grow concave root flares that run along the screen
    /// edge and melt the body into the wall — the pill and
    /// the flares are a single outline, drawn in one go,
    /// so there is no seam to see (the Weizhu handle's
    /// recipe, in the proportions Ann picked 2026-11-26:
    /// our pill, plus the flares). `flare` is the growth
    /// amount: 0 is the plain pill (while dragging), 1 the
    /// docked silhouette. The dome's inner half is the
    /// same in both states, so the morph reads as the
    /// roots growing out of the pill, not the whole shape
    /// swimming. Built for a right-hand dock; every x is
    /// mirrored for the left. `closed` adds the wall-side
    /// closing segment; the rim passes false so its stroke
    /// stops where the flares meet the wall.
    private func outlinePath(flare t: CGFloat, closed: Bool = true) -> CGPath {
        let w = bounds.width, h = bounds.height
        let r = pillWidth / 2
        let bodyTop = flareLength
        let bodyBottom = h - flareLength
        let k: CGFloat = 0.5523 // quarter-circle cubic factor
        func mx(_ x: CGFloat) -> CGFloat { isOnRightSide ? x : w - x }
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        let path = CGMutablePath()
        // Wall side, top: the flare's tip on the wall (the
        // plain pill starts lower, where its right edge
        // meets the dome).
        path.move(to: CGPoint(x: mx(w), y: lerp(bodyTop + r, 0)))
        // The root flare (docked) / the dome's wall quarter
        // (pill): one curve into the dome's apex either way.
        path.addCurve(to: CGPoint(x: mx(w / 2), y: bodyTop),
                      control1: CGPoint(x: mx(w), y: lerp(bodyTop + r - k * r, bodyTop * 0.45)),
                      control2: CGPoint(x: mx(lerp(w / 2 + k * r, w / 2 + r * 0.4)), y: bodyTop))
        // The dome's inner quarter — identical in both
        // states, the morph's anchor.
        path.addCurve(to: CGPoint(x: mx(0), y: bodyTop + r),
                      control1: CGPoint(x: mx(w / 2 - k * r), y: bodyTop),
                      control2: CGPoint(x: mx(0), y: bodyTop + r - k * r))
        path.addLine(to: CGPoint(x: mx(0), y: bodyBottom - r))
        path.addCurve(to: CGPoint(x: mx(w / 2), y: bodyBottom),
                      control1: CGPoint(x: mx(0), y: bodyBottom - r + k * r),
                      control2: CGPoint(x: mx(w / 2 - k * r), y: bodyBottom))
        // The bottom flare, mirroring the top.
        path.addCurve(to: CGPoint(x: mx(w), y: lerp(bodyBottom - r, h)),
                      control1: CGPoint(x: mx(lerp(w / 2 + k * r, w / 2 + r * 0.4)), y: bodyBottom),
                      control2: CGPoint(x: mx(w), y: lerp(bodyBottom - r + k * r, h - bodyTop * 0.45)))
        // The wall itself closes the outline (the rim's
        // open path ends here, at the wall).
        if closed {
            path.closeSubpath()
        }
        return path
    }

    /// The rim's wall-side segment at a given flare: the
    /// straight line between the outline's two wall
    /// points — the flare tips when docked, the pill's
    /// straight outer edge when floating.
    private func wallSegmentPath(flare t: CGFloat) -> CGPath {
        let w = bounds.width, h = bounds.height
        let r = pillWidth / 2
        let bodyTop = flareLength
        let bodyBottom = h - flareLength
        func mx(_ x: CGFloat) -> CGFloat { isOnRightSide ? x : w - x }
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: mx(w), y: lerp(bodyTop + r, 0)))
        path.addLine(to: CGPoint(x: mx(w), y: lerp(bodyBottom - r, h)))
        return path
    }

    /// Morph the outline (mask, rim and shadow together)
    /// between the pill and the docked silhouette.
    private func animateOutline(toDocked docked: Bool, duration: TimeInterval) {
        guard bounds.width > 0 else { return }
        let target = outlinePath(flare: docked ? 1 : 0)
        let rimTarget = outlinePath(flare: docked ? 1 : 0, closed: false)
        func morph(_ layer: CALayer, _ keyPath: String, from: CGPath?, to: CGPath, apply: (CGPath) -> Void) {
            let anim = CABasicAnimation(keyPath: keyPath)
            anim.fromValue = from
            anim.toValue = to
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            apply(to)
            layer.add(anim, forKey: "outlineMorph")
        }
        morph(shapeMask, "path", from: (shapeMask.presentation() as? CAShapeLayer)?.path ?? shapeMask.path, to: target) { shapeMask.path = $0 }
        morph(rimLayer, "path", from: (rimLayer.presentation() as? CAShapeLayer)?.path ?? rimLayer.path, to: rimTarget) { rimLayer.path = $0 }
        morph(layer, "shadowPath", from: layer.presentation()?.shadowPath ?? layer.shadowPath, to: target) { layer.shadowPath = $0 }
        // The wall segment rides the same morph: its
        // endpoints follow the flare, and it fades out as
        // the handle docks (its line becomes the wall)
        // and in as it leaves the edge.
        morph(wallRimLayer, "path", from: (wallRimLayer.presentation() as? CAShapeLayer)?.path ?? wallRimLayer.path, to: wallSegmentPath(flare: docked ? 1 : 0)) { wallRimLayer.path = $0 }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = wallRimLayer.presentation()?.opacity ?? wallRimLayer.opacity
        fade.toValue = docked ? 0 : 1
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        wallRimLayer.opacity = docked ? 0 : 1
        wallRimLayer.add(fade, forKey: "outlineMorph")
    }

    /// The grip: two short segments in a column, breathing
    /// together inside this container (Ann 2026-11-25) — the
    /// old orb glyph's two rows, its columns merged by the
    /// squash.
    private let gripView = UIView()
    private let gripTopSegment = UIView()
    private let gripBottomSegment = UIView()
    private var idleTimer: Timer?
    private var dragStartCenter: CGPoint = .zero
    private var dragMode: Int = 0 // 0 undecided, 2 move, 3 pull-to-open, 4 spent (the pull opened its form)
    /// Whether this drag has already told the manager
    /// it is leaning inward (the pull's peek is on
    /// stage): a drag that then becomes a move, or
    /// ends undecided, must tell it to take the peek
    /// back.
    private var pullPeekSent = false
    /// The quick-switch twin of the peek flag: this
    /// drag has told the manager it is leaning inward
    /// (the pre-pull veil is on stage) and has not
    /// locked yet.
    private var dragPrePullSent = false
    /// How far in (pt) a pull must reach to open, fed
    /// by the manager like the drag margin: this view
    /// predates the multitask availability boundary.
    var pullOpenTravel: CGFloat = 48
    /// The two-stage pull's second line: how far in the
    /// same drag must reach AFTER the open committed for
    /// The travel a converted drag (pull turned move)
    /// had already spent when it changed its mind: the
    /// move math runs on the travel past this point, so
    /// the handle does not jump by the spent amount.
    private var dragBase: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 1)

        applyMaterial()
        blurView.contentView.addSubview(tintView)
        for segment in [gripTopSegment, gripBottomSegment] {
            segment.backgroundColor = UIColor.black.withAlphaComponent(0.4)
            segment.layer.cornerRadius = 2.5
            gripView.addSubview(segment)
        }
        blurView.contentView.addSubview(gripView)
        clipView.addSubview(blurView)
        clipView.layer.mask = shapeMask
        rimLayer.fillColor = UIColor.clear.cgColor
        rimLayer.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        rimLayer.lineWidth = 1
        clipView.layer.addSublayer(rimLayer)
        wallRimLayer.fillColor = UIColor.clear.cgColor
        wallRimLayer.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        wallRimLayer.lineWidth = 1
        wallRimLayer.opacity = 0
        clipView.layer.addSublayer(wallRimLayer)
        addSubview(clipView)

        // One pan drives everything the handle does with
        // a moving finger: a plain drag moves the handle,
        // and with side-swipe quick switch on (Ann
        // 2026-11-30), the pan's direction lock can make
        // the same drag a quick-switch pull instead. The
        // long-press summon this replaces was hers to
        // cancel — she found press-and-hold unfluent next
        // to one unbroken slide. The tap waits for the
        // pan to fail, which a quick tap does at
        // touch-up, so taps stay instant.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.require(toFail: pan)
        addGestureRecognizer(tap)

        // Suspension strips layer animations: rebuild the
        // grip pulse when the app becomes active again. Off
        // screen this changes nothing visible; fadeIn rebuilds
        // it on appearance anyway.
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)

        alpha = 0.85
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appDidBecomeActive() {
        applyGripStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        clipView.frame = bounds
        blurView.frame = bounds
        // Keep the outline on the current bounds in the
        // current state; state CHANGES morph it through
        // animateOutline instead of snapping it here.
        shapeMask.frame = bounds
        rimLayer.frame = bounds
        wallRimLayer.frame = bounds
        if shapeMask.animation(forKey: "outlineMorph") == nil {
            let outline = outlinePath(flare: isFloating ? 0 : 1)
            shapeMask.path = outline
            rimLayer.path = outlinePath(flare: isFloating ? 0 : 1, closed: false)
            wallRimLayer.path = wallSegmentPath(flare: isFloating ? 0 : 1)
            wallRimLayer.opacity = isFloating ? 1 : 0
            layer.shadowPath = outline
        }
        tintView.frame = bounds
        // The segments keep the old orb glyph's proportions
        // (device feedback, Ann 2026-11-25: the first cut —
        // 38pt span, 8pt gap, 5pt wide — read as two unrelated
        // dashes, not as the glyph). The glyph spanned 0.375
        // of the orb's height, its cells took 0.44 of that
        // span each with a 0.12 gap between them; squashed, a
        // cell keeps its height and shrinks to a slim
        // 3.5pt-wide segment (scaled with the dock size),
        // ends fully rounded.
        let glyphSpan = bounds.height * 0.375
        let cellHeight = glyphSpan * 0.44
        let cellGap = glyphSpan * 0.12
        let segmentWidth = min(max(3.5 * bounds.height / 90, 2.5), 5)
        gripView.frame = CGRect(x: (bounds.width - segmentWidth) / 2, y: (bounds.height - glyphSpan) / 2, width: segmentWidth, height: glyphSpan)
        gripTopSegment.frame = CGRect(x: 0, y: 0, width: segmentWidth, height: cellHeight)
        gripBottomSegment.frame = CGRect(x: 0, y: cellHeight + cellGap, width: segmentWidth, height: cellHeight)
        gripTopSegment.layer.cornerRadius = segmentWidth / 2
        gripBottomSegment.layer.cornerRadius = segmentWidth / 2
    }

    /// Fade in to full resting strength (Ann 2026-12-05:
    /// the appearance fades — the instant swap was tried
    /// in 336 the same morning and she asked for the fade
    /// back; only the handle's disappearance is instant).
    func fadeIn() {
        applyGripStyle()
        // A fresh appearance is docked by definition: never
        // come back wearing the floating corners.
        isFloating = false
        shapeMask.removeAnimation(forKey: "outlineMorph")
        rimLayer.removeAnimation(forKey: "outlineMorph")
        wallRimLayer.removeAnimation(forKey: "outlineMorph")
        layer.removeAnimation(forKey: "outlineMorph")
        setNeedsLayout()
        alpha = 0
        UIView.animate(withDuration: 0.25) { self.alpha = 0.85 }
        restartIdleTimer()
    }

    /// The grip is a breathing light (Ann 2026-11-25): the
    /// shared breathing-light color, on the same
    /// layer-committed CABasicAnimation Weizhu's orb line
    /// uses. Re-read every time the handle appears, so a
    /// color picked in Settings applies the next time the
    /// dock hides.
    /// Re-read the breathing-light color NOW (Ann
    /// 2026-11-27): the manager calls this from its
    /// defaults-change observer, so a color picked in
    /// Settings shows on the resting handle immediately —
    /// no expand/collapse cycle to refresh it.
    func refreshGripColor() {
        applyGripStyle()
    }

    private func applyGripStyle() {
        // The color lands on the two segments; the pulse itself
        // sits on their container, so both segments breathe as
        // one squashed glyph.
        let gripColor = LCBreathingLightColor.current.uiColor
            ?? UIColor.black.withAlphaComponent(0.4)
        gripTopSegment.backgroundColor = gripColor
        gripBottomSegment.backgroundColor = gripColor
        gripView.layer.removeAnimation(forKey: "breathing")
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.38
        pulse.toValue = 1.0
        pulse.duration = 1.15
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        gripView.layer.add(pulse, forKey: "breathing")
    }

    // MARK: Idle dim (bright under the finger, dim when left alone)

    private func restartIdleTimer() {
        idleTimer?.invalidate()
        // Idle fade (Ann 2026-11-25): 5 seconds untouched, then
        // down to 0.45 — opacity +10 over the old 3s / 0.35.
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            guard let self else { return }
            UIView.animate(withDuration: 0.6) { self.alpha = 0.45 }
        }
    }

    private func brighten() {
        idleTimer?.invalidate()
        UIView.animate(withDuration: 0.15) { self.alpha = 1 }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        brighten()
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        restartIdleTimer()
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        restartIdleTimer()
        super.touchesCancelled(touches, with: event)
    }

    // MARK: Gestures

    @objc private func handleTap() {
        onExpand?()
    }

    /// The pan (Ann 2026-11-25, later; arbitration
    /// 2026-11-30): a move drag follows the finger in
    /// every direction, inside the same vertical bounds
    /// the dock itself is clamped to — where it can be
    /// dragged is exactly where it can land, so the sync
    /// after the drop never shifts it. On release it
    /// snaps magnetically to the nearest screen edge, and
    /// only the landed snap is reported. An inward drag
    /// is a pull-to-open instead (mode 3): it reports its
    /// travel to the manager, whose stage answers as the
    /// pull deepens, and reaching the full travel opens
    /// the handle's form on the spot — the pull selects
    /// nothing, and the rest of that drag is spent.
    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: superview)
        let inward = isOnRightSide ? -translation.x : translation.x
        let vertical = abs(translation.y)
        switch gesture.state {
        case .began:
            dragStartCenter = center
            dragBase = .zero
            dragMode = 0
            pullPeekSent = false
            dragPrePullSent = false
        case .changed:
            if dragMode == 0, sideSwipeEnabled {
                // The quick-switch pull (Ann 2026-11-30,
                // revived 2026-12-05): the same direction
                // lock, reported to the switcher instead
                // of the pull-to-open. Before the lock,
                // an inward lean is already answered
                // (the pre-pull veil): the finger is
                // never moving over a dead stage.
                if inward > 0 {
                    dragPrePullSent = true
                    onQuickSwitch?(.prePull, translation, .zero)
                }
                if inward >= 6, inward > vertical {
                    dragMode = 3
                    dragPrePullSent = false
                    onQuickSwitch?(.began, translation, .zero)
                } else if vertical >= 8, vertical > inward * 1.2 {
                    if dragPrePullSent {
                        dragPrePullSent = false
                        onQuickSwitch?(.prePullCancel, translation, .zero)
                    }
                    beginMoveDrag()
                }
            }
            if dragMode == 0, !sideSwipeEnabled {
                // The direction lock (Ann 2026-11-30,
                // Weizhu's FMBeadPanIntent thresholds,
                // which she asked to mirror): the drag's
                // first clear direction decides what the
                // drag IS — inward starts a pull, vertical
                // (or outward) starts a move — and it
                // stays that thing. A merely diagonal
                // start is neither yet and keeps waiting.
                // Before the lock, an inward lean is
                // already answered (the pull's peek): the
                // finger is never moving over a dead stage.
                // One refinement of hers the same day: once
                // the lean is on stage, the vertical bar is
                // the decisive one a locked pull uses, not
                // the quick one — a slow pull arcs, and the
                // quick bar stole it before it could lock.
                if inward > 0 {
                    pullPeekSent = true
                    onPullOpen?(.changed, inward)
                }
                if inward >= 6, inward > vertical {
                    dragMode = 3
                    pullPeekSent = false
                    onPullOpen?(.began, inward)
                } else if pullPeekSent, inward >= 24 {
                    // Halfway in with the stage answering,
                    // the drag is a pull whatever its arc:
                    // lock it, so the full travel can commit
                    // (a locked pull converts back only
                    // below this same depth — see mode 3).
                    dragMode = 3
                    pullPeekSent = false
                    onPullOpen?(.began, inward)
                } else if !pullPeekSent, vertical >= 8, vertical > inward * 1.2 {
                    beginMoveDrag()
                } else if pullPeekSent, vertical > 38, vertical > inward * 1.4 {
                    pullPeekSent = false
                    onPullOpen?(.cancelled, inward)
                    beginMoveDrag()
                } else if inward <= -8, abs(translation.x) > vertical {
                    beginMoveDrag()
                }
            }
            if dragMode == 3, sideSwipeEnabled {
                // No conversion to a move once the
                // switcher has begun (Ann 2026-12-15):
                // while the ribbon is still sliding
                // out, vertical travel neither selects
                // nor drags the handle away. Moving
                // the handle starts with a clean
                // vertical drag, before any pull locks.
                onQuickSwitch?(.changed, translation, .zero)
            }
            if dragMode == 3, !sideSwipeEnabled {
                // A pull that turns into a big vertical
                // slide while still shallow becomes a move
                // after all (Weizhu converts the same
                // way): the pull is cancelled and this
                // same drag takes the handle over from
                // where it stands — the spent travel
                // becomes the move's base, so the handle
                // does not jump. Deeper in, the pull is
                // committed to opening.
                if inward < 24, vertical > 38, vertical > inward * 1.4 {
                    onPullOpen?(.cancelled, inward)
                    dragBase = translation
                    dragStartCenter = center
                    beginMoveDrag()
                } else {
                    onPullOpen?(.changed, inward)
                    if inward >= pullOpenTravel {
                        // Opened: the rest of this drag is
                        // spent (mode 4) — it neither moves
                        // the handle nor selects anything.
                        dragMode = 4
                        onPullOpen?(.ended, inward)
                    }
                }
            }
            if dragMode == 2, let superview {
                let move = CGPoint(x: translation.x - dragBase.x, y: translation.y - dragBase.y)
                let margin = dragVerticalMargin
                // The clamp is on the BODY: the frame's
                // center is the body's center, but the frame
                // is taller than the body by the two flare
                // spaces at its ends.
                let bodyHeight = bounds.height - 2 * flareLength
                let minY = superview.safeAreaInsets.top + margin + bodyHeight / 2
                let maxY = superview.bounds.height - superview.safeAreaInsets.bottom - margin - bodyHeight / 2
                center = CGPoint(
                    x: min(max(dragStartCenter.x + move.x, bounds.width / 2), superview.bounds.width - bounds.width / 2),
                    y: min(max(dragStartCenter.y + move.y, minY), maxY)
                )
            }
        case .ended, .cancelled, .failed:
            if dragMode == 3, sideSwipeEnabled {
                // The switcher commits at the release,
                // not at a travel line: the manager
                // decides from the final travel and the
                // flick's velocity.
                onQuickSwitch?(gesture.state == .ended ? .ended : .cancelled,
                               translation, gesture.velocity(in: superview))
            } else if dragMode == 3 {
                // Released short of the full travel: the
                // peek retracts, nothing opens.
                onPullOpen?(.cancelled, inward)
            } else if dragMode == 2 {
                snapToNearestEdge(gesture)
            } else if dragPrePullSent {
                // The drag died still undecided, leaning
                // inward: the pre-veil goes back.
                dragPrePullSent = false
                onQuickSwitch?(.prePullCancel, translation, .zero)
            } else if pullPeekSent {
                // The drag died still undecided, leaning
                // inward: the peek goes back.
                pullPeekSent = false
                onPullOpen?(.cancelled, inward)
            }
            restartIdleTimer()
        default:
            break
        }
    }

    private func beginMoveDrag() {
        dragMode = 2
        isFloating = true
        // Leaving the edge: the root flares melt
        // back into the pill.
        animateOutline(toDocked: false, duration: 0.2)
    }

    /// The magnetic snap (Ann 2026-11-25: clean and crisp,
    /// Weizhu's orb snap as the reference — its 0.34s and
    /// release-velocity feed, damping taken firmer than its
    /// 0.78): the handle flies to its edge and the hidden
    /// dock is planted there only once it has landed.
    private func snapToNearestEdge(_ gesture: UIPanGestureRecognizer) {
        guard let superview else { isFloating = false; return }
        let toRight = center.x > superview.bounds.width / 2
        isOnRightSide = toRight
        // The flares grow as the handle flies home: the
        // outline morph runs the same 0.34s as the snap, so
        // the roots reach the wall exactly when the handle
        // lands (Ann 2026-11-26: the corners appear WITH
        // the animation, grown out of the pill itself).
        animateOutline(toDocked: true, duration: 0.34)
        let targetX = toRight ? superview.bounds.width - bounds.width / 2 : bounds.width / 2
        let distance = targetX - center.x
        let velocityX = gesture.velocity(in: superview).x
        let springVelocity = distance != 0 ? min(max(velocityX / distance, -3), 3) : 0
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: springVelocity, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.center.x = targetX
        } completion: { finished in
            // A new drag interrupting the snap owns the
            // handle now; only a landed snap reports.
            guard finished else { return }
            // Landed: flush against the edge; report.
            self.isFloating = false
            self.onMoveEnd?(self.center.y, toRight)
        }
    }
}

// MARK: - Handle quick switcher ribbon

/// The handle's quick switcher ribbon (Ann 2026-11-30):
/// the running apps' icons on a shallow arc at the
/// screen edge, pulled out of the hidden dock's
/// handle by an inward swipe. Modelled on the macOS
/// Dock's magnification: the icon at the centre is
/// the largest, its two neighbours are smaller and
/// translucent, anything further has faded out
/// entirely — only three stops are ever really
/// visible. The arc is SHALLOW (the centre stop sits
/// about 12pt further in from the edge than the
/// ends): her first sketch's deep arc was cut back
/// to the Dock's gentle wave at her word. A lens in
/// Weizhu's single-column construction lies over the
/// centre stop, with the highlighted app's name in a
/// chip beside it. The lens and the chip stay at the
/// centre while the icons travel through them: the
/// finger's drag scrolls the ribbon, it does not
/// drag the lens. Pure display: this view takes no
/// touches; the handle's pan recognizer drives it
/// through the manager, which feeds it every value
/// it needs (icon size, side, centre).
private final class LCDockQuickSwitchView: UIView {
    struct Item {
        let name: String
        var icon: UIImage?
    }

    var items: [Item] = [] {
        didSet { rebuildItemViews() }
    }
    /// The dock's icon size, fed by the manager.
    var iconSize: CGFloat = 54
    var isOnRightSide = true
    /// The column's centre Y in this view's
    /// coordinates, fed by the manager (near the
    /// handle's centre, clamped there so the whole
    /// column always fits on screen).
    var centerY: CGFloat = 0

    /// The glass block's frame — the rect a switched-to
    /// window grows out of, in the same coordinates the
    /// manager's parent uses (this view fills it).
    var highlightRect: CGRect { glassBlock.frame }

    private let glassBlock = UIView()
    private let glassRim = CAGradientLayer()
    private let glassRimRing = CAShapeLayer()
    private var glassBlockSize: CGFloat = 0
    private let nameChip = UIView()
    private let nameLabel = UILabel()
    private var itemViews: [UIView] = []
    private var lastNamedIndex = -1

    /// The current scroll position, in stop units: the
    /// fractional index under the glass.
    private(set) var position: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The lens is Weizhu's construction, verbatim
        // in spirit (Ann 2026-11-30, after two builds
        // of system glass read wrong on her device —
        // an effect view over the dimmed stage samples
        // mostly darkness and comes out flat): no
        // effect view at all, just a translucent white
        // fill, a gradient bright rim and a soft
        // shadow. That is what makes it read as a
        // liquid-glass magnifier on any backdrop, on
        // any system version.
        glassBlock.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.16)
                : UIColor.white.withAlphaComponent(0.26)
        }
        glassBlock.layer.shadowColor = UIColor.black.cgColor
        glassBlock.layer.shadowOpacity = 0.18
        glassBlock.layer.shadowRadius = 8
        glassBlock.layer.shadowOffset = CGSize(width: 0, height: 2)
        glassRim.colors = [UIColor.white.withAlphaComponent(0.9).cgColor,
                           UIColor.white.withAlphaComponent(0.2).cgColor]
        glassRim.startPoint = CGPoint(x: 0.5, y: 0)
        glassRim.endPoint = CGPoint(x: 0.5, y: 1)
        glassRimRing.fillColor = UIColor.clear.cgColor
        glassRimRing.strokeColor = UIColor.black.cgColor
        glassRimRing.lineWidth = 0.9
        glassRim.mask = glassRimRing
        glassBlock.layer.addSublayer(glassRim)
        addSubview(glassBlock)
        nameChip.backgroundColor = UIColor(white: 0, alpha: 0.45)
        nameChip.layer.cornerRadius = 8
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .white
        nameChip.addSubview(nameLabel)
        addSubview(nameChip)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func rebuildItemViews() {
        itemViews.forEach { $0.removeFromSuperview() }
        itemViews = items.map { _ in
            let container = UIView()
            // The dock icons' own shadow.
            container.layer.shadowColor = UIColor.black.cgColor
            container.layer.shadowOpacity = 0.3
            container.layer.shadowRadius = 4
            container.layer.shadowOffset = CGSize(width: 0, height: 3)
            let imageView = UIImageView()
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.backgroundColor = UIColor.gray.withAlphaComponent(0.3)
            container.addSubview(imageView)
            addSubview(container)
            return container
        }
        // The lens lies OVER the icons, like a
        // magnifier over what it magnifies (Ann
        // 2026-11-30 — the under-icon pad of the
        // second build was not the lens she meant).
        // Only the name chip rides above it.
        bringSubviewToFront(glassBlock)
        bringSubviewToFront(nameChip)
        lastNamedIndex = -1
    }

    /// The summon's progress, driven by the finger's
    /// inward pull (Ann 2026-11-30: the reveal follows
    /// the finger, no timed animation may fight it):
    /// the ribbon fades and slides out of the edge as
    /// the pull grows, and the glass lens pops from
    /// 0.7 to full size across the same travel — the
    /// spring pop Weizhu's lens does on appearance,
    /// tied to the finger instead of a clock.
    private(set) var revealProgress: CGFloat = 0

    func setReveal(_ progress: CGFloat) {
        revealProgress = progress
        alpha = progress
        let tuck: CGFloat = 30 * (1 - progress)
        transform = CGAffineTransform(translationX: isOnRightSide ? tuck : -tuck, y: 0)
        let pop = 0.7 + 0.3 * progress
        glassBlock.transform = CGAffineTransform(scaleX: pop, y: pop)
    }

    /// The home routes' fade (Ann 2026-12-06): as the
    /// drag pushes past an arm line, the whole column —
    /// icons, lens and name chip — fades toward gone.
    /// layoutItems applies it on every pass, so it can
    /// ride the finger in both directions.
    private var homeFade: CGFloat = 0

    func setHomeFade(_ fade: CGFloat) {
        homeFade = min(max(fade, 0), 1)
        layoutItems(position: position)
    }

    func setIcon(_ icon: UIImage?, at index: Int) {
        guard items.indices.contains(index) else { return }
        items[index].icon = icon
        layoutItems(position: position)
    }

    /// The slot pitch: the design pitch (0.92 of the icon
    /// size), compressed when the whole column would not
    /// otherwise fit — every stop shows now (Ann
    /// 2026-12-05: no count limit), so a long column packs
    /// tighter instead of running off the screen. The
    /// manager gears the finger by this same pitch.
    var slotPitch: CGFloat {
        let count = max(items.count, 1)
        return min(iconSize * 0.92, (bounds.height - 48) / CGFloat(count))
    }

    /// The icon size the current pitch leaves room for:
    /// when the column compresses, the icons shrink with
    /// it, keeping the design's overlap ratio.
    private var fittedIconSize: CGFloat {
        min(iconSize, slotPitch / 0.92)
    }

    /// Lay out every stop for a scroll position. The
    /// icons are FIXED in their slots now (Ann
    /// 2026-12-05): what travels is the glass, and the
    /// swell wave and the arc's inward push are smooth
    /// functions of the distance from the glass's
    /// position, so the wave follows the finger over a
    /// still column.
    func layoutItems(position newPosition: Double) {
        position = newPosition
        // The stops sit close enough to overlap: the
        // magnified centre covers its neighbours'
        // edges, like a stack of cards (Ann 2026-11-30
        // — she saw the spacing both ways and picked
        // the stack).
        let pitch = slotPitch
        let baseIcon = fittedIconSize
        let maxIcon = baseIcon * 1.35
        // The column's resting centre, set so the
        // centre stop's icon centre lands 88pt off
        // the edge (this 76 plus the arc's 12pt push
        // at the centre): a thumb that has pulled the
        // ribbon out rests some 50pt in, and the
        // selected icon must sit past it, inside the
        // screen, not under it (Ann 2026-11-30 — the
        // other half of her A+B fix; the first half
        // is the centre's 30pt rise in the manager).
        let restCenterX = isOnRightSide
            ? bounds.width - 76
            : 76
        // The column's middle stop: each icon's slot is
        // measured from here and never moves.
        let centerIndex = Double(itemViews.count - 1) / 2
        for (index, container) in itemViews.enumerated() {
            let d = Double(index) - newPosition
            let scale = 0.72 + 0.63 * exp(-(d * d) / 0.98)
            let inward = 12 * exp(-(d * d) / 1.62)
            let size = baseIcon * CGFloat(scale)
            container.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            container.center = CGPoint(
                x: isOnRightSide ? restCenterX - CGFloat(inward) : restCenterX + CGFloat(inward),
                y: centerY + CGFloat(Double(index) - centerIndex) * pitch)
            // Every stop shows, always (Ann 2026-12-05:
            // the two-stop fade and the hiding beyond
            // it are gone) — modulo the home routes'
            // fade, which takes the whole column at once.
            container.alpha = 1 - homeFade
            container.isHidden = false
            // Overlapping stops stack by closeness:
            // the nearer the centre, the higher the
            // card.
            container.layer.zPosition = -CGFloat(abs(d))
            if let imageView = container.subviews.first as? UIImageView {
                imageView.frame = container.bounds
                imageView.layer.cornerRadius = size * 0.2667
                imageView.image = items[index].icon
            }
        }
        // The lens pads the stop under it: the biggest
        // icon plus a margin all round, at the arc's
        // deepest point. Its corner is the icon's own
        // (0.2667 of size, the ratio every icon here
        // is cut with): the lens is the selected
        // icon's outline, scaled up (Ann 2026-11-30 —
        // Weizhu's rounder lens corner was borrowed
        // from a rectangular panel and never matched
        // an icon). The rim ring is re-cut only when
        // the size changes.
        // The lens itself travels now (Ann 2026-12-05):
        // it sits over the slot at the current position,
        // gliding between slots as the finger slides.
        let blockSize = maxIcon + 16
        glassBlock.bounds = CGRect(x: 0, y: 0, width: blockSize, height: blockSize)
        glassBlock.center = CGPoint(
            x: isOnRightSide ? restCenterX - 12 : restCenterX + 12,
            y: centerY + CGFloat(newPosition - centerIndex) * pitch)
        glassBlock.alpha = 1 - homeFade
        nameChip.alpha = 1 - homeFade
        let radius = blockSize * 0.2667
        glassBlock.layer.cornerRadius = radius
        glassBlock.layer.cornerCurve = .continuous
        if glassBlockSize != blockSize {
            glassBlockSize = blockSize
            glassRim.frame = glassBlock.bounds
            glassRimRing.frame = glassBlock.bounds
            glassRimRing.path = UIBezierPath(
                roundedRect: glassBlock.bounds.insetBy(dx: 0.45, dy: 0.45),
                cornerRadius: max(radius - 0.45, 0)).cgPath
        }
        // The name follows the nearest stop, changing
        // only when the highlight steps.
        let nearest = Int(newPosition.rounded())
        if nearest != lastNamedIndex, items.indices.contains(nearest) {
            lastNamedIndex = nearest
            nameLabel.text = items[nearest].name
            nameLabel.sizeToFit()
            let chipWidth = nameLabel.bounds.width + 16
            let chipHeight: CGFloat = 26
            nameChip.bounds = CGRect(x: 0, y: 0, width: chipWidth, height: chipHeight)
            nameChip.center = CGPoint(
                x: isOnRightSide
                    ? glassBlock.frame.minX - 10 - chipWidth / 2
                    : glassBlock.frame.maxX + 10 + chipWidth / 2,
                y: glassBlock.center.y)
            nameLabel.center = CGPoint(x: chipWidth / 2, y: chipHeight / 2)
        }
    }
}
