//
//  ZCJITUpdateCenter.swift
//  LiveContainerSwiftUI
//
//  The StikJIT payload's online channel (2.0.0.50):
//  ZCJIT.framework used to update only with zContainer
//  releases, because the payload had no channel of its
//  own. It has one now, shaped like the 汉化词表
//  channel: a version.json in LCTweaks naming the
//  payload zip, its sha256 and its notes. This center
//  checks it, downloads, verifies, and swaps the
//  payload copy in its ZCModules home, keeping the
//  previous copy until the new one is in place and
//  signed. A deleted payload stays deleted (the
//  tombstone rules of ZCJITModule): the channel only
//  ever updates a copy that exists, enabled or
//  disabled, and never resurrects one.
//
//  Which copy the spawner loads is ZCJITSpawner's
//  call: it prefers this copy when its declaration
//  version is newer than the bundled one, and the
//  LiveProcess appex falls back to the bundled copy
//  if its sandbox refuses the Documents load, so a
//  payload update can never take JIT down with it.
//

import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class ZCJITUpdateCenter {
    static let shared = ZCJITUpdateCenter()

    struct Channel: Decodable {
        var version: String
        var engine: String?
        var sha256: String
        var size: Int
        var date: String
        var url: String
        var notes: String?
    }

    /// The installed payload's declaration version.
    private(set) var installedVersion: String?
    /// A newer payload waiting on the channel.
    private(set) var available: Channel?
    private(set) var isChecking = false
    private(set) var isUpdating = false
    /// Last check/update outcome for the settings row.
    private(set) var statusText: String?

    private static let channelURL = URL(string: "https://raw.githubusercontent.com/Jonny-Zhou/LCTweaks/main/ZCJIT/version.json")!

    private init() {
        installedVersion = ZCJITModule.declaration?.version
    }

    /// Whether a payload copy exists to update. A
    /// deleted payload is never resurrected by the
    /// channel.
    var hasPayload: Bool {
        ZCJITModule.isAvailable || ZCJITModule.isDisabled
    }

    /// Checks the channel; sets `available` when its
    /// version is newer than the installed payload's.
    func check() async {
        guard hasPayload, !isChecking, !isUpdating else {
            return
        }
        installedVersion = ZCJITModule.declaration?.version
        isChecking = true
        defer { isChecking = false }
        do {
            let data = try await ZCDownloadEngine.shared.data(from: Self.channelURL, bypassCache: true)
            let channel = try JSONDecoder().decode(Channel.self, from: data)
            if let installed = installedVersion,
               ModuleVersion.compare(channel.version, installed) == .orderedDescending {
                available = channel
                statusText = nil
            } else {
                available = nil
                statusText = nil
            }
        } catch {
            statusText = "检查失败：\(error.localizedDescription)"
        }
    }

    /// Downloads the available payload, verifies it
    /// against the channel sha256, and swaps it into
    /// the payload's home. Returns true when the new
    /// payload is in place. The previous copy is kept
    /// beside the home until the swap and the
    /// point-of-use signing have both succeeded, and
    /// goes back if either fails.
    @discardableResult
    func update() async -> Bool {
        guard let channel = available, !isUpdating else {
            return false
        }
        guard let url = URL(string: channel.url) else {
            statusText = "载荷地址无效"
            return false
        }
        // Never swap the payload under a live attach:
        // the spawner resolves the payload path when
        // the attach starts, and a half-swapped home
        // must not meet it.
        switch ZCJITStatus.shared.state {
        case .attaching, .downloadingDDI:
            statusText = "JIT 正在附着，稍后再更新"
            LCUtils.zcLog("[ZC] JITBuiltin update deferred: attach in flight")
            return false
        case .idle, .attached, .failed:
            break
        }
        isUpdating = true
        defer { isUpdating = false }
        let fm = FileManager.default
        let stagingRoot = fm.temporaryDirectory
            .appending(path: "ZCJITUpdate-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: stagingRoot) }
        do {
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            let zipURL = stagingRoot.appending(path: "ZCJIT.framework.zip", directoryHint: .notDirectory)
            try await ZCDownloadEngine.shared.download(from: url, to: zipURL) { _ in }
            let zipData = try Data(contentsOf: zipURL)
            guard zipData.count == channel.size else {
                statusText = "载荷校验失败，未写入"
                LCUtils.zcLog("[ZC] JITBuiltin update size mismatch got=\(zipData.count) want=\(channel.size)")
                return false
            }
            let digest = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
            guard digest == channel.sha256.lowercased() else {
                statusText = "载荷校验失败，未写入"
                LCUtils.zcLog("[ZC] JITBuiltin update sha256 mismatch")
                return false
            }
            let extractDir = stagingRoot.appending(path: "extracted", directoryHint: .isDirectory)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            let unpacked = await Self.unpack(zipURL.path, into: extractDir.path)
            guard unpacked == 0 else {
                statusText = "载荷解包失败，未写入"
                LCUtils.zcLog("[ZC] JITBuiltin update unpack failed rc=\(unpacked)")
                return false
            }
            let stagedFramework = extractDir.appending(path: "ZCJIT.framework", directoryHint: .isDirectory)
            let stagedSidecar = extractDir.appending(path: "ZCJIT.framework.module.json", directoryHint: .notDirectory)
            // The staged payload must be the payload:
            // its binary, its nested engine and a
            // declaration naming the channel version.
            // Anything else never reaches the home.
            guard fm.fileExists(atPath: stagedFramework.appending(path: "ZCJIT").path),
                  fm.fileExists(atPath: stagedFramework.appending(path: "Frameworks/StikJIT.framework/StikJIT").path),
                  let sidecarData = try? Data(contentsOf: stagedSidecar),
                  let declaration = try? JSONDecoder().decode(ModuleDeclaration.self, from: sidecarData),
                  declaration.version == channel.version else {
                statusText = "载荷内容不完整，未写入"
                LCUtils.zcLog("[ZC] JITBuiltin update staged payload rejected")
                return false
            }

            let disabled = ZCJITModule.isDisabled
            let home = disabled ? ZCJITModule.disabledURL : ZCJITModule.moduleURL
            let backup = home.deletingLastPathComponent()
                .appending(path: "ZCJIT.framework.backup", directoryHint: .isDirectory)
            try? fm.removeItem(at: backup)
            if fm.fileExists(atPath: home.path) {
                try fm.moveItem(at: home, to: backup)
            }
            do {
                try fm.moveItem(at: stagedFramework, to: home)
                try? fm.removeItem(at: ZCJITModule.sidecarURL)
                try fm.copyItem(at: stagedSidecar, to: ZCJITModule.sidecarURL)
            } catch {
                // Put the previous payload back: a failed
                // swap leaves JIT exactly as it was.
                try? fm.removeItem(at: home)
                if fm.fileExists(atPath: backup.path) {
                    try? fm.moveItem(at: backup, to: home)
                }
                throw error
            }
            // Sign the new copy at the point of use, as
            // seeding does; the spawner's bundled
            // fallback covers the no-certificate case.
            await LCUtils.ensureLiveProcessModulesSigned()
            try? fm.removeItem(at: backup)
            installedVersion = channel.version
            available = nil
            statusText = "已更新到 \(channel.version)，下次附着生效"
            LCUtils.zcLog("[ZC] JITBuiltin payload updated version=\(channel.version) disabled=\(disabled)")
            return true
        } catch {
            statusText = "更新失败：\(error.localizedDescription)"
            LCUtils.zcLog("[ZC] JITBuiltin update failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Unpacks the payload zip off the main actor with
    /// the same extractor IPA installs use. Returns 0
    /// when it worked.
    @concurrent
    private nonisolated static func unpack(_ path: String, into destination: String) async -> Int32 {
        extract(path, destination, Progress())
    }
}
