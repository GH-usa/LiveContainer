//
//  LCSourceAppBanner.swift
//  LiveContainerSwiftUI
//
//  Split out of LCAltStoreSourcesView.swift (2026-11-26 refactor,
//  stage 4: pure move). The old per-source section header that
//  shared this file was deleted the same evening, when the
//  sources segment switched to filter chips + flat cards
//  (Ann 2026-11-26, second redesign round).
//
//  The card itself is UIKit (Ann 2026-12-11), written the
//  same way as the app-list card (LCAppBanner): one root
//  view owns the background, icon, labels and buttons, and
//  UIContextMenuInteraction sits on that same root view —
//  so a long press anywhere on the card, buttons included,
//  opens the menu, while the buttons keep their own taps.
//  The SwiftUI struct below is only the bridge: it observes
//  the download helper / downloads store and hands the
//  view controller a fresh configuration on every render.
//

import Foundation
import SwiftUI
import UIKit

struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    /// The source's name rides on its own badge line
    /// under the app name — in EVERY list, single-source
    /// browsing included (Ann 2026-11-27: the badge used
    /// to be flat-lists-only because the chip already
    /// named the source, but the chip selection persists
    /// across visits and scrolls away with the content,
    /// leaving badgeless cards that read as a bug; one
    /// rule, no exceptions, won).
    let buttonState: LCSourceAppButtonState
    /// Re-asks for the button state whenever the detail
    /// page renders: the row's own button uses the value
    /// above (the list re-renders often enough), but the
    /// pushed detail page would otherwise keep the state
    /// from the moment it was opened.
    let liveState: () -> LCSourceAppButtonState
    let action: () -> Void
    let copyAction: () -> Void
    /// Long-press "SideStore 签名安装" (Ann 2026-12-12):
    /// nil when the latest version has no download URL,
    /// same condition as the copy button.
    let sideStoreInstallAction: (() -> Void)?
    let ignoreAction: (() -> Void)?
    /// Lifts this version's ignore (Ann 2026-11-27);
    /// offered exactly when ignoreAction is not.
    let unignoreAction: (() -> Void)?
    let installVersionAction: (AltStoreSourceAppVersion) -> Void

    @AppStorage("dynamicColors") private var dynamicColors = true
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @ObservedObject private var store = LCDownloadStore.shared
    @ObservedObject private var iconCache = SourceIconCache.shared
    @State private var showDetail = false

    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        // Ours, not the source file's (Ann 2026-11-26):
        // MD5-of-bundle-id, see AltStoreSourceApp.lcCardColor.
        return app.lcCardColor
    }

    /// The kept package for the version this button would
    /// install (cloud button). The Ignored button is a
    /// toggle, not an install path: it must not be
    /// pre-empted by the cloud button (Ann 2026-11-27).
    private var storedPackageURL: URL? {
        guard buttonState == .get || buttonState == .update,
              let version = app.latestVersion?.version,
              let package = store.packages.first(where: {
                  $0.isComplete && $0.bundleID == app.bundleIdentifier && $0.version == version
              }) else { return nil }
        return store.fileURL(for: package)
    }

    private var configuration: LCSourceBannerConfiguration {
        let phase = downloadHelper.sourceInstallStates[app.bundleIdentifier]
        return LCSourceBannerConfiguration(
            app: app,
            source: source,
            buttonState: buttonState,
            dynamicColors: dynamicColors,
            primaryColor: UIColor(primaryColor),
            textColor: UIColor(primaryColor.readableTextColor()),
            phase: phase,
            statusText: phase.map {
                lcSourceInstallStatusText(phase: $0, bundleID: app.bundleIdentifier, helper: downloadHelper)
            },
            downloadProgress: downloadHelper.downloadProgress,
            isPaused: downloadHelper.isPaused,
            isActiveHere: phase == .downloading && downloadHelper.activeSourceBundleID == app.bundleIdentifier,
            storedPackageURL: storedPackageURL,
            iconRetryGeneration: iconCache.retryGeneration,
            downloadHelper: downloadHelper,
            action: action,
            copyAction: copyAction,
            sideStoreInstallAction: sideStoreInstallAction,
            ignoreAction: ignoreAction,
            unignoreAction: unignoreAction,
            onTap: { showDetail = true }
        )
    }

    var body: some View {
        LCSourceAppBannerRepresentable(configuration: configuration)
            .background {
                NavigationLink(isActive: $showDetail) {
                    LCSourceAppDetailView(
                        app: app,
                        source: source,
                        stateProvider: liveState,
                        action: action,
                        copyAction: copyAction,
                        installVersionAction: installVersionAction
                    )
                } label: {
                    EmptyView()
                }
                .hidden()
            }
    }
}

private struct LCSourceAppBannerRepresentable: UIViewControllerRepresentable {
    let configuration: LCSourceBannerConfiguration

    func makeUIViewController(context: Context) -> LCSourceBannerViewController {
        LCSourceBannerViewController(configuration: configuration)
    }

    func updateUIViewController(_ uiViewController: LCSourceBannerViewController, context: Context) {
        uiViewController.update(configuration: configuration)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: LCSourceBannerViewController, context: Context) -> CGSize? {
        guard let width = proposal.width else {
            return nil
        }
        return CGSize(width: width, height: LCSourceBannerRootView.bannerHeight(app: configuration.app))
    }
}

struct LCSourceBannerConfiguration {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let buttonState: LCSourceAppButtonState
    let dynamicColors: Bool
    let primaryColor: UIColor
    let textColor: UIColor
    let phase: LCSourceInstallPhase?
    let statusText: String?
    let downloadProgress: Float
    let isPaused: Bool
    let isActiveHere: Bool
    let storedPackageURL: URL?
    let iconRetryGeneration: Int
    let downloadHelper: DownloadHelper
    let action: () -> Void
    let copyAction: () -> Void
    let sideStoreInstallAction: (() -> Void)?
    let ignoreAction: (() -> Void)?
    let unignoreAction: (() -> Void)?
    let onTap: () -> Void
}

final class LCSourceBannerViewController: UIViewController, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate {
    private let bannerView = LCSourceBannerRootView()
    private var configuration: LCSourceBannerConfiguration
    private var copied = false
    private var copiedResetWork: DispatchWorkItem?
    private var iconTask: Task<Void, Never>?
    private var loadedIconURL: URL?
    private var loadedIconGeneration = -1

    init(configuration: LCSourceBannerConfiguration) {
        self.configuration = configuration
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = bannerView
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        bannerView.copyButton.addTarget(self, action: #selector(copyButtonTapped), for: .touchUpInside)
        bannerView.installControl.addTarget(self, action: #selector(installControlTapped), for: .touchUpInside)
        // Same writing as the app-list card: the interaction
        // sits on the card root, above the buttons in the
        // same layer — long-press anywhere opens the menu,
        // buttons still take their taps.
        bannerView.addInteraction(UIContextMenuInteraction(delegate: self))

        let tap = UITapGestureRecognizer(target: self, action: #selector(cardTapped))
        tap.delegate = self
        bannerView.addGestureRecognizer(tap)

        refreshView()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection == nil || traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            refreshView()
        }
    }

    deinit {
        iconTask?.cancel()
        copiedResetWork?.cancel()
    }

    func update(configuration: LCSourceBannerConfiguration) {
        loadViewIfNeeded()
        self.configuration = configuration
        refreshView()
    }

    private func refreshView() {
        preferredContentSize = CGSize(width: 0, height: LCSourceBannerRootView.bannerHeight(app: configuration.app))
        bannerView.update(configuration: configuration, copied: copied)
        loadIconIfNeeded()
    }

    /// Icon through the same cache the SwiftUI icon view
    /// used; a retry-generation bump re-runs the load for
    /// the same URL, keeping the old image up until the
    /// new one lands so manual refresh does not blink
    /// every visible icon to the placeholder.
    private func loadIconIfNeeded() {
        let url = configuration.app.iconURL
        guard url != loadedIconURL || configuration.iconRetryGeneration != loadedIconGeneration else { return }
        let urlChanged = url != loadedIconURL
        loadedIconURL = url
        loadedIconGeneration = configuration.iconRetryGeneration
        iconTask?.cancel()
        if urlChanged {
            bannerView.iconImageView.image = UIImage(named: "DefaultIcon")
        }
        guard let url else { return }
        iconTask = Task { [weak self] in
            let image = await SourceIconCache.shared.image(for: url)
            guard !Task.isCancelled, let self, self.loadedIconURL == url else { return }
            await MainActor.run {
                self.bannerView.iconImageView.image = image ?? UIImage(named: "DefaultIcon")
            }
        }
    }

    @objc private func cardTapped() {
        configuration.onTap()
    }

    /// Taps on the buttons belong to the buttons; taps
    /// anywhere else on the card open the detail page.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var touchedView = touch.view
        while let current = touchedView {
            if current is UIControl {
                return false
            }
            touchedView = current.superview
        }
        return true
    }

    @objc private func copyButtonTapped() {
        configuration.copyAction()
        copied = true
        bannerView.update(configuration: configuration, copied: copied)
        copiedResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copied = false
            self.bannerView.update(configuration: self.configuration, copied: false)
        }
        copiedResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    @objc private func installControlTapped() {
        if let phase = configuration.phase {
            // Only the active download's ring is tappable:
            // pause / resume, App Store style.
            guard phase == .downloading, configuration.isActiveHere else { return }
            if configuration.downloadHelper.isPaused {
                configuration.downloadHelper.resumePausedDownload()
            } else {
                configuration.downloadHelper.pauseDownload()
            }
        } else if let storedPackageURL = configuration.storedPackageURL {
            NotificationCenter.default.post(name: NSNotification.InstallLocalFileNotification, object: storedPackageURL)
        } else {
            configuration.action()
        }
    }

    // MARK: - Context menu

    /// The long-press menu, same items in the same order
    /// as the old SwiftUI contextMenu, built fresh at
    /// long-press time from the current configuration.
    private func makeContextMenu() -> UIMenu {
        let app = configuration.app
        var children: [UIMenuElement] = [
            UIAction(title: "lc.sources.detail".loc,
                     image: UIImage(systemName: "info.circle")) { [weak self] _ in
                self?.configuration.onTap()
            }
        ]
        if let sideStoreInstallAction = configuration.sideStoreInstallAction {
            children.append(UIAction(title: "lc.sources.action.sideStoreInstall".loc,
                                     image: UIImage(systemName: "square.and.arrow.down")) { _ in
                sideStoreInstallAction()
            })
        }
        if let phase = configuration.phase {
            if phase == .queued {
                children.append(UIAction(title: "lc.sources.action.prioritize".loc,
                                         image: UIImage(systemName: "arrow.up.to.line")) { _ in
                    NotificationCenter.default.post(name: NSNotification.InstallPrioritizeJobNotification, object: app.bundleIdentifier)
                })
            }
            if phase == .queued || phase == .downloading {
                children.append(UIAction(title: "lc.sources.action.cancelDownload".loc,
                                         image: UIImage(systemName: "xmark.circle"),
                                         attributes: .destructive) { _ in
                    let bundleID = app.bundleIdentifier
                    lcConfirmCancelDownload {
                        NotificationCenter.default.post(name: NSNotification.InstallCancelJobNotification, object: bundleID)
                    }
                })
            }
        }
        if let ignoreAction = configuration.ignoreAction {
            children.append(UIAction(title: "lc.sources.ignoreVersion".loc,
                                     image: UIImage(systemName: "bell.slash")) { _ in
                ignoreAction()
            })
        }
        if let unignoreAction = configuration.unignoreAction {
            children.append(UIAction(title: "lc.sources.action.unignore".loc,
                                     image: UIImage(systemName: "bell")) { _ in
                unignoreAction()
            })
        }
        return UIMenu(title: "", children: children)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.makeContextMenu()
        }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        // The card may already be off screen (removed
        // in the same instant the hold began); the
        // targeted preview's container must be in a
        // window or UIKit throws (Ann 2026-12-13).
        guard (view.superview ?? view).window != nil else { return nil }
        // Opaque snapshot preview, same writing as the
        // app-list card (b5d5856 with 5pt added on each
        // side, Ann 2026-12-11): the translucent card lets
        // the system dimming show through.
        let parameters = UIPreviewParameters()
        // Blended, not full color: composite the
        // translucent card background over the system
        // background, same as the app-list card, so
        // the install capsule stays visible
        // (Ann 2026-12-12).
        let cardColor = LCPopupFog.white
            .lcCompositedOverSystemBackground(traitCollection: traitCollection)
        parameters.backgroundColor = cardColor
        parameters.visiblePath = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: bannerView.bounds.width + 10, height: bannerView.bounds.height), cornerRadius: 22)
        let renderer = UIGraphicsImageRenderer(bounds: bannerView.bounds)
        let snapshot = renderer.image { _ in
            // System background fill: the translucent
            // card background drawn over it composites
            // to cardColor exactly once.
            UIColor.systemBackground.setFill()
            UIRectFill(bannerView.bounds)
            bannerView.drawHierarchy(in: bannerView.bounds, afterScreenUpdates: false)
        }
        let snapshotView = UIImageView(image: snapshot)
        snapshotView.frame = CGRect(x: 0, y: 0, width: bannerView.bounds.width + 10, height: bannerView.bounds.height)
        let target = UIPreviewTarget(container: view.superview ?? view, center: view.center)
        return UITargetedPreview(view: snapshotView, parameters: parameters, target: target)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        // The card may already be off screen (download
        // finished and the row was removed while the menu
        // was open); UITargetedPreview(view:) throws then.
        guard bannerView.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: bannerView.bounds, cornerRadius: 22)
        return UITargetedPreview(view: bannerView, parameters: parameters)
    }
}

/// The whole source card as one UIKit view, mirroring
/// LCAppBannerRootView: visual background, icon, text
/// stack and the trailing buttons are all subviews of
/// this root, so the context-menu interaction and the
/// buttons live in the same layer.
final class LCSourceBannerRootView: UIView {
    let visualBackgroundView = UIView()
    private let opaqueBackdropView = UIView()
    private let glassBackdropView = UIVisualEffectView(effect: nil)
    let iconImageView = UIImageView()
    let copyButton = UIButton(type: .system)
    let installControl = LCSourceInstallControl()

    private let nameLabel = UILabel()
    private let betaBadge = LCSourcePaddedLabel()
    private let sourceBadge = LCSourcePaddedLabel()
    private let statusLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let versionLabel = UILabel()
    private let textStack = UIStackView()
    private let nameRow = UIStackView()
    private let columnView = UIView()

    private var copyWidthConstraint: NSLayoutConstraint?
    private var copySpacingConstraint: NSLayoutConstraint?
    private var columnWidthConstraint: NSLayoutConstraint?

    /// Full-strength card color for the opaque long-press
    /// snapshot; the live card wears it at half alpha.
    private(set) var opaqueBackgroundColor: UIColor = .secondarySystemBackground

    private var currentApp: AltStoreSourceApp?
    private var fogObserver: Any?

    deinit {
        if let fogObserver = fogObserver {
            NotificationCenter.default.removeObserver(fogObserver)
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric,
               height: currentApp.map { Self.bannerHeight(app: $0) } ?? 80)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        initialize()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        initialize()
    }

    /// Card height from the text stack (Ann 2026-11-26
    /// four-line layout): name / source badge / date ·
    /// size or install status / intro, squeezed spacing
    /// 3 to sit with the fixed 56pt icon; the version
    /// under the install button extends 32pt below the
    /// card centre, so it floors the height too.
    static func bannerHeight(app: AltStoreSourceApp) -> CGFloat {
        var textHeight = UIFont.systemFont(ofSize: 15, weight: .bold).lineHeight
        textHeight += 3 + UIFont.systemFont(ofSize: 9, weight: .semibold).lineHeight + 6
        textHeight += 3 + UIFont.systemFont(ofSize: 12).lineHeight
        if !subtitleText(app: app).isEmpty {
            textHeight += 3 + UIFont.systemFont(ofSize: 11).lineHeight
        }
        let versionFloor: CGFloat = app.latestVersion?.version != nil ? 64 : 32
        return max(56, textHeight, versionFloor) + 24
    }

    private static func subtitleText(app: AltStoreSourceApp) -> String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        if let developer = app.developerName, !developer.isEmpty {
            return developer
        }
        return ""
    }

    // 第二行起 = 更新日期 · 大小（Ann 2026-11-26）：只读
    // versions 的 date 标准字段；两样都没有时回退
    // bundle ID。
    private static func dateSizeText(app: AltStoreSourceApp) -> String {
        var parts: [String] = []
        if let date = app.latestVersion?.releaseDate {
            parts.append(metadataDateFormatter.string(from: date))
        }
        if let size = app.latestVersion?.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.isEmpty ? app.bundleIdentifier : parts.joined(separator: " · ")
    }

    private static let metadataDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()


    private func applyGlassBackdrop() {
        if LCGlass.enabled {
            let glassBlur = LCGlass.blurPercent
            glassBackdropView.effect = glassBlur > 0 ? UIBlurEffect(style: LCGlass.blurStyle(glassBlur)) : nil
            glassBackdropView.isHidden = glassBlur <= 0
            opaqueBackdropView.backgroundColor = UIColor.white.withAlphaComponent(LCGlass.tintPercent / 100.0)
        } else {
            glassBackdropView.effect = nil
            glassBackdropView.isHidden = true
            opaqueBackdropView.backgroundColor = LCPopupFog.white
        }
    }

    private func initialize() {
        fogObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.applyGlassBackdrop()
        }
        glassBackdropView.isUserInteractionEnabled = false
        glassBackdropView.translatesAutoresizingMaskIntoConstraints = false
        glassBackdropView.layer.cornerRadius = 22
        glassBackdropView.layer.masksToBounds = true
        opaqueBackdropView.addSubview(glassBackdropView)
        NSLayoutConstraint.activate([
            glassBackdropView.leadingAnchor.constraint(equalTo: opaqueBackdropView.leadingAnchor),
            glassBackdropView.trailingAnchor.constraint(equalTo: opaqueBackdropView.trailingAnchor),
            glassBackdropView.topAnchor.constraint(equalTo: opaqueBackdropView.topAnchor),
            glassBackdropView.bottomAnchor.constraint(equalTo: opaqueBackdropView.bottomAnchor)
        ])
        applyGlassBackdrop()
        for label in [nameLabel, statusLabel, subtitleLabel, versionLabel] {
            label.layer.shadowColor = UIColor.white.cgColor
            label.layer.shadowOpacity = 0.85
            label.layer.shadowRadius = 2
            label.layer.shadowOffset = .zero
        }
        opaqueBackdropView.layer.cornerRadius = 22
        opaqueBackdropView.layer.masksToBounds = true
        opaqueBackdropView.isUserInteractionEnabled = false
        addSubview(opaqueBackdropView)

        visualBackgroundView.layer.cornerRadius = 22
        visualBackgroundView.layer.masksToBounds = true
        visualBackgroundView.isUserInteractionEnabled = false
        addSubview(visualBackgroundView)

        iconImageView.contentMode = .scaleAspectFill
        iconImageView.layer.cornerRadius = 56 * 0.2
        iconImageView.layer.masksToBounds = true
        iconImageView.image = UIImage(named: "DefaultIcon")
        addSubview(iconImageView)

        nameLabel.font = .systemFont(ofSize: 15, weight: .bold)
        nameLabel.textColor = .label
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        betaBadge.font = .systemFont(ofSize: 9, weight: .heavy)
        betaBadge.textColor = .white
        betaBadge.backgroundColor = .systemOrange
        betaBadge.textInsets = UIEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        betaBadge.setContentHuggingPriority(.required, for: .horizontal)
        betaBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        nameRow.axis = .horizontal
        nameRow.alignment = .center
        nameRow.spacing = 6
        nameRow.addArrangedSubview(nameLabel)
        nameRow.addArrangedSubview(betaBadge)

        sourceBadge.font = .systemFont(ofSize: 9, weight: .semibold)
        sourceBadge.textInsets = UIEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
        sourceBadge.lineBreakMode = .byTruncatingTail

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.lineBreakMode = .byTruncatingTail

        textStack.axis = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.addArrangedSubview(nameRow)
        textStack.addArrangedSubview(sourceBadge)
        textStack.addArrangedSubview(statusLabel)
        textStack.addArrangedSubview(subtitleLabel)
        addSubview(textStack)

        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(copyButton)

        versionLabel.font = .systemFont(ofSize: 10)
        versionLabel.textAlignment = .center
        versionLabel.lineBreakMode = .byTruncatingTail

        columnView.addSubview(installControl)
        columnView.addSubview(versionLabel)
        addSubview(columnView)

        for subview in [opaqueBackdropView, visualBackgroundView, iconImageView, textStack, copyButton, columnView, installControl, versionLabel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
        }

        let copyWidth = copyButton.widthAnchor.constraint(equalToConstant: 28)
        let copySpacing = columnView.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 8)
        let columnWidth = columnView.widthAnchor.constraint(equalToConstant: 70)
        copyWidthConstraint = copyWidth
        copySpacingConstraint = copySpacing
        columnWidthConstraint = columnWidth

        NSLayoutConstraint.activate([
            opaqueBackdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            opaqueBackdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            opaqueBackdropView.topAnchor.constraint(equalTo: topAnchor),
            opaqueBackdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            visualBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            visualBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            visualBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            visualBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 56),
            iconImageView.heightAnchor.constraint(equalToConstant: 56),

            textStack.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8),

            copyButton.heightAnchor.constraint(equalToConstant: 32),
            copyButton.centerYAnchor.constraint(equalTo: installControl.centerYAnchor),
            copyWidth,
            copySpacing,

            columnView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            columnView.topAnchor.constraint(equalTo: topAnchor),
            columnView.bottomAnchor.constraint(equalTo: bottomAnchor),
            columnWidth,

            // The column hangs from the BUTTON's centre
            // (Ann 2026-11-26): the button sits on the card
            // centre line, level with the copy button, and
            // the version drops below it.
            installControl.centerXAnchor.constraint(equalTo: columnView.centerXAnchor),
            installControl.centerYAnchor.constraint(equalTo: centerYAnchor),
            installControl.heightAnchor.constraint(equalToConstant: 32),

            versionLabel.topAnchor.constraint(equalTo: installControl.bottomAnchor, constant: 4),
            versionLabel.centerXAnchor.constraint(equalTo: columnView.centerXAnchor),
            versionLabel.widthAnchor.constraint(equalToConstant: 70),
        ])
    }

    func update(configuration: LCSourceBannerConfiguration, copied: Bool) {
        let app = configuration.app
        currentApp = app
        invalidateIntrinsicContentSize()
        let textColor = UIColor.label.withAlphaComponent(0.72)

        opaqueBackgroundColor = configuration.dynamicColors
            ? configuration.primaryColor
            : (UIColor(named: "AppBannerBG") ?? LCPopupFog.white)
        visualBackgroundView.backgroundColor = .clear

        nameLabel.text = app.name
        betaBadge.text = "lc.sources.badge.beta".loc.uppercased()
        betaBadge.isHidden = !app.isBeta

        // The badge wears the source's own assigned color
        // as a SOLID fill (Ann 2026-11-27): a solid fill
        // carries its own contrast — black or white text
        // by the fill's own luminance — so it reads the
        // same on every card color.
        let badgeFill = configuration.source.badgeColor.map { UIColor($0) } ?? .label
        sourceBadge.text = configuration.source.name
        sourceBadge.backgroundColor = badgeFill
        sourceBadge.textColor = Self.badgeTextColor(for: badgeFill)

        statusLabel.text = configuration.statusText ?? Self.dateSizeText(app: app)
        statusLabel.textColor = textColor

        let subtitle = Self.subtitleText(app: app)
        subtitleLabel.text = subtitle
        subtitleLabel.textColor = textColor
        subtitleLabel.isHidden = subtitle.isEmpty

        // No download URL, no copy button (Ann 2026-11-27
        // audit): it used to flash its checkmark having
        // copied nothing.
        let hasCopyButton = app.latestVersion?.downloadURL != nil
        copyButton.isHidden = !hasCopyButton
        copyWidthConstraint?.constant = hasCopyButton ? 28 : 0
        copySpacingConstraint?.constant = hasCopyButton ? 8 : 0
        copyButton.tintColor = .label
        copyButton.setImage(UIImage(systemName: copied ? "checkmark" : "doc.on.doc",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)),
                            for: .normal)

        installControl.update(configuration: configuration)
        columnWidthConstraint?.constant = max(70, installControl.intrinsicContentSize.width)

        versionLabel.text = app.latestVersion?.version
        versionLabel.textColor = textColor
        versionLabel.isHidden = app.latestVersion?.version == nil
    }

    /// Black on luminous fills, white on the rest — the
    /// badge palette (twelve hues at saturation 0.62,
    /// lightness 0.42) splits cleanly at this line: the
    /// golds and greens take black, the blues, purples
    /// and reds take white.
    private static func badgeTextColor(for color: UIColor) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return luminance > 0.45 ? .black : .white
    }
}

/// Capsule label with text insets, for the beta and
/// source badges.
final class LCSourcePaddedLabel: UILabel {
    var textInsets: UIEdgeInsets = .zero {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + textInsets.left + textInsets.right,
                      height: size.height + textInsets.top + textInsets.bottom)
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: textInsets))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        layer.masksToBounds = true
    }
}

/// The install action control, UIKit form of
/// LCSourceInstallButton's row variant (Ann 2026-11-25,
/// App Store model): progress ring while a job for this
/// app is in the pipeline, cloud button when the exact
/// version sits completed in the downloads library,
/// otherwise the GET / UPDATE / OPEN capsule. A UIControl
/// in the card root, so its taps and the card's
/// long-press menu share one layer.
final class LCSourceInstallControl: UIControl {
    private let capsuleLabel = UILabel()
    private let cloudImageView = UIImageView()
    private let ringTrackLayer = CAShapeLayer()
    private let ringProgressLayer = CAShapeLayer()
    private let ringCenterImageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var modeWidth: CGFloat = 70

    override var intrinsicContentSize: CGSize {
        CGSize(width: modeWidth, height: 32)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        initialize()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        initialize()
    }

    private func initialize() {
        // Same capsule text as the app page run button
        // (Ann 2026-12-13): 16pt bold, white on tint.
        capsuleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        capsuleLabel.textAlignment = .center
        capsuleLabel.lineBreakMode = .byTruncatingTail
        capsuleLabel.adjustsFontSizeToFitWidth = true
        capsuleLabel.minimumScaleFactor = 0.1
        addSubview(capsuleLabel)

        cloudImageView.contentMode = .center
        addSubview(cloudImageView)

        ringTrackLayer.fillColor = UIColor.clear.cgColor
        ringTrackLayer.lineWidth = 2.5
        ringProgressLayer.fillColor = UIColor.clear.cgColor
        ringProgressLayer.lineWidth = 2.5
        ringProgressLayer.lineCap = .round
        layer.addSublayer(ringTrackLayer)
        layer.addSublayer(ringProgressLayer)

        ringCenterImageView.contentMode = .center
        addSubview(ringCenterImageView)

        spinner.hidesWhenStopped = true
        addSubview(spinner)

        for subview in [capsuleLabel, cloudImageView, ringCenterImageView, spinner] {
            subview.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            capsuleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            capsuleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            capsuleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            cloudImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            cloudImageView.centerYAnchor.constraint(equalTo: centerYAnchor),

            ringCenterImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            ringCenterImageView.centerYAnchor.constraint(equalTo: centerYAnchor),

            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        // Ring is 30pt centred in the 32pt control.
        let ringRect = CGRect(x: bounds.midX - 15, y: bounds.midY - 15, width: 30, height: 30)
        let path = UIBezierPath(arcCenter: CGPoint(x: ringRect.midX, y: ringRect.midY),
                                radius: 15 - 1.25,
                                startAngle: -CGFloat.pi / 2,
                                endAngle: CGFloat.pi * 1.5,
                                clockwise: true)
        ringTrackLayer.frame = bounds
        ringTrackLayer.path = path.cgPath
        ringProgressLayer.frame = bounds
        ringProgressLayer.path = path.cgPath
    }

    func update(configuration: LCSourceBannerConfiguration) {
        let tint = configuration.primaryColor
        capsuleLabel.isHidden = true
        cloudImageView.isHidden = true
        ringCenterImageView.isHidden = true
        ringTrackLayer.isHidden = true
        ringProgressLayer.isHidden = true
        spinner.stopAnimating()
        backgroundColor = .clear

        if let phase = configuration.phase {
            modeWidth = 30
            ringTrackLayer.isHidden = false
            ringTrackLayer.strokeColor = UIColor.secondaryLabel.withAlphaComponent(0.25).cgColor
            switch phase {
            case .queued:
                ringCenterImageView.isHidden = false
                ringCenterImageView.tintColor = .secondaryLabel
                ringCenterImageView.image = UIImage(systemName: "ellipsis",
                                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold))
                setRingProgress(0, animated: false)
            case .downloading:
                ringProgressLayer.isHidden = false
                ringProgressLayer.strokeColor = tint.cgColor
                setRingProgress(CGFloat(min(max(configuration.downloadProgress, 0), 1)), animated: true)
                ringCenterImageView.isHidden = false
                ringCenterImageView.tintColor = tint
                ringCenterImageView.image = UIImage(systemName: (configuration.isActiveHere && configuration.isPaused) ? "play.fill" : "pause.fill",
                                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
            case .installing:
                ringProgressLayer.isHidden = false
                ringProgressLayer.strokeColor = tint.cgColor
                setRingProgress(1, animated: false)
                spinner.startAnimating()
            }
            isEnabled = phase == .downloading
        } else if configuration.storedPackageURL != nil {
            modeWidth = 64
            backgroundColor = .tertiarySystemFill
            cloudImageView.isHidden = false
            cloudImageView.tintColor = tint
            cloudImageView.image = UIImage(systemName: "icloud.and.arrow.down",
                                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
            isEnabled = true
        } else {
            // The Ignored state rests grey (Ann 2026-11-27):
            // a toggle waiting to be lifted, not a call to
            // action, so it does not wear the tint.
            let ignored = configuration.buttonState == .ignored
            capsuleLabel.isHidden = false
            capsuleLabel.text = configuration.buttonState.title
            capsuleLabel.textColor = ignored ? .secondaryLabel : .white
            backgroundColor = ignored ? .tertiarySystemFill : tint
            // Same fixed 70x32 capsule as the app page
            // run button (Ann 2026-12-13); longer titles
            // shrink to fit like there.
            modeWidth = 70
            isEnabled = true
        }
        invalidateIntrinsicContentSize()
    }

    /// Glide to the new arc like the SwiftUI ring did
    /// (easeOut 0.3, retargeting from wherever the arc
    /// currently is).
    private func setRingProgress(_ progress: CGFloat, animated: Bool) {
        let current = ringProgressLayer.presentation()?.strokeEnd ?? ringProgressLayer.strokeEnd
        ringProgressLayer.strokeEnd = progress
        guard animated, abs(progress - current) > 0.001 else { return }
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = current
        animation.toValue = progress
        animation.duration = 0.3
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ringProgressLayer.add(animation, forKey: "strokeEnd")
    }
}
