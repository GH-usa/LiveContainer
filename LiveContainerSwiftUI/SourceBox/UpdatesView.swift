import SwiftUI

/// GitHub update-channel switch on the 更新 page header's left,
/// aligned with the layout button on the right. Green capsule when
/// enabled, gray when disabled. Below it, the optional GitHub
/// Token row: masked state + clear button when set, tap to edit.
/// The token lives only in this device's Keychain.
struct GitHubUpdateToggle: View {
    @EnvironmentObject private var store: SourceStore

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                store.githubUpdatesEnabled.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(store.githubUpdatesEnabled ? Color.white : Color.secondary.opacity(0.6))
                    .frame(width: 7, height: 7)
                Text("GitHub更新")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(store.githubUpdatesEnabled ? Color.white : Color.secondary)
            .padding(.horizontal, CapsuleMetrics.actionHorizontalPadding)
            .frame(height: CapsuleMetrics.actionHeight)
            .background(
                store.githubUpdatesEnabled ? Color.green : Color.primary.opacity(0.08),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Token status row under the Updates title (1.0.56: moved out of
/// the header so the header row stays 42pt and the 更新 title
/// aligns with the other three pages).
struct GitHubTokenRow: View {
    @State private var tokenPresent = GitHubTokenStore.hasToken
    @State private var showTokenEditor = false

    var body: some View {
        tokenRow
            .sheet(isPresented: $showTokenEditor, onDismiss: {
                tokenPresent = GitHubTokenStore.hasToken
            }) {
                GitHubTokenEditor()
            }
    }

    private var tokenRow: some View {
        HStack(spacing: 6) {
            Button {
                showTokenEditor = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 9, weight: .semibold))
                    Text(tokenPresent ? "Token 已设置 ••••" : "Token 未设置（可选）")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(tokenPresent ? Color.green : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            if tokenPresent {
                Button("清除") {
                    GitHubTokenStore.clear()
                    tokenPresent = false
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.red)
                .buttonStyle(.plain)
            }
        }
    }
}

/// Token editor sheet. The token is written straight to the
/// Keychain and never displayed back (masked state only).
struct GitHubTokenEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var tokenPresent = GitHubTokenStore.hasToken

    var body: some View {
        NavigationStack {
            Form {
                Section("GitHub Token") {
                    if tokenPresent {
                        HStack {
                            Text("当前状态")
                            Spacer()
                            Text("已设置 ••••")
                                .foregroundStyle(.secondary)
                        }
                    }
                    SecureField(tokenPresent ? "粘贴新 Token 替换" : "粘贴 Token", text: $draft)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("保存") {
                        GitHubTokenStore.save(draft)
                        tokenPresent = GitHubTokenStore.hasToken
                        dismiss()
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if tokenPresent {
                        Button("清除 Token", role: .destructive) {
                            GitHubTokenStore.clear()
                            tokenPresent = false
                            dismiss()
                        }
                    }
                }
                Section {
                    Link(destination: URL(string: "https://github.com/settings/tokens/new")!) {
                        Label("创建 GitHub Token", systemImage: "arrow.up.right.square")
                    }
                    Text("Token 只保存在本机钥匙串，用于提高 GitHub 请求额度（5000 次/小时）。不填也能用，只是检查速度受限。\n\n点上方链接生成 Classic Token；检查公开仓库只需只读访问，不用勾选任何权限（scopes）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .wallpaperFormBackdrop()
            .navigationTitle("GitHub Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

struct UpdatesView: View {
    @EnvironmentObject private var store: SourceStore
    @EnvironmentObject private var downloads: DownloadEngine
    /// Dock re-tap counter: scrolls this page to top (no nav stack
    /// to pop on this tab).
    var retapCount: Int = 0
    @AppStorage("sourcebox.layoutMode") private var layoutRaw: String = CatalogLayout.banner.rawValue
    // 1.0.72: 已是最新默认展开 (Jonny 2026-12-22), not collapsed.
    @State private var showUpToDate = true

    private var layout: CatalogLayout { CatalogLayout(rawValue: layoutRaw) ?? .banner }

    var body: some View {
        // visibleUpdates revalidates every update
        // candidate against the installed set
        // (.113): compute it once per body instead
        // of four times — this page re-renders on
        // every download progress publish while
        // all four pages stay alive.
        let visible = store.visibleUpdates
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TabTopAnchor()
                    PageHeader(title: "更新", leading: {
                        GitHubUpdateToggle()
                    }) {
                        LayoutToggleButton()
                    }
                    // 1.0.56: Token row lives below the title now.
                    // Stacked under the GitHub capsule inside the
                    // header it made the header row taller and
                    // pushed this page's title below the others'.
                    GitHubTokenRow()
                    if store.githubChecking {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在检查 GitHub…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else if store.githubUpdatesEnabled, !store.githubStatusText.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(.green)
                            Text(store.githubStatusText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if !store.refreshing.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在检查更新…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .wallpaperSurface(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if visible.isEmpty {
                        if store.updateCheckInFlight {
                            // Checking is not "up to date" (Jonny
                            // 2026-12-22: badge said 1, this page
                            // said 已是最新 for 5-8s). Cache rows
                            // render above the moment they land;
                            // until then say what is happening.
                            EmptyStateView(
                                symbol: "arrow.triangle.2.circlepath",
                                title: store.lastKnownUpdateCount > 0
                                    ? "已发现 \(store.lastKnownUpdateCount) 个更新"
                                    : "正在检查更新",
                                message: store.lastKnownUpdateCount > 0
                                    ? "正在确认更新列表…"
                                    : "正在向软件源确认最新版本…"
                            )
                        } else {
                            EmptyStateView(symbol: "checkmark.circle", title: "已是最新", message: "容器里已安装的软件没有可用更新")
                        }
                    } else {
                        BigActionButton(title: "全部更新（\(visible.count)）") {
                            downloads.enqueueBatch(entries: visible)
                        }
                        if layout == .banner {
                            LazyVStack(spacing: 12) {
                                ForEach(visible) { entry in
                                    updateRow(entry)
                                }
                            }
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                ForEach(visible) { entry in
                                    updateCell(entry)
                                }
                            }
                        }
                    }
                    if !store.upToDate.isEmpty,
                       !(store.updateCheckInFlight && visible.isEmpty) {
                        DisclosureGroup(isExpanded: $showUpToDate) {
                            if layout == .banner {
                                LazyVStack(spacing: 10) {
                                    ForEach(store.upToDate) { entry in
                                        CatalogRow(entry: entry)
                                    }
                                }
                                .padding(.top, 8)
                            } else {
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                    ForEach(store.upToDate) { entry in
                                        CatalogGridCell(entry: entry)
                                    }
                                }
                                .padding(.top, 8)
                            }
                        } label: {
                            Text("已是最新（\(store.upToDate.count)）")
                                .font(.headline)
                                .wallpaperReadableText()
                        }
                        .padding(.top, 6)
                    }
                    if !store.ignoredUpdates.isEmpty {
                        DisclosureGroup {
                            if layout == .banner {
                                LazyVStack(spacing: 10) {
                                    ForEach(store.ignoredUpdates) { entry in
                                        ignoredRow(entry)
                                    }
                                }
                                .padding(.top, 8)
                            } else {
                                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                    ForEach(store.ignoredUpdates) { entry in
                                        ignoredCell(entry)
                                    }
                                }
                                .padding(.top, 8)
                            }
                        } label: {
                            Text("已忽略（\(store.ignoredUpdates.count)）")
                                .font(.headline)
                                .wallpaperReadableText()
                        }
                        .padding(.top, 6)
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
                store.startGitHubCheck(force: true)
            }
            .task {
                store.githubAutoCheckIfNeeded()
            }
            .tabRetapScroll(retapCount: retapCount)
        }
    }

    private func ignoredRow(_ entry: CatalogApp) -> some View {
        let best = entry.bestEntry
        let reason = store.isIgnored(entry)
            ? "已忽略此应用"
            : "已跳过 \(store.skippedVersion(entry) ?? best.latest?.version ?? "")"
        return HStack(spacing: 12) {
            SBAppIconView(iconURL: best.app.iconURL, name: best.app.name, tint: best.app.tintColor ?? best.sourceTint, size: 44, cornerRadius: 11)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("恢复") {
                store.unignoreApp(entry)
            }
            .actionCapsule(foreground: Color(red: 0.0, green: 0.45, blue: 0.95), background: Color(red: 0.88, green: 0.93, blue: 1.0))
            .buttonStyle(.plain)
        }
        .padding(10)
        .appCardStyle(cornerRadius: 18)
    }

    /// Grid-mode twin of ignoredRow: same content and 恢复 action,
    /// laid out for the two-column grid so 已忽略 follows the
    /// display-mode setting like every other section.
    private func ignoredCell(_ entry: CatalogApp) -> some View {
        let best = entry.bestEntry
        let reason = store.isIgnored(entry)
            ? "已忽略此应用"
            : "已跳过 \(store.skippedVersion(entry) ?? best.latest?.version ?? "")"
        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 5) {
                SBAppIconView(iconURL: best.app.iconURL, name: best.app.name, tint: best.app.tintColor ?? best.sourceTint, size: 56, cornerRadius: 13)
                StatusRingView(state: store.installState(for: entry, downloads: downloads))
                    .frame(width: 56)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.app.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 14, alignment: .leading)
                    .padding(.top, 2)
                SourceChip(text: best.sourceName, tint: best.sourceTint, compact: true)
                    .frame(maxWidth: .infinity, minHeight: 13, alignment: .leading)
                    .padding(.top, 2)
                Spacer(minLength: 6)
                Button("恢复") {
                    store.unignoreApp(entry)
                }
                .actionCapsule(foreground: Color(red: 0.0, green: 0.45, blue: 0.95), background: Color(red: 0.88, green: 0.93, blue: 1.0))
                .frame(width: CapsuleMetrics.actionWidth)
                .buttonStyle(.plain)
                .frame(height: CapsuleMetrics.actionHeight, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 104, maxHeight: .infinity, alignment: .topLeading)
        .appCardStyle(cornerRadius: 18)
    }

    private func ignoreMenu(_ entry: CatalogApp) -> some View {
        Menu {
            Button {
                store.skipVersion(entry)
            } label: {
                Label("跳过此版本", systemImage: "forward.end")
            }
            Button(role: .destructive) {
                store.ignoreApp(entry)
            } label: {
                Label("忽略此应用", systemImage: "bell.slash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private func updateRow(_ entry: CatalogApp) -> some View {
        let installed = store.installedApp(for: entry)
        let best = entry.bestEntry
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                SBAppIconView(iconURL: best.app.iconURL, name: best.app.name, tint: best.app.tintColor ?? best.sourceTint, size: 54, cornerRadius: 13)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.app.name)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    Text("\(installed?.version ?? "?") → \(best.latest?.version ?? "?") · \(Format.bytes(best.latest?.size))")
                        .font(.system(size: 13))
                        .wallpaperSecondaryText()
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        SourceChip(text: best.sourceName, tint: best.sourceTint)
                        if store.isGitHubEntry(entry) {
                            Text("GitHub")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color(red: 0.14, green: 0.16, blue: 0.18), in: Capsule())
                        }
                    }
                }
                Spacer()
                EntryActionButton(entry: entry)
                ignoreMenu(entry)
            }
            if let message = store.installState(for: entry, downloads: downloads).failureMessage {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            if let notes = best.latest?.localizedDescription, !notes.isEmpty {
                Text(notes)
                    .font(.system(size: 13))
                    .wallpaperSecondaryText()
                    .lineLimit(2)
            }
        }
        .padding(12)
        .appCardStyle()
    }

    private func updateCell(_ entry: CatalogApp) -> some View {
        let installed = store.installedApp(for: entry)
        let best = entry.bestEntry
        // Same compact aligned layout as CatalogGridCell: ring
        // centered under the icon, right column on one left edge,
        // button pinned to a shared baseline. The ignore menu
        // rides the name row's trailing edge.
        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 5) {
                SBAppIconView(iconURL: best.app.iconURL, name: best.app.name, tint: best.app.tintColor ?? best.sourceTint, size: 56, cornerRadius: 13)
                StatusRingView(state: store.installState(for: entry, downloads: downloads))
                    .frame(width: 56)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(entry.app.name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    ignoreMenu(entry)
                }
                .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                Text("\(installed?.version ?? "?") → \(best.latest?.version ?? "?") · \(Format.bytes(best.latest?.size))")
                    .font(.system(size: 11))
                    .wallpaperSecondaryText()
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 14, alignment: .leading)
                    .padding(.top, 2)
                HStack(spacing: 5) {
                    SourceChip(text: best.sourceName, tint: best.sourceTint, compact: true)
                    if store.isGitHubEntry(entry) {
                        Text("GitHub")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(red: 0.14, green: 0.16, blue: 0.18), in: Capsule())
                    }
                }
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
                EntryActionButton(entry: entry, compact: true)
                    .frame(height: 30, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 104, maxHeight: .infinity, alignment: .topLeading)
        .appCardStyle()
    }
}
