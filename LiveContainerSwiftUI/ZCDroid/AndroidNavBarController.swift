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
    /// Folded away by the bar's hide key (2.0.0.39): the
    /// bar is gone, a small expand key floats at the
    /// bottom edge, and the guest's bottom inset is
    /// zero. The window code reads the same key for the
    /// inset, so the two never disagree.
    static let collapsedKey = "zc.zcdroid.navBar.collapsed"
    /// The running app hid its system bars (core
    /// 1.0.34 reports it in bar-colors.json): the
    /// host's bar goes away entirely and the guest's
    /// bottom inset is zero, so fullscreen content
    /// spreads to the bottom edge (2.0.0.55). The
    /// window code reads the same keys for the
    /// insets, so chrome and insets never disagree.
    static let appHiddenKey = "zc.zcdroid.navBar.appHidden"
    /// The running app hid its status bar: the top
    /// backing goes away and the guest's top inset
    /// is zero (2.0.0.55).
    static let appStatusHiddenKey = "zc.zcdroid.navBar.appStatusHidden"

    static var isEnabled: Bool {
        (LCUtils.appGroupUserDefault.object(forKey: key) as? Bool) ?? true
    }

    static var isCollapsed: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: collapsedKey)
    }

    static func setCollapsed(_ collapsed: Bool) {
        LCUtils.appGroupUserDefault.set(collapsed, forKey: collapsedKey)
    }

    static var isAppHidden: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: appHiddenKey)
    }

    static var isAppStatusHidden: Bool {
        LCUtils.appGroupUserDefault.bool(forKey: appStatusHiddenKey)
    }

    static func setAppHidden(nav: Bool, status: Bool) {
        LCUtils.appGroupUserDefault.set(nav, forKey: appHiddenKey)
        LCUtils.appGroupUserDefault.set(status, forKey: appStatusHiddenKey)
    }
}

/// The bar's measurements, shared with the window code's
/// inset: the keys' strip is 42pt and the bar stands
/// 52pt tall at the screen's bottom (2.0.0.38: a touch
/// smaller than the 48+12 it shipped as, glyphs scaled
/// with the strip).
enum AndroidNavBarMetrics {
    /// The keys' strip height. When the bar's bottom edge
    /// is the screen's, the bar adds `bottomPadding`
    /// under the keys — enough to clear the Home
    /// indicator without floating the keys a whole safe
    /// area up (2.0.0.35: it grew by the full bottom
    /// safe area before, and the keys sat too high). The
    /// guest's bottom inset is keysHeight + bottomPadding
    /// there, matching the bar it can see.
    static let keysHeight: CGFloat = 42
    /// The room under the keys at the screen's bottom.
    static let bottomPadding: CGFloat = 10
    /// The window bar's height when it sits at a floating
    /// window's bottom (LCMultitaskBottomWindowBar): the
    /// nav bar rests on top of it instead of covering it.
    static let windowBarHeight: CGFloat = 44
    /// The window's resize grab square, which keeps its
    /// touches through the bar's strip.
    static let resizeCorner: CGFloat = 68
    /// The hide key's width at the bar's right end
    /// (2.0.0.39), the keyboard-collapse key of the bar:
    /// the three keys share what is left of the width.
    static let collapseKeyWidth: CGFloat = 48
    /// The expand key that stands in for the folded bar
    /// (2.0.0.39): a small capsule floating at the
    /// window's bottom-right, over content that now runs
    /// to the bottom.
    static let expandKeySize = CGSize(width: 48, height: 30)
    /// Its inset from the bar frame's right and bottom
    /// edges.
    static let expandKeyInset: CGFloat = 8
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
    /// The app's edge colors (2.0.0.36): the core
    /// reports them — the window colors the app declared
    /// and the edges sampled from its own rendered frame
    /// — and the bar and the strip behind the status bar
    /// wear them, so the chrome reads as part of the app
    /// instead of a gray bar under a black status strip.
    /// A host-side snapshot of the guest's remote scene
    /// stays as the fallback for a core too old to
    /// report: sampled a few times a second, not per
    /// frame, from the content rows just inside the
    /// chrome (2.0.0.35 sampled the inset band itself at
    /// the top and the bar's own rows at the bottom, and
    /// a remote scene's snapshot cannot be trusted to
    /// carry the guest's pixels at all).
    private var coreColors: ZCDroidCoreManager.CoreBarColors?
    private var coreColorsModified: Date?
    private var sampledTopColor: UIColor?
    private var sampledBottomColor: UIColor?
    private var lastColorSample: TimeInterval = 0
    private var lastColorLog = ""
    /// Power audit (2.0.0.42): the display link used to
    /// run the whole bar pipeline at full refresh rate
    /// forever — a subview scan, a file stat, two hex
    /// formats and a full recolor of the bar on every
    /// tick, on the desktop too. The link now drops to
    /// a few hertz once nothing has changed for a
    /// stretch, the colors file is statted at most four
    /// times a second (the core writes it at most
    /// twice), and resolved colors are cached until an
    /// input actually changes.
    private var lastCoreColorsStat: TimeInterval = 0
    private var resolvedSignature: String?
    private var resolvedCache: (top: UIColor?, bottom: UIColor?, glyphDark: Bool?)?
    /// The package the colors belong to (2.0.0.45):
    /// the core window is reused across APK switches,
    /// so the window changing is not the signal — the
    /// package launch.json names is. A switch resets
    /// every color input, pins the colors file's
    /// current stamp as the previous app's (ignored
    /// until the core rewrites it), and the chrome
    /// starts from the system color until this app's
    /// own color is read.
    private var colorPackage: String?
    private var launchJSONModified: Date?
    private var lastLaunchStat: TimeInterval = 0
    /// Sampled colors pass a stability gate before
    /// they reach the chrome (2.0.0.45): a candidate
    /// replaces the settled color only after it has
    /// held for half a second, and wobbles within a
    /// few steps of the settled color are ignored, so
    /// scrolling content under the seam can't make
    /// the chrome flicker or step. Declared colors
    /// bypass the gate — the app said them outright.
    /// Top and bottom settle independently.
    private var stableSampledTop: UIColor?
    private var stableSampledBottom: UIColor?
    private var pendingTop: (color: UIColor, since: TimeInterval)?
    private var pendingBottom: (color: UIColor, since: TimeInterval)?
    private var colorEpoch = 0
    private var stableTicks = 0
    private var linkThrottled = false
    private var lastStatusFrame: CGRect = .null
    /// The fold state the bar was last laid out in, so a
    /// toggle re-lays the bar even when its frame holds.
    private var lastCollapsed = false
    /// The app's bar-visibility state as last
    /// applied (2.0.0.55): nav/status hidden by the
    /// app itself, from the core's bar-colors file.
    private var lastAppHidesNav = false
    private var lastAppHidesStatus = false
    private var lastLayoutAppHidesNav = false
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
            // The host writes launch.json at the
            // switch's instant and posts this
            // (2.0.0.47): the immersive colors reset
            // then, not a poll later.
            NotificationCenter.default.addObserver(
                forName: Notification.Name("ZCDroidLaunchPackageDidChange"), object: nil, queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    self?.launchPackageDidChange(note.userInfo?["package"] as? String)
                }
            }
        }
        refreshSurface()
    }

    /// Re-decides the bar from the surface in front now,
    /// and re-asserts the core window's bottom inset for
    /// the switch's current state. Safe to call on every
    /// state change; the display link covers the rest.
    func refreshSurface() {
        wakeDisplayLink()
        refreshCoreInsets()
        updateBar()
    }

    /// Back to full refresh rate: a state change may
    /// move windows, and the bar tracks motion per
    /// frame until things settle again.
    private func wakeDisplayLink() {
        stableTicks = 0
        guard let displayLink else { return }
        if displayLink.isPaused {
            displayLink.isPaused = false
        }
        guard linkThrottled else { return }
        linkThrottled = false
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
    }

    /// Drops the link to a few hertz once the bar's
    /// world has held still (or stayed absent) for a
    /// stretch of ticks. Events and refreshSurface
    /// wake it again; at 4Hz a newly opened core
    /// window still gets its bar within a frame or
    /// two of settling, and the idle link wakes the
    /// main run loop half as often (2.0.0.49).
    /// A hidden bar with no core window for a full
    /// minute pauses the link outright (2.0.0.64
    /// heat audit): the desktop at rest should not
    /// wake the run loop four times a second for a
    /// bar that is not there. Scene activation,
    /// virtual-window changes and refreshSurface
    /// all wake it.
    private func throttleDisplayLinkIfSettled() {
        stableTicks += 1
        guard let displayLink else { return }
        if stableTicks >= 285, !displayLink.isPaused, window?.isHidden != false {
            displayLink.isPaused = true
            return
        }
        guard stableTicks >= 45, !linkThrottled else { return }
        linkThrottled = true
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 2, maximum: 4, preferred: 4)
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
            throttleDisplayLinkIfSettled()
            return
        }
        guard let frame = barFrame(for: target) else {
            noteVerdict("hidden: no frame")
            hideBar()
            throttleDisplayLinkIfSettled()
            return
        }
        let collapsed = AndroidNavBarSetting.isCollapsed
        noteVerdict(collapsed ? "shown (collapsed)" : "shown")
        if target !== targetWindow {
            targetWindow = target
            resetColorState()
            stableTicks = 0
            target.refreshSceneInsets()
        }
        showWindow()
        refreshLaunchPackage()
        refreshCoreColors()
        // The app hid its system bars (core 1.0.34):
        // the host chrome follows — the nav bar goes
        // away entirely (no expand key over fullscreen
        // content), the status backing too, and the
        // guest's insets go to zero so content spreads
        // edge to edge (2.0.0.55). The app shows its
        // bars again on its own tap, as on Android.
        let appHidesNav = coreColors?.navigationBarVisible == false
        let appHidesStatus = coreColors?.statusBarVisible == false
        if appHidesNav != lastAppHidesNav || appHidesStatus != lastAppHidesStatus {
            lastAppHidesNav = appHidesNav
            lastAppHidesStatus = appHidesStatus
            AndroidNavBarSetting.setAppHidden(nav: appHidesNav, status: appHidesStatus)
            LCUtils.zcLog("[ZC] android bars app-hidden nav=\(appHidesNav) status=\(appHidesStatus)")
            target.refreshSceneInsets()
        }
        let statusFrame = appHidesStatus ? CGRect.null : statusBackingFrame(for: target)
        sampleEdgeColorsIfNeeded(from: target, barFrame: frame, statusFrame: statusFrame)
        updateStableSamples()
        var changed = false
        if frame != lastBarFrame || statusFrame != lastStatusFrame || collapsed != lastCollapsed || appHidesNav != lastLayoutAppHidesNav {
            changed = true
            lastBarFrame = frame
            lastStatusFrame = statusFrame
            lastCollapsed = collapsed
            lastLayoutAppHidesNav = appHidesNav
            barController?.layoutBar(frame: frame, cornerRadius: barCornerRadius(for: target, frame: frame),
                                     statusFrame: statusFrame,
                                     statusCornerRadius: statusBackingCornerRadius(for: target, frame: statusFrame),
                                     collapsed: collapsed, navHidden: appHidesNav)
            window?.resizeCornerExclusion = resizeExclusion(for: target, barFrame: frame)
        }
        let signatureBefore = resolvedSignature
        let resolved = resolvedColors()
        if resolvedSignature != signatureBefore {
            changed = true
            barController?.applyColors(top: resolved.top, bottom: resolved.bottom, glyphDark: resolved.glyphDark)
        }
        if window?.isHidden == true {
            window?.isHidden = false
        }
        if changed {
            // Motion detected at the throttled rate
            // restores full rate at once, so a drag
            // that starts from a settled bar still
            // tracks per frame (2.0.0.42).
            wakeDisplayLink()
        } else {
            throttleDisplayLinkIfSettled()
        }
    }

    private func hideBar() {
        // No app on stage: the app-hidden state goes
        // with it, and the window that wore it hears
        // its insets back (2.0.0.55).
        if lastAppHidesNav || lastAppHidesStatus {
            lastAppHidesNav = false
            lastAppHidesStatus = false
            lastLayoutAppHidesNav = false
            AndroidNavBarSetting.setAppHidden(nav: false, status: false)
            targetWindow?.refreshSceneInsets()
        }
        if window?.isHidden == false {
            window?.isHidden = true
        }
        lastBarFrame = .null
        lastStatusFrame = .null
        if targetWindow != nil {
            // The next app to open starts from the
            // system color, even the same one reopened
            // (2.0.0.45).
            colorPackage = nil
            launchJSONModified = nil
            resetColorState()
        }
        targetWindow = nil
    }

    /// Drops every color input and pins the colors
    /// file's current stamp as stale: the file still
    /// holds the previous app's colors until the core
    /// rewrites it for this one, and refreshCoreColors
    /// ignores it until the stamp moves (2.0.0.45).
    private func resetColorState() {
        coreColors = nil
        sampledTopColor = nil
        sampledBottomColor = nil
        stableSampledTop = nil
        stableSampledBottom = nil
        pendingTop = nil
        pendingBottom = nil
        lastColorSample = 0
        lastCoreColorsStat = 0
        resolvedSignature = nil
        resolvedCache = nil
        colorEpoch += 1
        if let url = ZCDroidCoreManager.shared.barColorsFileURL() {
            coreColorsModified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        } else {
            coreColorsModified = nil
        }
    }

    /// Follows the package launch.json names: a
    /// switch resets the colors and puts the chrome
    /// on the system color at once, before this
    /// app's own color is read (2.0.0.45).
    private func refreshLaunchPackage() {
        let now = CACurrentMediaTime()
        guard now - lastLaunchStat >= 0.1 else { return }
        lastLaunchStat = now
        guard let docs = ZCDroidCoreManager.shared.guestDocumentsURL() else { return }
        let url = docs.appending(path: "ZCModules/ZCDroid/launch.json", directoryHint: .notDirectory)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard modified != launchJSONModified else { return }
        launchJSONModified = modified
        let package = ZCDroidCoreManager.shared.launchPackage()
        guard package != colorPackage else { return }
        colorPackage = package
        resetColorState()
        barController?.applyColors(top: nil, bottom: nil, glyphDark: nil, animated: false)
        wakeDisplayLink()
        LCUtils.zcLog("[ZC] android bar colors reset for package \(package ?? "none")")
    }

    /// The switch's own instant (2.0.0.47): the host
    /// writes launch.json before the core switches,
    /// and posts this as it does — the chrome drops
    /// to the system color then, not a poll later,
    /// and the first sample of the new app is taken
    /// at full rate.
    func launchPackageDidChange(_ package: String?) {
        guard package != colorPackage else { return }
        colorPackage = package
        launchJSONModified = nil
        resetColorState()
        barController?.applyColors(top: nil, bottom: nil, glyphDark: nil, animated: false)
        wakeDisplayLink()
        LCUtils.zcLog("[ZC] android bar colors reset at switch for package \(package ?? "none")")
        updateBar()
    }

    /// Runs the sampled candidates through the
    /// stability gate (2.0.0.45).
    private func updateStableSamples() {
        let now = CACurrentMediaTime()
        stabilize(candidate: coreColors?.sampledTopColor ?? sampledTopColor,
                  stable: &stableSampledTop, pending: &pendingTop, now: now)
        stabilize(candidate: coreColors?.sampledBottomColor ?? sampledBottomColor,
                  stable: &stableSampledBottom, pending: &pendingBottom, now: now)
    }

    private func stabilize(candidate: UIColor?, stable: inout UIColor?,
                           pending: inout (color: UIColor, since: TimeInterval)?, now: TimeInterval) {
        guard let candidate else { return }
        guard let current = stable else {
            // The first color of an app lands at once:
            // the stale-file gate already kept the
            // previous app's colors out.
            stable = candidate
            pending = nil
            colorEpoch += 1
            return
        }
        if Self.maxDelta(candidate, current) <= 6 {
            pending = nil
            return
        }
        // A jump this wide is a different app (or a
        // different scene), not scroll noise
        // (2.0.0.47): it lands at once instead of
        // waiting out the stability hold with the
        // previous color up.
        if Self.maxDelta(candidate, current) > 60 {
            stable = candidate
            pending = nil
            colorEpoch += 1
            return
        }
        if let held = pending, Self.maxDelta(candidate, held.color) <= 10 {
            if now - held.since >= 0.5 {
                stable = candidate
                pending = nil
                colorEpoch += 1
            }
            return
        }
        pending = (candidate, now)
    }

    /// The widest channel gap between two colors, in
    /// 0–255 steps.
    private static func maxDelta(_ a: UIColor, _ b: UIColor) -> CGFloat {
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: nil)
        b.getRed(&br, green: &bg, blue: &bb, alpha: nil)
        return max(abs(ar - br), abs(ag - bg), abs(ab - bb)) * 255
    }

    /// The strip the host tints with the app's top color
    /// over the guest's top inset band, in every window
    /// mode (2.0.0.39): the core paints nothing of the
    /// app's in that band — it reads as the window's own
    /// light background — so wherever the guest keeps a
    /// top band clear, the tint covers exactly that band
    /// and meets the content at the inset edge with no
    /// seam. At the screen's top (maximized, a split
    /// screen's top half) the band is the top inset the
    /// guest hears; on a floating window it is the
    /// window-controls strip the guest keeps clear. A
    /// bottom window bar keeps no top band, and neither
    /// does a split screen's bottom half.
    private func statusBackingFrame(for decorated: DecoratedAppSceneViewController) -> CGRect {
        guard let window = decorated.view.window else { return .null }
        let windowFrame = decorated.view.convert(decorated.view.bounds, to: nil)
        if decorated.isMaximized || decorated.isPhoneSplit,
           windowFrame.minY < 1, window.safeAreaInsets.top > 0 {
            // The guest's top inset at the screen's top:
            // the screen's own safe area, floored at 24 —
            // the same MAX the window code sends.
            return CGRect(x: windowFrame.minX, y: 0,
                          width: windowFrame.width,
                          height: max(24, window.safeAreaInsets.top))
        }
        let bottomWindowBar = LCUtils.appGroupUserDefault.bool(forKey: "LCMultitaskBottomWindowBar")
        guard !decorated.isMaximized, !decorated.isPhoneSplit, !bottomWindowBar else {
            return .null
        }
        // LCWindowTopStripHeight in the window code: the
        // strip the guest keeps clear for the window
        // controls, and the band the tint covers.
        return CGRect(x: windowFrame.minX, y: windowFrame.minY,
                      width: windowFrame.width, height: 44)
    }

    /// The radius the top tint's top corners take: the
    /// window's own on a floating window, square at the
    /// screen's top.
    private func statusBackingCornerRadius(for decorated: DecoratedAppSceneViewController,
                                           frame: CGRect) -> CGFloat {
        guard frame.minY >= 1 else { return 0 }
        return decorated.view.layer.cornerRadius
    }

    /// Re-reads the core's bar-colors file when it
    /// changes. The file is small and the check is one
    /// stat per sample tick; a missing file (a core too
    /// old to report) leaves the fallback sampling in
    /// charge.
    private func refreshCoreColors() {
        // The core rewrites the file at most twice a
        // second; statting it every display tick was
        // 120 syscalls a second for nothing (2.0.0.42).
        let now = CACurrentMediaTime()
        guard now - lastCoreColorsStat >= 0.1 else { return }
        lastCoreColorsStat = now
        guard let url = ZCDroidCoreManager.shared.barColorsFileURL() else { return }
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard modified != coreColorsModified else { return }
        coreColorsModified = modified
        let parsed = ZCDroidCoreManager.parseBarColors(at: url)
        // A core that names its package in the file
        // (2.0.0.47) gives the switch away even when
        // it happened inside the core (recents),
        // where launch.json never moved: reset, then
        // adopt this write as the new app's first.
        if let package = parsed?.package, package != colorPackage {
            colorPackage = package
            resetColorState()
            coreColorsModified = modified
            barController?.applyColors(top: nil, bottom: nil, glyphDark: nil, animated: false)
            LCUtils.zcLog("[ZC] android bar colors reset for core-reported package \(package)")
        }
        coreColors = parsed
    }

    /// The colors the chrome wears: a color the app
    /// declared for its bar wins; an app that declared
    /// none wears its frame's edge color, as the core
    /// sampled it, then the host's fallback sample. A
    /// translucent declared color blends over the edge
    /// color under it.
    private func resolvedColors() -> (top: UIColor?, bottom: UIColor?, glyphDark: Bool?) {
        // Cached until an input moves (2.0.0.42): the
        // resolution, the hex formatting and the log
        // line used to run on every display tick.
        let signature = "\(coreColorsModified?.timeIntervalSince1970 ?? -1)"
            + "|\(colorEpoch)|\(Self.hex(stableSampledTop))|\(Self.hex(stableSampledBottom))"
            + "|\(coreColors == nil ? 0 : 1)"
        if signature == resolvedSignature, let resolvedCache {
            return resolvedCache
        }
        resolvedSignature = signature
        func resolve(declared: UIColor?, declaredSet: Bool, sampled: UIColor?, fallback: UIColor?) -> UIColor? {
            let edge = sampled ?? fallback
            guard declaredSet, let declared else { return edge }
            var alpha: CGFloat = 0
            declared.getRed(nil, green: nil, blue: nil, alpha: &alpha)
            if alpha >= 0.99 { return declared }
            if alpha <= 0.01 { return edge }
            guard let edge else { return declared }
            var dr: CGFloat = 0, dg: CGFloat = 0, db: CGFloat = 0
            var er: CGFloat = 0, eg: CGFloat = 0, eb: CGFloat = 0
            declared.getRed(&dr, green: &dg, blue: &db, alpha: nil)
            edge.getRed(&er, green: &eg, blue: &eb, alpha: nil)
            return UIColor(red: dr * alpha + er * (1 - alpha),
                           green: dg * alpha + eg * (1 - alpha),
                           blue: db * alpha + eb * (1 - alpha), alpha: 1)
        }
        // Sampled colors arrive through the stability
        // gate, already merged from the core's samples
        // and the host fallback (2.0.0.45).
        let top = resolve(declared: coreColors?.statusBarColor,
                          declaredSet: coreColors?.statusBarColorSet ?? false,
                          sampled: stableSampledTop, fallback: nil)
        let bottom = resolve(declared: coreColors?.navigationBarColor,
                             declaredSet: coreColors?.navigationBarColorSet ?? false,
                             sampled: stableSampledBottom, fallback: nil)
        let glyphDark = coreColors?.lightNavigationBars
        let line = "[ZC] android bar colors top=\(Self.hex(top)) bottom=\(Self.hex(bottom)) "
            + "src=\(coreColors == nil ? "host-sample" : "core") glyphDark=\(glyphDark.map { "\($0)" } ?? "auto")"
        if line != lastColorLog {
            lastColorLog = line
            LCUtils.zcLog(line)
        }
        resolvedCache = (top, bottom, glyphDark)
        return (top, bottom, glyphDark)
    }

    private static func hex(_ color: UIColor?) -> String {
        guard let color else { return "none" }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: nil)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    /// The fallback sampler, for a core too old to
    /// report its colors: the window's hierarchy drawn
    /// small, the app's first content rows below the
    /// status inset and its last rows above the bar
    /// averaged. A remote scene's snapshot may not carry
    /// the guest's pixels, which is why this is the
    /// fallback and not the source.
    private func sampleEdgeColorsIfNeeded(from decorated: DecoratedAppSceneViewController,
                                          barFrame: CGRect, statusFrame: CGRect) {
        let now = CACurrentMediaTime()
        // One-second sampling (2.0.0.49): drawing the
        // window's hierarchy is main-thread work, and
        // the fallback color follows content just as
        // well at this cadence.
        guard now - lastColorSample >= 1.0 else { return }
        lastColorSample = now
        guard coreColors?.sampledTopColor == nil || coreColors?.sampledBottomColor == nil else { return }
        let view: UIView = decorated.view
        guard view.bounds.width > 8, view.bounds.height > 32, view.window != nil else { return }
        let sampleWidth: CGFloat = 48
        let scale = sampleWidth / view.bounds.width
        let sampleHeight = max(16, (view.bounds.height * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: sampleWidth, height: sampleHeight))
        let image = renderer.image { _ in
            view.drawHierarchy(in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight),
                               afterScreenUpdates: false)
        }
        guard let cg = image.cgImage,
              let data = cg.dataProvider?.data as Data? else { return }
        let bytesPerPixel = 4
        let bytesPerRow = cg.bytesPerRow
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 8, data.count >= bytesPerRow * height else { return }
        // The renderer's pixels are BGRA on little-endian
        // (alpha first, 32-bit little byte order); read the
        // channels in the order the bitmap declares.
        let alphaFirst = cg.alphaInfo == .premultipliedFirst || cg.alphaInfo == .first
        let littleEndian = cg.bitmapInfo.contains(.byteOrder32Little)
        let bgr = alphaFirst == littleEndian
        func average(rows: Range<Int>) -> UIColor? {
            var r = 0.0, g = 0.0, b = 0.0, n = 0.0
            for y in rows where y >= 0 && y < height {
                for x in 0..<width {
                    let i = y * bytesPerRow + x * bytesPerPixel
                    guard i + 2 < data.count else { continue }
                    if bgr {
                        b += Double(data[i]); g += Double(data[i + 1]); r += Double(data[i + 2])
                    } else {
                        r += Double(data[i]); g += Double(data[i + 1]); b += Double(data[i + 2])
                    }
                    n += 1
                }
            }
            guard n > 0 else { return nil }
            return UIColor(red: CGFloat(r / n / 255), green: CGFloat(g / n / 255),
                           blue: CGFloat(b / n / 255), alpha: 1)
        }
        func rows(fromPt lo: CGFloat, toPt hi: CGFloat) -> Range<Int> {
            let a = max(0, Int((lo * scale).rounded()))
            let b = min(height, max(a + 1, Int((hi * scale).rounded())))
            return a..<b
        }
        // Content rows just inside the chrome: below the
        // status inset at the top, above the bar's top
        // edge at the bottom — never the inset band or
        // the bar's own rows. Only the rows touching
        // the seam are averaged (2.0.0.44): averaging
        // deeper rows pulled a gradient header's mean
        // away from the color at the edge, and the
        // tint met the content with a visible step.
        let topInsetPt = statusFrame.isNull ? 0 : statusFrame.height
        let windowFrame = view.convert(view.bounds, to: nil)
        let barTopPt = barFrame.minY - windowFrame.minY
        if let top = average(rows: rows(fromPt: topInsetPt, toPt: topInsetPt + 3)) {
            sampledTopColor = Self.smoothed(sampledTopColor, toward: top)
        }
        if let bottom = average(rows: rows(fromPt: barTopPt - 3, toPt: barTopPt)) {
            sampledBottomColor = Self.smoothed(sampledBottomColor, toward: bottom)
        }
    }

    /// Eases a sampled color halfway to each new
    /// sample (2.0.0.44): raw samples jump between
    /// quantized values as content moves under them,
    /// and the chrome stepped with them. The first
    /// sample lands whole, so an app opening still
    /// gets its color at once.
    private static func smoothed(_ previous: UIColor?, toward next: UIColor) -> UIColor {
        guard let previous else { return next }
        var pr: CGFloat = 0, pg: CGFloat = 0, pb: CGFloat = 0
        var nr: CGFloat = 0, ng: CGFloat = 0, nb: CGFloat = 0
        previous.getRed(&pr, green: &pg, blue: &pb, alpha: nil)
        next.getRed(&nr, green: &ng, blue: &nb, alpha: nil)
        return UIColor(red: (pr + nr) / 2, green: (pg + ng) / 2, blue: (pb + nb) / 2, alpha: 1)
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
    /// launched and alive, not closing, not tucked into
    /// a side. Minimized and PiP windows hide their
    /// view, so visibility covers them. Liveness is
    /// isAppRunning again (2.0.0.69): the probe is
    /// kill(pid, 0) with ESRCH as the only death
    /// verdict now, so the cross-session getpgid
    /// failure that hid the bar for live guests
    /// (2.0.0.32) no longer applies — and a dead
    /// window stops holding the bar up.
    private func isOnStage(_ decorated: DecoratedAppSceneViewController) -> Bool {
        !decorated.view.isHidden
            && decorated.view.alpha > 0.1
            && !decorated.isStashed
            && !decorated.isAppTerminationRequested
            && decorated.appSceneVC.pid > 0
            && decorated.appSceneVC.isAppRunning
    }

    /// The strip the bar occupies on the core window, in
    /// the host view's coordinates: the window's bottom
    /// `keysHeight` points, resting on the window bar
    /// when that sits at the window's bottom.
    private func bottomStrip(of decorated: DecoratedAppSceneViewController) -> CGRect {
        let frame = decorated.view.frame
        let bottom = frame.maxY - windowBarInset(for: decorated)
        var height = AndroidNavBarMetrics.keysHeight
        if let window = decorated.view.window,
           abs(frame.maxY - window.bounds.height) < 1 {
            height += AndroidNavBarMetrics.bottomPadding
        }
        return CGRect(x: frame.minX, y: bottom - height,
                      width: frame.width, height: height)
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
        // The bar's bottom edge is the screen's: pad under
        // the keys just enough to clear the Home indicator
        // (2.0.0.35).
        if abs(windowFrame.maxY - window.bounds.height) < 1 {
            height += AndroidNavBarMetrics.bottomPadding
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

    /// 最近任务: the background card manager (2.0.0.35),
    /// the same cards the quick bar's home double-tap
    /// opens — swipe between apps, swipe up to close.
    /// With no cards to show (nothing else running), the
    /// dock comes out instead.
    private func recentsPressed() {
        let now = CACurrentMediaTime()
        guard now - lastRecentsDispatch >= AndroidNavBarMetrics.keyDebounce else { return }
        lastRecentsDispatch = now
        guard #available(iOS 16.0, *) else { return }
        let dock = MultitaskDockManager.shared
        LCUtils.zcLog("[ZC] android nav recents")
        if !dock.openTaskSwitcher() {
            dock.showDockFromHidden()
        }
    }

    /// 隐藏: folds the bar away (2.0.0.39). The expand
    /// key takes its place at the bottom edge and the
    /// guest's bottom inset goes to zero, so content
    /// runs to the window's bottom — the iOS Home
    /// indicator is the system's and stays.
    private func collapsePressed() {
        LCUtils.zcLog("[ZC] android nav bar collapsed")
        AndroidNavBarSetting.setCollapsed(true)
        refreshSurface()
    }

    /// 展开: brings the bar back and re-reserves its
    /// strip in the guest's layout.
    private func expandPressed() {
        LCUtils.zcLog("[ZC] android nav bar expanded")
        AndroidNavBarSetting.setCollapsed(false)
        refreshSurface()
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
        controller.collapseHandler = { [weak self] in self?.collapsePressed() }
        controller.expandHandler = { [weak self] in self?.expandPressed() }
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
            Task { @MainActor in
                self?.refreshSurface()
                self?.restoreCoreSurfaces()
            }
        })
        sceneObservers.append(center.addObserver(
            forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restoreCoreSurfaces() }
        })
        // A core window opening while the link is
        // paused at rest (2.0.0.64) wakes it through
        // the window host's change post.
        sceneObservers.append(center.addObserver(
            forName: .virtualWindowsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshSurface() }
        })
    }

    /// Brings the core guest's surface back after the app
    /// returns from the background (2.0.0.35): coming
    /// back sometimes left the APK black or dead, its
    /// surface torn down with the backgrounding and never
    /// recreated. Re-asserting the scene's frame and
    /// insets makes the guest rebuild its surface and
    /// resume rendering instead of sitting on a stale
    /// one.
    private func restoreCoreSurfaces() {
        guard #available(iOS 16.0, *) else { return }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  ZCDroidCoreManager.isCoreGuestBundleID(decorated.appSceneVC.bundleId),
                  !decorated.view.isHidden,
                  decorated.appSceneVC.pid > 0 else {
                continue
            }
            LCUtils.zcLog("[ZC] core surface restore on foreground")
            decorated.refreshSceneInsets()
            decorated.view.setNeedsLayout()
            decorated.view.layoutIfNeeded()
            decorated.view.setNeedsDisplay()
        }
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
        let hit = super.hitTest(point, with: event)
        // A key claims its own rect even inside the resize
        // corner (2.0.0.39): the hide key stands at the
        // bar's right end, squarely in the grab square of
        // a floating window, and a dead key helps no one.
        // The corner keeps the rest of its square — the
        // bar's background and the strip above the keys —
        // so resizing still has somewhere to grab.
        if hit is AndroidNavKey {
            return hit
        }
        if !resizeCornerExclusion.isNull, resizeCornerExclusion.contains(point) {
            return nil
        }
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
    var collapseHandler: (() -> Void)?
    var expandHandler: (() -> Void)?

    private let bar = AndroidNavBarView()
    /// The strip behind the iOS status bar, wearing the
    /// app's top color so the status area reads as part
    /// of the app (2.0.0.35). Never takes touches.
    private let statusBacking = UIView()
    /// The strip under the folded bar (2.0.0.46): with
    /// the bar collapsed, the guest's bottom room is
    /// its own to paint and the region under the
    /// expand key used to show the host's black
    /// instead of the app's color. This backing wears
    /// the bar's bottom color over exactly the bar's
    /// frame, so the folded bottom reads as the app's
    /// navigation area, capsule included. Never takes
    /// touches.
    private let bottomBacking = UIView()
    /// The expand key standing in for the folded bar
    /// (2.0.0.39): a small capsule at the bottom edge
    /// wearing the bar's bottom color.
    private let expandKey = AndroidNavKey(glyph: .expand, label: "zc.zcdroid.navShow".loc)
    private var isCollapsed = false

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
        bar.collapseKey.addTarget(self, action: #selector(collapseTapped), for: .touchUpInside)
        expandKey.addTarget(self, action: #selector(expandTapped), for: .touchUpInside)
        expandKey.layer.cornerRadius = AndroidNavBarMetrics.expandKeySize.height / 2
        expandKey.layer.masksToBounds = true
        expandKey.layer.shadowColor = UIColor.black.cgColor
        expandKey.layer.shadowOpacity = 0.25
        expandKey.layer.shadowRadius = 6
        expandKey.layer.shadowOffset = CGSize(width: 0, height: 1)
        expandKey.isHidden = true
        statusBacking.isUserInteractionEnabled = false
        statusBacking.isHidden = true
        bottomBacking.isUserInteractionEnabled = false
        bottomBacking.isHidden = true
        view.addSubview(statusBacking)
        view.addSubview(bottomBacking)
        view.addSubview(bar)
        view.addSubview(expandKey)
    }

    func layoutBar(frame: CGRect, cornerRadius: CGFloat, statusFrame: CGRect,
                   statusCornerRadius: CGFloat, collapsed: Bool, navHidden: Bool = false) {
        bar.frame = frame
        bar.bottomCornerRadius = cornerRadius
        bar.setNeedsLayout()
        let size = AndroidNavBarMetrics.expandKeySize
        let inset = AndroidNavBarMetrics.expandKeyInset
        expandKey.frame = CGRect(x: frame.maxX - inset - size.width,
                                 y: frame.maxY - inset - size.height,
                                 width: size.width, height: size.height)
        statusBacking.frame = statusFrame
        statusBacking.layer.cornerRadius = statusCornerRadius
        statusBacking.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        statusBacking.layer.masksToBounds = statusCornerRadius > 0
        statusBacking.isHidden = statusFrame.isNull || statusFrame.isEmpty
        bottomBacking.frame = frame
        bottomBacking.layer.cornerRadius = cornerRadius
        bottomBacking.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        bottomBacking.layer.masksToBounds = cornerRadius > 0
        // The app hid its navigation bar (2.0.0.55):
        // no bar, no expand key, no backing — the
        // content owns the whole bottom edge until
        // the app shows its bars again.
        if navHidden {
            bar.isHidden = true
            expandKey.isHidden = true
            bottomBacking.isHidden = true
            return
        }
        setCollapsed(collapsed, animated: collapsed != isCollapsed && !bar.frame.isEmpty)
    }

    /// Folds or unfolds the bar with a short crossfade:
    /// the bar and its expand key trade places, neither
    /// ever both gone nor both up.
    private func setCollapsed(_ collapsed: Bool, animated: Bool) {
        let changed = collapsed != isCollapsed
        isCollapsed = collapsed
        if collapsed {
            expandKey.isHidden = false
            bottomBacking.isHidden = false
        } else {
            bar.isHidden = false
        }
        let apply = {
            self.bar.alpha = collapsed ? 0 : 1
            self.expandKey.alpha = collapsed ? 1 : 0
            self.bottomBacking.alpha = collapsed ? 1 : 0
        }
        let finish = {
            self.bar.isHidden = collapsed
            self.expandKey.isHidden = !collapsed
            self.bottomBacking.isHidden = !collapsed
        }
        if animated && changed {
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction],
                           animations: apply) { _ in finish() }
        } else {
            apply()
            finish()
        }
    }

    /// Wears the app's edge colors (2.0.0.36): the bar
    /// its bottom color, the status strip its top color.
    /// With no color yet both take the same fallback
    /// dark, so the two strips never clash. The expand
    /// key and the folded bottom backing wear the
    /// bar's bottom color too (2.0.0.46).
    /// The last colors actually worn, so an unchanged
    /// re-apply costs no layer writes (2.0.0.42: this
    /// ran every display tick and kept the render
    /// server committing at full refresh rate).
    private var appliedTop: UIColor?
    private var appliedBottom: UIColor?
    private var appliedGlyphDark: Bool?
    private var hasAppliedColors = false

    /// Before the app's color is read — no declared
    /// color, no sample yet — the chrome follows the
    /// system appearance (2.0.0.44): white in a light
    /// appearance, black in a dark one, the way the
    /// app's own window starts. A dynamic color, so
    /// an appearance change re-resolves it in place.
    private static let unreadColor = UIColor { trait in
        trait.userInterfaceStyle == .dark ? .black : .white
    }

    func applyColors(top: UIColor?, bottom: UIColor?, glyphDark: Bool?, animated: Bool = true) {
        if hasAppliedColors,
           appliedTop == top, appliedBottom == bottom, appliedGlyphDark == glyphDark {
            return
        }
        hasAppliedColors = true
        appliedTop = top
        appliedBottom = bottom
        appliedGlyphDark = glyphDark
        // Colors crossfade instead of snapping
        // (2.0.0.44): samples arrive in steps, and a
        // hard swap between two close colors reads as
        // banding at the seam with the app's content.
        // A switch's reset to the system color snaps
        // instead (2.0.0.47): crossfading away from
        // the previous app's color is exactly the
        // lingering tint the reset exists to end.
        Self.setBackgroundColorAnimated(statusBacking, top ?? Self.unreadColor, animated: animated)
        bar.applyColor(bottom ?? Self.unreadColor, sampled: bottom != nil, glyphDark: glyphDark, animated: animated)
        Self.setBackgroundColorAnimated(bottomBacking, bottom ?? Self.unreadColor, animated: animated)
        Self.setBackgroundColorAnimated(expandKey, bottom ?? Self.unreadColor, animated: animated)
        expandKey.setGlyphColor(bar.glyphColor)
    }

    /// A short crossfade between two solid colors, so
    /// the chrome eases into the app's color instead
    /// of stepping to it.
    static func setBackgroundColorAnimated(_ view: UIView, _ color: UIColor, animated: Bool = true) {
        let layer = view.layer
        layer.backgroundColor = color.cgColor
        guard animated else {
            layer.removeAnimation(forKey: "zcBarColor")
            return
        }
        let animation = CABasicAnimation(keyPath: "backgroundColor")
        animation.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        animation.toValue = color.cgColor
        animation.duration = 0.3
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "zcBarColor")
    }

    @objc private func backTapped() { backHandler?() }
    @objc private func homeTapped() { homeHandler?() }
    @objc private func recentsTapped() { recentsHandler?() }
    @objc private func collapseTapped() { collapseHandler?() }
    @objc private func expandTapped() { expandHandler?() }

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
/// drawn since it had three buttons — and the hide key
/// at the right end (2.0.0.39), the keyboard-collapse
/// key of the bar. The keys' strip is the top 42pt;
/// any height past it is safe-area room the keys stand
/// clear of.
final class AndroidNavBarView: UIView {
    let backKey = AndroidNavKey(glyph: .back, label: "zc.zcdroid.navBack".loc)
    let homeKey = AndroidNavKey(glyph: .home, label: "zc.zcdroid.navHome".loc)
    let recentsKey = AndroidNavKey(glyph: .recents, label: "zc.zcdroid.navRecents".loc)
    /// The hide key at the bar's right end (2.0.0.39),
    /// the keyboard-collapse key of the bar: folds the
    /// bar away and leaves its expand key behind.
    let collapseKey = AndroidNavKey(glyph: .collapse, label: "zc.zcdroid.navHide".loc)

    /// The glyph color the keys currently wear, so the
    /// expand key can match without re-deriving it.
    private(set) var glyphColor = UIColor(white: 1, alpha: 0.92)

    /// The radius the bar's bottom corners take, the
    /// window's own while the bar closes the window.
    var bottomCornerRadius: CGFloat = 0 {
        didSet { setNeedsLayout() }
    }

    private let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    /// The app's sampled bottom color under the glass
    /// (2.0.0.35): the bar wears the app's own edge
    /// color; the glass stays as a faint sheen over it.
    private let colorView = UIView()
    private let hairline = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        colorView.isUserInteractionEnabled = false
        colorView.alpha = 0
        addSubview(colorView)
        glass.isUserInteractionEnabled = false
        addSubview(glass)
        hairline.backgroundColor = UIColor(white: 1, alpha: 0.1)
        hairline.isUserInteractionEnabled = false
        addSubview(hairline)
        addSubview(backKey)
        addSubview(homeKey)
        addSubview(recentsKey)
        addSubview(collapseKey)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -2)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Wears the app's bottom edge color (2.0.0.36),
    /// solid (2.0.0.44): the glass sheen that used to
    /// sit over the sampled color tinted it away from
    /// the app's own edge and read as a layer laid
    /// over the app, with a visible step where the
    /// bar met the content. The color is now the
    /// whole face, crossfaded on change. The keys
    /// flip by the bottom color's own luminance —
    /// the unread system color included, so a light
    /// appearance starts with dark keys on white.
    func applyColor(_ color: UIColor, sampled: Bool, glyphDark: Bool?, animated: Bool = true) {
        AndroidNavBarViewController.setBackgroundColorAnimated(colorView, color, animated: animated)
        colorView.alpha = 1
        glass.alpha = 0
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        // The unread color is dynamic; read its
        // components in this view's own appearance.
        color.resolvedColor(with: traitCollection).getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        // The keys answer to the color actually under
        // them (2.0.0.45): a clearly light bottom takes
        // dark keys and a clearly dark one light keys,
        // whatever the app declared — a declared light
        // bar over a white bottom used to leave white
        // keys invisible. The declared flag only
        // breaks the tie in the middle band.
        let dark: Bool
        if luminance > 0.6 {
            dark = true
        } else if luminance < 0.4 {
            dark = false
        } else {
            dark = glyphDark ?? (luminance > 0.5)
        }
        let glyph = dark
            ? UIColor(white: 0.15, alpha: 0.9)
            : UIColor(white: 1, alpha: 0.92)
        glyphColor = glyph
        for key in [backKey, homeKey, recentsKey, collapseKey] {
            key.setGlyphColor(glyph)
        }
        hairline.backgroundColor = dark
            ? UIColor(white: 0, alpha: 0.12)
            : UIColor(white: 1, alpha: 0.1)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        colorView.frame = bounds
        glass.frame = bounds
        hairline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0.5)
        // The hide key stands at the right end; the three
        // keys share what is left in thirds (2.0.0.39).
        let collapseWidth = AndroidNavBarMetrics.collapseKeyWidth
        let third = max(0, bounds.width - collapseWidth) / 3
        let keysHeight = AndroidNavBarMetrics.keysHeight
        backKey.frame = CGRect(x: 0, y: 0, width: third, height: keysHeight)
        homeKey.frame = CGRect(x: third, y: 0, width: third, height: keysHeight)
        recentsKey.frame = CGRect(x: third * 2, y: 0, width: third, height: keysHeight)
        collapseKey.frame = CGRect(x: bounds.width - collapseWidth, y: 0,
                                   width: collapseWidth, height: keysHeight)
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
        let colorMask = CAShapeLayer()
        colorMask.path = path.cgPath
        colorView.layer.mask = colorMask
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
        /// The bar's hide key: a chevron pointing down,
        /// the way the bar goes (2.0.0.39).
        case collapse
        /// The folded bar's expand key: the same chevron
        /// pointing up, the way the bar comes back.
        case expand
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
        glyphLayer.lineWidth = 1.7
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

    func setGlyphColor(_ color: UIColor) {
        glyphLayer.strokeColor = color.cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = bounds.insetBy(dx: 6, dy: 5)
        glyphLayer.frame = bounds
        glyphLayer.path = glyphPath(in: bounds).cgPath
    }

    /// The key's outline, centered: Back's triangle
    /// pointing at the way back, Home's circle, Recents'
    /// rounded square. The outlines are drawn for a 48pt
    /// strip and scaled to the strip they sit in, so the
    /// glyphs shrink with the bar (2.0.0.38).
    private func glyphPath(in rect: CGRect) -> UIBezierPath {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let scale = rect.height / 48
        switch glyph {
        case .back:
            let path = UIBezierPath()
            path.move(to: CGPoint(x: center.x + 7 * scale, y: center.y - 9 * scale))
            path.addLine(to: CGPoint(x: center.x + 7 * scale, y: center.y + 9 * scale))
            path.addLine(to: CGPoint(x: center.x - 8 * scale, y: center.y))
            path.close()
            return path
        case .home:
            return UIBezierPath(arcCenter: center, radius: 9 * scale,
                                startAngle: 0, endAngle: .pi * 2, clockwise: true)
        case .recents:
            return UIBezierPath(roundedRect: CGRect(x: center.x - 8.5 * scale, y: center.y - 8.5 * scale,
                                                    width: 17 * scale, height: 17 * scale),
                                cornerRadius: 3.5 * scale)
        case .collapse, .expand:
            // An open chevron, wider than tall, pointing
            // the way the bar travels. The expand key's
            // strip is shorter than the bar's, so its
            // scale follows its own height.
            let direction: CGFloat = glyph == .collapse ? 1 : -1
            let s = glyph == .expand ? max(scale, 0.85) : scale
            let path = UIBezierPath()
            path.move(to: CGPoint(x: center.x - 8 * s, y: center.y - 3.5 * s * direction))
            path.addLine(to: CGPoint(x: center.x, y: center.y + 3.5 * s * direction))
            path.addLine(to: CGPoint(x: center.x + 8 * s, y: center.y - 3.5 * s * direction))
            return path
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
