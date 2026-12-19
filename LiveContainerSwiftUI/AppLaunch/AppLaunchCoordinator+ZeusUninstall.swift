//
//  AppLaunchCoordinator+ZeusUninstall.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Uninstalling an app for a Zeus uninstall request
/// (2.0.0.23, SourceBox's uninstall): the copy the request
/// names has its running window closed, then goes the way
/// the Home Screen's own removal takes it — bundle, and
/// with `deletingData` its containers and keychain items.
extension AppLaunchCoordinator {
    /// What a Zeus uninstall came to.
    enum ZeusUninstallOutcome {
        case removed
        case failed(failure: ZeusRequestFailure, message: String)
    }

    /// Uninstalls the copy of `bundleIdentifier` the request
    /// names: the one in `replacesFolder` when it gives a
    /// folder, else the only copy zContainer holds. The host
    /// itself, the built-in SideStore and shared apps are
    /// never uninstalled this way — SideStore and the host
    /// aren't in the app lists this looks through, and a
    /// shared app has to be made private first, as on the
    /// Home Screen. A locked or hidden copy asks for Face ID
    /// first, as an install naming it does. The running
    /// copy's windows close and are waited out before the
    /// files go; a copy still running after that, in another
    /// zContainer or being signed, is left as it is.
    func uninstallForZeus(bundleIdentifier: String, replacesFolder: String?, deletingData: Bool) async -> ZeusUninstallOutcome {
        guard bundleIdentifier != Bundle.main.bundleIdentifier else {
            return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallNotFound".loc)
        }
        let visible = sharedModel.apps.filter { $0.appInfo.bundleIdentifier() == bundleIdentifier }
        let hidden = sharedModel.hiddenApps.filter { $0.appInfo.bundleIdentifier() == bundleIdentifier }

        let target: LCAppModel
        if let replacesFolder {
            guard let named = (visible + hidden).first(where: { $0.appInfo.relativeBundlePath == replacesFolder }) else {
                return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallNotFound".loc)
            }
            target = named
        } else {
            let copies = visible + hidden
            guard !copies.isEmpty else {
                return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallNotFound".loc)
            }
            guard copies.count == 1 else {
                return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallMultiple".loc)
            }
            target = copies[0]
        }

        guard !target.uiIsShared else {
            return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallShared".loc)
        }
        do {
            guard try await unlock([target]) else {
                return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallLocked".loc)
            }
        } catch {
            return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallLocked".loc)
        }

        await terminateRunningWindows(of: target)
        do {
            try checkNotRunning(target)
        } catch {
            return .failed(failure: .running, message: error.localizedDescription)
        }
        guard !target.isAppRunning else {
            return .failed(failure: .running, message: AppInstallError.running(appName: target.displayName).localizedDescription)
        }

        let bundlePath = target.appInfo.bundlePath()
        await uninstall(target, deletingData: deletingData)
        // The removal renames the bundle away before deleting
        // it in the background, so its path being gone is
        // what says the uninstall took.
        if let bundlePath, FileManager.default.fileExists(atPath: bundlePath) {
            return .failed(failure: .unreadable, message: "zc.zeusRequest.uninstallFailed".loc)
        }
        LCUtils.zcLog("[ZC] zeus uninstall removed \(bundleIdentifier)")
        return .removed
    }
}
