//
//  LCDownloadsView.swift
//  LiveContainerSwiftUI
//
//  The downloads library page — third segment of the sources
//  page (Ann 2026-11-24). Every package LiveContainer downloads
//  or imports is kept here: a finished package installs again
//  from its button (any kept version — old versions are never
//  overwritten), a long press offers to share or delete it,
//  and an interrupted download resumes from its button.
//  The card body itself deliberately has no tap (Ann
//  2026-11-27), so install-via-button is unambiguous.
//
//  This segment rides the shared segment shell
//  (LCSegmentShell) — the picker as first row, so all
//  three segments share one geometry by construction
//  (until the 2026-11-26 stage-3 refactor this segment
//  was a List while the others were scroll views, which
//  put its picker lower and narrower than theirs). The
//  cards carried two-sided swipe actions for a day
//  (2026-11-27); Ann removed them on 2026-11-28 so the
//  three segments could page by swiping without a
//  gesture conflict, and the long-press menu — deleted
//  when the swipes arrived — came back to carry them.
//  Each
//  package is a card in the sources segment's card
//  style — same tint recipe, 56pt icon, install capsule
//  — minus the source-badge and intro lines a kept
//  package does not have (Ann 2026-11-26); the info
//  line keeps its version · size · date format. Tapping
//  install asks first ("Install X?" — Ann 2026-11-26).
//  No search bar here: Ann removed the updates
//  and downloads bars on 2026-11-26 — little in those
//  lists worth searching; only the sources segment
//  searches.
//

import SwiftUI
import UIKit

/// File scope, not a static property of the view: static
/// stored properties are not supported in generic types,
/// and LCDownloadsView is generic over its picker row.
private let lcDownloadsDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter
}()

struct LCDownloadsView<SegmentPicker: View>: View {
    private let segmentPicker: SegmentPicker

    @ObservedObject private var store = LCDownloadStore.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @AppStorage("dynamicColors") private var dynamicColors = true
    @Environment(\.colorScheme) private var colorScheme
    @State private var showClearAllConfirm = false
    @State private var packageToShare: LCDownloadedPackage?
    /// The package whose install is waiting on the
    /// confirmation alert (Ann 2026-11-26).
    @State private var packageToInstall: LCDownloadedPackage?
    @State private var showInstallConfirm = false
    /// The package whose deletion is waiting on its
    /// confirmation alert — deleting asks too (Ann
    /// 2026-11-26, right after the install confirm).
    @State private var packageToDelete: LCDownloadedPackage?
    @State private var showDeleteConfirm = false

    init(@ViewBuilder segmentPicker: () -> SegmentPicker) {
        self.segmentPicker = segmentPicker()
    }

    /// The packages the page actually shows: the record the
    /// transfer slot is currently working on is hidden (Ann
    /// 2026-11-27 — she started it from a source row, its
    /// progress is on that row's ring and on the capsule, and
    /// its card here only wore a misleading resume button).
    /// It reappears the moment the session lets go of it:
    /// finished (as a complete package) or interrupted (as a
    /// resumable partial). Paused still counts as in-flight —
    /// isDownloading stays true while paused.
    private var visiblePackages: [LCDownloadedPackage] {
        store.packages.filter { record in
            !(downloadHelper.isDownloading && record.id == downloadHelper.activeRecordID)
        }
    }

    /// Total space the visible packages actually occupy:
    /// a complete package its full size, a partial one
    /// what has been downloaded of it — the same set the
    /// clear-all capsule deletes, so the number on the
    /// capsule is what tapping it frees (Ann 2026-11-29
    /// audit; it used to count complete packages only
    /// while the delete took the partials too).
    private var visibleTotalSize: Int64 {
        visiblePackages.reduce(0) { $0 + ($1.isComplete ? $1.size : $1.downloadedBytes) }
    }

    var body: some View {
        LCSegmentShell {
            segmentPicker
        } content: {
            if store.packages.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 48))
                        .foregroundStyle(.primary).lcTextHalo()
                    Text("lc.downloads.empty".loc)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary).lcTextHalo()
                }
                .padding()
                .padding(.top, 48)
                .frame(maxWidth: .infinity, alignment: .center)
            } else if visiblePackages.isEmpty {
                // Everything in the library is in-flight
                // right now (hidden, see visiblePackages):
                // just the picker, no empty-state claim and
                // no clear-all capsule over zero cards.
                Color.clear
            } else {
                VStack(spacing: 12) {
                    // Total size and clear-all, merged
                    // into one full-width capsule in the
                    // updates segment's update-all style
                    // (Ann 2026-11-26): the size rides in
                    // the button's label, and the tap still
                    // lands on the clear-all confirmation.
                    Button {
                        showClearAllConfirm = true
                    } label: {
                        Text("lc.downloads.clearAll".loc + " · " + "lc.downloads.totalSize %@".localizeWithFormat(Self.formatSize(visibleTotalSize)))
                            .bold()
                            .frame(maxWidth: .infinity)
                            .frame(height: 40)
                            .modifier { content in
                                if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
                                    content
                                        .glassEffect(.regular.interactive(true), in: .capsule)
                                } else {
                                    content
                                        .foregroundColor(.white)
                                        .background(Capsule().fill(Color("FontColor")))
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal)

                    // One card per package, in the
                    // sources segment's card style. The
                    // card's actions live in its long-press
                    // menu (Ann 2026-11-28: the swipe actions
                    // went away so the segments can page by
                    // swiping; the menu carries 分享安装包 —
                    // complete packages only, a partial file
                    // has nothing to share — and 删除安装包,
                    // which still asks first).
                    VStack(spacing: 12) {
                        ForEach(visiblePackages) { record in
                            // Long press rides the same
                            // UIKit snapshot preview as the
                            // source / app cards (Ann
                            // 2026-12-12): the SwiftUI card
                            // is hosted in a view controller
                            // whose root view carries the
                            // context-menu interaction, so
                            // the menu lifts an opaque
                            // snapshot of the card instead
                            // of the system default preview.
                            LCDownloadCardHost(
                                cardBackgroundColor: dynamicColors
                                    ? UIColor(cardTint(for: record).opacity(0.5))
                                    : (UIColor(named: "AppBannerBG") ?? .secondarySystemBackground)
                            ) {
                                var children: [UIMenuElement] = []
                                if record.isComplete {
                                    children.append(UIAction(title: "lc.downloads.share".loc,
                                                             image: UIImage(systemName: "square.and.arrow.up")) { _ in
                                        packageToShare = record
                                    })
                                }
                                children.append(UIAction(title: "lc.downloads.delete".loc,
                                                         image: UIImage(systemName: "trash"),
                                                         attributes: .destructive) { _ in
                                    requestDelete(record)
                                })
                                return UIMenu(title: "", children: children)
                            } content: {
                                card(for: record)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
        .alert("lc.downloads.confirmInstall %@".localizeWithFormat(packageToInstall?.appName ?? ""), isPresented: $showInstallConfirm) {
            Button("lc.common.yes".loc) {
                if let record = packageToInstall {
                    performInstall(record)
                }
                packageToInstall = nil
            }
            Button("lc.common.no".loc, role: .cancel) {
                packageToInstall = nil
            }
        }
        .alert("lc.downloads.confirmDelete %@".localizeWithFormat(packageToDelete?.appName ?? ""), isPresented: $showDeleteConfirm) {
            Button("lc.common.yes".loc, role: .destructive) {
                if let record = packageToDelete {
                    store.remove(record)
                }
                packageToDelete = nil
            }
            Button("lc.common.no".loc, role: .cancel) {
                packageToDelete = nil
            }
        }
        .alert("lc.downloads.clearAll".loc, isPresented: $showClearAllConfirm) {
            Button("lc.common.cancel".loc, role: .cancel) { }
            Button("lc.downloads.clearAll".loc, role: .destructive) {
                // Clear-all spares the in-flight record
                // (Ann 2026-11-27): it is hidden from this
                // page while downloading and must not be
                // deleted under its running transfer.
                store.removeAll(exceptingID: downloadHelper.isDownloading ? downloadHelper.activeRecordID : nil)
            }
        } message: {
            Text("lc.downloads.clearAllMessage".loc)
        }
        .sheet(item: $packageToShare) { record in
            ActivityViewController(activityItems: [store.fileURL(for: record)])
        }
    }

    // MARK: - Cards

    /// Installing asks first (Ann 2026-11-26).
    private func requestInstall(_ record: LCDownloadedPackage) {
        packageToInstall = record
        showInstallConfirm = true
    }

    private func performInstall(_ record: LCDownloadedPackage) {
        NotificationCenter.default.post(name: NSNotification.InstallLocalFileNotification, object: store.fileURL(for: record))
    }

    /// Deleting a kept package asks first too (Ann
    /// 2026-11-26): the swipe's delete button lands
    /// here; "Clear all" already had its own
    /// confirmation.
    private func requestDelete(_ record: LCDownloadedPackage) {
        packageToDelete = record
        showDeleteConfirm = true
    }

    /// The sources cards' tint recipe, keyed by bundle id
    /// (name when a package somehow has none).
    private func cardTint(for record: LCDownloadedPackage) -> Color {
        lcCardColor(forKey: record.bundleID ?? record.appName)
    }

    private func cardTextColor(for record: LCDownloadedPackage) -> Color {
        _ = colorScheme == .dark // trigger refresh
        let color = dynamicColors ? cardTint(for: record) : Color("FontColor")
        return color.readableTextColor()
    }

    @ViewBuilder
    private func card(for record: LCDownloadedPackage) -> some View {
        // The sources segment's card, minus the badge and
        // intro lines (Ann 2026-11-26): 56pt icon, name,
        // the info line in its existing version · size ·
        // date format, and the install capsule. Only the
        // capsule acts — the card body has no tap of its
        // own (Ann 2026-11-27).
        let tint = cardTint(for: record)
        let textColor = cardTextColor(for: record)
        HStack(spacing: 12) {
            iconView(for: record)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 56 * 0.2))
            VStack(alignment: .leading, spacing: 3) {
                Text(record.appName)
                    .font(.system(size: 15)).bold()
                    .foregroundColor(textColor)
                    .lineLimit(1)
                Text(detailText(for: record))
                    .font(.system(size: 12))
                    .foregroundColor(textColor)
                    .lineLimit(1)
                if !record.isComplete && record.totalBytes > 0 {
                    ProgressView(value: Double(record.downloadedBytes), total: Double(record.totalBytes))
                        .progressViewStyle(.linear)
                        .tint(textColor)
                }
            }
            Spacer()
            if record.isComplete {
                Button {
                    requestInstall(record)
                } label: {
                    Text("lc.downloads.install".loc)
                        .bold()
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                        .frame(height: 32)
                        .background(Capsule().fill(dynamicColors ? tint : Color("FontColor")))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    downloadHelper.resumeDownload(record: record)
                } label: {
                    Text("lc.downloads.resume".loc)
                        .bold()
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 18)
                        .frame(height: 32)
                        .background(Capsule().fill(dynamicColors ? tint : Color("FontColor")))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(dynamicColors ? tint.opacity(0.5) : Color("AppBannerBG"))
        }
        .contentShape(Rectangle())
        // No tap of its own on the card body: install /
        // resume live on the capsule alone, and share /
        // delete ride the long-press menu the list wraps
        // around each card (Ann 2026-11-28).
    }

    @ViewBuilder
    private func iconView(for record: LCDownloadedPackage) -> some View {
        if let iconFile = store.iconURL(for: record),
           let image = UIImage(contentsOfFile: iconFile.path) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else if let bundleID = record.bundleID,
                  let app = (sharedModel.apps + sharedModel.hiddenApps).first(where: { $0.appInfo.bundleIdentifier() == bundleID }) {
            Image(uiImage: app.appInfo.iconIsDarkIcon(false) ?? UIImage())
                .resizable()
                .scaledToFill()
        } else if let iconURLString = record.iconURL, let url = URL(string: iconURLString) {
            SourceIconView(url: url)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(UIColor.tertiarySystemFill))
                Image(systemName: "app")
                    .foregroundStyle(.primary).lcTextHalo()
            }
        }
    }

    private func detailText(for record: LCDownloadedPackage) -> String {
        if record.isComplete {
            var parts: [String] = []
            if let version = record.version, !version.isEmpty {
                parts.append("v\(version)")
            }
            parts.append(Self.formatSize(record.size))
            parts.append(lcDownloadsDateFormatter.string(from: record.savedAt))
            return parts.joined(separator: " · ")
        }
        if record.totalBytes > 0 {
            return "lc.downloads.progressOfTotal %@ %@".localizeWithFormat(Self.formatSize(record.downloadedBytes), Self.formatSize(record.totalBytes))
        }
        return "lc.downloads.incomplete".loc
    }

    // MARK: - Formatting

    static func formatSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Hosts one download card so its long press matches the
/// source / app cards (Ann 2026-12-12): a UIKit root view
/// carries the UIContextMenuInteraction and the highlight
/// preview is an opaque snapshot of the card, widened 5pt
/// on each side and re-centered, with the translucent card
/// color composited over the system background so the
/// install capsule stays visible — the same writing as
/// LCSourceBannerViewController / LCAppBannerViewController.
/// The card face itself stays the SwiftUI card above; only
/// the long-press layer is UIKit. Buttons inside keep
/// their own taps, as on the source card.
private struct LCDownloadCardHost<Content: View>: UIViewControllerRepresentable {
    let cardBackgroundColor: UIColor
    let menuProvider: () -> UIMenu
    let content: Content

    init(cardBackgroundColor: UIColor,
         menuProvider: @escaping () -> UIMenu,
         @ViewBuilder content: () -> Content) {
        self.cardBackgroundColor = cardBackgroundColor
        self.menuProvider = menuProvider
        self.content = content()
    }

    func makeUIViewController(context: Context) -> LCDownloadCardViewController<Content> {
        LCDownloadCardViewController(content: content,
                                     cardBackgroundColor: cardBackgroundColor,
                                     menuProvider: menuProvider)
    }

    func updateUIViewController(_ uiViewController: LCDownloadCardViewController<Content>, context: Context) {
        uiViewController.update(content: content,
                                cardBackgroundColor: cardBackgroundColor,
                                menuProvider: menuProvider)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: LCDownloadCardViewController<Content>, context: Context) -> CGSize? {
        guard let width = proposal.width else {
            return nil
        }
        let height = uiViewController.hostingController
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: height)
    }
}

private final class LCDownloadCardViewController<Content: View>: UIViewController, UIContextMenuInteractionDelegate {
    let hostingController: UIHostingController<Content>
    private var cardBackgroundColor: UIColor
    private var menuProvider: () -> UIMenu

    init(content: Content, cardBackgroundColor: UIColor, menuProvider: @escaping () -> UIMenu) {
        self.hostingController = UIHostingController(rootView: content)
        self.cardBackgroundColor = cardBackgroundColor
        self.menuProvider = menuProvider
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // Pre-iOS 16 sizing fallback, same as the source
        // card: height only (12pt padding + 56pt icon +
        // 12pt padding), width from the list.
        preferredContentSize = CGSize(width: 0, height: 80)

        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.view.backgroundColor = .clear
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hostingController.didMove(toParent: self)

        // The interaction sits on the card root, above the
        // install / resume capsule in the same layer —
        // long-press anywhere opens the menu, the capsule
        // still takes its tap.
        view.addInteraction(UIContextMenuInteraction(delegate: self))
    }

    func update(content: Content, cardBackgroundColor: UIColor, menuProvider: @escaping () -> UIMenu) {
        loadViewIfNeeded()
        hostingController.rootView = content
        self.cardBackgroundColor = cardBackgroundColor
        self.menuProvider = menuProvider
    }

    // MARK: - Context menu

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.menuProvider()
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
        // source / app-list cards (b5d5856 with 5pt added
        // on each side, Ann 2026-12-11): the translucent
        // card lets the system dimming show through.
        let parameters = UIPreviewParameters()
        // Blended, not full color: composite the
        // translucent card background over the system
        // background, same as the source card, so the
        // install capsule stays visible (Ann 2026-12-12).
        parameters.backgroundColor = cardBackgroundColor
            .lcCompositedOverSystemBackground(traitCollection: traitCollection)
        parameters.visiblePath = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: view.bounds.width + 10, height: view.bounds.height), cornerRadius: 22)
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        let snapshot = renderer.image { _ in
            // System background fill: the translucent
            // card background drawn over it composites
            // to the blended color exactly once.
            UIColor.systemBackground.setFill()
            UIRectFill(view.bounds)
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        let snapshotView = UIImageView(image: snapshot)
        snapshotView.frame = CGRect(x: 0, y: 0, width: view.bounds.width + 10, height: view.bounds.height)
        let target = UIPreviewTarget(container: view.superview ?? view, center: view.center)
        return UITargetedPreview(view: snapshotView, parameters: parameters, target: target)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        // The card may already be off screen (record
        // removed while the menu was open);
        // UITargetedPreview(view:) throws then.
        guard view.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: 22)
        return UITargetedPreview(view: view, parameters: parameters)
    }
}
