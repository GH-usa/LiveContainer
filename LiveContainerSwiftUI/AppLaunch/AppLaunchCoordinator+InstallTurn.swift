//
//  AppLaunchCoordinator+InstallTurn.swift
//  LiveContainerSwiftUI
//
//  Installing one app at a time (2.0.0.52): an install
//  request that arrives while another install runs
//  queues for its turn instead of failing busy, and
//  the turn itself cannot stick — an install that
//  stops making progress (no download growth, no
//  signing progress, no question on screen) for four
//  minutes is treated as dead: its claim is released,
//  the queue moves on, and the stuck install's late
//  ending cannot clear the next install's claim
//  (claims carry a generation). Each install unpacks,
//  moves and signs on its own, and the questions it
//  asks share one alert, so installs still run one
//  at a time.
//

import Foundation

extension AppLaunchCoordinator {
    /// How long an install may show no progress at all
    /// before its claim is taken as stuck.
    private static var installStaleLimit: TimeInterval { 240 }

    /// Claims the install turn, waiting for any install
    /// already running, and returns the claim's
    /// generation. The caller ends the claim with
    /// `endInstallTurn(_:)`.
    func claimInstallTurn() async -> Int {
        await waitForInstallTurn()
        isInstalling = true
        installCancelRequested = false
        installingTargetKey = nil
        installingIcon = nil
        installingName = nil
        installingHasInstalledCopy = false
        installingIdentityKnown = false
        installingBundleIdentifier = nil
        relaunchAfterInstall = false
        relaunchFolderAfterInstall = nil
        installDownloadURL = nil
        noteInstallActivity()
        return installGeneration
    }

    /// Ends the claim `generation` made. A claim that
    /// was force-released as stuck ends nothing: the
    /// turn belongs to a newer install by then.
    func endInstallTurn(_ generation: Int) {
        guard generation == installGeneration else {
            return
        }
        isInstalling = false
        installingTargetKey = nil
        installingIcon = nil
        installingName = nil
        installingHasInstalledCopy = false
        installingIdentityKnown = false
        installingBundleIdentifier = nil
        installDownloadURL = nil
    }

    /// Records that the running install did something:
    /// a phase change, a question asked, progress seen.
    func noteInstallActivity() {
        installActivityAt = Date()
    }

    /// Waits while another install runs, recovering a
    /// stuck claim instead of waiting on it forever.
    func waitForInstallTurn() async {
        var lastSignature = ""
        var lastChange = Date()
        while isInstalling {
            let signature = installActivitySignature()
            if signature != lastSignature {
                lastSignature = signature
                lastChange = Date()
                noteInstallActivity()
            }
            let idle = Date().timeIntervalSince(max(lastChange, installActivityAt))
            if idle > Self.installStaleLimit, !installPromptIsUp {
                LCUtils.zcLog("[ZC] install lock recovered: no progress for \(Int(idle))s, releasing stuck install")
                installCancelRequested = true
                installGeneration += 1
                isInstalling = false
                installingTargetKey = nil
                installingIcon = nil
                installingName = nil
                installingHasInstalledCopy = false
                installingIdentityKnown = false
                installingBundleIdentifier = nil
                installDownloadURL = nil
                break
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Whether an install question is on screen: a
    /// person thinking is not a stuck install.
    private var installPromptIsUp: Bool {
        installReplacePrompt.isPresented || updatePrompt.isPresented || jitPrompt.isPresented
    }

    /// What the running install is visibly doing, as
    /// one string: its target, the target's signing
    /// progress, its download's size so far, and the
    /// name it peeked. Any change counts as progress.
    private func installActivitySignature() -> String {
        var parts: [String] = [installingTargetKey ?? "-", installingName ?? "-"]
        if let key = installingTargetKey,
           let app = (sharedModel.apps + sharedModel.hiddenApps).first(where: { $0.homeKey == key }) {
            parts.append("\(app.signProgress)")
        }
        if let installDownloadURL,
           let size = (try? FileManager.default.attributesOfItem(atPath: installDownloadURL.path))?[.size] as? NSNumber {
            parts.append("\(size.int64Value)")
        }
        return parts.joined(separator: "|")
    }
}
