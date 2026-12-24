import SwiftUI
import UniformTypeIdentifiers

struct DownloadsView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    /// Dock re-tap counter: scrolls this page to top (no nav stack
    /// to pop on this tab).
    var retapCount: Int = 0
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("sourcebox.layoutMode") private var layoutRaw: String = CatalogLayout.banner.rawValue
    @AppStorage("sourcebox.clipboardPromptedChange") private var clipboardPromptedChange: Int = -1
    @State private var shareJob: DownloadJob?
    @State private var showLinkSheet = false
    @State private var showImporter = false
    @State private var linkInitialText = ""
    @State private var clipboardHasLink = false
    @State private var clipboardError: String?

    private var layout: CatalogLayout { CatalogLayout(rawValue: layoutRaw) ?? .banner }

    /// Batch progress strip (1.0.54): one glance at the newest
    /// multi-select install — finished/total, failures called
    /// out without stopping the queue.
    private func batchStrip(_ batch: (total: Int, finished: Int, active: Int, failed: Int)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(red: 0.0, green: 0.45, blue: 0.95))
                Text("批量安装：已完成 \(batch.finished)/\(batch.total)")
                    .font(.system(size: 13, weight: .semibold))
                if batch.failed > 0 {
                    Text("· \(batch.failed) 个失败（不影响其余）")
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
                Spacer()
            }
            ProgressView(value: Double(batch.finished), total: Double(max(batch.total, 1)))
                .tint(Color(red: 0.0, green: 0.45, blue: 0.95))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var active: [DownloadJob] {
        downloads.jobs.filter { $0.state == .downloading || $0.state == .queued || $0.state == .paused }
    }

    private var failed: [DownloadJob] {
        downloads.jobs.filter { $0.state == .failed }
    }

    private var completed: [DownloadJob] {
        downloads.jobs.filter { $0.state == .completed }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TabTopAnchor()
                    PageHeader(title: "下载") {
                        LayoutToggleButton()
                    }

                    HStack(spacing: 10) {
                        Button {
                            showImporter = true
                        } label: {
                            Label("导入安装", systemImage: "square.and.arrow.down")
                                .actionCapsule(foreground: .white, background: Color(red: 0.0, green: 0.45, blue: 0.95))
                        }
                        .buttonStyle(.plain)
                        Button {
                            linkInitialText = ""
                            showLinkSheet = true
                        } label: {
                            Label("链接下载", systemImage: "link")
                                .actionCapsule(foreground: .white, background: Color(red: 0.0, green: 0.45, blue: 0.95))
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        if !completed.isEmpty {
                            Button("清除已完成") {
                                downloads.clearFinished()
                            }
                            .font(.subheadline)
                        }
                    }

                    if clipboardHasLink {
                        clipboardBanner
                    }

                    if let batch = downloads.latestBatch {
                        batchStrip(batch)
                    }

                    if downloads.jobs.isEmpty {
                        EmptyStateView(symbol: "icloud.and.arrow.down", title: "暂无下载", message: "在软件页点安装，或点上方「链接下载」粘贴 IPA 链接")
                    }

                    if layout == .banner {
                        if !active.isEmpty {
                            sectionTitle("进行中")
                            LazyVStack(spacing: 12) {
                                ForEach(active) { job in activeRow(job) }
                            }
                        }
                        if !failed.isEmpty {
                            sectionTitle("失败")
                            LazyVStack(spacing: 12) {
                                ForEach(failed) { job in failedRow(job) }
                            }
                        }
                        if !completed.isEmpty {
                            sectionTitle("已完成")
                            LazyVStack(spacing: 12) {
                                ForEach(completed) { job in completedRow(job) }
                            }
                        }
                    } else {
                        if !active.isEmpty {
                            sectionTitle("进行中")
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(active) { job in activeCell(job) }
                            }
                        }
                        if !failed.isEmpty {
                            sectionTitle("失败")
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(failed) { job in failedCell(job) }
                            }
                        }
                        if !completed.isEmpty {
                            sectionTitle("已完成")
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(completed) { job in completedCell(job) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 97)
            }
            .wallpaperTransparentNavigation()
            .wallpaperScrollEdges()
            .navigationBarHidden(true)
            .tabRetapScroll(retapCount: retapCount)
            .sheet(item: $shareJob) { job in
                ShareSheet(items: [downloads.shareFileURL(job)])
            }
            .sheet(isPresented: $showLinkSheet) {
                LinkDownloadSheet(initialText: linkInitialText)
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: ["ipa"].compactMap { UTType(filenameExtension: $0) },
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    downloads.enqueueLocalFiles(urls)
                }
            }
            .onAppear { checkClipboard() }
            .onChange(of: scenePhase) { phase in
                if phase == .active { checkClipboard() }
            }
        }
    }

    /// Clipboard link prompt: pattern detection first (no paste-permission
    /// prompt); the clipboard text itself is only read after the user taps.
    private var clipboardBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 18))
                .foregroundStyle(Color(red: 0.0, green: 0.45, blue: 0.95))
            VStack(alignment: .leading, spacing: 2) {
                Text("剪贴板里可能有下载链接")
                    .font(.system(size: 15, weight: .semibold))
                if let clipboardError {
                    Text(clipboardError)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button("查看") { openClipboardLink() }
                .actionCapsule(foreground: Color(red: 0.0, green: 0.45, blue: 0.95), background: Color(red: 0.88, green: 0.93, blue: 1.0))
                .buttonStyle(.plain)
            Button {
                clipboardPromptedChange = UIPasteboard.general.changeCount
                clipboardHasLink = false
                clipboardError = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .appCardStyle(cornerRadius: 18)
    }

    private func checkClipboard() {
        guard UIPasteboard.general.changeCount != clipboardPromptedChange else { return }
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            Task { @MainActor in
                if case .success(let patterns) = result, patterns.contains(.probableWebURL) {
                    clipboardHasLink = true
                }
            }
        }
    }

    private func openClipboardLink() {
        clipboardPromptedChange = UIPasteboard.general.changeCount
        guard let pasted = UIPasteboard.general.string else {
            clipboardHasLink = false
            return
        }
        switch LinkDownloadParser.parse(pasted) {
        case .success:
            clipboardHasLink = false
            clipboardError = nil
            linkInitialText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            showLinkSheet = true
        case .failure(let error):
            clipboardError = error.userMessage
        }
    }

    /// Liquid capsule progress: fill sweeps with progress, % + speed
    /// inside. Rendering is the shared dual-color capsule so the
    /// label stays readable across the fill boundary in both
    /// appearances; while the engine probes routes the capsule
    /// reads 连接中… instead of a bare 0%.
    private func progressCapsule(_ progress: Double, speed: Double = 0, height: CGFloat = CapsuleMetrics.progressHeight, preparing: Bool = false) -> some View {
        let clamped = min(max(progress, 0), 1)
        let speedText = Format.speed(speed)
        let text: String
        if preparing {
            text = clamped > 0 ? "\(Int(clamped * 100))% · 连接中" : "连接中…"
        } else {
            text = speedText.isEmpty ? "\(Int(clamped * 100))%" : "\(Int(clamped * 100))% · \(speedText)"
        }
        return ProgressCapsuleView(progress: clamped, text: text, height: height)
    }

    /// Labeled download controls: pause keeps resume state, cancel
    /// cleans up. Both capsules stretch to equal halves of the
    /// card (preview 20:31 CST), at the unified action height.
    private func downloadControls(_ job: DownloadJob) -> some View {
        HStack(spacing: 10) {
            if job.state == .downloading {
                smallButton("暂停", flexible: true) { downloads.pause(job) }
            } else if job.state == .paused || job.state == .queued {
                smallButton(job.state == .paused ? "继续" : "暂停", flexible: true) {
                    if job.state == .paused { downloads.resume(job) } else { downloads.pause(job) }
                }
            }
            Button("取消") { downloads.cancel(job) }
                .actionCapsule(foreground: .red, background: Color.red.opacity(0.10), flexible: true)
                .buttonStyle(.plain)
        }
    }

    private func jobIcon(_ job: DownloadJob, size: CGFloat = 52) -> some View {
        SBAppIconView(iconURL: job.iconURL, name: job.appName, tint: nil, size: size, cornerRadius: size * 0.24)
    }

    /// Horizontal grid card (1.0.69, preview approved 20:35 CST):
    /// icon + name/size on one row, full-width progress, then
    /// the pause/cancel capsules — the 软件 grid card's shape
    /// instead of the old centered vertical stack.
    private func activeCell(_ job: DownloadJob) -> some View {
        let progress = downloads.progress[job.id] ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("\(Format.downloadedBytes(downloads.downloadedBytes(job))) / \(Format.bytes(job.totalBytes > 0 ? job.totalBytes : nil))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            progressCapsule(progress, speed: downloads.speeds[job.id] ?? 0, preparing: downloads.preparingJobIDs.contains(job.id))
            if let note = downloads.statusNotes[job.id] {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                    Text(note)
                        .font(.system(size: 12))
                        .lineLimit(2)
                }
                .foregroundStyle(.orange)
            }
            downloadControls(job)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .appCardStyle()
    }

    private func failedCell(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                        Text(job.errorMessage ?? "下载失败")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                smallButton("重试", flexible: true) { downloads.resume(job) }
                iconButton("trash") { downloads.cancel(job) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .appCardStyle()
    }

    /// Horizontal completed card: icon + name/version/badge,
    /// the host result line full-width, then 分享 (and
    /// 发送安装 while pending) as a wide capsule beside the
    /// circular trash button.
    private func completedCell(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("\(job.version) · \(Format.bytes(job.totalBytes))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    dispatchBadge(job)
                }
                Spacer(minLength: 0)
            }
            if let message = dispatchLine(job) {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(job.dispatchState == .failed ? .red : .secondary)
                    .lineLimit(2)
            }
            completedButtons(job, stacked: job.dispatchState != .succeeded)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .appCardStyle()
        .contextMenu {
            if job.isAPK != true {
                Button {
                    Task { await DispatchCoordinator.shared.dispatch(job: job, store: store, downloads: downloads, forceReinstall: true) }
                } label: {
                    Label("重新安装", systemImage: "arrow.clockwise")
                }
            }
            Button {
                shareJob = job
            } label: {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) {
                downloads.deleteCompleted(job)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// Completed-card actions. Succeeded: 分享 wide + trash.
    /// Pending in the narrow grid card the two capsules stack
    /// (two wide capsules + trash cannot share ~170pt); the
    /// full-width banner row keeps them on one line.
    @ViewBuilder
    private func completedButtons(_ job: DownloadJob, stacked: Bool) -> some View {
        if stacked {
            VStack(spacing: 8) {
                smallButton(job.selfUpdate ? "已内置" : "发送安装", flexible: true) {
                    Task { await DispatchCoordinator.shared.dispatch(job: job, store: store, downloads: downloads) }
                }
                HStack(spacing: 10) {
                    smallButton("分享", flexible: true) { shareJob = job }
                    iconButton("trash") { downloads.deleteCompleted(job) }
                }
            }
        } else {
            HStack(spacing: 10) {
                if job.dispatchState != .succeeded {
                    smallButton(job.selfUpdate ? "已内置" : "发送安装", flexible: true) {
                        Task { await DispatchCoordinator.shared.dispatch(job: job, store: store, downloads: downloads) }
                    }
                }
                smallButton("分享", flexible: true) { shareJob = job }
                iconButton("trash") { downloads.deleteCompleted(job) }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .padding(.top, 6)
            .wallpaperReadableText()
    }

    private func activeRow(_ job: DownloadJob) -> some View {
        let progress = downloads.progress[job.id] ?? 0
        let written = downloads.downloadedBytes(job)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text("\(Format.downloadedBytes(written)) / \(Format.bytes(job.totalBytes > 0 ? job.totalBytes : nil))")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            progressCapsule(progress, speed: downloads.speeds[job.id] ?? 0, preparing: downloads.preparingJobIDs.contains(job.id))
            if let note = downloads.statusNotes[job.id] {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                    Text(note)
                        .font(.caption)
                }
                .foregroundStyle(.orange)
            }
            if job.state == .queued {
                Text("等待中")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if job.state == .paused {
                Text("已暂停")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            downloadControls(job)
        }
        .padding(12)
        .appCardStyle()
    }

    private func failedRow(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                        Text(job.errorMessage ?? "下载失败")
                            .font(.system(size: 13))
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                smallButton("重试", flexible: true) { downloads.resume(job) }
                iconButton("trash") { downloads.cancel(job) }
            }
        }
        .padding(12)
        .appCardStyle()
    }

    private func completedRow(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                jobIcon(job)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.appName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text("\(job.version) · \(Format.bytes(job.totalBytes))")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    dispatchBadge(job)
                }
                Spacer(minLength: 0)
            }
            if let message = dispatchLine(job) {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(job.dispatchState == .failed ? .red : .secondary)
                    .lineLimit(2)
            }
            completedButtons(job, stacked: false)
        }
        .padding(12)
        .appCardStyle()
    }

    /// Host-aware result line (1.0.69): a persisted
    /// "zContainer 已安装 …" must not show inside
    /// LiveContainer (or the reverse). The installed
    /// record's origin wins; otherwise the detected host
    /// names the line, and with no host identified the line
    /// says so instead of naming the wrong container.
    private func dispatchLine(_ job: DownloadJob) -> String? {
        guard let message = job.dispatchMessage else { return nil }
        let containerInstalled = message.hasPrefix("zContainer 已安装")
            || message.hasPrefix("LiveContainer 已安装")
        guard containerInstalled else { return message }
        let installed = store.installedApp(forSourceBID: job.bundleIdentifier)
        let version = installed?.version ?? job.version
        switch installed?.origin {
        case .zContainer: return "zContainer 已安装 \(version)"
        case .liveContainer: return "LiveContainer 已安装 \(version)"
        case .record, nil: break
        }
        switch ContainerBridge.shared.hostInfo.kind {
        case .zContainer: return "zContainer 已安装 \(version)"
        case .liveContainer: return "LiveContainer 已安装 \(version)"
        case .standalone:
            if let preferred = ContainerBridge.shared.preferredContainer {
                return "\(preferred.displayName) 已安装 \(version)"
            }
            return "容器未识别"
        }
    }

    private func dispatchBadge(_ job: DownloadJob) -> some View {
        // Installing: live elapsed readout (host reports no %).
        if job.dispatchState == .dispatching || job.dispatchState == .waitingResult {
            let since = job.dispatchStartedAt ?? job.finishedAt ?? job.createdAt
            return AnyView(TimelineView(.periodic(from: since, by: 1)) { context in
                let elapsed = max(0, context.date.timeIntervalSince(since))
                Text(job.selfUpdate ? "宿主更新中… \(Format.elapsed(elapsed))" : "安装中… \(Format.elapsed(elapsed))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.13), in: Capsule())
            })
        }
        let (text, color): (String, Color) = {
            // APK jobs settle as kept downloads, never as
            // installed apps (1.0.70).
            if job.isAPK == true, job.dispatchState == .succeeded {
                return ("已下载", Color(red: 0.0, green: 0.45, blue: 0.95))
            }
            switch job.dispatchState {
            case .succeeded: return ("已安装", .green)
            case .waitingResult: return (job.selfUpdate ? "等待宿主更新" : "等待确认", .orange)
            case .dispatching: return ("发送中", .orange)
            case .deferred: return ("等待安装", .orange)
            case .failed: return ("安装失败", .red)
            case .notDispatched: return ("待发送", .secondary)
            }
        }()
        return AnyView(Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(color.opacity(0.13), in: Capsule()))
    }

    private func smallButton(_ title: String, flexible: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .actionCapsule(foreground: Color(red: 0.0, green: 0.45, blue: 0.95),
                               background: Color(red: 0.88, green: 0.93, blue: 1.0),
                               flexible: flexible)
        }
        .buttonStyle(.plain)
    }

    /// Circular icon button sized to the action-capsule
    /// height so it lines up with the capsules beside it.
    private func iconButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: CapsuleMetrics.actionHeight, height: CapsuleMetrics.actionHeight)
                .background(Color.primary.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

}

/// Coordinates post-download dispatch and Zeus result tracking.
@MainActor
final class DispatchCoordinator {
    static let shared = DispatchCoordinator()
    private var pollingTask: Task<Void, Never>?
    /// Auto-retry budget when the target guest is still running: the Zeus
    /// request carries terminateRunning, and we re-dispatch while the host
    /// quits the guest.
    private var runningRetries: [UUID: Int] = [:]
    private let maxRunningRetries = 3
    /// Jobs with a hand-off currently running; foreground
    /// retries and completion callbacks must not overlap.
    private var inFlight: Set<UUID> = []
    /// Foreground opens that may fail before the hand-off
    /// is declared a real failure. Background deferrals
    /// never count against this.
    private let maxHandoffAttempts = 3
    /// Serial chain for host hand-offs (1.0.54): batch installs
    /// dispatch to the host install entry one at a time, in
    /// completion order. A failed hand-off marks its own job and
    /// the chain moves on — the queue never stalls on one app.
    private var dispatchChain: Task<Void, Never>?

    func dispatch(job: DownloadJob, store: SourceStore, downloads: DownloadEngine, forceReinstall: Bool = false) async {
        runningRetries[job.id] = 0
        downloads.resetHandoffAttempts(job.id)
        let previous = dispatchChain
        let task = Task { @MainActor in
            await previous?.value
            await dispatchOnce(job: job, store: store, downloads: downloads, forceReinstall: forceReinstall)
        }
        dispatchChain = task
        await task.value
    }

    private func dispatchOnce(job: DownloadJob, store: SourceStore, downloads: DownloadEngine, forceReinstall: Bool = false) async {
        guard !inFlight.contains(job.id) else { return }
        inFlight.insert(job.id)
        defer { inFlight.remove(job.id) }
        if job.selfUpdate {
            await dispatchSelfOnce(job: job, store: store, downloads: downloads)
            return
        }
        // APK jobs never dispatch (1.0.70): no container
        // installs Android packages anymore, so the
        // download settles as a kept file for sharing.
        // The payload sniff covers extensionless URLs
        // that served an APK under an app.ipa name.
        if job.isAPK == true
            || downloads.finalFileURL(job).pathExtension.lowercased() == "apk"
            || IPAInspector.isAPKPackage(downloads.finalFileURL(job)) {
            downloads.markAPKDownloadOnly(job.id)
            return
        }
        // Same version already installed in the container:
        // skip the reinstall (Jonny 2026-12-23). Only an
        // exact version match (build too, when both sides
        // carry one) is skipped — upgrades and downgrades
        // dispatch as before, and record-bridge entries
        // never count as proof of installation.
        if !forceReinstall, Self.sameVersionInstalled(job: job, store: store) {
            downloads.updateDispatch(job.id, state: .succeeded, message: "已是同版本，无需重装")
            return
        }
        if job.isLinkDownload == true {
            await dispatchLinkOnce(job: job, store: store, downloads: downloads)
            return
        }
        guard let entry = store.catalog.flatMap({ $0.groupMembers }).first(where: { $0.app.bundleIdentifier == job.bundleIdentifier }),
              let version = entry.app.versions.first(where: { $0.version == job.version }) ?? entry.latest else {
            downloads.updateDispatch(job.id, state: .failed, message: "找不到对应软件信息，请刷新源后重试")
            return
        }
        downloads.updateDispatch(job.id, state: .dispatching, message: "正在发送到容器…")
        let outcome = await ContainerBridge.shared.dispatch(
            fileURL: downloads.finalFileURL(job),
            app: entry,
            version: version,
            installed: store.installedApp(forSourceBID: job.bundleIdentifier),
            willHandOff: { stagedName in
                downloads.updateDispatch(job.id, state: .waitingResult, message: Self.classicHandOffMessage(stagedName: stagedName))
            }
        )
        // The job keys on the source-declared ID; the IPA's
        // real ID is the install identity. Record the join
        // so installed state resolves for placeholder-ID
        // sources (91Sign sb.store.*).
        store.recordBIDAlias(source: job.bundleIdentifier, real: outcome.realBundleID)
        switch outcome {
        case .sentToZeus(let requestID, _):
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message, zeusRequestID: requestID)
            startPolling(store: store, downloads: downloads)
        case .handedToHost:
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message)
            startPolling(store: store, downloads: downloads)
        case .openedDeepLink:
            // Opening the host link only hands the
            // package over (1.0.59): 已安装 waits for
            // the host's own list to show the app, the
            // same proof the LC hand-off polls for. A
            // host-side failure then ends as a failure
            // here instead of a false 已安装.
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message)
            startPolling(store: store, downloads: downloads)
        case .shared:
            downloads.updateDispatch(job.id, state: .succeeded, message: outcome.message)
        case .deferred(let message, let zeusRequestID, _):
            handleDeferred(job: job, message: message, zeusRequestID: zeusRequestID, downloads: downloads)
        case .failed(let message):
            downloads.updateDispatch(job.id, state: .failed, message: message)
        }
    }

    /// A hand-off that could not open the host: keep the
    /// download and retry on the next foreground. Only
    /// repeated foreground failures become a real error.
    private func handleDeferred(job: DownloadJob, message: String, zeusRequestID: UUID?, downloads: DownloadEngine) {
        if ContainerBridge.shared.appIsActive {
            let attempts = downloads.noteHandoffAttempt(job.id)
            if attempts >= maxHandoffAttempts {
                let hostName = ContainerBridge.shared.hostDisplayName
                downloads.updateDispatch(job.id, state: .failed, message: "无法打开 \(hostName)，请确认容器可打开后点发送安装重试")
                return
            }
        }
        downloads.updateDispatch(job.id, state: .deferred, message: message, zeusRequestID: zeusRequestID)
    }

    /// Foreground retry for deferred hand-offs (and jobs
    /// older builds failed with a background open). Runs
    /// from checkPendingResults, which fires on every
    /// return to the foreground and at launch.
    func retryDeferred(store: SourceStore, downloads: DownloadEngine) {
        guard ContainerBridge.shared.appIsActive else { return }
        let candidates = downloads.jobs.filter { job in
            guard job.state == .completed, !inFlight.contains(job.id) else { return false }
            if job.dispatchState == .deferred { return true }
            // Heal jobs failed by ≤1.0.51 background opens.
            // The attempt-cap failure (…点发送安装重试） is
            // excluded: it already exhausted foreground
            // retries and waits for a manual tap.
            if job.dispatchState == .failed, let message = job.dispatchMessage,
               message.hasPrefix("无法打开") || message.hasPrefix("未能把更新交给"),
               !message.contains("点发送安装重试"),
               FileManager.default.fileExists(atPath: downloads.finalFileURL(job).path) {
                return true
            }
            return false
        }
        guard !candidates.isEmpty else { return }
        Task { @MainActor in
            // Let the first frame land before a hand-off
            // switches away to the host.
            try? await Task.sleep(for: .seconds(1))
            guard ContainerBridge.shared.appIsActive else { return }
            for job in candidates {
                guard let current = downloads.jobs.first(where: { $0.id == job.id }),
                      current.state == .completed,
                      current.dispatchState == .deferred || current.dispatchState == .failed else { continue }
                await retryOne(job: current, store: store, downloads: downloads)
            }
        }
    }

    private func retryOne(job: DownloadJob, store: SourceStore, downloads: DownloadEngine) async {
        if job.dispatchState == .failed {
            downloads.resetHandoffAttempts(job.id)
        }
        // A deferred Zeus hand-off already wrote its
        // request: re-open that same request instead of
        // writing a duplicate.
        if let requestID = job.zeusRequestID {
            if ContainerBridge.shared.zeusResult(requestID: requestID) != nil {
                downloads.updateDispatch(job.id, state: .waitingResult, message: "已发送到 \(ContainerBridge.shared.hostDisplayName)，等待安装确认", zeusRequestID: requestID)
                checkPendingResults(store: store, downloads: downloads)
                return
            }
            if ContainerBridge.shared.zeusRequestPending(requestID: requestID) {
                downloads.updateDispatch(job.id, state: .dispatching, message: "正在发送到容器…")
                if await ContainerBridge.shared.reopenZeusRequest(requestID: requestID) {
                    downloads.updateDispatch(job.id, state: .waitingResult, message: "已发送到 \(ContainerBridge.shared.hostDisplayName)，等待安装确认", zeusRequestID: requestID)
                    startPolling(store: store, downloads: downloads)
                } else {
                    handleDeferred(job: job, message: ContainerBridge.deferredMessage, zeusRequestID: requestID, downloads: downloads)
                }
                return
            }
        }
        await dispatchOnce(job: job, store: store, downloads: downloads)
    }

    /// Self-update, embedded edition: the box is built into
    /// zContainer and updates with it, so a downloaded box IPA
    /// never dispatches (dispatching would install a guest copy
    /// back). A job at the built-in version settles as done;
    /// anything else settles as failed with the explanation.
    private func dispatchSelfOnce(job: DownloadJob, store: SourceStore, downloads: DownloadEngine) async {
        if SelfUpdate.isCurrent(version: job.version, build: job.build) {
            downloads.updateDispatch(job.id, state: .succeeded, message: "已是当前版本，无需更新")
        } else {
            downloads.updateDispatch(job.id, state: .failed, message: ZCSourceBoxIdentity.builtInMessage)
        }
    }

    /// Classic-mode LC hand-off instruction (shared by the
    /// pre-switch persistence and the outcome handling).
    private static func classicHandOffMessage(stagedName: String?) -> String {
        "已交给 LiveContainer：请在 LiveContainer 界面点左上角 + → 从文件安装，选择 SourceBoxStaging 里的 \(stagedName ?? "安装包")"
    }

    /// Link jobs dispatch on their IPA-derived identity (no catalog row).
    private func dispatchLinkOnce(job: DownloadJob, store: SourceStore, downloads: DownloadEngine) async {
        downloads.updateDispatch(job.id, state: .dispatching, message: "正在发送到容器…")
        let realBID = job.bundleIdentifier.hasPrefix("sb.link.") ? nil : job.bundleIdentifier
        let outcome = await ContainerBridge.shared.dispatchLink(
            fileURL: downloads.finalFileURL(job),
            bundleID: realBID,
            name: job.appName,
            installed: realBID.flatMap { store.installed[$0] },
            version: job.version,
            build: job.build,
            downloadURL: job.urlString,
            willHandOff: { stagedName in
                downloads.updateDispatch(job.id, state: .waitingResult, message: Self.classicHandOffMessage(stagedName: stagedName))
            }
        )
        switch outcome {
        case .sentToZeus(let requestID, _):
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message, zeusRequestID: requestID)
            startPolling(store: store, downloads: downloads)
        case .handedToHost:
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message)
            startPolling(store: store, downloads: downloads)
        case .openedDeepLink:
            // As in the catalog path (1.0.59): the deep
            // link is a hand-off, not a result. The
            // job waits, and polling the host's list
            // by the package/bundle identity decides
            // 已安装 or failure.
            store.recordBIDAlias(source: job.bundleIdentifier, real: outcome.realBundleID)
            downloads.updateDispatch(job.id, state: .waitingResult, message: outcome.message)
            startPolling(store: store, downloads: downloads)
        case .shared:
            downloads.updateDispatch(job.id, state: .succeeded, message: outcome.message)
        case .deferred(let message, let zeusRequestID, _):
            handleDeferred(job: job, message: message, zeusRequestID: zeusRequestID, downloads: downloads)
        case .failed(let message):
            downloads.updateDispatch(job.id, state: .failed, message: message)
        }
    }

    /// Exact same version already physically installed.
    /// Downgrades (job older than installed) return false
    /// so they still install; a differing build on either
    /// side also installs.
    private static func sameVersionInstalled(job: DownloadJob, store: SourceStore) -> Bool {
        guard let installed = store.installedApp(forSourceBID: job.bundleIdentifier),
              installed.origin != .record,
              let installedVersion = installed.version,
              VersionCompare.compare(job.version, installedVersion) == .orderedSame
        else { return false }
        if let build = job.build, let installedBuild = installed.build,
           let b = Int(build), let ib = Int(installedBuild) {
            return b == ib
        }
        return true
    }

    /// Whether a physical installed scan shows the job's target
    /// version (or newer). Record-bridge entries never count: the
    /// host's own bundles are the proof.
    private func installedMatches(job: DownloadJob, store: SourceStore) -> Bool {
        guard let installed = store.installedApp(forSourceBID: job.bundleIdentifier),
              installed.origin != .record,
              let installedVersion = installed.version else { return false }
        return !VersionCompare.isNewer(
            version: job.version,
            build: job.build,
            than: installedVersion,
            installedBuild: installed.build
        )
    }

    private func indicatesRunning(_ result: ZeusResultPayload) -> Bool {
        let outcome = result.outcome.lowercased()
        if outcome.contains("running") { return true }
        let message = result.message ?? ""
        return message.contains("正在运行") || message.lowercased().contains("is running")
    }

    func checkPendingResults(store: SourceStore, downloads: DownloadEngine) {
        // Heal APK jobs older builds left waiting on a
        // host install (1.0.70): they settle as kept
        // downloads before any retry logic sees them.
        for job in downloads.jobs where job.state == .completed && job.dispatchState != .succeeded {
            if job.isAPK == true
                || downloads.finalFileURL(job).pathExtension.lowercased() == "apk"
                || IPAInspector.isAPKPackage(downloads.finalFileURL(job)) {
                downloads.markAPKDownloadOnly(job.id)
            }
        }
        // Every foreground return (and launch) also
        // retries hand-offs deferred in the background.
        retryDeferred(store: store, downloads: downloads)
        var anyPending = false
        for job in downloads.jobs where job.dispatchState == .waitingResult {
            // Self-update reconciliation: after the host swaps the bundle
            // and relaunches the box, the running build itself is the
            // proof of success — even if the Result file never landed.
            if job.selfUpdate, SelfUpdate.isCurrent(version: job.version, build: job.build) {
                runningRetries[job.id] = nil
                downloads.updateDispatch(job.id, state: .succeeded, message: "SourceBox 已更新到 \(job.version)")
                store.recordDispatch(
                    bundleID: SelfUpdate.bundleID,
                    version: job.version,
                    build: job.build,
                    container: ContainerBridge.shared.hostDisplayName,
                    succeeded: true
                )
                continue
            }
            guard let requestID = job.zeusRequestID else {
                // LiveContainer hand-off (no Zeus result channel):
                // completion is the installed version reaching the
                // dispatched one, read from the physical guest scan.
                // Forced: this poll IS the completion detector, a
                // throttled scan would delay the flip (and the
                // badge clearing) by a whole poll cycle or more.
                store.refreshInstalled(force: true)
                if installedMatches(job: job, store: store) {
                    runningRetries[job.id] = nil
                    downloads.updateDispatch(job.id, state: .succeeded, message: "LiveContainer 已安装 \(job.version)")
                    store.recordDispatch(
                        bundleID: store.realBID(forSourceBID: job.bundleIdentifier),
                        version: job.version,
                        build: job.build,
                        container: "LiveContainer",
                        succeeded: true
                    )
                } else {
                    anyPending = true
                }
                continue
            }
            if let result = ContainerBridge.shared.zeusResult(requestID: requestID) {
                if result.succeeded {
                    runningRetries[job.id] = nil
                    // The host reports the real bundle ID it
                    // installed; keep the alias current even if
                    // dispatch-time inspection missed it.
                    store.recordBIDAlias(source: job.bundleIdentifier, real: result.bundleIdentifier)
                    downloads.updateDispatch(job.id, state: .succeeded, message: "zContainer 已安装 \(result.version ?? job.version)")
                    store.recordDispatch(
                        bundleID: store.realBID(forSourceBID: job.bundleIdentifier),
                        version: result.version ?? job.version,
                        build: result.build ?? job.build,
                        container: "zContainer",
                        succeeded: true
                    )
                } else if indicatesRunning(result) {
                    let attempt = (runningRetries[job.id] ?? 0) + 1
                    if attempt <= maxRunningRetries {
                        runningRetries[job.id] = attempt
                        downloads.updateDispatch(job.id, state: .dispatching, message: "应用正在运行，正在关闭后自动重试（\(attempt)/\(maxRunningRetries)）…")
                        let retryJob = job
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(4))
                            await self.dispatchOnce(job: retryJob, store: store, downloads: downloads)
                        }
                    } else {
                        runningRetries[job.id] = nil
                        downloads.updateDispatch(job.id, state: .failed, message: "应用仍在运行且未能自动关闭，请在 zContainer 里关闭它后点发送安装")
                    }
                } else {
                    runningRetries[job.id] = nil
                    downloads.updateDispatch(job.id, state: .failed, message: result.message ?? "zContainer 未完成安装（\(result.outcome)）")
                }
            } else {
                anyPending = true
            }
        }
        if anyPending {
            startPolling(store: store, downloads: downloads)
        }
    }

    private func startPolling(store: SourceStore, downloads: DownloadEngine) {
        guard pollingTask == nil else { return }
        pollingTask = Task { @MainActor in
            defer { pollingTask = nil }
            // Fast polls first so 已安装 flips within ~2s of host
            // confirmation, then relax.
            for iteration in 0..<140 {
                try? await Task.sleep(for: .seconds(iteration < 20 ? 1.5 : 5))
                if Task.isCancelled { return }
                let pending = downloads.jobs.contains { $0.dispatchState == .waitingResult }
                if !pending { return }
                checkPendingResults(store: store, downloads: downloads)
            }
            for job in downloads.jobs where job.dispatchState == .waitingResult {
                if job.selfUpdate, SelfUpdate.isCurrent(version: job.version, build: job.build) {
                    downloads.updateDispatch(job.id, state: .succeeded, message: "SourceBox 已更新到 \(job.version)")
                } else {
                    let hostName = job.zeusRequestID != nil ? "zContainer" : ContainerBridge.shared.hostDisplayName
                    downloads.updateDispatch(job.id, state: .failed, message: job.selfUpdate ? "等待 \(hostName) 完成自更新超时，可点「交给宿主更新」重试" : "等待 \(hostName) 完成安装超时，可点发送安装重试")
                }
            }
        }
    }
}
