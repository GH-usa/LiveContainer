//
//  HomeRouter+LaunchChecks.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The checks `start(in:)` runs when the main window opens. Each one reports
/// what it finds through `launchProblem` or `crashReport`.
extension HomeRouter {
    /// Shows the error the last app launch left, then forgets it. A
    /// signing marker left behind means zContainer stopped mid-sign:
    /// the app it names is re-signed in the background, and only a
    /// failed re-sign is reported, naming the app — the marker alone
    /// never claims zContainer itself is damaged (2.0.0.42).
    func checkLastLaunchError() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "SigningInProgress") {
            let bundle = defaults.string(forKey: "SigningInProgressBundle")
            defaults.removeObject(forKey: "SigningInProgress")
            defaults.removeObject(forKey: "SigningInProgressBundle")
            defaults.removeObject(forKey: "SigningInProgressAt")
            recoverInterruptedSigning(bundle: bundle)
        }
        guard let errorStr = defaults.string(forKey: "error") else {
            return
        }
        defaults.removeObject(forKey: "error")
        crashReport = errorStr
        isShowingCrashReport = true
    }

    /// Re-signs the app an interrupted signing marker names. An app
    /// that isn't installed never finished installing — its staging
    /// folder was swept at launch — so there is nothing to repair
    /// and nothing to report.
    private func recoverInterruptedSigning(bundle: String?) {
        guard let bundle, !bundle.isEmpty else {
            // A marker from before it named its app.
            crashReport = "lc.signer.crashDuringSignErr".loc
            isShowingCrashReport = true
            return
        }
        let apps = sharedModel.apps + sharedModel.hiddenApps
        guard let app = apps.first(where: { $0.appInfo.relativeBundlePath == bundle }) else {
            LCUtils.zcLog("[ZC] sign recovery: \(bundle) not installed, interrupted install swept")
            return
        }
        let name = app.displayName
        LCUtils.zcLog("[ZC] sign recovery: re-signing \(name) after interrupted signing")
        Task {
            do {
                try await app.forceResign()
                LCUtils.zcLog("[ZC] sign recovery: \(name) re-signed")
            } catch {
                LCUtils.zcLog("[ZC] sign recovery: \(name) re-sign failed: \(error.localizedDescription)")
                crashReport = "上次签名「\(name)」时 zContainer 被系统终止，自动重新签名也失败了：\(error.localizedDescription)\n\n可以长按「\(name)」图标重新签名，或删除后重新安装。"
                isShowingCrashReport = true
            }
        }
    }

    /// Remembers the team zContainer is signed by. A secondary zContainer has
    /// to be signed by the primary one's team, or it reports a mismatch.
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if sharedModel.multiLCStatus != 2 {
                return
            }
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                launchProblem = "lc.settings.multiLC.teamIdMismatch".loc
            }
            return
        }

        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }

        if sharedModel.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                launchProblem = "lc.settings.multiLC.teamIdMismatch".loc
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }

    /// Records a secondary zContainer's bundle ID for the primary one, and
    /// checks once that the bundle ID in Info.plist matches the App ID
    /// zContainer was signed with.
    func checkAndSaveBundleId() {
        if sharedModel.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }

        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }

        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil),
              let appIdentifier = value.takeRetainedValue() as? String else {
            launchProblem = "Unable to determine application-identifier"
            return
        }

        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }

        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }

        if bundleId != correctBundleId {
            launchProblem = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }

    /// Checks the certificate Zeus put inside the app once after it's stored,
    /// quietly, and shows what went wrong if something did, unless onboarding
    /// shows, whose steps say so themselves.
    func checkZeusCertificate() async {
        guard let problem = await ZeusCertificate.checkIfNeeded(), !onboarding.isPresented else {
            return
        }
        launchProblem = problem
    }

    /// Reports when zContainer isn't signed with a development certificate,
    /// which it needs to sign and run the apps inside it.
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil),
              (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            launchProblem = "lc.settings.notDevCert".loc
            return
        }
    }

    /// Opens SideStore for a handoff LCBootstrap turned into a
    /// desktop landing instead of a classic transform: a share to
    /// SideStore on a cold start, or a guest switch that relaunched
    /// zContainer. LCBootstrap leaves the open URL in the app group;
    /// this takes it once, while it's fresh, so SideStore opens in
    /// its window with the shared file. The share's launch URL
    /// reaches `dispatchURL` too, and `openSideStore` drops the
    /// duplicate, so the file is delivered once either way.
    func openPendingSideStoreLaunch() {
        let group = LCUtils.appGroupUserDefault
        guard let writtenAt = group.object(forKey: "ZCPendingSideStoreLaunchDate") as? Date else {
            return
        }
        let urlStr = group.string(forKey: "ZCPendingSideStoreLaunchURL")
        group.removeObject(forKey: "ZCPendingSideStoreLaunchDate")
        group.removeObject(forKey: "ZCPendingSideStoreLaunchURL")
        let age = Date().timeIntervalSince(writtenAt)
        guard age >= 0, age <= 120 else {
            ZCSideStoreSupport.log("pending SideStore launch stale (age=\(Int(age))s), dropped")
            return
        }
        ZCSideStoreSupport.log("pending SideStore launch taken url=\(urlStr ?? "(none)")")
        Task { await coordinator.openSideStore(urlStr: urlStr) }
    }

    /// Saves a bookmark to the Documents folder once, which the extensions use
    /// to reach the private apps.
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }

        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            launchProblem = "Failed to create bookmark for Documents folder?"
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
