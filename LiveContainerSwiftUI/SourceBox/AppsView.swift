import SwiftUI

struct AppsView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    /// Dock re-tap counter: scrolls this page to top (no nav stack
    /// to pop on this tab).
    var retapCount: Int = 0
    @AppStorage("sourcebox.layoutMode") private var layoutRaw: String = CatalogLayout.banner.rawValue
    @AppStorage("sourcebox.sortMode") private var sortRaw: String = CatalogSort.defaultOrder.rawValue
    @State private var searchText = ""
    @State private var selectedSourceID: UUID?
    @State private var revealLimit = 240
    /// Filtered rows, computed off the main actor from the store's
    /// precomputed catalog indexes. Sorting never happens in the view:
    /// switching 默认/最新 is an instant swap between two ready arrays.
    /// (The old in-body filter+sort over 22k entries froze, then
    /// watchdog-killed, the app on every sort switch.)
    @State private var filtered: [CatalogApp] = []
    @State private var filtering = false
    /// Multi-select batch install (1.0.54): select mode swaps
    /// row taps to selection toggles; the bottom bar queues the
    /// whole selection through DownloadEngine.enqueueBatch.
    @State private var selecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var batchToast: String?

    private var layout: CatalogLayout { CatalogLayout(rawValue: layoutRaw) ?? .banner }
    private var sort: CatalogSort { CatalogSort(rawValue: sortRaw) ?? .defaultOrder }

    private var filterKey: String {
        "\(sortRaw)|\(searchText)|\(selectedSourceID?.uuidString ?? "")|\(store.catalogGeneration)"
    }

    /// True while the catalog has not painted yet: initial cache
    /// load running, a filter pass in flight, or a refresh still
    /// working toward the first paint. The empty state must not
    /// show in any of these — cached content is on its way.
    private var awaitingCatalog: Bool {
        store.awaitingFirstPaint || filtering || (!store.firstPaintReady && !store.refreshing.isEmpty)
    }

    private var emptyMessage: String {
        if !searchText.isEmpty { return "换个关键词试试" }
        if selectedSourceID != nil { return "该源暂无可显示的软件" }
        return "先在软件源里添加并刷新软件源"
    }

    private func recomputeFiltered() async {
        let base = sort == .newest ? store.catalogNewest : store.catalog
        let query = searchText.lowercased()
        let selected = selectedSourceID
        filtering = true
        let result = await Task.detached(priority: .userInitiated) {
            base.filter { entry in
                if let selected, entry.sourceID != selected { return false }
                if query.isEmpty { return true }
                return entry.searchText.contains(query)
            }
        }.value
        guard !Task.isCancelled else { return }
        filtered = result
        filtering = false
        // First paint warms only the first screenful; the reveal
        // sentinel keeps warming 240-icon chunks while scrolling.
        // Prefetching 240 at cold start competed with snapshot
        // decode and payload parsing for disk and CPU.
        IconCache.shared.prefetch(result.prefix(48).compactMap { $0.app.iconURL })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TabTopAnchor()
                    PageHeader(title: "软件", titleTrailing: {
                        // 1.0.66: multi-select is a plain circle
                        // symbol on the title line's far right —
                        // regular stroke, no glass/border backing
                        // (Jonny 07:44–07:46 CST, preview v3).
                        // Hollow circle unselected; selecting turns
                        // it into a solid circle with a check
                        // (checkmark.circle.fill in primary: white
                        // disc, dark check in dark mode). The 42pt
                        // frame is the tap target; the 19pt glyph
                        // sits 2.5pt low so its bottom edge aligns
                        // with the title glyphs' bottom (38pt text
                        // descender space ≈ 9pt below baseline).
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selecting.toggle()
                                if !selecting { selectedIDs.removeAll() }
                            }
                        } label: {
                            Image(systemName: selecting ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 19, weight: .regular))
                                .foregroundStyle(.primary)
                                .wallpaperReadableText()
                                .frame(width: 42, height: 42)
                                .offset(y: 2.5)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(selecting ? "完成" : "多选")
                    }) {
                        if store.catalogUpdating || filtering {
                            ProgressView()
                                .controlSize(.small)
                        }
                        SortToggleButton()
                        LayoutToggleButton()
                    }
                    if !store.refreshing.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在刷新 \(store.refreshing.count) 个软件源…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    searchField
                    filterChips
                    if filtered.isEmpty {
                        if awaitingCatalog {
                            // Cache exists (or a refresh is in flight)
                            // but nothing has painted yet: show a
                            // neutral loading state, never the
                            // "没有软件" empty state.
                            VStack(spacing: 10) {
                                ProgressView()
                                Text("正在加载软件目录…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            .wallpaperReadableText()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                        } else {
                            EmptyStateView(symbol: "square.grid.3x3", title: "没有软件", message: emptyMessage)
                        }
                    } else if layout == .banner {
                        LazyVStack(spacing: 10) {
                            ForEach(filtered.prefix(revealLimit)) { entry in
                                CatalogRow(entry: entry, selection: selecting ? selectedIDs.contains(entry.id) : nil, onToggleSelect: { toggleSelect(entry) })
                            }
                            revealSentinel
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            ForEach(filtered.prefix(revealLimit)) { entry in
                                CatalogGridCell(entry: entry, selection: selecting ? selectedIDs.contains(entry.id) : nil, onToggleSelect: { toggleSelect(entry) })
                            }
                        }
                        revealSentinel
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 97)
            }
            .wallpaperTransparentNavigation()
            .wallpaperScrollEdges()
            .navigationBarHidden(true)
            .refreshable {
                await store.refreshAll(force: true)
            }
            .tabRetapScroll(retapCount: retapCount)
            .overlay(alignment: .bottom) {
                if selecting {
                    batchBar
                        .padding(.horizontal, 16)
                        .padding(.bottom, 92)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottom) {
                if let batchToast {
                    CopyToastView(text: batchToast)
                        .padding(.bottom, 160)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: selecting)
            .animation(.easeInOut(duration: 0.2), value: batchToast)
            .onChange(of: searchText) { _ in revealLimit = 240 }
            .onChange(of: selectedSourceID) { _ in revealLimit = 240 }
            .onChange(of: sortRaw) { _ in revealLimit = 240 }
            .task(id: filterKey) {
                await recomputeFiltered()
            }
        }
    }

    // MARK: Batch install (1.0.54)

    /// An entry can join a batch when it has a downloadable
    /// latest version and is not behind a source unlock.
    /// APK entries never join (1.0.70): batch install
    /// dispatches installs, and APKs are download-only.
    private func batchEligible(_ entry: CatalogApp) -> Bool {
        !entry.groupLocked && entry.bestEntry.latest != nil && !entry.isAPKEntry
    }

    private func toggleSelect(_ entry: CatalogApp) {
        guard batchEligible(entry) else {
            showBatchToast(entry.isAPKEntry
                ? "「\(entry.app.name)」是 APK，仅支持单个下载"
                : "「\(entry.app.name)」暂不可批量安装")
            return
        }
        if selectedIDs.contains(entry.id) {
            selectedIDs.remove(entry.id)
        } else {
            selectedIDs.insert(entry.id)
        }
    }

    private var batchBar: some View {
        HStack(spacing: 12) {
            Button("全选") {
                selectedIDs = Set(filtered.filter(batchEligible).map(\.id))
            }
            .font(.system(size: 15, weight: .semibold))
            .buttonStyle(.plain)
            Text("已选 \(selectedIDs.count) 个")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                let entries = filtered.filter { selectedIDs.contains($0.id) }
                let queued = downloads.enqueueBatch(entries: entries)
                selecting = false
                selectedIDs.removeAll()
                showBatchToast(queued > 0 ? "已加入批量队列 \(queued) 个，下载页看进度" : "所选应用已在队列中")
            } label: {
                Text("批量安装")
                    .actionCapsule(foreground: .white, background: selectedIDs.isEmpty ? Color.gray : Color(red: 0.0, green: 0.45, blue: 0.95))
            }
            .buttonStyle(.plain)
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .wallpaperSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func showBatchToast(_ text: String) {
        batchToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if batchToast == text { batchToast = nil }
        }
    }

    @ViewBuilder
    private var revealSentinel: some View {
        if filtered.count > revealLimit {
            Color.clear.frame(height: 1)
                .onAppear {
                    // Warm the next chunk's icons before they scroll in.
                    IconCache.shared.prefetch(filtered[revealLimit..<min(filtered.count, revealLimit + 240)].compactMap { $0.app.iconURL })
                    revealLimit += 240
                }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索软件", text: $searchText)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        // Fixed 46pt: the source-detail description slot uses the
        // same height so both pages' first grid row aligns.
        .frame(height: 46)
        .wallpaperSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "全部", selected: selectedSourceID == nil) {
                    selectedSourceID = nil
                }
                ForEach(store.records.filter { $0.enabled }) { record in
                    chip(title: store.sourceName(for: record), selected: selectedSourceID == record.id) {
                        selectedSourceID = record.id
                    }
                }
            }
            .padding(4)
        }
        // Fixed 42pt: the source-detail filtered row uses the same
        // height so both pages' first grid row aligns.
        .frame(height: 42)
        .wallpaperSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func chip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: CapsuleMetrics.actionFontSize, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .padding(.horizontal, CapsuleMetrics.actionHorizontalPadding)
                .frame(minHeight: CapsuleMetrics.actionHeight, maxHeight: CapsuleMetrics.actionHeight)
                .background(selected ? Color.gray.opacity(0.16) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Shared install/unlock tap handling for rows and grid cells.
struct EntryActionButton: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    var entry: CatalogApp
    var compact: Bool = false
    /// Card toast channel for 打开 failures; pages without a
    /// toast (detail / 更新） fall back to an alert below.
    var onToast: ((String) -> Void)? = nil
    @State private var showUnlock = false
    @State private var showOpenFailed = false
    @State private var openFailureMessage = "无法打开该应用"

    private var activeJob: DownloadJob? {
        for member in entry.groupMembers {
            if let job = downloads.activeJob(forBundleID: member.app.bundleIdentifier, version: member.latest?.version) {
                return job
            }
        }
        return nil
    }

    var body: some View {
        StatePillButton(state: store.installState(for: entry, downloads: downloads), speed: currentSpeed, compact: compact, action: {
            // Tap on a transfer capsule toggles pause/resume; cancel
            // lives on long-press.
            if let job = activeJob {
                switch job.state {
                case .downloading, .queued: downloads.pause(job)
                case .paused: downloads.resume(job)
                default: break
                }
                return
            }
            if entry.groupLocked {
                showUnlock = true
            } else if case .downloadFailed = store.installState(for: entry, downloads: downloads),
                      let job = failedDownloadJob {
                // Retry: resume the failed job (keeps downloaded
                // segments), same as the 下载 page's 重试.
                downloads.resume(job)
            } else if case .installFailed = store.installState(for: entry, downloads: downloads),
                      let job = failedJob {
                // Retry: re-send the already-downloaded IPA to the
                // host instead of downloading it again.
                Task { await DispatchCoordinator.shared.dispatch(job: job, store: store, downloads: downloads) }
            } else if case .builtIn = store.installState(for: entry, downloads: downloads) {
                // The box itself: focus the embedded box
                // (the desktop brings its window forward);
                // never install a guest copy back.
                NotificationCenter.default.post(name: .zcSourceBoxFocus, object: nil)
            } else if case .installed = store.installState(for: entry, downloads: downloads) {
                // 打开： launch through the host link (LC/ZC),
                // the same route as the long-press 打开应用
                // menu. A failed open is surfaced, never faked.
                guard let installed = store.installedApp(for: entry) else {
                    reportOpenFailure("未找到该应用的安装记录，请下拉刷新后重试")
                    return
                }
                Task {
                    if case .failed(let message) = await ContainerBridge.shared.openInstalledApp(installed) {
                        reportOpenFailure(message)
                    }
                }
            } else {
                let target = entry.bestEntry
                if let latest = target.latest {
                    downloads.enqueue(app: target, version: latest)
                }
            }
        }, cancelAction: activeJob.map { job in { downloads.cancel(job) } })
        .sheet(isPresented: $showUnlock) {
            if let record = store.records.first(where: { $0.id == entry.bestEntry.sourceID }) {
                UnlockSheet(record: record)
            }
        }
        .alert(openFailureMessage, isPresented: $showOpenFailed) {
            Button("好", role: .cancel) {}
        }
    }

    private func reportOpenFailure(_ message: String) {
        if let onToast {
            onToast(message)
        } else {
            openFailureMessage = message
            showOpenFailed = true
        }
    }

    private var failedJob: DownloadJob? {
        for member in entry.groupMembers {
            guard let latest = member.latest,
                  let job = downloads.failedInstallJob(forBundleID: member.app.bundleIdentifier, version: latest.version),
                  job.version == latest.version else { continue }
            return job
        }
        return nil
    }

    private var failedDownloadJob: DownloadJob? {
        for member in entry.groupMembers {
            guard let latest = member.latest,
                  let job = downloads.failedDownloadJob(forBundleID: member.app.bundleIdentifier, version: latest.version),
                  job.version == latest.version else { continue }
            return job
        }
        return nil
    }

    private var currentSpeed: Double {
        for member in entry.groupMembers {
            if let job = downloads.activeJob(forBundleID: member.app.bundleIdentifier, version: member.latest?.version) {
                return downloads.speeds[job.id] ?? 0
            }
        }
        return 0
    }
}

/// Long-press menu shared by app cards （软件 / 更新 / 源详情）:
/// 打开应用 and 卸载应用 appear only for installed apps,
/// 复制链接 only when a download URL exists. The capsule's own
/// tap/long-press actions are separate and unchanged.
struct AppCardMenu: View {
    @EnvironmentObject private var store: SourceStore
    var entry: CatalogApp
    var onCopy: (String) -> Void
    var onToast: (String) -> Void
    var onUninstall: (InstalledApp) -> Void

    var body: some View {
        Group {
            if let installed = store.installedApp(for: entry),
               installed.folder != nil || installed.bundleIdentifier == ZCSourceBoxIdentity.bundleID {
                Button {
                    Task {
                        if case .failed(let message) = await ContainerBridge.shared.openInstalledApp(installed) {
                            onToast(message)
                        }
                    }
                } label: {
                    Label("打开应用", systemImage: "arrow.up.forward.app")
                }
            }
            if let url = entry.bestEntry.latest?.downloadURL, !url.isEmpty {
                Button {
                    onCopy(url)
                } label: {
                    Label("复制链接", systemImage: "doc.on.doc")
                }
            }
            if let installed = store.installedApp(for: entry),
               installed.bundleIdentifier != ZCSourceBoxIdentity.bundleID {
                Button(role: .destructive) {
                    onUninstall(installed)
                } label: {
                    Label("卸载应用", systemImage: "trash")
                }
            }
        }
    }
}

struct CatalogRow: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    var entry: CatalogApp
    /// Batch-select state (1.0.54): nil = normal mode (tap opens
    /// detail); true/false = select mode, tap toggles selection
    /// and the install capsule gives way to a checkmark.
    var selection: Bool? = nil
    var onToggleSelect: (() -> Void)? = nil
    @State private var showDetail = false
    @State private var actionToast: String?
    @State private var pendingUninstall: InstalledApp?

    var body: some View {
        HStack(spacing: 12) {
            SBAppIconView(iconURL: entry.app.iconURL, name: entry.app.name, tint: entry.app.tintColor ?? entry.sourceTint, size: 56, cornerRadius: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.app.name)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                Text(versionLine)
                    .font(.system(size: 12))
                    .wallpaperSecondaryText()
                    .lineLimit(1)
                SourceChip(text: entry.sourceSummary, tint: entry.bestEntry.sourceTint)
                if let message = store.installState(for: entry, downloads: downloads).failureMessage {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            Spacer()
            if let selection {
                Image(systemName: selection ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 26))
                    .foregroundStyle(selection ? Color(red: 0.0, green: 0.45, blue: 0.95) : Color.secondary.opacity(0.5))
            } else {
                EntryActionButton(entry: entry, onToast: showToast)
            }
        }
        .padding(12)
        .appCardStyle()
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {
            if selection != nil {
                onToggleSelect?()
            } else {
                showDetail = true
            }
        }
        .contextMenu {
            AppCardMenu(entry: entry, onCopy: copyDownloadLink, onToast: showToast, onUninstall: { pendingUninstall = $0 })
        }
        .overlay(alignment: .bottom) {
            if let actionToast {
                CopyToastView(text: actionToast)
                    .padding(.bottom, 6)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: actionToast)
        .confirmationDialog(
            "卸载「\(pendingUninstall?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingUninstall != nil },
                set: { if !$0 { pendingUninstall = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("卸载", role: .destructive) {
                if let app = pendingUninstall {
                    pendingUninstall = nil
                    performUninstall(app)
                }
            }
            Button("取消", role: .cancel) { pendingUninstall = nil }
        } message: {
            Text("将删除该应用及其数据，此操作不可撤销。")
        }
        .sheet(isPresented: $showDetail) {
            AppDetailView(entry: entry)
        }
    }

    private func copyDownloadLink(_ url: String) {
        UIPasteboard.general.string = url
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已复制下载链接")
    }

    private func showToast(_ text: String) {
        actionToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if actionToast == text { actionToast = nil }
        }
    }

    private func performUninstall(_ app: InstalledApp) {
        Task {
            let outcome = await ContainerBridge.shared.uninstallInstalledApp(app)
            switch outcome {
            case .removed:
                showToast("已卸载")
                store.refreshInstalled(force: true)
            case .sentToHost:
                showToast("已发送卸载请求")
                store.refreshInstalled(force: true)
            case .failed(let message):
                showToast(message)
            }
        }
    }

    /// Version + size line; the source rides its own chip so the
    /// hierarchy stays name → version → source.
    private var versionLine: String {
        let best = entry.bestEntry
        guard let latest = best.latest else { return "暂无版本" }
        var text = "\(latest.version) · \(Format.bytes(latest.size))"
        if let junkReason = entry.junkReason {
            text += " · 已过滤（\(junkReason)）"
        }
        return text
    }
}

struct CatalogGridCell: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    var entry: CatalogApp
    /// Batch-select state (1.0.54), same contract as CatalogRow.
    var selection: Bool? = nil
    var onToggleSelect: (() -> Void)? = nil
    @State private var showDetail = false
    @State private var actionToast: String?
    @State private var pendingUninstall: InstalledApp?

    var body: some View {
        // Compact grid card (Jonny 07:32/07:47, source label
        // 08:14): icon left with the status ring centered under
        // it; right column name → version·size → source → button,
        // all on one left edge. Fixed line heights + a
        // bottom-pinned button keep every card's button baseline
        // identical; card height 104pt.
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 5) {
                SBAppIconView(iconURL: entry.app.iconURL, name: entry.app.name, tint: entry.app.tintColor ?? entry.sourceTint, size: 56, cornerRadius: 13)
                StatusRingView(state: store.installState(for: entry, downloads: downloads))
                    .frame(width: 56)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                Text(versionLine)
                    .font(.system(size: 11))
                    .wallpaperSecondaryText()
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 14, alignment: .leading)
                    .padding(.top, 2)
                SourceChip(text: entry.sourceSummary, tint: entry.bestEntry.sourceTint, compact: true)
                    .frame(maxWidth: .infinity, minHeight: 13, alignment: .leading)
                    .padding(.top, 2)
                if let message = store.installState(for: entry, downloads: downloads).failureMessage {
                    Text(message)
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                }
                Spacer(minLength: 6)
                if let selection {
                    Image(systemName: selection ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 24))
                        .foregroundStyle(selection ? Color(red: 0.0, green: 0.45, blue: 0.95) : Color.secondary.opacity(0.5))
                        .frame(height: 30, alignment: .leading)
                } else {
                    EntryActionButton(entry: entry, compact: true, onToast: showToast)
                        .frame(height: 30, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 104, maxHeight: .infinity, alignment: .topLeading)
        .appCardStyle()
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture {
            if selection != nil {
                onToggleSelect?()
            } else {
                showDetail = true
            }
        }
        .contextMenu {
            AppCardMenu(entry: entry, onCopy: copyDownloadLink, onToast: showToast, onUninstall: { pendingUninstall = $0 })
        }
        .overlay(alignment: .bottom) {
            if let actionToast {
                CopyToastView(text: actionToast)
                    .padding(.bottom, 6)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: actionToast)
        .confirmationDialog(
            "卸载「\(pendingUninstall?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingUninstall != nil },
                set: { if !$0 { pendingUninstall = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("卸载", role: .destructive) {
                if let app = pendingUninstall {
                    pendingUninstall = nil
                    performUninstall(app)
                }
            }
            Button("取消", role: .cancel) { pendingUninstall = nil }
        } message: {
            Text("将删除该应用及其数据，此操作不可撤销。")
        }
        .sheet(isPresented: $showDetail) {
            AppDetailView(entry: entry)
        }
    }

    private func copyDownloadLink(_ url: String) {
        UIPasteboard.general.string = url
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("已复制下载链接")
    }

    private func showToast(_ text: String) {
        actionToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if actionToast == text { actionToast = nil }
        }
    }

    private func performUninstall(_ app: InstalledApp) {
        Task {
            let outcome = await ContainerBridge.shared.uninstallInstalledApp(app)
            switch outcome {
            case .removed:
                showToast("已卸载")
                store.refreshInstalled(force: true)
            case .sentToHost:
                showToast("已发送卸载请求")
                store.refreshInstalled(force: true)
            case .failed(let message):
                showToast(message)
            }
        }
    }

    /// Version + size line; the source rides its own chip so the
    /// hierarchy stays name → version → source.
    private var versionLine: String {
        let best = entry.bestEntry
        guard let latest = best.latest else { return "暂无版本" }
        var text = "\(latest.version) · \(Format.bytes(latest.size))"
        if let junkReason = entry.junkReason {
            text += " · 已过滤（\(junkReason)）"
        }
        return text
    }
}

/// Small confirmation capsule shown briefly after a card action.
struct CopyToastView: View {
    var text: String = "已复制下载链接"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(2)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.78), in: Capsule())
    }
}

struct AppDetailView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    @Environment(\.dismiss) private var dismiss
    var entry: CatalogApp
    @State private var selectedMemberID: String?

    /// Member chosen in the source picker (defaults to the best entry).
    private var selected: CatalogApp {
        if let selectedMemberID,
           let match = entry.groupMembers.first(where: { $0.id == selectedMemberID }) {
            return match
        }
        return entry.bestEntry
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if let message = store.installState(for: selected, downloads: downloads).failureMessage {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                            Text(message)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    if entry.groupLocked {
                        lockedBanner
                    }
                    if entry.alternates.count > 0 {
                        sourcePicker
                    }
                    if !selected.app.screenshotURLs.isEmpty {
                        screenshots
                    }
                    if let description = selected.app.localizedDescription, !description.isEmpty {
                        section(title: "简介") {
                            Text(description)
                                .font(.body)
                        }
                    }
                    if let latest = selected.latest, let notes = latest.localizedDescription, !notes.isEmpty {
                        section(title: "更新说明") {
                            Text(notes)
                                .font(.body)
                        }
                    }
                    section(title: "版本历史") {
                        VStack(spacing: 10) {
                            ForEach(selected.app.versions) { version in
                                versionRow(version)
                            }
                        }
                    }
                    infoSection
                }
                .padding(16)
            }
            .wallpaperBackdrop()
            .wallpaperTransparentNavigation()
            .wallpaperScrollEdges()
            .navigationTitle(entry.app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            SBAppIconView(iconURL: selected.app.iconURL, name: selected.app.name, tint: selected.app.tintColor ?? selected.sourceTint, size: 84, cornerRadius: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(selected.app.name)
                    .font(.title2.bold())
                    .wallpaperReadableText()
                if let developer = selected.app.developerName {
                    Text(developer)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let latest = selected.latest {
                    Text("\(latest.version) · \(Format.bytes(latest.size))")
                        .font(.subheadline)
                        .wallpaperSecondaryText()
                }
            }
            Spacer()
            EntryActionButton(entry: selected)
        }
    }

    /// Same app from several sources: pick which source to download from.
    private var sourcePicker: some View {
        section(title: "来源（\(entry.groupMembers.count)）") {
            VStack(spacing: 8) {
                ForEach(entry.groupMembers) { member in
                    Button {
                        selectedMemberID = member.id
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: member.id == selected.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(member.id == selected.id ? Color(red: 0.0, green: 0.45, blue: 0.95) : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.sourceName)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(memberSubtitle(member))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if member.locked {
                                Text("需解锁")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                        }
                        .padding(12)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func memberSubtitle(_ member: CatalogApp) -> String {
        guard let latest = member.latest else { return member.app.name }
        return "\(latest.version) · \(Format.bytes(latest.size))"
    }

    private var lockedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
            Text("该软件来自 UDID 自签源，绑定 UDID 解锁后才能下载。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var screenshots: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(selected.app.screenshotURLs, id: \.self) { string in
                    ScreenshotView(urlString: string)
                }
            }
        }
    }

    private func versionRow(_ version: AltVersion) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(version.version + (version.buildVersion.map { " (\($0))" } ?? ""))
                    .font(.system(size: 15, weight: .semibold))
                Text([version.parsedDate.map { SourceBoxDate.relative($0).replacingOccurrences(of: "更新于 ", with: "") },
                      Format.bytes(version.size)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .wallpaperSecondaryText()
            }
            Spacer()
            if version.isDownloadable {
                Button("下载") {
                    downloads.enqueue(app: selected, version: version)
                }
                .actionCapsule(foreground: Color(red: 0.0, green: 0.45, blue: 0.95), background: Color(red: 0.88, green: 0.93, blue: 1.0))
                .buttonStyle(.plain)
            } else {
                Text("需解锁")
                    .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.14))
            }
        }
        .padding(12)
        .wallpaperSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var infoSection: some View {
        section(title: "信息") {
            VStack(spacing: 8) {
                infoRow("来源", selected.sourceName)
                if !selected.app.isStoreApp {
                    // Real bundle ID once known (placeholder-ID
                    // sources declare sb.store.* in the catalog).
                    infoRow("包名", store.realBID(forSourceBID: selected.app.bundleIdentifier))
                }
                if let category = selected.app.category {
                    infoRow("类别", category)
                }
                if let minOS = selected.latest?.minOSVersion {
                    infoRow("最低系统", "iOS " + minOS)
                }
                if let installed = store.installedApp(for: entry) {
                    if installed.bundleIdentifier == ZCSourceBoxIdentity.bundleID {
                        infoRow("已内置", [installed.version, "zContainer"].compactMap { $0 }.joined(separator: " · "))
                    } else {
                        infoRow("已安装", [installed.version, installed.origin.label].compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .wallpaperReadableText()
            content()
                .wallpaperReadableText()
        }
    }
}

struct ScreenshotView: View {
    var urlString: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.15)
            }
        }
        .frame(width: 150, height: 300)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .task(id: urlString) {
            image = await IconCache.shared.image(for: urlString, pointSize: 150)
        }
    }
}
