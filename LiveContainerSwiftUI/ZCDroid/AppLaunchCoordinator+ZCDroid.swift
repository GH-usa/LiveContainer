//
//  AppLaunchCoordinator+ZCDroid.swift
//  LiveContainerSwiftUI
//
//  Installing the ZCDroid core (2.0.0.24): the core's IPA
//  goes through the ordinary install pipeline as a silent
//  update that closes the running copy's windows first, so
//  it replaces the placeholder (or the older core) in
//  place, keeping the container the APK data lives in.
//  The core manager marks the result hidden. Since
//  2.0.0.30 the install rides the hostCoreUpdate policy:
//  the swap was always in place (same folder, same
//  container, signed in place, no re-registration), but
//  the hidden-app Face ID gate fired on every core
//  update because the core guest is hidden. The core is
//  zContainer's own guest and its IPA is SHA-256
//  verified against the core manifest before install,
//  so the gate no longer applies to it.
//

import Foundation

extension AppLaunchCoordinator {
    /// Installs the downloaded core IPA silently, as an
    /// install from Files does but with the silent update
    /// policy. Returns what the install did.
    func installCoreIPA(_ url: URL) async throws -> AppInstallOutcome {
        await waitForInstallTurn()
        isInstalling = true
        installCancelRequested = false
        installingTargetKey = nil
        installingHasInstalledCopy = false
        relaunchAfterInstall = false
        relaunchFolderAfterInstall = nil
        defer {
            isInstalling = false
            installingTargetKey = nil
            installingHasInstalledCopy = false
        }
        return try await installIpaFile(url, policy: .hostCoreUpdate(bundleIdentifier: ZCDroidCoreManager.bundleID))
    }
}
