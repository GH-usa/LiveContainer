//
//  DesktopUpdatePrompt.swift
//  LiveContainerSwiftUI
//

import Foundation
import Observation
import SwiftUI
import UIKit

/// The desktop's update prompt (2.0.0.10): pending module
/// updates and a newer zContainer both surface on the Home
/// Screen as one banner, the way the old desktop modules
/// announced them. Module state comes from ModuleUpdateCenter
/// (the same checks the badges use); the zContainer check
/// reads this build's own source — the combined build reads
/// the combined source, the standalone the standalone one.
/// Dismissing remembers the exact update set, so the banner
/// stays gone for those versions and returns when a newer
/// one appears.
@MainActor
@Observable
final class DesktopUpdateCenter {
    static let shared = DesktopUpdateCenter()

    struct ZCUpdate: Equatable {
        var version: String
        var notes: String
        var sourceURL: URL
    }

    private(set) var zcUpdate: ZCUpdate?
    private(set) var moduleUpdateCount = 0
    /// A newer 汉化词表 waiting on its channel (2.0.0.12).
    private(set) var tableUpdateVersion: String?

    @ObservationIgnored private var moduleSignature = ""
    @ObservationIgnored private var isRefreshing = false

    private let defaults = UserDefaults.standard
    private static let dismissedKey = "ZCDesktopUpdateDismissed"
    private static let lastCheckKey = "ZCDesktopUpdateLastCheck"

    private init() {}

    /// The exact update set on offer right now; dismissal is
    /// remembered against it.
    private var signature: String {
        "zc=\(zcUpdate?.version ?? "-");modules=\(moduleSignature);table=\(tableUpdateVersion ?? "-")"
    }

    var hasUpdates: Bool {
        zcUpdate != nil || moduleUpdateCount > 0 || tableUpdateVersion != nil
    }

    /// Every update waiting, counted the way the Settings
    /// icon's badge counts them: each module, the zContainer
    /// update and the 汉化词表 update (2.0.0.16).
    var pendingUpdateCount: Int {
        moduleUpdateCount + (zcUpdate == nil ? 0 : 1) + (tableUpdateVersion == nil ? 0 : 1)
    }

    /// This build's version, as the update sheet shows it.
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    var shouldShowBanner: Bool {
        hasUpdates && signature != (defaults.string(forKey: Self.dismissedKey) ?? "")
    }

    /// Hides the banner for this update set; a newer version
    /// of anything changes the signature and brings it back.
    func dismiss() {
        defaults.set(signature, forKey: Self.dismissedKey)
    }

    /// Shows the last known module updates at once, without
    /// the network.
    func refreshKnown() {
        ModuleUpdateCenter.shared.refreshKnown()
        syncModules()
    }

    /// Checks modules and the zContainer source, throttled to
    /// half an hour between network rounds.
    func refresh(force: Bool = false) async {
        guard !isRefreshing else {
            return
        }
        if !force,
           let last = defaults.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < 1800 {
            syncModules()
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        await ModuleUpdateCenter.shared.checkAll()
        syncModules()
        if ZCSideStoreSupport.isAvailable {
            await TranslatorTableCenter.shared.check()
            tableUpdateVersion = TranslatorTableCenter.shared.available?.version
        }
        await checkZCUpdate()
        defaults.set(Date(), forKey: Self.lastCheckKey)
    }

    private func syncModules() {
        let updates = ModuleUpdateCenter.shared.updates
        moduleUpdateCount = updates.count
        moduleSignature = updates.keys.sorted()
            .map { "\($0)=\(updates[$0] ?? "")" }
            .joined(separator: ",")
    }

    private func checkZCUpdate() async {
        let source = ZCSideStoreSupport.isAvailable
            ? "https://github.com/Jonny-Zhou/zContainer/releases/download/zc-ss/apps.json"
            : "https://github.com/Jonny-Zhou/zContainer/releases/download/zc/apps.json"
        guard let url = URL(string: source),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let probe = try? JSONDecoder().decode(ZCSourceProbe.self, from: data),
              let app = probe.apps.first else {
            return
        }
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if ModuleVersion.compare(app.version, current) == .orderedDescending {
            zcUpdate = ZCUpdate(version: app.version, notes: app.versionDescription ?? "", sourceURL: url)
        } else {
            zcUpdate = nil
        }
    }
}

private struct ZCSourceProbe: Decodable {
    struct App: Decodable {
        var version: String
        var versionDescription: String?
    }
    var apps: [App]
}

/// The banner itself: one card under the status bar, a row
/// per kind of update, each row opening its flow — module
/// updates open module management, a zContainer update opens
/// its sheet. The close button dismisses this update set.
struct DesktopUpdateBanner: View {
    @State private var showModules = false
    @State private var showZCUpdate = false

    var body: some View {
        let center = DesktopUpdateCenter.shared
        if center.shouldShowBanner {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(.tint)
                    Text("有更新可用")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    Button {
                        center.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .homeGlass(.circle, isInteractive: true)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("忽略本次更新提示")
                }
                if center.moduleUpdateCount > 0 {
                    Button {
                        showModules = true
                    } label: {
                        bannerRow(
                            symbol: "puzzlepiece.extension.fill",
                            text: "\(center.moduleUpdateCount) 个模块有更新"
                        )
                    }
                    .buttonStyle(.plain)
                }
                if let tableVersion = center.tableUpdateVersion {
                    Button {
                        showModules = true
                    } label: {
                        bannerRow(
                            symbol: "character.book.closed.fill",
                            text: "汉化词表 \(tableVersion) 可用"
                        )
                    }
                    .buttonStyle(.plain)
                }
                if let zcUpdate = center.zcUpdate {
                    Button {
                        showZCUpdate = true
                    } label: {
                        bannerRow(
                            symbol: "app.badge.fill",
                            text: "zContainer \(zcUpdate.version) 可用"
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .homeGlass(.rounded(22))
            .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
            .padding(.horizontal, 16)
            .transition(.move(edge: .top).combined(with: .opacity))
            .sheet(isPresented: $showModules) {
                NavigationStack {
                    LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showModules = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $showZCUpdate) {
                if let zcUpdate = center.zcUpdate {
                    ZCUpdateSheet(update: zcUpdate)
                }
            }
        }
    }

    private func bannerRow(symbol: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 32)
        .contentShape(.rect)
    }
}

/// The zContainer update sheet: what is new, and the two ways
/// into the install — open the source in Classic, or copy
/// its address for any source-capable installer.
struct ZCUpdateSheet: View {
    let update: DesktopUpdateCenter.ZCUpdate
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        Image(systemName: "app.badge.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("zContainer \(update.version)")
                                .font(.headline)
                            Text("当前版本 \(currentVersion)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !update.notes.isEmpty {
                        Text(update.notes)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(spacing: 10) {
                        Button {
                            openInClassic()
                        } label: {
                            Label("在 Classic 中打开更新源", systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        Button {
                            UIPasteboard.general.string = update.sourceURL.absoluteString
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制更新源地址", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }
                    Text("更新通过 Classic 或软件源覆盖安装，应用和数据都会保留。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .navigationTitle("zContainer 更新")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") {
                        DesktopUpdateCenter.shared.dismiss()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private func openInClassic() {
        // altstore-classic:// is Classic's own scheme (2.2+);
        // altstore:// is claimed by AltStore PAL where both
        // are installed, which answers with a marketplace
        // error. Older Classics without the scheme fall back
        // to the Classic jump page.
        var components = URLComponents()
        components.scheme = "altstore-classic"
        components.host = "source"
        components.queryItems = [URLQueryItem(name: "url", value: update.sourceURL.absoluteString)]
        guard let url = components.url else {
            return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
            if !opened, let jump = URL(string: "https://htmlpreview.github.io/?https://raw.githubusercontent.com/Jonny-Zhou/Source/main/links/open-classic.html") {
                UIApplication.shared.open(jump)
            }
        }
    }
}
