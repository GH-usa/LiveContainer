import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct SourcesView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var wallpaper: SBWallpaperStore
    /// Dock re-tap counter for this tab (scroll-to-top, then pop).
    var retapCount: Int = 0
    @State private var editMode: EditMode = .inactive
    @State private var showAdd = false
    @State private var selectedSource: UUID?
    @State private var unlockRecord: SourceRecord?
    @State private var editRecord: SourceRecord?
    @State private var errorRecord: SourceRecord?
    /// Working order while editing; committed on 完成 (exit saves).
    @State private var draftOrder: [UUID] = []
    @State private var showWallpaperPicker = false
    @State private var wallpaperItem: PhotosPickerItem?

    private var displayedRecords: [SourceRecord] {
        guard editMode == .active, !draftOrder.isEmpty else { return store.records }
        let byID = Dictionary(uniqueKeysWithValues: store.records.map { ($0.id, $0) })
        var ordered = draftOrder.compactMap { byID[$0] }
        let placed = Set(ordered.map { $0.id })
        ordered += store.records.filter { !placed.contains($0.id) }
        return ordered
    }

    var body: some View {
        NavigationStack {
            // Native List reorder: edit mode shows the system drag
            // handles and onMove edits draftOrder; 完成 commits via
            // applySourceOrder. (The hand-rolled drag ghosted and
            // overlapped neighbours.)
            List {
                TabTopAnchor()
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                header
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 5, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                if store.records.isEmpty {
                    EmptyStateView(symbol: "books.vertical", title: "还没有软件源", message: "点右上角 + 添加一个 AltSource 源地址")
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 7, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                ForEach(displayedRecords) { record in
                    SourceCard(record: record, editMode: editMode == .active) {
                        if editMode != .active, record.enabled {
                            selectedSource = record.id
                        }
                    }
                    .modifier(SourceCardMenu(
                        enabled: editMode != .active,
                        hasError: record.lastError != nil,
                        onCopy: { UIPasteboard.general.string = record.urlString },
                        onEdit: { editRecord = record },
                        onRefresh: { Task { await store.refreshSource(record.id, force: true) } },
                        onErrorDetail: { errorRecord = record },
                        onDelete: { store.deleteSource(record) }
                    ))
                    .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .onMove { offsets, destination in
                    var ids = displayedRecords.map { $0.id }
                    ids.move(fromOffsets: offsets, toOffset: destination)
                    draftOrder = ids
                }
                Text(editMode == .active
                     ? "拖动右侧手柄调整顺序 · 点「完成」保存"
                     : "点按源查看软件 · 开关可暂停使用该源 · 长按更多操作")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .wallpaperReadableText()
                    .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                // Bottom clearance for the Dock (raised 19pt in 1.0.40).
                Color.clear
                    .frame(height: 121)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .wallpaperTransparentNavigation()
            .wallpaperScrollEdges()
            .environment(\.editMode, $editMode)
            .environment(\.defaultMinListRowHeight, 1)
            .sheet(item: $unlockRecord) { record in
                UnlockSheet(record: record)
            }
            .sheet(item: $editRecord) { record in
                EditSourceSheet(record: record)
            }
            .sheet(item: $errorRecord) { record in
                RefreshErrorSheet(record: record)
            }
            .refreshable {
                await store.refreshAll(force: true)
            }
            // Re-tap: scroll to top; at the top this page already is
            // the tab root. While a detail page is pushed it owns
            // the re-tap (scroll detail top, then pop back here).
            .tabRetapScroll(retapCount: retapCount, enabled: selectedSource == nil)
            .navigationBarHidden(true)
            .navigationDestination(isPresented: Binding(
                get: { selectedSource != nil },
                set: { if !$0 { selectedSource = nil } }
            )) {
                if let sourceID = selectedSource {
                    SourceAppsView(sourceID: sourceID, retapCount: retapCount) {
                        withAnimation { selectedSource = nil }
                    }
                }
            }
            .sheet(isPresented: $showAdd) {
                AddSourceSheet()
            }
            .photosPicker(isPresented: $showWallpaperPicker, selection: $wallpaperItem,
                          matching: .any(of: [.images, .livePhotos, .videos]))
            .onChange(of: wallpaperItem) { item in
                guard let item else { return }
                Task { @MainActor in
                    await wallpaper.setPicked(item)
                    wallpaperItem = nil
                }
            }
            .alert("提示", isPresented: Binding(
                get: { store.globalError != nil },
                set: { if !$0 { store.globalError = nil } }
            )) {
                Button("好") { store.globalError = nil }
            } message: {
                Text(store.globalError ?? "")
            }
        }
    }

    private var header: some View {
        // 1.0.56: shared PageHeader so the 软件源 title sits on
        // the same baseline as the other three pages. The old
        // hand-rolled header carried a "SourceBox" subtitle line
        // that pushed this title ~24pt below the others; dropping
        // it also raises the whole page. The + menu moves to the
        // right of 编辑 (independent circle next to the capsule).
        // PageHeader's -12 top padding cancels ScrollView stack
        // spacing; this page is a List with no such spacing, so
        // +12 restores the shared start line (safeTop+1).
        PageHeader(title: "软件源") {
            HStack(spacing: 10) {
                Button(editMode == .active ? "完成" : "编辑") {
                    toggleEditMode()
                }
                .font(.system(size: 16, weight: .medium))
                .padding(.horizontal, 16)
                .frame(height: CapsuleMetrics.toolbarHeight)
                .compatGlass(in: Capsule())
                .buttonStyle(.plain)
                Menu {
                    Button {
                        showAdd = true
                    } label: {
                        Label("添加软件源", systemImage: "plus")
                    }
                    // No host-source import in the embedded
                    // box (there is no LiveContainer host).
                    Button {
                        showWallpaperPicker = true
                    } label: {
                        Label("设置壁纸", systemImage: "photo")
                    }
                    if wallpaper.image != nil {
                        Button {
                            wallpaper.clear()
                        } label: {
                            Label("恢复默认壁纸", systemImage: "arrow.counterclockwise")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .frame(width: 42, height: 42)
                        .compatGlass(in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 12)
    }

    // MARK: Edit mode (native List reorder)

    private func toggleEditMode() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            if editMode == .active {
                // Exit saves the order.
                store.applySourceOrder(draftOrder)
                draftOrder = []
                editMode = .inactive
            } else {
                draftOrder = store.records.map { $0.id }
                editMode = .active
            }
        }
    }
}

/// Long-press menu for a source card. In edit mode the modifier returns
/// the card untouched — registering a contextMenu with empty content
/// still creates a preview interaction that fights the List's native
/// reorder drag.
private struct SourceCardMenu: ViewModifier {
    var enabled: Bool
    var hasError: Bool
    var onCopy: () -> Void
    var onEdit: () -> Void
    var onRefresh: () -> Void
    var onErrorDetail: () -> Void
    var onDelete: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu {
                Button(action: onCopy) {
                    Label("复制地址", systemImage: "doc.on.doc")
                }
                Button(action: onEdit) {
                    Label("编辑", systemImage: "pencil")
                }
                Button(action: onRefresh) {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                if hasError {
                    Button(action: onErrorDetail) {
                        Label("查看刷新错误", systemImage: "exclamationmark.triangle")
                    }
                }
                Button(role: .destructive, action: onDelete) {
                    Label("删除", systemImage: "trash")
                }
            }
        } else {
            content
        }
    }
}

struct SourceCard: View {
    @EnvironmentObject private var store: SourceStore
    /// Over a custom wallpaper the tinted card goes translucent
    /// (material under a lighter tint) so the photo reads
    /// through; with no wallpaper the card is the original
    /// opaque tint (1.0.46).
    @Environment(\.wallpaperActive) private var wallpaperActive
    var record: SourceRecord
    var editMode: Bool
    var onTap: () -> Void

    @State private var showUpdated = false

    private var refreshStatusText: String {
        if let progress = store.refreshProgress[record.id] {
            return "缓存数据 · 刷新中 \(Int(progress * 100))%"
        }
        return "缓存数据 · 刷新中…"
    }

    /// " · 已过滤 N 个" when this source carries hidden junk entries.
    private var filteredSuffix: String {
        let count = store.filteredCount(for: record)
        return count > 0 ? " · 已过滤 \(count) 个" : ""
    }

    /// Second line of the card: refresh state first, then the transient
    /// 已更新 confirmation, then failure / lock / freshness.
    private var statusLine: (text: String, color: Color) {
        // Wallpaper opacities stepped up in 1.0.52: the
        // 更新于 line at 0.65 washed out over photos
        // (Jonny 20:56 CST). No-wallpaper values unchanged.
        let hasData = store.payloads[record.id] != nil || store.metadata[record.id] != nil
        if store.refreshing.contains(record.id) {
            return (hasData ? refreshStatusText : "刷新中…", wallpaperActive ? Color.primary.opacity(0.88) : .white.opacity(0.85))
        }
        if showUpdated, let finished = store.refreshFinishedAt[record.id] {
            return ("已更新 \(Self.timeText(finished))\(filteredSuffix)", wallpaperActive ? Color.primary.opacity(0.92) : .white.opacity(0.9))
        }
        if let error = record.lastError {
            return (hasData ? "缓存数据 · 刷新失败（\(error)）" : error, wallpaperActive ? .orange : .yellow)
        }
        if store.isStoreSource(record), store.lockedCount(for: record) > 0 {
            return ("\(store.lockedCount(for: record)) 个软件需解锁 · \(SourceBoxDate.relative(record.lastFetchedAt))\(filteredSuffix)", wallpaperActive ? Color.primary.opacity(0.88) : .white.opacity(0.85))
        }
        return ("\(SourceBoxDate.relative(record.lastFetchedAt))\(filteredSuffix)", wallpaperActive ? Color.primary.opacity(0.85) : .white.opacity(0.75))
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    /// Third line: the source address (local files show their name).
    private var urlLineText: String {
        if record.isLocalFile {
            return "本地文件 · \(record.urlString.replacingOccurrences(of: "local://", with: ""))"
        }
        return record.urlString
    }

    var body: some View {
        // Metadata fallbacks keep name/icon/tint/count correct before the
        // payload finishes loading (or if its cache is damaged).
        let tintHex = store.sourceTint(for: record)
        let tint = tintHex != nil ? Color(hex: tintHex) : Color.fallbackTint(for: record.urlString)
        let appCount = store.appCount(for: record)
        HStack(alignment: .center, spacing: 14) {
            if editMode {
                Button {
                    store.deleteSource(record)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.red)
                        .background(Circle().fill(.white))
                }
                .buttonStyle(.plain)
            }
            // Tappable area: icon + texts (the toggle on the right keeps its
            // own touches).
            Button(action: onTap) {
                HStack(spacing: 14) {
                    SourceIconView(iconURL: store.sourceIconURL(for: record), name: store.sourceName(for: record), size: 56)
                    // Three-line text block （名称 / 状态 / 链接）, vertically
                    // centered against the icon.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.sourceName(for: record))
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(wallpaperActive ? Color.primary : .white)
                            .lineLimit(1)
                        Text(statusLine.text)
                            .font(.system(size: 13, weight: wallpaperActive ? .semibold : .regular))
                            .foregroundStyle(statusLine.color)
                            .wallpaperReadableText()
                            .lineLimit(1)
                        // Address line: fixed width (the full text column,
                        // capped at 340pt) so it doesn't stretch/shrink
                        // with the status line above it.
                        Text(urlLineText)
                            .font(.system(size: 11, weight: wallpaperActive ? .semibold : .regular))
                            .foregroundStyle(wallpaperActive ? Color.primary.opacity(0.82) : .white.opacity(0.5))
                            .wallpaperReadableText()
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 340, alignment: .leading)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(editMode)
            // Edit mode: the List's native reorder handle takes the
            // trailing edge, so the count/toggle column steps aside.
            if !editMode {
                // Right column: app count on top, enable toggle below it.
                VStack(spacing: 6) {
                    if store.refreshing.contains(record.id), appCount == nil {
                        ProgressView()
                            .tint(wallpaperActive ? Color.primary : .white)
                            .frame(height: 30)
                    } else if let appCount {
                        Text("\(appCount)")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(wallpaperActive ? Color.primary : .white)
                            .frame(minWidth: 34)
                            .frame(height: 30)
                            .padding(.horizontal, 4)
                            .background(wallpaperActive ? Color.primary.opacity(0.12) : Color.white.opacity(0.28), in: Capsule())
                    } else {
                        Color.clear.frame(height: 30)
                    }
                    Toggle("", isOn: Binding(
                        get: { record.enabled },
                        set: { store.setEnabled(record, $0) }
                    ))
                    .labelsHidden()
                    .tint(.green)
                    .scaleEffect(0.78)
                    .frame(height: 26)
                }
            }
        }
        .padding(.horizontal, 18)
        .frame(height: 96, alignment: .center)
        .background {
            if wallpaperActive {
                // 1.0.48: the shared translucent glass (light
                // blur + low-opacity polarity fill) under a
                // light source tint — the wallpaper clearly
                // shows through while the source keeps its
                // color identity; card text follows the
                // system color scheme (1.0.49: the wallpaper
                // never forces a scheme). 1.0.64 (Jonny): only
                // the source-color tag layer goes 20% more
                // transparent — tint fill 0.30→0.24 /
                // 0.14→0.11; the glass blur and rim stay.
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .opacity(0.42)
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(tint.opacity(record.enabled ? 0.24 : 0.11))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
                    }
            } else {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(tint.opacity(record.enabled ? 1 : 0.45))
            }
        }
        .saturation(record.enabled ? 1 : 0.35)
        .task(id: store.refreshFinishedAt[record.id]) {
            guard store.refreshFinishedAt[record.id] != nil else { return }
            showUpdated = true
            try? await Task.sleep(for: .seconds(8))
            showUpdated = false
        }
    }
}

struct AddSourceSheet: View {
    @EnvironmentObject private var store: SourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var showScanner = false
    @State private var showImporter = false
    @State private var importResults: [SourceImportResult] = []
    @State private var importMessage: String?

    private var detectedLinks: [String] { SourceLinkExtractor.extract(urlText) }

    var body: some View {
        NavigationStack {
            Form {
                Section("源地址") {
                    ZStack(alignment: .topLeading) {
                        if urlText.isEmpty {
                            Text("粘贴一个或多个源链接（一行一个，或混在文字里）")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                        }
                        TextEditor(text: $urlText)
                            .frame(minHeight: 88)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if !detectedLinks.isEmpty {
                        Text("识别到 \(detectedLinks.count) 个链接")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let importMessage {
                        Text(importMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    Button {
                        if let pasted = UIPasteboard.general.string {
                            urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            importMessage = nil
                        }
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                    if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                        Button {
                            showScanner = true
                        } label: {
                            Label("扫码添加", systemImage: "qrcode.viewfinder")
                        }
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("从文件导入 JSON", systemImage: "folder")
                    }
                }
                Section {
                    Button(detectedLinks.count > 1 ? "添加全部（\(detectedLinks.count)）" : "添加") {
                        importFromText()
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !importResults.isEmpty {
                    Section("导入结果") {
                        ForEach(importResults) { result in
                            HStack(spacing: 10) {
                                Image(systemName: resultIcon(result.outcome))
                                    .foregroundStyle(resultColor(result.outcome))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(result.link)
                                        .font(.system(size: 13))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(result.outcome.label)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text(importSummary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("完成") { dismiss() }
                    }
                }
            }
            .wallpaperFormBackdrop()
            .navigationTitle("添加软件源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerView { value in
                    urlText = value
                    showScanner = false
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        store.addLocalSource(data: data, suggestedName: url.lastPathComponent)
                        if store.globalError == nil { dismiss() }
                    } else {
                        store.globalError = "读取文件失败"
                    }
                case .failure(let error):
                    store.globalError = error.localizedDescription
                }
            }
        }
    }

    private func importFromText() {
        let results = store.addSources(fromText: urlText)
        if results.isEmpty {
            importMessage = "没有找到 http(s) 链接，请检查粘贴内容"
            return
        }
        importMessage = nil
        // Single clean add keeps the old one-tap flow; anything else
        // (bulk, duplicates, failures) shows the per-link summary.
        if results.count == 1, results[0].outcome == .added {
            dismiss()
            return
        }
        importResults = results
        urlText = ""
    }

    private var importSummary: String {
        let added = importResults.filter { $0.outcome == .added }.count
        let existing = importResults.filter { $0.outcome == .existing }.count
        let invalid = importResults.filter { if case .invalid = $0.outcome { return true }; return false }.count
        return "成功添加 \(added) · 跳过已存在 \(existing) · 失败 \(invalid)"
    }

    private func resultIcon(_ outcome: SourceImportOutcome) -> String {
        switch outcome {
        case .added: return "checkmark.circle.fill"
        case .existing: return "arrow.uturn.forward.circle.fill"
        case .invalid: return "xmark.circle.fill"
        }
    }

    private func resultColor(_ outcome: SourceImportOutcome) -> Color {
        switch outcome {
        case .added: return .green
        case .existing: return .secondary
        case .invalid: return .red
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    var onScan: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onScan: onScan)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onScan: (String) -> Void
        private var delivered = false

        init(onScan: @escaping (String) -> Void) {
            self.onScan = onScan
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !delivered else { return }
            for item in addedItems {
                if case .barcode(let barcode) = item, let value = barcode.payloadStringValue {
                    delivered = true
                    dataScanner.stopScanning()
                    onScan(value)
                    return
                }
            }
        }
    }
}

struct SourceAppsView: View {
    @EnvironmentObject private var store: SourceStore
    @Environment(\.wallpaperActive) private var wallpaperActive
    @AppStorage("sourcebox.layoutMode") private var layoutRaw: String = CatalogLayout.banner.rawValue
    @AppStorage("sourcebox.sortMode") private var sortRaw: String = CatalogSort.defaultOrder.rawValue
    var sourceID: UUID
    /// Dock re-tap counter: scroll this detail page to top first,
    /// then pop back to the sources root via onPopToRoot.
    var retapCount: Int = 0
    var onPopToRoot: () -> Void = {}
    @State private var revealLimit = 240
    @State private var showUnlock = false
    @State private var showErrorDetail = false
    @State private var showDescription = false

    private var layout: CatalogLayout { CatalogLayout(rawValue: layoutRaw) ?? .banner }
    private var sort: CatalogSort { CatalogSort(rawValue: sortRaw) ?? .defaultOrder }

    var body: some View {
        let source = store.payloads[sourceID]
        let record = store.records.first { $0.id == sourceID }
        ScrollView {
            // Spacing 12 + 1pt top pad puts the first block on the
            // 软件 page's search-field line (pixel-measured); the
            // fixed-height header block below keeps the first grid
            // row on the same baseline on both pages.
            LazyVStack(alignment: .leading, spacing: 12) {
                TabTopAnchor()
                if let source {
                    if store.refreshing.contains(sourceID) {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(store.refreshProgress[sourceID].map { "正在刷新… \(Int($0 * 100))%" } ?? "正在刷新…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if let record, let error = record.lastError {
                        // Cached data stays on screen; the failure is a
                        // banner with the full reason one tap away.
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("刷新失败（\(error)）")
                                    .font(.system(size: 15, weight: .semibold))
                                Text("正在显示缓存数据")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("详情") { showErrorDetail = true }
                                .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.14))
                                .buttonStyle(.plain)
                            Button("重试") {
                                Task { await store.refreshSource(sourceID, force: true) }
                            }
                            .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.14))
                            .buttonStyle(.plain)
                        }
                        .padding(12)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                    if source.isStore, let record {
                        let stats = store.unlockStats(for: record)
                        if stats.locked > 0 {
                            HStack(spacing: 10) {
                                Image(systemName: "lock.fill")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(stats.locked) 个软件待解锁")
                                        .font(.system(size: 15, weight: .semibold))
                                    Text(stats.downloadable > 0
                                         ? "已绑定 · \(stats.downloadable) 个软件可下载"
                                         : "绑定 UDID 解锁后即可下载")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("去解锁") { showUnlock = true }
                                    .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.14))
                                    .buttonStyle(.plain)
                            }
                            .padding(12)
                            .wallpaperSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        } else if stats.downloadable > 0 {
                            HStack(spacing: 10) {
                                Image(systemName: "lock.open.fill")
                                    .foregroundStyle(.green)
                                Text("已绑定 · \(stats.downloadable) 个软件可下载")
                                    .font(.system(size: 15, weight: .semibold))
                                Spacer()
                            }
                            .padding(12)
                            .wallpaperSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                    // Fixed-height header block aligned with the 软件
                    // page: description slot = search-field height
                    // (46), filtered slot = chips-bar height (42),
                    // 12pt gaps — the first grid row lands on the
                    // same baseline on both pages no matter how long
                    // the description is. Long descriptions truncate
                    // and open in full on tap.
                    let description = source.description ?? ""
                    let filteredCount = record.map { store.filteredCount(for: $0) } ?? 0
                    if !description.isEmpty || filteredCount > 0 {
                        VStack(alignment: .leading, spacing: 12) {
                            if !description.isEmpty {
                                descriptionSlot(description, expanded: filteredCount == 0)
                            } else {
                                Color.clear.frame(height: 46)
                            }
                            if filteredCount > 0 {
                                HStack(spacing: 10) {
                                    Image(systemName: "line.3.horizontal.decrease.circle")
                                        .foregroundStyle(.secondary)
                                    Text("已过滤 \(filteredCount) 个垃圾条目")
                                        .font(.system(size: 14))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Toggle("显示已过滤", isOn: $store.showFilteredEntries)
                                        .font(.system(size: 14))
                                        .fixedSize()
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 42)
                                .wallpaperSurface(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }
                    // Precomputed off-main by the store (grouped + both
                    // sort orders); switching sort is an instant swap.
                    // Before the rebuild lands, entries build straight
                    // from the cached payload — never a blank page.
                    let entries = store.sourceEntriesOrFallback(sourceID, sort: sort)
                    if entries.isEmpty {
                        if store.catalogUpdating || store.isPreparingEntries(sourceID) {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在整理软件列表…")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                        } else {
                            EmptyStateView(
                                symbol: "tray",
                                title: "暂无可显示的软件",
                                message: (record.map { store.filteredCount(for: $0) } ?? 0) > 0
                                    ? "条目已被垃圾过滤隐藏，可打开上方「显示已过滤」查看"
                                    : "这个源目前没有可显示的软件"
                            )
                        }
                    }
                    if layout == .banner {
                        ForEach(entries.prefix(revealLimit)) { entry in
                            CatalogRow(entry: entry)
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                            ForEach(entries.prefix(revealLimit)) { entry in
                                CatalogGridCell(entry: entry)
                            }
                        }
                    }
                    if entries.count > revealLimit {
                        Color.clear.frame(height: 1)
                            .onAppear {
                                IconCache.shared.prefetch(entries[revealLimit..<min(entries.count, revealLimit + 240)].compactMap { $0.app.iconURL })
                                revealLimit += 240
                            }
                    }
                } else if !store.cacheLoaded {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在载入缓存…")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                } else {
                    VStack(spacing: 16) {
                        EmptyStateView(
                            symbol: "exclamationmark.triangle",
                            title: "源数据不可用",
                            message: record?.lastError.map { "刷新失败（\($0)），且没有可用缓存" } ?? "没有可用缓存，请刷新重试"
                        )
                        HStack(spacing: 12) {
                            Button("重新刷新") {
                                Task { await store.refreshSource(sourceID, force: true) }
                            }
                            .actionCapsule(foreground: .accentColor, background: Color.accentColor.opacity(0.16))
                            .buttonStyle(.plain)
                            if record?.lastError != nil {
                                Button("查看错误详情") { showErrorDetail = true }
                                    .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.16))
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.top, 1)
            .padding(.horizontal, 16)
            .padding(.bottom, 97)
        }
        .onChange(of: sortRaw) { _ in revealLimit = 240 }
        .task(id: store.catalogGeneration) {
            IconCache.shared.prefetch(store.sourceEntriesOrFallback(sourceID, sort: sort).prefix(240).compactMap { $0.app.iconURL })
        }
        .navigationTitle(record.map { store.sourceName(for: $0) } ?? source?.name ?? "软件源")
        .navigationBarTitleDisplayMode(.large)
        // Same two separate pills as the 软件 page header (sort
        // capsule + circular layout button); on iOS 26 the
        // toolbar's shared glass background is hidden so they
        // don't nest inside it (compat modifier, 1.0.50).
        .sourceDetailToolbar()
        .refreshable {
            await store.refreshSource(sourceID, force: true)
        }
        // 1.0.77: entering a source detail revalidates it in the
        // background (cache paints first, landing payload updates
        // the UI) — detail entry used to show cache only, so a
        // source could sit on days-old versions until a pull.
        .task {
            await store.refreshSourceOnDetailEntry(sourceID)
        }
        .wallpaperTransparentNavigation()
        .wallpaperScrollEdges()
        .tabRetapScroll(retapCount: retapCount, onPopToRoot: onPopToRoot)
        .sheet(isPresented: $showUnlock) {
            if let record {
                UnlockSheet(record: record)
            }
        }
        .sheet(isPresented: $showErrorDetail) {
            if let record {
                RefreshErrorSheet(record: record)
            }
        }
        .sheet(isPresented: $showDescription) {
            NavigationStack {
                ScrollView {
                    Text(store.payloads[sourceID]?.description ?? "")
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .wallpaperReadableText()
                }
                .wallpaperBackdrop()
                .wallpaperScrollEdges()
                .navigationTitle("源简介")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showDescription = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// Description in its fixed-height alignment slot (46pt, or the
    /// full 100pt block when there is no filtered row). Text beyond
    /// the slot truncates; tapping opens the full text.
    private func descriptionSlot(_ text: String, expanded: Bool) -> some View {
        let tappable = text.count > (expanded ? 100 : 52)
        return Text(text)
            .font(.subheadline)
            .lineSpacing(-1)
            .foregroundStyle(wallpaperActive ? Color.primary.opacity(0.85) : Color.secondary)
            .lineLimit(expanded ? 4 : 2)
            .frame(maxWidth: .infinity, minHeight: expanded ? 100 : 46, alignment: .topLeading)
            // Over a wallpaper the description sits on the shared
            // glass so it never drowns in the photo (1.0.48);
            // the fixed slot height keeps page alignment.
            .padding(.horizontal, wallpaperActive ? 10 : 0)
            .padding(.vertical, wallpaperActive ? 6 : 0)
            .background {
                if wallpaperActive {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .opacity(0.30)
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.primary.opacity(0.10))
                        }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if tappable { showDescription = true }
            }
    }
}

/// Full refresh-failure detail: error code, reason, every host tried.
/// Copyable, with a retry that force-refreshes the source.
struct RefreshErrorSheet: View {
    @EnvironmentObject private var store: SourceStore
    @Environment(\.dismiss) private var dismiss
    var record: SourceRecord
    @State private var copied = false

    private var liveRecord: SourceRecord {
        store.records.first { $0.id == record.id } ?? record
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.system(size: 22))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.sourceName(for: liveRecord))
                                .font(.system(size: 17, weight: .semibold))
                            Text(liveRecord.lastError ?? "刷新失败")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .wallpaperReadableText()
                    }
                    Text(liveRecord.lastErrorDetail ?? liveRecord.lastError ?? "没有更多详情")
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    HStack(spacing: 12) {
                        Button {
                            UIPasteboard.general.string = liveRecord.lastErrorDetail ?? liveRecord.lastError ?? ""
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制详情", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .actionCapsule(foreground: .accentColor, background: Color.accentColor.opacity(0.16))
                        }
                        .buttonStyle(.plain)
                        Button {
                            Task { await store.refreshSource(record.id, force: true) }
                            dismiss()
                        } label: {
                            Label("重新刷新", systemImage: "arrow.clockwise")
                                .actionCapsule(foreground: .orange, background: Color.orange.opacity(0.16))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .wallpaperBackdrop()
            .wallpaperScrollEdges()
            .navigationTitle("刷新错误")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Edit a source: custom display name and address. Saving a new address
/// force-refreshes; the cached payload stays visible until it lands.
struct EditSourceSheet: View {
    @EnvironmentObject private var store: SourceStore
    @Environment(\.dismiss) private var dismiss
    var record: SourceRecord
    @State private var nameText: String = ""
    @State private var urlText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("源名称") {
                    TextField(store.payloads[record.id]?.name ?? "自定义名称（留空用源自带名称）", text: $nameText)
                        .autocorrectionDisabled()
                }
                Section("源地址") {
                    TextField("https://…", text: $urlText)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .font(.system(size: 14, design: .monospaced))
                        .disabled(record.isLocalFile)
                    if record.isLocalFile {
                        Text("本地文件源不能改地址")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .wallpaperFormBackdrop()
            .navigationTitle("编辑软件源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.updateSource(record, customName: nameText, urlString: urlText)
                        dismiss()
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                nameText = record.customName ?? ""
                urlText = record.urlString
            }
        }
    }
}
