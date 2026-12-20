//
//  LCSourceAppDetailView.swift
//  LiveContainerSwiftUI
//
//  Detail page for an app listed in a source: description, screenshots,
//  version history, per-version detail and installing a specific version.
//

import Foundation
import SwiftUI
import UIKit

struct LCSourceAppDetailView: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    /// Asked fresh on every render — the button state
    /// from when this page was opened goes stale the
    /// moment the app is installed from here (it kept
    /// saying Get, and tapping installed it again).
    /// Observing the shared model below is what makes
    /// the page re-render when an install lands.
    let stateProvider: () -> LCSourceAppButtonState
    let action: () -> Void
    let copyAction: () -> Void
    let installVersionAction: (AltStoreSourceAppVersion) -> Void

    @State private var copied = false
    @State private var copiedVersionID: UUID?
    @State private var activeToast: LCSourceToastData?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var notesExpanded = false
    @State private var headerTextHeight: CGFloat = 0
    @EnvironmentObject private var downloadHelper: DownloadHelper
    @EnvironmentObject private var sharedModel: SharedModel
    @AppStorage("dynamicColors") private var dynamicColors = true

    private var liveButtonState: LCSourceAppButtonState {
        stateProvider()
    }

    /// 与列表行完全同款的按钮颜色（Ann 2026-11-26）：列表用 App 的
    /// 主题色，详情页之前写死 FontColor，同一个按钮两个颜色不协调。
    /// 主题色现由客户端按 bundle id 定（lcCardColor），两边共用。
    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        return app.lcCardColor
    }

    /// 头部图标边长：跟文字栈一样高（Ann 2026-11-26：图标大小看
    /// 情况缩放）——四行时随四行长高，行数少时回落，下限是原来的
    /// 72、上限 108 防失控。
    private var headerIconSize: CGFloat {
        min(max(headerTextHeight, 72), 108)
    }

    /// 版本历史按渠道显示（Ann 2026-12-12）：源文件带
    /// releaseChannels 时，关 beta 显示 stable 渠道（含
    /// 刚转正的版本，扁平 versions 列表里没有），开 beta
    /// 显示所选 beta 渠道。开关与渠道名读 SideStore 同
    /// 一套 UserDefaults 键（二合一同容器；独立版没设过
    /// 就是关 beta、看 stable）。没渠道的源照旧用
    /// versions。
    private var historyVersions: [AltStoreSourceAppVersion] {
        guard !app.releaseChannels.isEmpty else { return app.versions }
        func releases(track: String) -> [AltStoreSourceAppVersion]? {
            app.releaseChannels.first {
                $0.track.lowercased() == track.lowercased()
            }?.releases
        }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "isBetaUpdatesEnabled") {
            let track = defaults.string(forKey: "betaUdpatesTrack")
            let betaTrack = (track?.isEmpty == false) ? track! : "nightly"
            if let beta = releases(track: betaTrack), !beta.isEmpty {
                return beta
            }
        }
        if let stable = releases(track: "stable"), !stable.isEmpty {
            return stable
        }
        return app.versions
    }

    private var descriptionText: String? {
        if let description = app.description, !description.isEmpty {
            return description
        }
        return app.latestVersion?.localizedDescription
    }

    var body: some View {
        List {
            Section {
                // 头部一行排完（Ann 2026-11-26）：图标 + 名字信息 +
                // 复制图标 + 与列表同款的安装按钮（不再用宽按钮那行）；
                // 安装中时版本行让位给状态文字，和列表行同款逻辑。
                HStack(alignment: .center, spacing: 14) {
                    SourceIconView(url: app.iconURL)
                        .frame(width: headerIconSize, height: headerIconSize)
                        .clipShape(RoundedRectangle(cornerRadius: headerIconSize * 16 / 72))
                    // 头部四行（Ann 2026-11-26）：名字 / 开发者 / 版本
                    // （安装中让位给状态文字）/ 大小。量出文字栈高度
                    // 喂给图标，图标随行数缩放。
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name)
                            .font(.headline)
                        if let developer = app.developerName, !developer.isEmpty {
                            Text(developer)
                                .font(.subheadline)
                                .foregroundStyle(.primary).lcTextHalo()
                        }
                        if let phase = downloadHelper.sourceInstallStates[app.bundleIdentifier] {
                            Text(lcSourceInstallStatusText(phase: phase, bundleID: app.bundleIdentifier, helper: downloadHelper))
                                .font(.footnote)
                                .foregroundStyle(.primary).lcTextHalo()
                                .lineLimit(1)
                        } else if let latest = app.latestVersion {
                            Text(versionOnlyText(latest))
                                .font(.footnote)
                                .foregroundStyle(.primary).lcTextHalo()
                        }
                        if let size = app.latestVersion?.size {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(.footnote)
                                .foregroundStyle(.primary).lcTextHalo()
                        }
                    }
                    .background(
                        GeometryReader { proxy in
                            Color.clear
                                .onAppear { headerTextHeight = proxy.size.height }
                                .onChange(of: proxy.size.height) { headerTextHeight = $0 }
                        }
                    )
                    Spacer()
                    // Same rule as the row (Ann 2026-11-27
                    // audit): no download URL, no copy
                    // button.
                    if app.latestVersion?.downloadURL != nil {
                        Button {
                            copyAction()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copied = false
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                    }
                    LCSourceInstallButton(
                        app: app,
                        buttonState: liveButtonState,
                        tint: primaryColor,
                        action: action
                    )
                }
                .padding(.vertical, 4)
            }
                .listRowBackground(LCGlassRowBackground())
                .listRowSeparator(.hidden)

            if let descriptionText {
                Section {
                    Text(descriptionText)
                        .font(.body)
                } header: {
                    Text("lc.sources.detail.description".loc)
                }
                    .listRowBackground(LCGlassRowBackground())
                    .listRowSeparator(.hidden)
            }

            // 更新说明（Ann 2026-12-10）：最新版说明
            // 直接显示，「更多」进全部版本的历史记录。
            if let latest = app.latestVersion,
               let notes = latest.localizedDescription, !notes.isEmpty
            {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(versionOnlyText(latest))
                                .font(.subheadline).bold()
                            Spacer()
                            if let date = latest.releaseDate {
                                Text(date.formatted(date: .abbreviated, time: .omitted))
                                    .font(.footnote)
                                    .foregroundStyle(.primary).lcTextHalo()
                            }
                        }
                        Text(notes)
                            .font(.body)
                            .lineLimit(notesExpanded ? nil : 3)
                        HStack {
                            Spacer()
                            Button(notesExpanded ? "lc.sources.detail.collapse".loc : "lc.sources.detail.more".loc) {
                                withAnimation { notesExpanded.toggle() }
                            }
                            .font(.subheadline)
                        }
                    }
                } header: {
                    Text("lc.sources.detail.releaseNotes".loc)
                }
                    .listRowBackground(LCGlassRowBackground())
                    .listRowSeparator(.hidden)
            }

            // 包名单独一段放在介绍下面（Ann 2026-11-26 定版）：段标题
            // 就是 Bundle ID，里面只写包名本身。在头部试过几版都
            // 格格不入，这里最顺眼。
            Section {
                Text(app.bundleIdentifier)
            } header: {
                Text("lc.sources.detail.bundleId".loc)
            }
                .listRowBackground(LCGlassRowBackground())
                .listRowSeparator(.hidden)

            if !app.screenshots.isEmpty {
                Section {
                    // screenshots scroller
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(app.screenshots, id: \.self) { url in
                                LCSourceScreenshotView(url: url)
                                    .frame(height: 280)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("lc.sources.detail.screenshots".loc)
                }
                    .listRowBackground(LCGlassRowBackground())
                    .listRowSeparator(.hidden)
            }

            if !historyVersions.isEmpty {
                Section {
                    // version history rows
                    ForEach(historyVersions) { version in
                        NavigationLink {
                            LCSourceAppVersionDetailView(
                                app: app,
                                version: version,
                                installAction: { installVersionAction(version) }
                            )
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(versionTitle(version))
                                        .font(.body)
                                    Text(versionSubtitle(version))
                                        .font(.footnote)
                                        .foregroundStyle(.primary).lcTextHalo()
                                }
                                Spacer()
                                // 复制该版本下载链接（Ann
                                // 2026-12-12）：在安装按钮前面，
                                // 和列表行复制同款图标/对勾反馈。
                                Button {
                                    copyVersionURL(version)
                                } label: {
                                    Image(systemName: copiedVersionID == version.id ? "checkmark" : "doc.on.doc")
                                        .frame(width: 36, height: 36)
                                }
                                .buttonStyle(.borderless)
                                Button {
                                    installVersionAction(version)
                                } label: {
                                    Text("lc.common.install".loc)
                                        .font(.subheadline).bold()
                                        .foregroundStyle(primaryColor)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("lc.sources.detail.versions".loc)
                }
                    .listRowBackground(LCGlassRowBackground())
                    .listRowSeparator(.hidden)
            }
        }
        // 复制提醒条和源页同款（Ann 2026-12-12）：源页的
        // Toast 浮层在列表页上，推到详情页就看不见了，
        // 这里自己挂一份。
        .overlay(alignment: .top) {
            if let activeToast {
                LCSourceToastView(toast: activeToast) {
                    activeToast.undo?()
                    dismissToast()
                }
                .padding(.top, 54)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(1)
            }
        }
        .lcWallpaperBackground(frosted: false, fog: true)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: activeToast?.id)
        // 顶部导航栏不显示 App 名字（Ann 2026-11-26）：名字在头部卡片里有
    }

    private func copyVersionURL(_ version: AltStoreSourceAppVersion) {
        UIPasteboard.general.string = version.downloadURL.absoluteString
        copiedVersionID = version.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedVersionID == version.id {
                copiedVersionID = nil
            }
        }
        showToast(.success, "已复制，打开SideStore自动签名安装")
    }

    private func showToast(_ kind: LCToastKind, _ message: String, undo: (() -> Void)? = nil) {
        let toast = LCSourceToastData(kind: kind, message: message, undo: undo)
        activeToast = toast
        toastDismissTask?.cancel()
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, activeToast?.id == toast.id else { return }
            activeToast = nil
        }
    }

    private func dismissToast() {
        toastDismissTask?.cancel()
        activeToast = nil
    }

    private func versionOnlyText(_ version: AltStoreSourceAppVersion) -> String {
        if let build = version.buildVersion, !build.isEmpty {
            return "\(version.version) (\(build))"
        }
        return version.version
    }

    private func versionTitle(_ version: AltStoreSourceAppVersion) -> String {
        if let build = version.buildVersion, !build.isEmpty {
            return "\(version.version) (\(build))"
        }
        return version.version
    }

    private func versionSubtitle(_ version: AltStoreSourceAppVersion) -> String {
        var parts: [String] = []
        if let date = version.releaseDate {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if let size = version.size {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " • ")
    }
}

struct LCSourceAppVersionDetailView: View {
    let app: AltStoreSourceApp
    let version: AltStoreSourceAppVersion
    let installAction: () -> Void

    @State private var copied = false

    var body: some View {
        List {
            Section {
                HStack(alignment: .center, spacing: 14) {
                    SourceIconView(url: app.iconURL)
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name)
                            .font(.headline)
                        Text(versionTitle)
                            .font(.subheadline)
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                }
                .padding(.vertical, 4)
            }
                .listRowBackground(LCGlassRowBackground())
                .listRowSeparator(.hidden)

            Section {
                if let date = version.releaseDate {
                    HStack {
                        Text("lc.sources.detail.releaseDate".loc)
                        Spacer()
                        Text(date.formatted(date: .abbreviated, time: .omitted))
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                }
                if let size = version.size {
                    HStack {
                        Text("lc.sources.detail.size".loc)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                }
            }
                .listRowBackground(LCGlassRowBackground())
                .listRowSeparator(.hidden)

            if let notes = version.localizedDescription, !notes.isEmpty {
                Section {
                    Text(notes)
                        .font(.body)
                } header: {
                    Text("lc.sources.detail.releaseNotes".loc)
                }
                    .listRowBackground(LCGlassRowBackground())
                    .listRowSeparator(.hidden)
            }

            Section {
                // 分隔线的起点是跟着行里文字的左缘走的：这两个
                // 按钮的文字居中，左缘被顶到行中间，行下面的分
                // 隔线就只剩右半截（Ann 2026-11-23 真机）。把分
                // 隔线的对齐点钉回行首，和普通行一致。
                Button {
                    installAction()
                } label: {
                    Text("lc.sources.detail.installVersion".loc)
                        .bold()
                        .frame(maxWidth: .infinity)
                        .modifier(ListRowSeparatorLeadingFix())
                }
                Button {
                    UIPasteboard.general.string = version.downloadURL.absoluteString
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "lc.common.copied".loc : "lc.sources.detail.copyDownloadURL".loc,
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                        .modifier(ListRowSeparatorLeadingFix())
                }
            }
                .listRowBackground(LCGlassRowBackground())
                .listRowSeparator(.hidden)
        }
        .lcWallpaperBackground(frosted: false, fog: true)
        .navigationTitle(versionTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var versionTitle: String {
        if let build = version.buildVersion, !build.isEmpty {
            return "\(version.version) (\(build))"
        }
        return version.version
    }
}

/// 把列表分隔线的对齐点钉回行首（用在居中文字的按钮行上，
/// 见 LCSourceAppVersionDetailView 的按钮区）。分隔线对齐
/// API 是 iOS 16 的，本工程最低 iOS 15：低版本保持原样
/// （分隔线半截，纯外观，不影响功能）。
private struct ListRowSeparatorLeadingFix: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        } else {
            content
        }
    }
}


