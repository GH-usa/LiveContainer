//
//  LCAppGridView.swift
//  LiveContainerSwiftUI
//
//  Native grid layout for the app list. It renders the very same app models,
//  in the very same order, as the banner list in LCAppListView — only the
//  arrangement differs. All actions are delegated back to LCAppListView via
//  LCAppGridActions so both layouts share one implementation.
//

import Combine
import SwiftUI
import UIKit

struct LCAppGridActions {
    // The rect is the tapped cell icon's frame in window coordinates:
    // a running app's window grows out of it (iOS-style entrance).
    let onLaunch: (LCAppModel, CGRect?) -> Void
    let onLaunchMultitaskToggle: (LCAppModel) -> Void
    /// Long-press menu: launch multitask, but as a small
    /// window regardless of the global "launch multitask
    /// windows maximized" default (Ann 2026-11-27).
    let onLaunchSmallWindow: (LCAppModel) -> Void
    let onOpenSettings: (LCAppModel) -> Void
    let onOpenDataFolder: (LCAppModel) -> Void
    let onCopyLaunchUrl: (LCAppModel) -> Void
    let onSaveIcon: (LCAppModel) async -> Void
    let onCreateAppClip: (LCAppModel) async -> Void
    let onUninstall: (LCAppModel, Bool) async -> Void
    let onError: (String) -> Void
    let isRunning: (LCAppModel) -> Bool
    let onCloseRunning: (LCAppModel) -> Void
}

struct LCAppGridView: View {
    let apps: [LCAppModel]
    let columns: Int
    let iconSize: Int
    let darkModeIcon: Bool
    let actions: LCAppGridActions



    private var gridColumns: [GridItem] {
        // Two-column cards sit 12pt apart, like the
        // reference layout (Ann 2026-12-13); the icon
        // grid keeps its 16pt.
        Array(repeating: GridItem(.flexible(), spacing: columns == 2 ? 12 : 16), count: columns)
    }

    private var iconScale: CGFloat {
        switch iconSize {
        case 1: return 0.85
        case 2: return 0.7
        default: return 1.0
        }
    }

    /// The app list is full-width with .padding() (16pt) around the collection
    /// and 16pt inter-column spacing, so the cell width can be derived from
    /// the screen width without a GeometryReader (which misbehaves in grids).
    private var cellIconSize: CGFloat {
        let screenWidth = UIScreen.main.bounds.width
        let cellWidth = (screenWidth - 32 - CGFloat(columns - 1) * 16) / CGFloat(columns)
        return max(min(cellWidth * iconScale, cellWidth), 44)
    }

    var body: some View {
        LazyVGrid(columns: gridColumns, spacing: 12) {
            ForEach(apps, id: \.self) { app in
                if columns == 2 {
                    LCAppGridCardCell(
                        app: app,
                        darkModeIcon: darkModeIcon,
                        actions: actions,
                        onUninstall: { runUninstallFlow(app) }
                    )
                } else {
                    LCAppGridCell(
                        app: app,
                        iconSize: cellIconSize,
                        darkModeIcon: darkModeIcon,
                        actions: actions,
                        onUninstall: { runUninstallFlow(app) }
                    )
                }
            }
        }
    }

    /// Uninstall asks exactly like the list does (Ann
    /// 2026-11-27: the grid's SwiftUI confirmation sheets
    /// became the banner's UIKit alerts — same titles,
    /// same messages, same buttons): a destructive
    /// confirm / cancel alert, then — only when the app
    /// has data containers — the delete-data alert whose
    /// two answers are Delete and No (No keeps the data
    /// and still uninstalls; there is no third, aborting
    /// button, again like the list).
    private func runUninstallFlow(_ app: LCAppModel) {
        Task {
            guard let presenter = LCIconExportHelper.topViewController() else { return }
            let displayName = app.appInfo.displayName() ?? app.displayName
            let confirmed = await presenter.presentConfirmation(
                title: "lc.appBanner.confirmUninstallTitle".loc,
                message: "lc.appBanner.confirmUninstallMsg %@".localizeWithFormat(displayName),
                confirmTitle: "lc.appBanner.uninstall".loc,
                cancelTitle: "lc.common.cancel".loc
            )
            guard confirmed == true else { return }
            var deleteData = false
            if !app.appInfo.containers.isEmpty {
                deleteData = await presenter.presentConfirmation(
                    title: "lc.appBanner.deleteDataTitle".loc,
                    message: "lc.appBanner.deleteDataMsg %@".localizeWithFormat(displayName),
                    confirmTitle: "lc.common.delete".loc,
                    cancelTitle: "lc.common.no".loc
                ) == true
            }
            await actions.onUninstall(app, deleteData)
        }
    }
}

/// The grid cell's icon as ONE UIKit view (Ann 2026-11-25,
/// approved after three SwiftUI arrangements failed): the icon,
/// the status ribbon and the running close badge all live inside
/// this single view, and a UIContextMenuInteraction on it provides
/// the long-press menu. That is what finally lets the badge and
/// the menu coexist — the badge is a real UIButton (its taps
/// always land), the menu's targeted preview snapshots this whole
/// view (badge included, nothing clipped by the platter, nothing
/// left floating at the cell's old spot), and tap / double-tap /
/// long-press arbitration is UIKit's own, exactly like the home
/// screen. The SwiftUI attempts each broke one leg of that tripod:
/// a badge inside the menu's source view rendered but never fired
/// its tap, a badge outside it stayed behind during the lift, and
/// hiding it via the preview's lifecycle was unreliable.
///
/// The view is a quarter-badge wider and taller than the icon so
/// the badge (whose center sits a quarter of its diameter inside
/// the icon's top-right corner) fits fully inside its bounds; the
/// cell compensates the layout so the icon itself lands exactly
/// where it always did.
private final class LCGridIconHostView: UIView, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    struct RibbonSpec: Equatable {
        var shared = false
        var jit = false
        var is32 = false
        var locked = false
        var visible: Bool { shared || jit || is32 || locked }
    }

    private let iconContainer = UIView()
    private let iconImageView = UIImageView()
    private let dimOverlay = UIView()
    private let ribbonView = UIView()
    private var ribbonBackground: UIView?
    private let ribbonStack = UIStackView()
    private let badgeButton = UIButton(type: .custom)

    private var iconSize: CGFloat = 0
    private var lastBadgeSize: CGFloat = 0
    private var lastRibbonMeasureSize: CGFloat = -1
    private var lastRibbonMeasureSpec = RibbonSpec()
    private var showBadge = false
    private var ribbonSpec = RibbonSpec()
    private var lastIcon: UIImage?
    private var isPressed = false
    private var isLaunching = false
    /// The launch dim, latched optimistically the moment a
    /// single tap fires (Ann 2026-11-27, on device: the
    /// icon flashed back to full brightness between the
    /// press dim lifting and the model's isAppRunning
    /// engaging — the flag is only set halfway through
    /// runApp, after its pre-checks, while the press dim's
    /// linger had already run out). The latch bridges from
    /// the tap to the model's flag taking over; see
    /// updateModelLaunching for the handover, and the
    /// safety release in handleSingleTap for the paths
    /// that never engage the flag (already on stage, auth
    /// declined, alert dismissed).
    private var optimisticLaunch = false
    /// True once the model's flag has been seen on during
    /// this launch, so its later off is recognised as the
    /// launch ending rather than background noise.
    private var modelEngaged = false
    private var optimisticWorkItem: DispatchWorkItem?
    private var inMenu = false
    private var clearWorkItem: DispatchWorkItem?
    private weak var observedApp: LCAppModel?
    private var launchSink: AnyCancellable?

    private var onLaunch: ((CGRect?) -> Void)?
    private var onClose: (() -> Void)?
    private var menuProvider: (() -> UIMenu)?
    private var tapRecognizer: UITapGestureRecognizer?
    /// False when embedded in the two-column card
    /// (Ann 2026-12-13): the card owns tap and menu as
    /// one view, like the list banner, so the icon's
    /// own tap/menu must not also fire. Press feedback
    /// still lands on the icon (alpha fade, like the
    /// banner), driven by the card's touches. The
    /// badge button stays live either way.
    private var interactive = true

    private var badgeSize: CGFloat { min(max(iconSize * 0.4, 18), 34) }
    private var overhang: CGFloat { badgeSize * 0.25 }
    private var ribbonHeight: CGFloat { iconSize * 0.28 }
    private var ribbonGlyphSize: CGFloat { iconSize * 0.16 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        iconImageView.contentMode = .scaleAspectFit
        iconImageView.isUserInteractionEnabled = false
        iconContainer.clipsToBounds = true
        iconContainer.addSubview(iconImageView)

        ribbonView.clipsToBounds = true
        ribbonView.isUserInteractionEnabled = false
        ribbonStack.axis = .horizontal
        ribbonStack.alignment = .center
        ribbonView.addSubview(ribbonStack)
        iconContainer.addSubview(ribbonView)
        // The press/launch dim is a black veil over the icon, not
        // the icon's own transparency: a transparent icon blends
        // toward the page behind it and reads as a white haze in
        // light mode (Ann 2026-11-25), while the veil darkens the
        // artwork itself on any background.
        dimOverlay.backgroundColor = .black
        dimOverlay.alpha = 0
        dimOverlay.isUserInteractionEnabled = false
        iconContainer.addSubview(dimOverlay)
        addSubview(iconContainer)

        badgeButton.backgroundColor = .red
        badgeButton.tintColor = .white
        badgeButton.layer.shadowColor = UIColor.black.withAlphaComponent(0.25).cgColor
        badgeButton.layer.shadowRadius = 2
        badgeButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        badgeButton.layer.shadowOpacity = 1
        badgeButton.addTarget(self, action: #selector(handleBadgeTap), for: .touchUpInside)
        addSubview(badgeButton)

        // No double tap (Ann 2026-11-27: it went, in both
        // the grid and the list — the settings it opened
        // upstream and the windowed launch briefly tried
        // here both live in the long-press menu instead).
        // The single tap no longer waits for a double tap
        // to fail, so launches answer at once.
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self
        addGestureRecognizer(singleTap)
        tapRecognizer = singleTap

        let menu = UIContextMenuInteraction(delegate: self)
        addInteraction(menu)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(icon: UIImage, iconSize: CGFloat, showBadge: Bool, ribbon: RibbonSpec,
                   isLaunching: Bool, app: LCAppModel,
                   onLaunch: @escaping (CGRect?) -> Void,
                   onClose: @escaping () -> Void,
                   menuProvider: @escaping () -> UIMenu,
                   interactive: Bool = true) {
        self.interactive = interactive
        tapRecognizer?.isEnabled = interactive
        self.onLaunch = onLaunch
        self.onClose = onClose
        self.menuProvider = menuProvider
        updateModelLaunching(isLaunching)
        if observedApp !== app {
            // A recycled host starts clean for its new app.
            observedApp = app
            clearWorkItem?.cancel()
            clearWorkItem = nil
            isPressed = false
            optimisticWorkItem?.cancel()
            optimisticWorkItem = nil
            optimisticLaunch = false
            modelEngaged = false
            // The launch flag's last change can be swallowed
            // while the launched app covers the grid — SwiftUI
            // then never re-runs configure, and the dim outlives
            // the launch until a scroll forces a repaint (Ann
            // 2026-11-25: back home the icon was still hazed;
            // scrolling or switching tabs cleared it). So the
            // host also follows the model directly and lifts the
            // dim the moment the launch really ends, covered
            // or not.
            launchSink = app.$isAppRunning
                .receive(on: DispatchQueue.main)
                .sink { [weak self] running in
                    self?.updateModelLaunching(running)
                }
        }
        if self.iconSize != iconSize {
            self.iconSize = iconSize
            lastIcon = nil
            ribbonSpec = RibbonSpec()
        }
        if lastIcon !== icon {
            lastIcon = icon
            iconImageView.image = icon
        }
        if self.showBadge != showBadge {
            self.showBadge = showBadge
        }
        if ribbonSpec != ribbon {
            ribbonSpec = ribbon
            rebuildRibbon()
        }
        applyDim()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconContainer.frame = CGRect(x: 0, y: overhang, width: iconSize, height: iconSize)
        iconContainer.layer.cornerRadius = iconSize * 0.2667
        iconImageView.frame = iconContainer.bounds
        dimOverlay.frame = iconContainer.bounds
        ribbonView.frame = CGRect(x: 0, y: iconSize - ribbonHeight, width: iconSize, height: ribbonHeight)
        ribbonView.isHidden = !ribbonSpec.visible
        // The glass is drawn 6pt taller than the band and the band
        // clips the overflow, so the glass's bright top rim lands
        // above the visible area (Ann 2026-11-24).
        ribbonBackground?.frame = CGRect(x: 0, y: -6, width: iconSize, height: ribbonHeight + 6)
        ribbonStack.spacing = iconSize * 0.07
        // The glyph row is only re-measured when what it shows or
        // the size it shows at actually changed (Ann 2026-11-25:
        // re-measuring it on every layout pass did nothing —
        // remove it). The row hugs its content and sits centered
        // in the band, like the SwiftUI HStack it replaces.
        if lastRibbonMeasureSize != iconSize || lastRibbonMeasureSpec != ribbonSpec {
            lastRibbonMeasureSize = iconSize
            lastRibbonMeasureSpec = ribbonSpec
            let stackSize = ribbonStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            ribbonStack.frame = CGRect(x: (iconSize - stackSize.width) / 2,
                                       y: (ribbonHeight - stackSize.height) / 2,
                                       width: stackSize.width, height: stackSize.height)
        }
        let badgeCenter = CGPoint(x: iconSize - overhang, y: overhang * 2)
        badgeButton.frame = CGRect(x: badgeCenter.x - badgeSize / 2, y: badgeCenter.y - badgeSize / 2,
                                   width: badgeSize, height: badgeSize)
        badgeButton.layer.cornerRadius = badgeSize / 2
        // Same for the badge's image: it only depends on the
        // badge size, so it is only rebuilt when that changes
        // instead of being thrown away and re-created on every
        // layout pass (Ann 2026-11-25).
        if badgeSize != lastBadgeSize {
            lastBadgeSize = badgeSize
            badgeButton.setImage(UIImage(systemName: "xmark",
                                         withConfiguration: UIImage.SymbolConfiguration(pointSize: badgeSize * 0.5, weight: .bold)),
                                 for: .normal)
        }
        badgeButton.isHidden = !showBadge
    }

    private func rebuildRibbon() {
        ribbonBackground?.removeFromSuperview()
        ribbonBackground = nil
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            let effect = UIGlassEffect(style: .regular)
            effect.tintColor = UIColor.black.withAlphaComponent(0.3)
            let glass = UIVisualEffectView(effect: effect)
            ribbonView.insertSubview(glass, at: 0)
            ribbonBackground = glass
        } else {
            let band = UIView()
            band.backgroundColor = UIColor.black.withAlphaComponent(0.45)
            ribbonView.insertSubview(band, at: 0)
            ribbonBackground = band
        }
        for subview in ribbonStack.arrangedSubviews {
            ribbonStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        func glyph(_ systemName: String) {
            let config = UIImage.SymbolConfiguration(pointSize: ribbonGlyphSize, weight: .bold)
            let imageView = UIImageView(image: UIImage(systemName: systemName, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal))
            imageView.contentMode = .center
            ribbonStack.addArrangedSubview(imageView)
        }
        // Banner order: shared, JIT, 32, lock ("32" replaces the
        // bolt for 32-bit apps — the two never show together).
        if ribbonSpec.shared { glyph("arrowshape.turn.up.left.fill") }
        if ribbonSpec.jit { glyph("bolt.fill") }
        if ribbonSpec.is32 {
            let label = UILabel()
            label.text = "32"
            label.font = .systemFont(ofSize: ribbonGlyphSize * 0.92, weight: .bold)
            label.textColor = .white
            ribbonStack.addArrangedSubview(label)
        }
        if ribbonSpec.locked { glyph("lock.fill") }
        setNeedsLayout()
    }

    // MARK: Press feedback (mirrors the banner's and the home
    // screen's: the icon just dims to 0.7, no shrink, and stays
    // dimmed for the whole launch).

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive else { super.touchesBegan(touches, with: event); return }
        clearWorkItem?.cancel()
        clearWorkItem = nil
        setPressed(true)
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive else { super.touchesEnded(touches, with: event); return }
        // The tap fires as the touch ends and the launch
        // latch takes over the dimming (see handleSingleTap);
        // hold the press dim a beat past the lift so the two
        // meet with no gap.
        let work = DispatchWorkItem { [weak self] in self?.setPressed(false) }
        clearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard interactive else { super.touchesCancelled(touches, with: event); return }
        // A scroll or the context menu taking over cancels the
        // touch: clear immediately, no linger.
        clearWorkItem?.cancel()
        clearWorkItem = nil
        setPressed(false)
        super.touchesCancelled(touches, with: event)
    }

    private func setPressed(_ pressed: Bool) {
        isPressed = pressed
        applyDim()
    }

    /// The model's launch flag, from configure or from the
    /// direct subscription — the handover point for the
    /// optimistic latch. When the flag comes on, the model
    /// owns the dim and the latch steps aside; when it goes
    /// off again after having been on, the launch is over.
    private func updateModelLaunching(_ running: Bool) {
        if running {
            modelEngaged = true
            optimisticWorkItem?.cancel()
            optimisticWorkItem = nil
            optimisticLaunch = false
        } else if modelEngaged {
            modelEngaged = false
        }
        isLaunching = running
        applyDim()
    }

    private func applyDim() {
        let active = (isPressed || isLaunching || optimisticLaunch) && !inMenu
        if interactive {
            // 3/4/5-column grid: black veil over the
            // icon, badge faded with it, as before.
            // Reset the card-mode icon fade so a host
            // recycled out of a card never stays faded.
            iconImageView.alpha = 1
            dimOverlay.alpha = active ? 0.3 : 0
            badgeButton.alpha = active ? 0.7 : 1
        } else {
            // Two-column card, exactly like the list
            // banner (Ann 2026-12-13): the card itself
            // does not dim and the icon wears no black
            // veil — the icon alone fades to 0.7 while
            // pressed or running, with the banner's
            // spring. The close badge stays at full
            // alpha: it is a button and must stay
            // readable (the banner has no counterpart
            // on the icon). The latch state tracks
            // underneath either way, so a host recycled
            // between modes mid-launch re-derives
            // correctly; configure re-runs this on
            // every mode switch.
            dimOverlay.alpha = 0
            badgeButton.alpha = 1
            let alpha: CGFloat = active ? 0.7 : 1
            guard iconImageView.alpha != alpha else { return }
            UIView.animate(withDuration: 0.35, delay: 0,
                           usingSpringWithDamping: 0.62,
                           initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.iconImageView.alpha = alpha
            }
        }
    }

    // MARK: Taps

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Taps that land on the close badge belong to the badge
        // alone: no launch, no settings, whatever the tap count.
        if showBadge, badgeButton.frame.contains(touch.location(in: self)) {
            return false
        }
        return true
    }

    /// Latch the launch dim NOW, before the launch flow
    /// starts: the model's flag only engages halfway
    /// through runApp, and the press dim's linger may
    /// already be spent by the time it does — the gap
    /// between them was the flash (Ann 2026-11-27). The
    /// latch hands over when the flag engages (see
    /// updateModelLaunching); the 2s safety release
    /// covers launches that never engage it (the app was
    /// already on stage, auth was declined, the
    /// run-anyway alert was dismissed).
    private func latchLaunchDim() {
        optimisticLaunch = true
        applyDim()
        optimisticWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.optimisticLaunch = false
            self.applyDim()
        }
        optimisticWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    @objc private func handleSingleTap() {
        latchLaunchDim()
        // The tapped icon's frame in window coordinates: a running
        // app's window grows out of it (iOS-style entrance).
        let rect = iconContainer.convert(iconContainer.bounds, to: nil)
        onLaunch?(rect)
    }

    @objc private func handleBadgeTap() {
        onClose?()
    }

    /// Card mode: the card's touches drive the icon's
    /// press fade (the icon host itself receives no
    /// touches there — see applyDim).
    func setCardPressed(_ pressed: Bool) {
        setPressed(pressed)
    }

    /// Card mode: the card's tap launches; the icon
    /// still latches the launch state so the fade
    /// holds through the launch, like the banner's
    /// running state.
    func noteLaunchTap() {
        latchLaunchDim()
    }

    /// Card mode: the card's menu lifts undimmed.
    func setInMenu(_ inMenu: Bool) {
        self.inMenu = inMenu
        applyDim()
    }

    var badgeFrameInSuperview: CGRect {
        showBadge ? badgeButton.frame.offsetBy(dx: frame.minX, dy: frame.minY) : .zero
    }

    var iconRectInWindow: CGRect {
        iconContainer.convert(iconContainer.bounds, to: nil)
    }

    // MARK: Context menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        // In the two-column card the card owns the menu;
        // the icon must not also present its own.
        guard interactive else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.menuProvider?()
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        // The lift shows this view undimmed even if it was pressed
        // (or mid-launch) when the hold began.
        inMenu = true
        applyDim()
        return targetedPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        targetedPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                willEndFor configuration: UIContextMenuConfiguration,
                                animator: UIContextMenuInteractionAnimating?) {
        inMenu = false
        applyDim()
    }

    private func targetedPreview() -> UITargetedPreview? {
        // The icon may already be off screen (app removed
        // while the menu was open); UITargetedPreview(view:)
        // throws then.
        guard window != nil else { return nil }
        // The visible shape is the icon's rounded rect plus the
        // badge's circle — exactly what is on screen, so the
        // platter has nothing extra to show or clip.
        let params = UIPreviewParameters()
        let path = UIBezierPath(roundedRect: iconContainer.frame, cornerRadius: iconSize * 0.2667)
        if showBadge {
            path.append(UIBezierPath(ovalIn: badgeButton.frame))
        }
        params.visiblePath = path
        params.backgroundColor = .clear
        return UITargetedPreview(view: self, parameters: params)
    }
}

/// SwiftUI wrapper for LCGridIconHostView; also builds the
/// long-press menu as a UIMenu with the same items, in the same
/// order, as the banner's context menu.
private struct LCGridIconHost: UIViewRepresentable {
    let app: LCAppModel
    let iconSize: CGFloat
    let darkModeIcon: Bool
    let isRunning: Bool
    let actions: LCAppGridActions
    let onUninstall: () -> Void

    func makeUIView(context: Context) -> LCGridIconHostView {
        let view = LCGridIconHostView()
        configure(view)
        return view
    }

    func updateUIView(_ uiView: LCGridIconHostView, context: Context) {
        configure(uiView)
    }

    private func configure(_ view: LCGridIconHostView) {
        view.configure(
            icon: app.appInfo.iconIsDarkIcon(darkModeIcon),
            iconSize: iconSize,
            showBadge: isRunning,
            ribbon: .init(shared: app.uiIsShared,
                          jit: app.uiIsJITNeeded && !app.uiIs32bit,
                          is32: app.uiIs32bit,
                          locked: app.uiIsLocked && !app.uiIsHidden),
            isLaunching: app.isAppRunning,
            app: app,
            onLaunch: { rect in actions.onLaunch(app, rect) },
            onClose: { actions.onCloseRunning(app) },
            menuProvider: { Self.buildMenu(app: app, actions: actions, onUninstall: onUninstall) }
        )
    }

    static func buildMenu(app: LCAppModel, actions: LCAppGridActions, onUninstall: @escaping () -> Void) -> UIMenu {
        var rest: [UIMenuElement] = []
        if !app.uiIsShared, app.uiSelectedContainer != nil {
            rest.append(UIAction(title: "lc.appBanner.openDataFolder".loc,
                                 image: UIImage(systemName: "folder")) { _ in
                actions.onOpenDataFolder(app)
            })
        }
        if #available(iOS 16.0, *) {
            // The toggle item names the mode it launches
            // INTO (Ann 2026-11-27: the upstream titles
            // "Run" / "Multitask" hid that the first is a
            // single-task launch).
            rest.append(UIAction(
                title: app.shouldLaunchInMultitaskMode ? "lc.appBanner.runSingleTask".loc : "lc.appBanner.runMultitask".loc,
                image: UIImage(systemName: app.shouldLaunchInMultitaskMode ? "play.fill" : "macwindow.badge.plus")
            ) { _ in
                actions.onLaunchMultitaskToggle(app)
            })
            rest.append(UIAction(
                title: "lc.appBanner.runSmallWindow".loc,
                image: UIImage(systemName: "macwindow")
            ) { _ in
                actions.onLaunchSmallWindow(app)
            })
        }
        rest.append(UIMenu(title: "lc.appBanner.addToHomeScreen".loc,
                           image: UIImage(systemName: "plus.app"),
                           children: [
                            UIAction(title: "lc.appBanner.copyLaunchUrl".loc,
                                     image: UIImage(systemName: "link")) { _ in
                                actions.onCopyLaunchUrl(app)
                            },
                            UIAction(title: "lc.appBanner.saveAppIcon".loc,
                                     image: UIImage(systemName: "square.and.arrow.down")) { _ in
                                Task { await actions.onSaveIcon(app) }
                            },
                            UIAction(title: "lc.appBanner.createAppClip".loc,
                                     image: UIImage(systemName: "appclip")) { _ in
                                Task { await actions.onCreateAppClip(app) }
                            },
                           ]))
        rest.append(UIAction(title: "lc.tabView.settings".loc,
                             image: UIImage(systemName: "gear")) { _ in
            actions.onOpenSettings(app)
        })
        if !app.uiIsShared {
            rest.append(UIAction(title: "lc.appBanner.uninstall".loc,
                                 image: UIImage(systemName: "trash"),
                                 attributes: .destructive) { _ in
                onUninstall()
            })
        }
        if app.uiContainers.count > 1 {
            let containers = UIMenu(title: "Containers", children: app.uiContainers.map { container in
                UIAction(title: container.name,
                         state: container == app.uiSelectedContainer ? .on : .off) { _ in
                    app.uiSelectedContainer = container
                }
            })
            // An inline group renders with separators around it —
            // the UIMenu form of the SwiftUI menu's Divider below
            // the Containers submenu.
            return UIMenu(children: [containers, UIMenu(title: "", options: .displayInline, children: rest)])
        }
        return UIMenu(children: rest)
    }
}

private struct LCAppGridCell: View {
    @ObservedObject var app: LCAppModel
    let iconSize: CGFloat
    let darkModeIcon: Bool
    let actions: LCAppGridActions
    let onUninstall: () -> Void

    // Close-badge diameter, scaled with the icon (0.4x, clamped).
    private var badgeSize: CGFloat {
        min(max(iconSize * 0.4, 18), 34)
    }
    // The UIKit icon host is a quarter-badge larger than the icon
    // on the top and right so the badge fits inside it; the offset
    // below puts the icon itself back on the exact spot it occupied
    // before the host existed, and the reduced spacing keeps the
    // icon-to-name gap at its old 6pt.
    private var hostSize: CGFloat { iconSize + badgeSize * 0.25 }

    var body: some View {
        VStack(spacing: 6 - badgeSize * 0.125) {
            LCGridIconHost(app: app,
                           iconSize: iconSize,
                           darkModeIcon: darkModeIcon,
                           isRunning: actions.isRunning(app),
                           actions: actions,
                           onUninstall: onUninstall)
                .frame(width: hostSize, height: hostSize)
                .offset(x: badgeSize * 0.125, y: -badgeSize * 0.125)

            Text(app.displayName)
                .font(.footnote)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .top)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Two-column card cell (Ann 2026-12-13), matching the
/// reference two-column layout: 76pt card, 24pt corners,
/// fixed 48pt icon on the left (the icon-size setting
/// only governs the 3/4/5-column grid), name over
/// version, and a pastel wash of the icon's own average
/// color. The whole card is ONE UIKit view, like the
/// list banner (Ann 2026-12-13, on device: long-press
/// only worked on the icon when the card was SwiftUI
/// pieces): tap, long-press menu, preview lift and
/// press feedback all belong to the card; the icon host
/// inside only draws the icon, ribbon and close badge.
private struct LCAppGridCardCell: View {
    @ObservedObject var app: LCAppModel
    let darkModeIcon: Bool
    let actions: LCAppGridActions
    let onUninstall: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        LCGridCardHost(app: app,
                       darkModeIcon: darkModeIcon,
                       dark: colorScheme == .dark,
                       actions: actions,
                       onUninstall: onUninstall)
            .frame(height: 76)
    }
}

private struct LCGridCardHost: UIViewRepresentable {
    let app: LCAppModel
    let darkModeIcon: Bool
    let dark: Bool
    let actions: LCAppGridActions
    let onUninstall: () -> Void

    func makeUIView(context: Context) -> LCGridCardHostView {
        let view = LCGridCardHostView()
        configure(view)
        return view
    }

    func updateUIView(_ uiView: LCGridCardHostView, context: Context) {
        configure(uiView)
    }

    private func configure(_ view: LCGridCardHostView) {
        view.configure(app: app,
                       darkModeIcon: darkModeIcon,
                       dark: dark,
                       isRunning: actions.isRunning(app),
                       actions: actions,
                       onUninstall: onUninstall)
    }
}

/// The two-column card as one UIKit view: gradient
/// wash, icon host, name and version are all subviews;
/// one tap recognizer and one context-menu interaction
/// on the card itself, exactly like the list banner.
private final class LCGridCardHostView: UIView, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private let gradientLayer = CAGradientLayer()
    private let iconHost = LCGridIconHostView()
    private let nameLabel = UILabel()
    private let versionLabel = UILabel()

    private let iconSize: CGFloat = 48
    private var badgeSize: CGFloat { min(max(iconSize * 0.4, 18), 34) }
    private var hostSize: CGFloat { iconSize + badgeSize * 0.25 }

    private var onLaunch: ((CGRect?) -> Void)?
    private var onClose: (() -> Void)?
    private var menuProvider: (() -> UIMenu)?
    private var isRunning = false
    private var bottomColor: UIColor = .systemBackground
    private var clearWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 24
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        clipsToBounds = true
        layer.addSublayer(gradientLayer)
        addSubview(iconHost)

        // Dynamic Type, capped at the xLarge sizes so
        // the fixed 76pt card never bursts
        // (Ann 2026-12-13): name body semibold capped
        // at 20, version subheadline capped at 18.
        nameLabel.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 20)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = .label
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.numberOfLines = 1
        addSubview(nameLabel)

        versionLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 15), maximumPointSize: 18)
        versionLabel.adjustsFontForContentSizeCategory = true
        // Near-black like the reference, not secondary
        // gray; label color keeps it near-white in
        // dark mode (Ann 2026-12-13).
        versionLabel.textColor = UIColor.label.withAlphaComponent(0.85)
        versionLabel.lineBreakMode = .byTruncatingTail
        versionLabel.numberOfLines = 1
        addSubview(versionLabel)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.delegate = self
        addGestureRecognizer(tap)
        addInteraction(UIContextMenuInteraction(delegate: self))

        // One VoiceOver button for the whole card.
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "lc.appBanner.run".loc
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(app: LCAppModel, darkModeIcon: Bool, dark: Bool,
                   isRunning: Bool, actions: LCAppGridActions,
                   onUninstall: @escaping () -> Void) {
        self.isRunning = isRunning
        onLaunch = { rect in actions.onLaunch(app, rect) }
        onClose = { actions.onCloseRunning(app) }
        menuProvider = { LCGridIconHost.buildMenu(app: app, actions: actions, onUninstall: onUninstall) }

        let base = LCGridCardColor.baseColor(app: app, darkModeIcon: darkModeIcon)
        let top = LCGridCardColor.wash(base, dark: dark, top: true)
        bottomColor = LCGridCardColor.wash(base, dark: dark, top: false)
        gradientLayer.colors = [top.cgColor, bottomColor.cgColor]
        layer.borderColor = UIColor.white.withAlphaComponent(dark ? 0.12 : 0.7).cgColor

        // Embedded: the card owns tap/menu; the
        // icon host draws icon, ribbon and badge, and
        // its badge button stays live.
        iconHost.configure(
            icon: app.appInfo.iconIsDarkIcon(darkModeIcon),
            iconSize: iconSize,
            showBadge: isRunning,
            ribbon: .init(shared: app.uiIsShared,
                          jit: app.uiIsJITNeeded && !app.uiIs32bit,
                          is32: app.uiIs32bit,
                          locked: app.uiIsLocked && !app.uiIsHidden),
            isLaunching: app.isAppRunning,
            app: app,
            onLaunch: { rect in actions.onLaunch(app, rect) },
            onClose: { actions.onCloseRunning(app) },
            menuProvider: { LCGridIconHost.buildMenu(app: app, actions: actions, onUninstall: onUninstall) },
            interactive: false
        )

        nameLabel.text = app.displayName
        versionLabel.text = app.version
        accessibilityLabel = "\(app.displayName), \(app.version)"
        // The badge is merged into the card element,
        // so closing stays reachable as a custom
        // action (UIKit's, available at 15.0).
        accessibilityCustomActions = isRunning
            ? [UIAccessibilityCustomAction(name: "lc.common.close".loc,
                                           target: self,
                                           selector: #selector(handleAccessibilityClose))]
            : nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientLayer.frame = bounds
        // Icon left edge at 12; the host is a
        // quarter-badge taller than the icon, nudged
        // up so the icon itself centers in the card.
        iconHost.frame = CGRect(x: 12,
                                y: (bounds.height - hostSize) / 2 - badgeSize * 0.125,
                                width: hostSize, height: hostSize)
        let textX = 12 + hostSize + 4
        let textWidth = max(bounds.width - textX - 10, 0)
        let nameHeight = nameLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let versionHeight = versionLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let textY = (bounds.height - nameHeight - 3 - versionHeight) / 2
        nameLabel.frame = CGRect(x: textX, y: textY, width: textWidth, height: nameHeight)
        versionLabel.frame = CGRect(x: textX, y: textY + nameHeight + 3, width: textWidth, height: versionHeight)
    }

    // MARK: Press feedback (icon fade, like the banner)
    //
    // The card itself never dims — exactly like the
    // list banner, only the icon fades to 0.7 while
    // pressed or running (Ann 2026-12-13). The card's
    // touches drive the icon host's pressed state;
    // the launch latch takes over on tap.

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        clearWorkItem?.cancel()
        clearWorkItem = nil
        iconHost.setCardPressed(true)
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Hold the press fade a beat past the lift so
        // it meets the launch latch with no gap (the
        // grid icon's own linger, same reason).
        let work = DispatchWorkItem { [weak self] in self?.iconHost.setCardPressed(false) }
        clearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        // Scroll or the context menu taking over: clear
        // immediately, no linger, no launch.
        clearWorkItem?.cancel()
        clearWorkItem = nil
        iconHost.setCardPressed(false)
        super.touchesCancelled(touches, with: event)
    }

    // MARK: Tap

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Taps on the close badge belong to the badge
        // alone: close, never launch.
        if isRunning, iconHost.badgeFrameInSuperview.contains(touch.location(in: self)) {
            return false
        }
        return true
    }

    @objc private func handleTap() {
        iconHost.noteLaunchTap()
        onLaunch?(iconHost.iconRectInWindow)
    }

    @objc private func handleAccessibilityClose() -> Bool {
        onClose?()
        return true
    }

    override func accessibilityActivate() -> Bool {
        iconHost.noteLaunchTap()
        onLaunch?(iconHost.iconRectInWindow)
        return true
    }

    // MARK: Context menu (whole card, like the banner)

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.menuProvider?()
        }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        // The card may already be off screen (removed
        // in the same instant the hold began); the
        // targeted preview's container must be in a
        // window or UIKit throws (Ann 2026-12-13).
        guard (superview ?? self).window != nil else { return nil }
        // Lift undimmed, whole card in one snapshot.
        // Unlike the list banner, no width is added:
        // the banner is a full row wide, so its +10pt
        // stretch is ~2.5% and invisible, but on a
        // half-row card (~193pt) the same +10pt is
        // ~5% and visibly squashes the icon
        // (Ann 2026-12-13, device screenshot).
        clearWorkItem?.cancel()
        clearWorkItem = nil
        iconHost.setCardPressed(false)
        iconHost.setInMenu(true)
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = bottomColor
            .lcCompositedOverSystemBackground(traitCollection: traitCollection)
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: 24)
        let renderer = UIGraphicsImageRenderer(bounds: bounds)
        let snapshot = renderer.image { _ in
            UIColor.systemBackground.setFill()
            UIRectFill(bounds)
            drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        let snapshotView = UIImageView(image: snapshot)
        snapshotView.frame = bounds
        // UIKit scales a half-row preview up toward the
        // menu width: on Ann's 430pt phone the 193x76
        // card lifted at ~230x88, about 1.14x (measured
        // from her 2026-12-13 screenshot; the snapshot
        // then was 203 wide, 230/203 ~= 1.13, height
        // 88/76 ~= 1.16). Counter-scale by the inverse
        // so the lifted card matches the card in place.
        // Expressed against the ~220pt width UIKit
        // seems to aim for (193 * 1.14) so narrower
        // cards on smaller phones counter-scale more;
        // the 220 is an estimate from one screenshot
        // and may need calibration on device.
        let counterScale = min(1, bounds.width / 220)
        // UIKit also pulls the lifted preview toward
        // the screen center: with the size fixed, Ann's
        // 2026-12-14 screenshots (430pt wide) measure
        // the left column ~4pt too far right and the
        // right column ~6pt too far left, icon still
        // 48pt. Counter with a horizontal offset
        // proportional to the card center's distance
        // from the window center (about -5pt for the
        // left column, +5pt for the right at 0.05);
        // the coefficient is calibrated from that one
        // pair of screenshots and may need tuning.
        // `center` is in superview coordinates, so the
        // window center is converted into the same
        // space before comparing. No window, no offset;
        // vertical position is left alone.
        var targetCenter = center
        if let superview, let window = superview.window {
            let windowCenter = superview.convert(
                CGPoint(x: window.bounds.midX, y: window.bounds.midY),
                from: window)
            targetCenter.x += (center.x - windowCenter.x) * 0.05
        }
        let target = UIPreviewTarget(
            container: superview ?? self,
            center: targetCenter,
            transform: CGAffineTransform(scaleX: counterScale, y: counterScale))
        return UITargetedPreview(view: snapshotView, parameters: parameters, target: target)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        // The card may already be off screen (removed
        // while the menu was open);
        // UITargetedPreview(view:) throws then
        // (Ann 2026-12-13).
        guard window != nil else { return nil }
        // No counter-scale here: this preview is the
        // card itself, so UIKit animates the platter
        // back onto the card's real frame; a transform
        // would land it at the wrong size.
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: bounds, cornerRadius: 24)
        return UITargetedPreview(view: self, parameters: parameters)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                willEndFor configuration: UIContextMenuConfiguration,
                                animator: UIContextMenuInteractionAnimating?) {
        iconHost.setInMenu(false)
    }
}

/// Card background color for the two-column grid
/// (Ann 2026-12-13): the icon's average color washed
/// out to a pastel, top a touch lighter than the
/// bottom, like the reference. Icons that average out
/// near-white, near-black or gray (white artwork with
/// a dark glyph and friends) fall back to the shared
/// bundle-id card color, washed the same way, so those
/// cards still tell apart. Results are cached per app
/// and icon variant; scrolling never re-samples.
private enum LCGridCardColor {
    private static var cache: [String: UIColor] = [:]

    static func baseColor(app: LCAppModel, darkModeIcon: Bool) -> UIColor {
        // Same image the cell displays; appInfo memory-
        // caches it, so this is the same cheap lookup
        // the icon host already makes. The cache key
        // carries the icon object's identity and the app
        // version (Ann 2026-12-13 review): a replaced
        // icon or an updated app recolors the card
        // instead of keeping the old tint until restart.
        // A missing icon caches the fallback under a
        // "none" key, so redraws do not retry sampling;
        // once an icon exists its identity key misses
        // and the real color takes over.
        let icon = app.appInfo.iconIsDarkIcon(darkModeIcon)
        let prefix = app.bundleIdentifier + (darkModeIcon ? "|dark|" : "|light|")
        let iconKey: String
        if let icon, icon.size.width > 0, icon.size.height > 0 {
            iconKey = "\(ObjectIdentifier(icon))|\(app.version)"
        } else {
            iconKey = "none|\(app.version)"
        }
        let key = prefix + iconKey
        if let cached = cache[key] { return cached }
        let base: UIColor
        if let icon, icon.size.width > 0, icon.size.height > 0,
           let average = averageColor(of: icon), isUsable(average) {
            base = average
        } else {
            base = UIColor(lcCardColor(forKey: app.bundleIdentifier))
        }
        // Drop this app's stale entries so replaced
        // icons do not accumulate.
        for stale in cache.keys where stale.hasPrefix(prefix) && stale != key {
            cache.removeValue(forKey: stale)
        }
        cache[key] = base
        return base
    }

    /// Pastel wash for light mode (about two-thirds
    /// white, the top edge a little more); in dark mode
    /// the same base is pressed down with black instead,
    /// so the card stays a dark tint under light text.
    static func wash(_ base: UIColor, dark: Bool, top: Bool) -> UIColor {
        if dark {
            return mix(base, with: .black, amount: top ? 0.62 : 0.72)
        }
        return mix(base, with: .white, amount: top ? 0.76 : 0.68)
    }

    private static func mix(_ color: UIColor, with other: UIColor, amount: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        color.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * amount,
                       green: g1 + (g2 - g1) * amount,
                       blue: b1 + (b2 - b1) * amount,
                       alpha: 1)
    }

    /// Too white, too black or too gray to tint a card.
    /// White means every channel is high: HSB brightness
    /// is the max channel, so a saturated blue or orange
    /// (one channel at 1.0) used to read as "too white"
    /// and fall back (Ann 2026-12-13 review). The min
    /// channel separates white artwork from vivid color;
    /// low saturation still catches gray.
    private static func isUsable(_ color: UIColor) -> Bool {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return min(red, green, blue) < 0.92
            && brightness > 0.10
            && saturation > 0.10
    }

    /// Plain average over a 16x16 downscale, skipping
    /// (near-)transparent pixels.
    private static func averageColor(of image: UIImage) -> UIColor? {
        guard let cgImage = image.cgImage else { return nil }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.1 else { continue }
            // Undo premultiplication.
            red += Double(pixels[index]) / 255 / alpha
            green += Double(pixels[index + 1]) / 255 / alpha
            blue += Double(pixels[index + 2]) / 255 / alpha
            count += 1
        }
        guard count > 0 else { return nil }
        return UIColor(red: min(red / count, 1),
                       green: min(green / count, 1),
                       blue: min(blue / count, 1),
                       alpha: 1)
    }
}

struct LCAppGridSkeletonCell: View {
    // Two-column mode gets a card-shaped placeholder
    // (Ann 2026-12-13).
    var cardStyle = false

    var body: some View {
        if cardStyle {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.gray.opacity(0.3))
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 8) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.gray.opacity(0.3))
                        .frame(width: 72, height: 14)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.gray.opacity(0.3))
                        .frame(width: 44, height: 12)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(height: 76)
            .background(Color.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        } else {
            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.gray.opacity(0.3))
                    .aspectRatio(1, contentMode: .fit)
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.gray.opacity(0.3))
                    .frame(height: 12)
                    .padding(.horizontal, 8)
            }
        }
    }
}

// MARK: - App layout settings

/// Unified app layout (Ann 2026-12-13): one column
/// count for every layout — 1 is the list, 2 the
/// two-column cards, 3-5 the grid. Existing installs
/// derive their count from the old list/grid switch
/// until they pick one here; picking writes the new
/// count, marks the migration done, and keeps the old
/// switch in sync for downgrades. See LCAppListView.
struct LCAppLayoutSettingsView: View {
    @AppStorage("LCAppListGridMode", store: LCUtils.appGroupUserDefault) private var gridMode = false
    @AppStorage("LCAppGridColumns", store: LCUtils.appGroupUserDefault) private var gridColumns = 5
    @AppStorage("LCAppLayoutMigrated", store: LCUtils.appGroupUserDefault) private var layoutMigrated = false
    @AppStorage("LCAppGridIconSize", store: LCUtils.appGroupUserDefault) private var gridIconSize = 0

    private var layoutColumns: Int {
        if layoutMigrated {
            return min(max(gridColumns, 1), 5)
        }
        return gridMode ? min(max(gridColumns, 2), 5) : 1
    }

    private var layoutColumnsBinding: Binding<Int> {
        Binding(
            get: { layoutColumns },
            set: { newValue in
                gridColumns = min(max(newValue, 1), 5)
                gridMode = newValue > 1
                layoutMigrated = true
            }
        )
    }

    // Centered card content (Ann 2026-12-14); the
    // dimmed backdrop and tap-outside-to-close live in
    // LCAppListView, same as the breathing-light color
    // picker. No Done button: picks apply on the tap.
    var body: some View {
        VStack(spacing: 16) {
            Text("lc.appList.appLayout".loc)
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("lc.appGrid.columns".loc)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Picker("lc.appGrid.columns".loc, selection: layoutColumnsBinding) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                    Text("4").tag(4)
                    Text("5").tag(5)
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("lc.appGrid.iconSize".loc)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Picker("lc.appGrid.iconSize".loc, selection: $gridIconSize) {
                    Text("lc.appGrid.iconSize.large".loc).tag(0)
                    Text("lc.appGrid.iconSize.medium".loc).tag(1)
                    Text("lc.appGrid.iconSize.small".loc).tag(2)
                }
                .pickerStyle(.segmented)
            }
            // The list and the two-column cards fix
            // their icon size (Ann 2026-12-13); gray
            // the size picker out instead of letting
            // it look broken. The chosen size is kept
            // and applies again at 3-5 columns.
            .disabled(layoutColumns <= 2)
            .opacity(layoutColumns <= 2 ? 0.5 : 1)
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 24)
                .fill(Color(uiColor: .systemBackground))
        )
        .shadow(color: Color.black.opacity(0.25), radius: 24, y: 8)
    }
}

// MARK: - Icon export helper

/// Presents a document picker to export a generated app icon, mirroring what
/// the banner view controller does for "Save App Icon".
final class LCIconExportHelper: NSObject, UIDocumentPickerDelegate {
    private static let shared = LCIconExportHelper()
    private var temporaryDirectory: URL?

    static func exportPNG(imageData: Data, fileName: String) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent(fileName)
        try imageData.write(to: fileURL, options: .atomic)
        shared.temporaryDirectory = directory

        DispatchQueue.main.async {
            guard let presenter = Self.topViewController(), presenter.presentedViewController == nil else {
                shared.cleanup()
                return
            }
            let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            picker.delegate = shared
            presenter.present(picker, animated: true)
        }
    }

    static func topViewController() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var controller = keyWindow?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }

    private func cleanup() {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        cleanup()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        cleanup()
    }
}
