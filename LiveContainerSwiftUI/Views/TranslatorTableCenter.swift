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

    /// The DIY table path the module actually reads: it builds
    /// the path from LC_HOME_PATH (the host home), so the file
    /// belongs in the host's Documents/SideStoreTranslator/.
    /// Writing only into the SS guest container left the module
    /// on its embedded 2045-entry table (picker residue,
    /// 2026-12-19). The guest-container copy is kept as a
    /// secondary write for compatibility.
    static var tableURL: URL {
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
    }

    /// Row subtitle: current version + date, or the table state.
    var rowDetail: String {
        if let statusText {
            return statusText
        }
        if let available {
            return "新词表 \(available.version) 可用 · \(available.date)"
        }
        if let installedVersion {
            return "当前 \(installedVersion)\(installedDate.map { " · \($0)" } ?? "")"
        }
        return hasTable ? "已有词表，点按检查更新" : "未安装词表，点按下载"
    }

    /// Checks the channel; sets `available` when its table
    /// differs from the installed one (sha256 is the truth,
    /// version text only labels it).
    func check() async {
        guard !isChecking, !isUpdating else {
            return
        }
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
            let (data, _) = try await URLSession.shared.data(from: Self.channelURL)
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
            let (data, _) = try await URLSession.shared.data(from: url)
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

    /// The installed table's sha256: the live file when it
    /// exists (hand-placed tables count), else the recorded one.
    private func installedSHA256() -> String? {
        if let data = try? Data(contentsOf: Self.tableURL) {
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return defaults.string(forKey: Self.shaKey)
    }
}

/// The 汉化词表 row in module management: current version and
/// date; tap checks, then prompts before anything is written.
struct TranslatorTableRow: View {
    @State private var center = TranslatorTableCenter.shared
    @State private var showPrompt = false
    @State private var showUpToDate = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "character.book.closed.fill")
                .foregroundStyle(.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("汉化词表")
                    .foregroundStyle(.primary)
                Text(center.rowDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if center.isChecking || center.isUpdating {
                ProgressView()
            } else if center.available != nil {
                Button("更新") {
                    showPrompt = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.accentColor))
                .buttonStyle(.plain)
            } else {
                // Explicit check entry (2.0.0.14): the whole-row
                // tap hid the action. No update answers with a
                // prompt instead of silence.
                Button("检查更新") {
                    Task {
                        await center.check()
                        if center.available != nil {
                            showPrompt = true
                        } else if center.statusText == nil {
                            showUpToDate = true
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                .buttonStyle(.plain)
            }
        }
        .task {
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
}
