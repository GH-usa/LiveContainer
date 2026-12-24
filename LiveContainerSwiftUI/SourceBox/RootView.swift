import SwiftUI
import UIKit

enum SourceBoxTab: Int, CaseIterable {
    case sources
    case apps
    case updates
    case downloads

    var title: String {
        switch self {
        case .sources: return "软件源"
        case .apps: return "软件"
        case .updates: return "更新"
        case .downloads: return "下载"
        }
    }

    var symbol: String {
        switch self {
        case .sources: return "books.vertical"
        case .apps: return "square.grid.3x3"
        case .updates: return "arrow.up.circle"
        case .downloads: return "icloud.and.arrow.down"
        }
    }

    var filledSymbol: String {
        switch self {
        case .sources: return "books.vertical.fill"
        case .apps: return "square.grid.3x3.fill"
        case .updates: return "arrow.up.circle.fill"
        case .downloads: return "icloud.and.arrow.down.fill"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    @EnvironmentObject private var wallpaper: SBWallpaperStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.sourceBoxWindowVisible) private var windowVisible
    @Binding var pendingTab: SourceBoxTab?
    @State private var tab: SourceBoxTab = .sources
    /// Per-tab re-tap counters. Tapping the already-selected Dock
    /// item bumps its counter: the page scrolls to top first, and
    /// a further re-tap at the top pops back to the tab root.
    @State private var retapCounts: [SourceBoxTab: Int] = [:]
    /// Resume recovery: returning from background could leave the page
    /// crossfade stuck invisible (black screen). On becoming active we
    /// force a visibility reset and rebuild the glass dock.
    @State private var pagesVisible = true
    @State private var dockCollapsed = false
    @State private var collapseAmount: CGFloat = 0
    @State private var resumeEpoch = 0
    /// Dock 模板规则（Jonny 2026-12-24，照 WallGo 1.0.2）：
    /// 输入法弹起 Dock 隐藏、不被顶到键盘上方，收起恢复。
    @State private var keyboardVisible = false

    /// "SourceBox_1.0.80 (87)" — the embedded box's fixed
    /// version constants. Bundle.main is zContainer, so the
    /// bundle's version/date must never show here.
    private static var versionLine: String {
        ZCSourceBoxIdentity.versionLine
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // All four pages stay alive; switching is a pure
            // crossfade instead of rebuilding the incoming page
            // (the old switch rebuilt the whole list on every tap
            // and stuttered).
            ZStack {
                page(.sources) { SourcesView(retapCount: retapCounts[.sources] ?? 0) }
                page(.apps) { AppsView(retapCount: retapCounts[.apps] ?? 0) }
                page(.updates) { UpdatesView(retapCount: retapCounts[.updates] ?? 0) }
                page(.downloads) { DownloadsView(retapCount: retapCounts[.downloads] ?? 0) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(alignment: .leading, spacing: 2) {
                GlassDock(tab: $tab, updateCount: store.displayBadgeCount,
                          collapsed: dockCollapsed, collapseAmount: collapseAmount,
                          onExpand: { setDockCollapsed(false) }) { item in
                    retapCounts[item, default: 0] += 1
                }
                    .id(resumeEpoch)
                    .padding(.leading, 20)
                    .padding(.trailing, 20)

                // 1.0.72: resident version line under the Dock
                // (Jonny approved preview 3, SS-style small text).
                // Version reads the bundle; the date is the build
                // date injected by CI (SourceBoxBuildDate), so it
                // follows every release automatically.
                Text(Self.versionLine)
                    .frame(maxWidth: .infinity)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            }
            // The Dock itself keeps its 1.0.42 position (24pt
            // above the physical bottom edge); the version line
            // sits in that gap, 2pt under the Dock.
            .padding(.bottom, 9)
            .ignoresSafeArea(.container, edges: .bottom)
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .opacity(keyboardVisible ? 0 : 1)
            .allowsHitTesting(!keyboardVisible)
        }
        // Custom wallpaper (1.0.48): the single backdrop lives
        // at the box root (ZCSourceBoxScreen) behind this view;
        // pages are transparent and show it through. Only the
        // active flag is published here for card surfaces.
        .environment(\.wallpaperActive, wallpaper.image != nil)
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillShowNotification)) { _ in
            withAnimation(.easeInOut(duration: 0.25)) { keyboardVisible = true }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeInOut(duration: 0.25)) { keyboardVisible = false }
        }
        .background(DockScrollInstaller { collapse in
            setDockCollapsed(collapse)
        })
        .task {
            // Proactive check at launch: cache paints first, stale
            // sources refetch in the background (freshness
            // throttle inside).
            store.autoRefreshIfNeeded()
            // 1.0.77: while the box stays in the foreground,
            // re-check every minute so new versions surface
            // without a manual pull (Jonny 03:19). The freshness
            // throttle inside makes most rounds no-ops; cache
            // keeps rendering and landings update the UI live.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { break }
                // Minimized into the shortcut bar the box
                // does no foreground refresh (2.0.0.102):
                // the host scene stays active, so the
                // minute round would otherwise refetch
                // sources behind the desktop forever.
                if scenePhase == .active, windowVisible {
                    store.autoRefreshIfNeeded()
                }
            }
        }
        .onChange(of: tab) { newTab in
            // Page-switch bookkeeping runs after the 0.25s
            // crossfade so the fade itself never contends with
            // scan/refresh work on the main thread (60fps feel).
            // A rapid re-switch supersedes the pending pass.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.27) {
                guard tab == newTab else { return }
                // Reconcile installed state + pending install results on page
                // switches so 已安装 never waits for the next full refresh.
                store.refreshInstalled()
                DispatchCoordinator.shared.checkPendingResults(store: store, downloads: downloads)
                // Entering any page checks proactively (1.0.77:
                // 软件源 entry used to skip this, so its list sat
                // on cache); the freshness throttle makes rapid
                // tab flips cheap.
                store.autoRefreshIfNeeded()
            }
        }
        .onChange(of: pendingTab) { pending in
            if let pending {
                tab = pending
                pendingTab = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { return }
            // Force the active page visible again on the next runloop and
            // rebuild the glass dock: covers a crossfade left at opacity 0
            // and a glass container that didn't re-render after resume.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { pagesVisible = false }
            DispatchQueue.main.async {
                var restore = Transaction()
                restore.disablesAnimations = true
                withTransaction(restore) { pagesVisible = true }
                resumeEpoch += 1
            }
        }
    }

    /// Dock 收起/展开（复用美人图定稿）：上滑收起、下滑展开，
    /// 单 Dock 本体形变，高度保持盒子 Dock 实际高度不变。
    private func setDockCollapsed(_ collapse: Bool) {
        guard collapse != dockCollapsed else { return }
        dockCollapsed = collapse
        Self.logDock(collapse ? "dock collapse" : "dock expand", tab: tab.title)
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            collapseAmount = collapse ? 1 : 0
        }
    }

    private static func logDock(_ message: String, tab: String) {
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false) else { return }
        let dir = support.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "engine.log", directoryHint: .notDirectory)
        let line = "\(ISO8601DateFormatter().string(from: Date())) [dock] \(message) tab=\(tab)\n"
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: file, options: [.atomic])
        }
    }

    /// Page switch is a pure crossfade （渐隐渐显）: the outgoing
    /// page fades out while the incoming fades in, ~0.25s, with
    /// no slide or scale so nothing jumps. All four pages stay
    /// alive and laid out in the stack from launch, so a switch
    /// never pays first-render cost. Each page is composited
    /// into a single layer before the opacity animation, so the
    /// fade runs on the GPU as one quad per page — no per-frame
    /// re-render of lists or glass, no double-blend flash.
    private func page<Content: View>(_ item: SourceBoxTab, @ViewBuilder content: () -> Content) -> some View {
        let active = tab == item
        return content()
            .compositingGroup()
            .opacity(active && pagesVisible ? 1 : 0)
            .allowsHitTesting(active)
            .zIndex(active ? 1 : 0)
            .animation(.easeInOut(duration: 0.25), value: tab)
    }
}

/// AltStore-style tab bar + Dock 收起（复用美人图定稿，Jonny 2026-12-24）：
/// 单 Dock 本体形变——左/底锚定、高度保持盒子 Dock 实际高度（68pt，
/// 图标 26+间距 3+页名约 13+上下内边距 16+栏内边距 10）不变，宽度
/// spring(0.32/0.86) 连续缩到 Ø68 圆（直径=Dock 高度，当前页图标
/// 22pt+页名 11pt），非当前页随收缩汇聚淡出；上滑收起/下滑展开
/// （56pt 纵向占优检测），点圆第一下只展开。禁止双元素切换。
struct GlassDock: View {
    @Binding var tab: SourceBoxTab
    var updateCount: Int
    var collapsed: Bool = false
    var collapseAmount: CGFloat = 0
    var onExpand: () -> Void = {}
    /// Fired when the already-selected tab is tapped again.
    var onRetap: (SourceBoxTab) -> Void = { _ in }
    @Namespace private var dockNamespace

    /// 盒子 Dock 实际高度；收起圆钮直径与它相等。
    static let dockHeight: CGFloat = 68

    private var selectedPill: Color { Color(red: 0.07, green: 0.07, blue: 0.09).opacity(0.88) }

    var body: some View {
        GeometryReader { geo in
            let h = Self.dockHeight
            let expandedWidth = max(geo.size.width, h)
            let width = expandedWidth + (h - expandedWidth) * collapseAmount
            let itemWidth = expandedWidth / CGFloat(SourceBoxTab.allCases.count)
            Group {
                if #available(iOS 26.0, *) {
                    GlassEffectContainer(spacing: 6) {
                        dockContent(itemWidth: itemWidth, width: width)
                            .glassEffect(.regular, in: Capsule())
                    }
                } else {
                    dockContent(itemWidth: itemWidth, width: width)
                        .modifier(DockGlassModifier())
                }
            }
            .frame(width: width, height: h, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: Self.dockHeight)
        .shadow(color: .black.opacity(0.14), radius: 18, y: 6)
        .accessibilityLabel(collapsed ? "展开 Dock，当前页\(tab.title)" : "Dock")
    }

    private func dockContent(itemWidth: CGFloat, width: CGFloat) -> some View {
        let h = Self.dockHeight
        return ZStack {
            // 当前页深色胶囊，随形变收成圆内衬
            selectionPillView
                .frame(width: (itemWidth - 6) + ((h - 8) - (itemWidth - 6)) * collapseAmount,
                       height: h - 10)
                .position(x: itemX(tab, itemWidth: itemWidth), y: h / 2)
                .opacity(1 - collapseAmount * 0.45)
            ForEach(SourceBoxTab.allCases, id: \.rawValue) { item in
                dockItem(item)
                    .frame(width: itemWidth, height: h)
                    .scaleEffect(item == tab ? 1 : 1 - collapseAmount * 0.2)
                    .opacity(item == tab ? 1 : max(0, 1 - collapseAmount * 1.6))
                    .position(x: itemX(item, itemWidth: itemWidth), y: h / 2)
            }
        }
        .frame(width: width, height: h)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0).onEnded { value in
            dockTapped(at: value.location, itemWidth: itemWidth)
        })
    }

    /// 页签中心 x：展开均分，收起汇聚到圆心（当前页留下，其余淡出）
    private func itemX(_ item: SourceBoxTab, itemWidth: CGFloat) -> CGFloat {
        let expandedX = (CGFloat(item.rawValue) + 0.5) * itemWidth
        let center = Self.dockHeight / 2
        return expandedX + (center - expandedX) * collapseAmount
    }

    /// 点按：收起态第一下只展开；展开态点当前页重点击、点其他页切页
    private func dockTapped(at location: CGPoint, itemWidth: CGFloat) {
        if collapsed || collapseAmount > 0.5 {
            onExpand()
            return
        }
        let idx = min(max(Int(location.x / max(itemWidth, 1)), 0),
                      SourceBoxTab.allCases.count - 1)
        guard let item = SourceBoxTab(rawValue: idx) else { return }
        if item == tab {
            onRetap(item)
        } else {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                tab = item
            }
        }
    }

    @ViewBuilder
    private var selectionPillView: some View {
        if #available(iOS 26.0, *) {
            Capsule()
                .fill(selectedPill)
                .glassEffect(.regular.tint(Color.black.opacity(0.30)).interactive(), in: Capsule())
                .glassEffectID("dockSelection", in: dockNamespace)
                .glassEffectTransition(.matchedGeometry)
        } else {
            Capsule()
                .fill(selectedPill)
                .matchedGeometryEffect(id: "dockSelection", in: dockNamespace)
        }
    }

    private func dockItem(_ item: SourceBoxTab) -> some View {
        let selected = tab == item
        return VStack(spacing: 3) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: selected ? item.filledSymbol : item.symbol)
                    .font(.system(size: 22, weight: selected ? .semibold : .regular))
                    .frame(width: 30, height: 26)
                if item == .updates, updateCount > 0 {
                    Text("\(min(updateCount, 99))")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.red, in: Capsule())
                        .offset(x: 10, y: -6)
                }
            }
            Text(item.title)
                .font(.system(size: 11, weight: selected ? .bold : .regular))
        }
        .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.62))
        .allowsHitTesting(false)
    }
}

/// Dock 玻璃：iOS 26+ 系统 glassEffect（在 GlassDock 内）；iOS 16/17
/// B 近似（Jonny 2026-12-23 选定，省电优先）：ultraThinMaterial 打底 +
/// 解析覆盖层，参数用他的 GlassLab 模块2·自定义原数值。缺外圈约 3pt
/// bend 折射、frost 精确量与饱和度——已接受的近似，不冒充原效果。
struct DockGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(.ultraThinMaterial))
            .overlay(LowGlassOverlay(dark: scheme == .dark,
                                     cornerRadius: GlassDock.dockHeight / 2)
                .clipShape(Capsule())
                .allowsHitTesting(false))
            .overlay(Capsule()
                .stroke(LinearGradient(
                    colors: [.black.opacity(scheme == .dark ? 0.61 : 0.31),
                             .clear, .clear,
                             .black.opacity(scheme == .dark ? 0.61 : 0.31)],
                    startPoint: .leading, endPoint: .trailing),
                    lineWidth: 1)
                .padding(-0.5)
                .allowsHitTesting(false))
            .shadow(color: Color.black.opacity(0.154), radius: 9.72, x: 0, y: 3.24)
    }
}

/// 低版本解析覆盖层（同美人图）：rim 1.5、innerShadow 0.36194、
/// fresnel 0.35、topRefl 0.1、bevel 30 原数值逐层描边积分。
struct LowGlassOverlay: View {
    var dark: Bool
    var cornerRadius: CGFloat
    var body: some View {
        Canvas { ctx, size in
            let h = size.height
            let minHalf = min(size.width, h) / 2
            let topGrad = Gradient(stops: [
                .init(color: Color(red: 1, green: 1, blue: 0.72).opacity(0.019), location: 0),
                .init(color: .clear, location: 0.875),
            ])
            ctx.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .linearGradient(topGrad,
                                           startPoint: CGPoint(x: size.width / 2, y: 0),
                                           endPoint: CGPoint(x: size.width / 2, y: h)))
            for step in 0..<30 {
                let depth = CGFloat(step) * 0.5 + 0.25
                let inset = depth
                guard size.width > inset * 2 + 2, h > inset * 2 + 2 else { break }
                let rect = CGRect(x: inset, y: inset,
                                  width: size.width - inset * 2,
                                  height: h - inset * 2)
                let radius = max(cornerRadius - inset, 0)
                let path = Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
                let rimLine = exp(-depth / 1.4)
                let rimGlow = exp(-depth / 4.5) * 0.18
                let t = min(depth / (0.7 * minHalf), 1)
                let edgeF = (1 - t) * (1 - t)
                let border = exp(-depth / 0.8)
                func lightAlpha(_ studio: CGFloat) -> CGFloat {
                    var a = (rimLine * studio + rimGlow) * 1.5 * 0.55
                    a += 0.35 * edgeF * (0.4 + 0.6 * studio) * 0.22
                    if dark { a += border * 0.22 }
                    return min(a, 1) * 0.5
                }
                let rimGrad = Gradient(stops: [
                    .init(color: .white.opacity(lightAlpha(0.55)), location: 0),
                    .init(color: .white.opacity(lightAlpha(0)), location: 0.5),
                    .init(color: .white.opacity(lightAlpha(0.9)), location: 1),
                ])
                ctx.stroke(path,
                           with: .linearGradient(rimGrad,
                                                 startPoint: CGPoint(x: 0, y: h / 2),
                                                 endPoint: CGPoint(x: size.width, y: h / 2)),
                           lineWidth: 0.5)
                let innerBand = pow(max(1 - depth / 15, 0), 1.5)
                let band2 = max(1 - abs(depth - 13.5) / 7.8, 0) * 0.7
                func darkAlpha(_ dir: CGFloat, _ dir2: CGFloat) -> CGFloat {
                    var a = 0.36194 * innerBand * min(dir + band2 * dir2, 1.6) * 0.28
                    if !dark { a += border * 0.10 }
                    return min(a, 1) * 0.5
                }
                let innerGrad = Gradient(stops: [
                    .init(color: .black.opacity(darkAlpha(1.4, 0.4)), location: 0),
                    .init(color: .black.opacity(darkAlpha(1.0, 0.5)), location: 0.5),
                    .init(color: .black.opacity(darkAlpha(0.3, 0.9)), location: 1),
                ])
                ctx.stroke(path,
                           with: .linearGradient(innerGrad,
                                                 startPoint: CGPoint(x: 0, y: 0),
                                                 endPoint: CGPoint(x: size.width, y: 0)),
                           lineWidth: 0.5)
            }
        }
    }
}

/// 滚动方向检测（同美人图）：每个 UIScrollView 挂同步 pan（不拦截滚动），
/// 累计上滑 ≥56pt 且纵向占优 → 收起；下滑 ≥56pt → 展开；触发后重置锚点。
struct DockScrollInstaller: UIViewRepresentable {
    var onDirection: (Bool) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        Handler.shared.onDirection = onDirection
        Handler.shared.scopeView = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        Handler.shared.onDirection = onDirection
        Handler.shared.scopeView = uiView
        DispatchQueue.main.async { Self.install(from: uiView) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Self.install(from: uiView) }
    }

    /// Embedded in zContainer, the window also holds the
    /// desktop: only scroll views inside the box's own
    /// frame get the recognizer, and the handler ignores
    /// gestures while the box is not on screen, so
    /// scrolling the desktop never collapses the box
    /// Dock and no recognizer behaviour leaks out of the
    /// box window.
    static func install(from view: UIView) {
        guard let window = view.window, view.isVisibleInWindow else { return }
        let scopeFrame = view.convert(view.bounds, to: window)
        guard !scopeFrame.isEmpty else { return }
        var scrollViews: [UIScrollView] = []
        collect(window, into: &scrollViews)
        for sv in scrollViews {
            guard sv.isVisibleInWindow,
                  !sv.isAncestor(of: view),
                  sv.convert(sv.bounds, to: window).intersects(scopeFrame)
            else { continue }
            let installed = sv.gestureRecognizers?.contains {
                ($0 as? UIPanGestureRecognizer)?.delegate === Handler.shared
            } ?? false
            if installed { continue }
            let pan = UIPanGestureRecognizer(target: Handler.shared,
                                             action: #selector(Handler.handle(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = Handler.shared
            sv.addGestureRecognizer(pan)
        }
    }

    private static func collect(_ view: UIView, into out: inout [UIScrollView]) {
        if let sv = view as? UIScrollView { out.append(sv) }
        for sub in view.subviews { collect(sub, into: &out) }
    }

    @MainActor final class Handler: NSObject, UIGestureRecognizerDelegate {
        static let shared = Handler()
        var onDirection: ((Bool) -> Void)?
        /// The box's installer view: gestures count only
        /// while it is on screen and the scrolled view
        /// sits inside its frame.
        weak var scopeView: UIView?
        private var anchor: CGFloat = 0

        @objc func handle(_ gesture: UIPanGestureRecognizer) {
            guard let scopeView, scopeView.isVisibleInWindow,
                  let window = scopeView.window,
                  let gestureView = gesture.view,
                  gestureView.convert(gestureView.bounds, to: window)
                    .intersects(scopeView.convert(scopeView.bounds, to: window))
            else { return }
            let t = gesture.translation(in: gesture.view)
            switch gesture.state {
            case .began:
                anchor = t.y
            case .changed:
                let dy = t.y - anchor
                guard abs(dy) >= 56, abs(dy) > abs(t.x) * 1.2 else { return }
                anchor = t.y
                onDirection?(dy < 0)
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

private extension UIView {
    /// In a window, no hidden/transparent ancestor, and
    /// intersecting the window's bounds.
    var isVisibleInWindow: Bool {
        guard let window else { return false }
        var cursor: UIView? = self
        while let view = cursor {
            if view.isHidden || view.alpha < 0.01 { return false }
            cursor = view.superview
        }
        return convert(bounds, to: window).intersects(window.bounds)
    }

    func isAncestor(of view: UIView) -> Bool {
        var cursor = view.superview
        while let current = cursor {
            if current === self { return true }
            cursor = current.superview
        }
        return false
    }
}

/// Shared scroll-to-top anchor placed as the first row of every
/// tab page (and of the source detail page).
enum TabScrollAnchor {
    static let top = "sourcebox.tabTop"
    static let scrollSpace = "sourcebox.scrollSpace"
}

struct TabTopAnchor: View {
    var body: some View {
        Color.clear
            .frame(height: 1)
            .id(TabScrollAnchor.top)
            // Pre-iOS 18 at-top detection (1.0.50): report the
            // anchor's position in the page's scroll coordinate
            // space; the retap modifier reads it where
            // onScrollGeometryChange is unavailable. Harmless
            // on iOS 18+, which uses the geometry API instead.
            .background {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: ScrollTopPreferenceKey.self,
                        value: geo.frame(in: .named(TabScrollAnchor.scrollSpace)).minY
                    )
                }
            }
    }
}

/// Anchor minY in the page scroll space, for the pre-iOS 18
/// retap fallback.
private struct ScrollTopPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Dock re-tap handling for one scrollable tab page: the first
/// re-tap scrolls the page to its top anchor; a re-tap while
/// already at the top pops navigation back to the tab root.
/// `enabled` lets the sources root stand down while a source
/// detail page is pushed (the detail page handles the re-tap).
struct TabRetapScrollModifier: ViewModifier {
    var retapCount: Int
    var enabled: Bool = true
    var onPopToRoot: () -> Void = {}
    @State private var isAtTop = true
    /// At-top anchor position for the iOS 17 fallback.
    @State private var topBaseline: CGFloat = 0

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            Group {
                if #available(iOS 18.0, *) {
                    content
                        .onScrollGeometryChange(for: Bool.self) { geometry in
                            geometry.visibleRect.minY <= 1
                        } action: { _, atTop in
                            isAtTop = atTop
                        }
                } else {
                    // iOS 17 fallback: the top anchor reports
                    // its position in the scroll space. Its
                    // resting value at the top includes the
                    // safe-area inset, so track the maximum
                    // seen as the at-top baseline; scrolling
                    // only ever pushes the anchor below it.
                    // The baseline is re-learned after every
                    // scroll-to-top (see below), so a rotation
                    // that lowers the resting position cannot
                    // strand the at-top test (1.0.51).
                    content
                        .coordinateSpace(name: TabScrollAnchor.scrollSpace)
                        .onPreferenceChange(ScrollTopPreferenceKey.self) { minY in
                            let baseline = max(topBaseline, minY)
                            if baseline != topBaseline { topBaseline = baseline }
                            let atTop = minY >= baseline - 2
                            if atTop != isAtTop { isAtTop = atTop }
                        }
                }
            }
            .onChange(of: retapCount) { _ in
                guard enabled else { return }
                if isAtTop {
                    onPopToRoot()
                } else {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(TabScrollAnchor.top, anchor: .top)
                    }
                    isAtTop = true
                    // iOS 17 fallback: re-learn the at-top
                    // baseline from the anchor's resting
                    // position after this scroll, so rotating
                    // (which moves the resting position) can
                    // never leave pop-to-root unreachable.
                    // Unused on iOS 18+, which reads scroll
                    // geometry directly.
                    topBaseline = 0
                }
            }
        }
    }
}

extension View {
    func tabRetapScroll(retapCount: Int, enabled: Bool = true, onPopToRoot: @escaping () -> Void = {}) -> some View {
        modifier(TabRetapScrollModifier(retapCount: retapCount, enabled: enabled, onPopToRoot: onPopToRoot))
    }
}
