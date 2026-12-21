//
//  TranslatorTableCenter.swift
//  LiveContainerSwiftUI
//

import CryptoKit
import Foundation
import Observation
import SwiftUI

/// The 汉化词表 channel (2.0.0.12): the original
/// SideStoreTranslator module reads its table from
/// Documents/SideStoreTranslator/zh-Hans.json under
/// LC_HOME_PATH (the host home) when present.
/// zContainer owns keeping that file current: it
/// checks the table channel, prompts, downloads, verifies
/// the sha256 the channel declares, backs the previous
/// table up, and writes the new one — effective on the next
/// SideStore launch. The module itself stays a plain
/// manually-managed module; only its table updates here.
/// Since 2.0.0.25 the table lives under
/// ZCModules/SideStoreTranslator/ and the legacy folder is
/// a link to it, so the module's hardcoded read path keeps
/// landing on the same bytes.
@MainActor
@Observable
final class TranslatorTableCenter {
    static let shared = TranslatorTableCenter()

    struct Channel: Decodable {
        var version: String
        var sha256: String
        var size: Int
        var date: String
        var count: Int
        var url: String
        /// The table's update notes (2.0.0.50), shown
        /// in the auto-update notice when the channel
        /// carries them.
        var notes: String?
    }

    /// The table version last written by zContainer, when known.
    private(set) var installedVersion: String?
    /// The channel date of the installed table, when known.
    private(set) var installedDate: String?
    /// A newer table waiting on the channel, when a check found one.
    private(set) var available: Channel?
    private(set) var isChecking = false
    private(set) var isUpdating = false
    /// Last check/update outcome for the row's status line.
    private(set) var statusText: String?

    @ObservationIgnored private let defaults = UserDefaults.standard
    private static let versionKey = "ZCTranslatorTableVersion"
    private static let dateKey = "ZCTranslatorTableDate"
    private static let shaKey = "ZCTranslatorTableSHA256"
    private static let channelURL = URL(string: "https://raw.githubusercontent.com/Jonny-Zhou/LCTweaks/main/SideStoreTranslatorTable/version.json")!

    private init() {
        installedVersion = defaults.string(forKey: Self.versionKey)
        installedDate = defaults.string(forKey: Self.dateKey)
    }

    /// The table's canonical home under ZCModules/
    /// (2.0.0.25). The module builds its read path from
    /// LC_HOME_PATH (the host home) as
    /// Documents/SideStoreTranslator/zh-Hans.json; that
    /// folder is a link into here, so writing the canonical
    /// file is writing what the module reads. Writing only
    /// into the SS guest container left the module on its
    /// embedded 2045-entry table (picker residue,
    /// 2026-12-19). The guest-container copy is kept as a
    /// secondary write for compatibility.
    static var tableURL: URL {
        LCPath.translatorTablePath
            .appendingPathComponent("zh-Hans.json")
    }

    /// The module's hardcoded read path, kept working by
    /// the ZCModules link (or a mirrored copy when the link
    /// cannot be made).
    static var legacyTableURL: URL {
        LCPath.docPath
            .appendingPathComponent("SideStoreTranslator/zh-Hans.json")
    }

    /// Secondary copy inside the built-in SideStore guest.
    static var guestTableURL: URL {
        LCPath.docPath
            .appendingPathComponent("SideStore/Documents/SideStoreTranslator/zh-Hans.json")
    }

    /// Whether the SideStore guest exists to receive a table.
    var sideStoreAvailable: Bool {
        ZCSideStoreSupport.isAvailable
    }

    /// Whether a table file is in place (written by us or by hand).
    var hasTable: Bool {
        FileManager.default.fileExists(atPath: Self.tableURL.path)
            || FileManager.default.fileExists(atPath: Self.legacyTableURL.path)
    }

    /// Checks the channel; sets `available` when its table
    /// differs from the installed one (sha256 is the truth,
    /// version text only labels it).
    func check() async {
        guard !isChecking, !isUpdating else {
            return
        }
        // The legacy read path must keep landing on the
        // canonical table (2.0.0.25): heal the link, and
        // adopt a table dropped at the legacy path by hand.
        ZCModulesMigration.migrateTranslatorTable()
        // 2.0.0.15 wrote the table only into the SS guest
        // container, where the module never reads it; carry
        // that copy to the host path it does read.
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.tableURL.path), fm.fileExists(atPath: Self.guestTableURL.path) {
            try? fm.createDirectory(at: Self.tableURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: Self.guestTableURL, to: Self.tableURL)
            LCUtils.zcLog("translator table migrated guest->host")
        }
        isChecking = true
        defer { isChecking = false }
        do {
            let data = try await ZCDownloadEngine.shared.data(from: Self.channelURL, bypassCache: true)
            let channel = try JSONDecoder().decode(Channel.self, from: data)
            if channel.sha256.lowercased() == installedSHA256() {
                available = nil
                if installedVersion == nil {
                    // The file on disk already is this table
                    // (placed by hand); adopt its identity.
                    installedVersion = channel.version
                    installedDate = channel.date
                    defaults.set(channel.version, forKey: Self.versionKey)
                    defaults.set(channel.date, forKey: Self.dateKey)
                    defaults.set(channel.sha256.lowercased(), forKey: Self.shaKey)
                }
                statusText = nil
            } else {
                available = channel
                statusText = nil
            }
        } catch {
            statusText = "检查失败：\(error.localizedDescription)"
        }
    }

    /// Downloads the available table, verifies it against the
    /// channel sha256, backs the previous table up beside it,
    /// and writes it into the SideStore guest.
    func update() async {
        guard let channel = available, !isUpdating else {
            return
        }
        guard let url = URL(string: channel.url) else {
            statusText = "词表地址无效"
            return
        }
        isUpdating = true
        defer { isUpdating = false }
        do {
            let data = try await ZCDownloadEngine.shared.data(from: url)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == channel.sha256.lowercased() else {
                statusText = "词表校验失败，未写入"
                return
            }
            let fm = FileManager.default
            let table = Self.tableURL
            try fm.createDirectory(at: table.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: table.path) {
                let backup = table.deletingLastPathComponent()
                    .appendingPathComponent("zh-Hans.backup.json")
                try? fm.removeItem(at: backup)
                try fm.copyItem(at: table, to: backup)
            }
            try data.write(to: table, options: .atomic)
            // The module reads through the legacy link; make
            // sure it is in place (or mirrored) after a write.
            ZCModulesMigration.ensureTranslatorLink()
            // Secondary copy in the SS guest container.
            let guestTable = Self.guestTableURL
            try? fm.createDirectory(at: guestTable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: guestTable, options: .atomic)
            installedVersion = channel.version
            installedDate = channel.date
            defaults.set(channel.version, forKey: Self.versionKey)
            defaults.set(channel.date, forKey: Self.dateKey)
            defaults.set(digest, forKey: Self.shaKey)
            available = nil
            statusText = "已更新到 \(channel.version)，下次打开 SideStore 生效"
            LCUtils.zcLog("translator table updated version=\(channel.version) count=\(channel.count)")
        } catch {
            statusText = "更新失败：\(error.localizedDescription)"
        }
    }

    /// How an automatic table update ended (2.0.0.50).
    enum AutoUpdateOutcome: Equatable {
        case updated(version: String, notes: String?)
        case upToDate
        case failed
    }

    /// The cold-start automatic update (2.0.0.50):
    /// checks the channel and writes a newer table
    /// without being asked. The write is the manual
    /// update's own — sha256 verified, previous
    /// table backed up — and it takes effect on the
    /// next SideStore launch, as always.
    func autoUpdateIfAvailable() async -> AutoUpdateOutcome {
        await check()
        guard let channel = available else {
            return statusText == nil ? .upToDate : .failed
        }
        await update()
        if installedVersion == channel.version, available == nil {
            return .updated(version: channel.version, notes: channel.notes)
        }
        return .failed
    }

    /// The installed table's sha256: the live file when it
    /// exists (hand-placed tables count), else the recorded one.
    private func installedSHA256() -> String? {
        if let data = try? Data(contentsOf: Self.tableURL) {
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        if let data = try? Data(contentsOf: Self.legacyTableURL) {
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return defaults.string(forKey: Self.shaKey)
    }
}

/// Settings > General > SideStore 汉化 (2.0.0.29): the
/// built-in translator's page. The toggle is the one
/// switch the host assist reads before loading the
/// payload into SideStore; below it the 汉化词表 panel
/// keeps its shape — current table version up top, an
/// explicit 检查更新 that answers 已是最新 when nothing
/// waits, and the update prompt before anything is
/// written. The table channel and its checks are
/// unchanged; only the entry moved off the module list.
struct TranslatorSettingsView: View {
    @State private var center = TranslatorTableCenter.shared
    @State private var translatorEnabled = TranslatorBuiltIn.isEnabled
    @State private var showPrompt = false
    @State private var showUpToDate = false

    var body: some View {
        List {
            Section {
                Toggle("启用汉化", isOn: $translatorEnabled)
                    .onChange(of: translatorEnabled) { _, newValue in
                        TranslatorBuiltIn.isEnabled = newValue
                    }
            } footer: {
                Text("关闭后 SideStore 显示英文界面，下次打开 SideStore 生效。")
            }
            Section {
                header
                if center.available != nil {
                    Button {
                        showPrompt = true
                    } label: {
                        HStack(spacing: 8) {
                            if center.isUpdating {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(center.isUpdating ? "更新中" : "更新到 \(center.available?.version ?? "")")
                                .font(ZCFont.style(.body).weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(center.isUpdating)
                }
            }
            Section("信息") {
                LabeledContent("当前版本", value: center.installedVersion ?? "未安装")
                if let installedDate = center.installedDate {
                    LabeledContent("词表日期", value: installedDate)
                }
                if let available = center.available {
                    LabeledContent("最新版本", value: "\(available.version)（\(available.count) 条）")
                }
            }
            Section {
                Button {
                    Task {
                        await center.check()
                        if center.available != nil {
                            showPrompt = true
                        } else if center.statusText == nil {
                            showUpToDate = true
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if center.isChecking {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("检查更新")
                    }
                }
                .disabled(center.isChecking || center.isUpdating)
            } footer: {
                Text("SideStore 汉化词表由 zContainer 维护更新：打开 zContainer 时自动检查并更新，写入 SideStore 后下次打开生效。")
            }
            if let statusText = center.statusText {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                        Text(statusText)
                            .font(ZCFont.style(.footnote))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("SideStore 汉化")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            TranslatorBuiltIn.syncLogToHostLogs()
            await center.check()
        }
        .alert("汉化词表", isPresented: $showUpToDate) {
            Button("好", role: .cancel) {}
        } message: {
            Text("已是最新\(center.installedVersion.map { "（当前 \($0)）" } ?? "")。")
        }
        .alert("汉化词表更新", isPresented: $showPrompt) {
            Button("更新") {
                Task { await center.update() }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            if let available = center.available {
                Text("新词表 \(available.version)（\(available.count) 条，\(available.date)）。更新后下次打开 SideStore 生效，旧词表会备份保留。")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            SettingsIcon(systemImage: "character.book.closed.fill", color: .indigo, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text("汉化词表")
                    .font(ZCFont.style(.headline))
                    .lineLimit(2)
                Text(statusLine)
                    .font(ZCFont.style(.subheadline))
                    .foregroundStyle(center.available == nil ? Color.secondary : Color.orange)
                    .lineLimit(2)
            }
            Spacer()
            if center.isChecking || center.isUpdating {
                ProgressView()
            }
        }
        .padding(.vertical, 4)
    }

    private var statusLine: String {
        if let available = center.available {
            return "版本 \(center.installedVersion ?? "未安装") · 有新版本 \(available.version)"
        }
        if let installedVersion = center.installedVersion {
            return "版本 \(installedVersion)\(center.installedDate.map { " · \($0)" } ?? "")"
        }
        return center.hasTable ? "已有词表，点按检查更新" : "未安装词表，点按下载"
    }
}
