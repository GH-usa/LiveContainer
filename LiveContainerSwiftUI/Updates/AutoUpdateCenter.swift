//
//  AutoUpdateCenter.swift
//  LiveContainerSwiftUI
//
//  The cold-start automatic updates (2.0.0.50): the
//  汉化词表, the StikJIT payload and the ZCDroid
//  core used to update only when someone opened
//  their settings pages. Now opening zContainer
//  checks all three channels, downloads and
//  installs what is newer, and reports the round
//  in one shared desktop notice with each update's
//  notes. The installs are the manual updates' own
//  pipelines — sha256-verified, backed up where a
//  backup exists, the core's silent no-Face-ID
//  install unchanged — only the asking is gone.
//  A core guest on stage defers the core update
//  until it is gone; a failed item retries on the
//  next opening and says so in the notice.
//

import Foundation
import Observation

@MainActor
@Observable
final class AutoUpdateCenter {
    static let shared = AutoUpdateCenter()

    /// One item of the shared update notice: what
    /// updated (or failed), to which version, and
    /// the notes its channel published.
    struct NoticeItem: Identifiable, Equatable {
        var id: String
        var name: String
        var version: String?
        var notes: String?
        var failed: Bool
    }

    private(set) var isRunning = false

    /// Rounds run this process (2.0.0.64 heat
    /// sampler's wake counter).
    private(set) var roundCount = 0

    @ObservationIgnored private var lastRunAt: Date?
    @ObservationIgnored private var coreDeferred = false

    private init() {}

    /// Runs the round once per cold start (AppRootView
    /// schedules it a few seconds in, behind the
    /// desktop's opening frames).
    func run() async {
        guard !isRunning else {
            return
        }
        isRunning = true
        defer { isRunning = false }
        roundCount += 1
        lastRunAt = Date()
        var items: [NoticeItem] = []

        // 汉化词表: only where SideStore and the
        // translator are in play.
        if ZCSideStoreSupport.isAvailable, TranslatorBuiltIn.isEnabled {
            switch await TranslatorTableCenter.shared.autoUpdateIfAvailable() {
            case .updated(let version, let notes):
                items.append(NoticeItem(id: "translator", name: "SideStore 汉化词表", version: version, notes: notes, failed: false))
            case .failed:
                items.append(NoticeItem(id: "translator", name: "SideStore 汉化词表", version: nil, notes: nil, failed: true))
            case .upToDate:
                break
            }
        }

        // StikJIT 载荷: only a payload that exists
        // updates; a deleted one stays deleted.
        if ZCJITUpdateCenter.shared.hasPayload {
            await ZCJITUpdateCenter.shared.check()
            if let channel = ZCJITUpdateCenter.shared.available {
                if await ZCJITUpdateCenter.shared.update() {
                    items.append(NoticeItem(id: "jit", name: "StikJIT 载荷", version: channel.version, notes: channel.notes, failed: false))
                } else {
                    items.append(NoticeItem(id: "jit", name: "StikJIT 载荷", version: nil, notes: nil, failed: true))
                }
            }
        }

        // ZCDroid 核心: only an installed core
        // updates itself.
        switch await ZCDroidCoreManager.shared.autoUpdateAndWait() {
        case .updated(let version, let notes):
            coreDeferred = false
            items.append(NoticeItem(id: "core", name: "ZCDroid 核心", version: version, notes: notes, failed: false))
        case .deferredCoreRunning:
            coreDeferred = true
        case .failed:
            items.append(NoticeItem(id: "core", name: "ZCDroid 核心", version: nil, notes: nil, failed: true))
        case .upToDate, .busy, .notInstalled:
            break
        }

        // The desktop's pending-update state follows
        // the round at once: what just updated no
        // longer counts as waiting.
        DesktopUpdateCenter.shared.syncFromCenters()
        // zContainer's own update rides the same
        // shared notice (2.0.0.58): four updates,
        // one notice. It cannot install itself —
        // the item says it is waiting and carries
        // its notes; the update itself stays the
        // manual Classic/SideStore/BariStore route.
        if let zcUpdate = DesktopUpdateCenter.shared.zcUpdate {
            items.append(NoticeItem(
                id: "zc",
                name: "zContainer（需手动更新）",
                version: zcUpdate.version,
                notes: zcUpdate.notes,
                failed: false
            ))
        }
        if !items.isEmpty {
            DesktopUpdateCenter.shared.presentAutoNotice(items)
        }
        LCUtils.zcLog("[ZC] auto-update round done items=\(items.map { "\($0.id):\($0.failed ? "failed" : $0.version ?? "?")" }.joined(separator: ",")) deferred=\(coreDeferred)")
    }

    /// Foreground returns count as opening zContainer
    /// too: a stale round (half an hour) or a core
    /// update deferred by a running guest runs again.
    /// A ten-minute floor between rounds (2.0.0.64
    /// heat audit): scene activations fire on every
    /// guest open and close, and a deferred core
    /// update used to re-run the whole round — three
    /// manifest downloads — on each one.
    func runIfStale() {
        let sinceLast = lastRunAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let stale = sinceLast > 1800
        guard sinceLast > 600, stale || coreDeferred else {
            return
        }
        Task { await run() }
    }
}
