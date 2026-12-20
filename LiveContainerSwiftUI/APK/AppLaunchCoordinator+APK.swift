//
//  AppLaunchCoordinator+APK.swift
//  LiveContainerSwiftUI
//
//  Installing an APK: the APK is read, a bundle folder is made
//  for it in the Applications folder — an Info.plist naming the
//  app, the APK itself, and its icon already drawn — and from
//  there it installs as any app does: the same replace question
//  when a copy is installed, the same swap that keeps its data,
//  the same place on the Home Screen. Nothing is patched or
//  signed; an Android runtime opens it instead.
//

import Foundation
import UIKit

extension AppLaunchCoordinator {
    /// Installs an APK file, as `installIpaFile` installs an IPA.
    func installApkFile(_ url: URL, policy: AppInstallPolicy = .ask) async throws -> AppInstallOutcome {
        defer {
            refreshGuestURLSchemes()
            onAppsChanged()
        }
        let fm = FileManager.default
        installProgress = 0.05

        let metadata = try readAPKMetadata(at: url)
        let bundleIdentifier = metadata.package
        let folderStem = bundleIdentifier.sanitizeNonACSII()
        guard (1...255).contains(folderStem.count), !folderStem.hasPrefix("."),
              !folderStem.contains(where: { $0 == "/" || $0 == ":" || $0 == "\0" }) else {
            throw "zc.apk.noPackageName".loc
        }
        // The APK's own icon and name stand on the
        // desktop under the pie (2.0.0.49), as an
        // IPA's peeked icon does.
        installingName = metadata.label
        installingIcon = metadata.iconPNG.flatMap { UIImage(data: $0) }
        if installingTargetKey == nil {
            installingTargetKey = installTargetKey(bundleIdentifier: bundleIdentifier, replacesFolder: nil)
        } else {
            installingHasInstalledCopy = (sharedModel.apps + sharedModel.hiddenApps)
                .contains { $0.appInfo.bundleIdentifier() == bundleIdentifier }
        }
        installProgress = 0.2

        // The bundle folder is made in tmp and moved in whole,
        // as an unpacked IPA's app is.
        let stagingRoot = fm.temporaryDirectory
            .appending(path: "Unpack-APK-" + UUID().uuidString, directoryHint: .isDirectory)
        let staging = stagingRoot.appending(path: "\(folderStem).app", directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { Task.detached(priority: .utility) { try? FileManager().removeItem(at: stagingRoot) } }

        try Self.writeAPKBundle(metadata: metadata, apkURL: url, to: staging)
        guard let newAppInfo = LCAppInfo(bundlePath: staging.path) else {
            throw "lc.appList.appInfoInitError".loc
        }
        installProgress = 0.5
        if installCancelRequested {
            throw CancellationError()
        }

        let choice: AppReplaceOption?
        switch policy {
        case .ask:
            // The silent install mode covers APKs too
            // (2.0.0.51), as it does IPAs.
            if AppInstallMode.current == .silent {
                choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: nil, silent: true, terminateRunning: true)
            } else {
                choice = try await askWhereToInstall(newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem)
            }
        case let .fromZeus(expected, replacesFolder, silent, terminateRunning):
            guard bundleIdentifier == expected else {
                throw AppInstallError.bundleMismatch(expected: expected, found: bundleIdentifier)
            }
            choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: replacesFolder, silent: silent, terminateRunning: terminateRunning)
        case let .silentUpdate(terminateRunning):
            choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: nil, silent: true, terminateRunning: terminateRunning)
        case let .hostCoreUpdate(expected):
            // The core is an IPA; this arm only keeps the
            // switch exhaustive if one ever arrives here.
            guard bundleIdentifier == expected else {
                throw AppInstallError.bundleMismatch(expected: expected, found: bundleIdentifier)
            }
            choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: nil, silent: true, terminateRunning: true, skipUnlock: true)
        }
        guard let choice else {
            return .cancelled
        }
        if installCancelRequested {
            throw CancellationError()
        }
        let appToReplace = choice.appToReplace
        installingTargetKey = appToReplace?.homeKey
        installingHasInstalledCopy = appToReplace != nil
        if let appToReplace {
            try checkNotRunning(appToReplace)
            appToReplace.isAppRunning = true
        }
        var isOldAppReplaced = false
        defer {
            if !isOldAppReplaced {
                appToReplace?.isAppRunning = false
            }
        }
        installProgress = 0.7

        let finalNewApp: LCAppInfo
        var settingsAtSwap: NSDictionary?
        if let appToReplace {
            settingsAtSwap = NSDictionary(dictionary: appToReplace.appInfo.info())
            // No signing step for an APK app: stage and swap
            // straight away (2.0.0.42 split the two for IPA
            // installs, which sign in between).
            let stagedApp = try await stageReplacement(of: appToReplace, withAppAt: staging)
            finalNewApp = try await swapStagedReplacement(stagedApp, replacing: appToReplace)
        } else {
            // A new Android app's shell goes straight to
            // Android/Apps (2.0.0.57), its data in
            // Android/data — never into Applications.
            let folderName = choice.nameOfFolderToInstall
            let relativePath = LCPath.androidBundleRelativePath(package: bundleIdentifier, folder: folderName)
            let outputFolder = LCPath.bundleURL(relativePath: relativePath, isShared: false)
            try fm.createDirectory(at: outputFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: outputFolder.path) {
                throw "lc.appList.appInfoInitError".loc
            }
            try fm.moveItem(at: staging, to: outputFolder)
            guard let installedApp = LCAppInfo(bundlePath: outputFolder.path) else {
                throw "lc.appList.appInfoInitError".loc
            }
            installedApp.relativeBundlePath = relativePath
            installedApp.installationDate = Date.now
            finalNewApp = installedApp
        }
        // An APK app is never patched or signed; its runtime
        // opens it. The marks are written again here so a
        // replace keeps them whatever the old settings carried.
        finalNewApp.isAPKApp = true
        finalNewApp.apkPackage = bundleIdentifier
        finalNewApp.dontSign = true
        // An update keeps the runtime the app was set to; a
        // new install takes the ZCDroid default the bundle
        // was written with (2.0.0.24).
        if let appToReplace {
            finalNewApp.apkRuntime = appToReplace.appInfo.apkRuntime
        }
        if let appToReplace, let settingsAtSwap {
            Self.carryChanges(from: appToReplace.appInfo, since: settingsAtSwap, to: finalNewApp)
        }
        installProgress = 1

        let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
        // Pre-import into the runtime's library now, off the
        // install's path, so the first open starts the game
        // instead of waiting on the copy (2.0.0.18). With no
        // runtime ready the install still completes: the
        // core download is offered when the app is opened,
        // not at install (2.0.0.24).
        if let runtimeApp = APKRuntimeSupport.runtimeApp(for: newAppModel, in: sharedModel) {
            let runtime = APKRuntimeSupport.resolvedRuntime(for: newAppModel, in: sharedModel)
            Task { @MainActor in
                APKRuntimeSupport.stageAPK(of: newAppModel, for: runtimeApp, runtime: runtime)
            }
        }
        if let appToReplace {
            if appToReplace.uiIsHidden {
                Self.replaceAPK(appToReplace, with: newAppModel, in: &sharedModel.hiddenApps)
            } else {
                Self.replaceAPK(appToReplace, with: newAppModel, in: &sharedModel.apps)
            }
            isOldAppReplaced = true
            LCUtils.zcLog("[ZC] APK updated \(bundleIdentifier) \(metadata.versionName)")
            UnopenedApps.shared.mark(newAppModel)
            return .replaced(newAppModel)
        }
        Self.makeAPKContainer(for: newAppModel)
        sharedModel.apps.append(newAppModel)
        LCUtils.zcLog("[ZC] APK installed \(bundleIdentifier) \(metadata.versionName)")
        // A new app announces itself (2.0.0.47), as
        // an IPA install does: the desktop turns to
        // its page.
        if let key = newAppModel.homeKey {
            NotificationCenter.default.post(
                name: Notification.Name("ZCNewAppInstalled"), object: nil,
                userInfo: ["homeKey": key]
            )
        }
        UnopenedApps.shared.mark(newAppModel)
        return .added(newAppModel)
    }

    /// Re-reads every installed APK's label with
    /// the Chinese config preferred (2.0.0.50) and
    /// renames the desktop icon where the stored
    /// name was the default config's — the fix for
    /// Chinese apps installed under their English
    /// names reaches them without a reinstall.
    /// Runs off the launch path; only apps whose
    /// label actually changes are touched.
    func rescanAPKLabels() async {
        let apps = (sharedModel.apps + sharedModel.hiddenApps).filter { $0.uiIsAPKApp }
        for app in apps {
            guard let apkURL = app.appInfo.apkFileURL,
                  let bundlePath = app.appInfo.bundlePath() else {
                continue
            }
            let label = await Task.detached(priority: .utility) {
                readAPKLabel(at: apkURL)
            }.value
            guard let label, label != app.displayName else {
                continue
            }
            let folder = URL(filePath: bundlePath)
            let infoURL = folder.appending(path: "Info.plist", directoryHint: .notDirectory)
            guard var info = (try? Data(contentsOf: infoURL)).flatMap({
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            }) else {
                continue
            }
            info["CFBundleName"] = label
            info["CFBundleDisplayName"] = label
            guard let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0),
                  (try? data.write(to: infoURL, options: .atomic)) != nil else {
                continue
            }
            guard let newInfo = LCAppInfo(bundlePath: bundlePath) else {
                continue
            }
            let newModel = LCAppModel(appInfo: newInfo, delegate: self)
            if app.uiIsHidden {
                Self.replaceAPK(app, with: newModel, in: &sharedModel.hiddenApps)
            } else {
                Self.replaceAPK(app, with: newModel, in: &sharedModel.apps)
            }
            LCUtils.zcLog("[ZC] APK label rescanned \(app.bundleIdentifier) -> \(label)")
        }
    }

    /// Puts `newApp` where `oldApp` is in `apps` in one change,
    /// as the IPA replace does.
    private static func replaceAPK(_ oldApp: LCAppModel, with newApp: LCAppModel, in apps: inout [LCAppModel]) {
        if let index = apps.firstIndex(of: oldApp) {
            apps[index] = newApp
        } else {
            apps.append(newApp)
        }
    }

    /// Makes an APK app's data container at install, so its
    /// settings and removal work before it's ever opened.
    private static func makeAPKContainer(for app: LCAppModel) {
        let folderName = ContainerNaming.uniqueFolderName(bundleIdentifier: app.bundleIdentifier, isShared: app.uiIsShared)
        let container = LCContainer(folderName: folderName, name: folderName, isShared: app.uiIsShared)
        container.makeLCContainerInfoPlist(
            appIdentifier: app.bundleIdentifier,
            keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount)
        )
        try? FileManager.default.createDirectory(
            at: container.containerURL.appending(path: "Documents", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        app.uiContainers = [container]
        app.uiSelectedContainer = container
        app.appInfo.containers = app.uiContainers
        app.appInfo.dataUUID = folderName
    }

    /// Writes an APK app's bundle folder: the Info.plist that
    /// names it, the settings file that marks it an APK app,
    /// the APK itself, and its icon in the files the icon
    /// pipeline reads first.
    private static func writeAPKBundle(metadata: APKMetadata, apkURL: URL, to folder: URL) throws {
        let fm = FileManager.default
        let info: [String: Any] = [
            "CFBundleIdentifier": metadata.package,
            "CFBundleName": metadata.label,
            "CFBundleDisplayName": metadata.label,
            "CFBundleShortVersionString": metadata.versionName,
            "CFBundleVersion": String(metadata.versionCode),
            "CFBundleExecutable": "APKApp",
            "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleDevelopmentRegion": "en",
            "MinimumOSVersion": "17.0",
            "UIDeviceFamily": [1, 2],
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: folder.appending(path: "Info.plist", directoryHint: .notDirectory))

        let appInfo: [String: Any] = [
            "isAPKApp": true,
            "apkPackage": metadata.package,
            "apkRuntime": APKRuntime.zcdroid.rawValue,
            "dontSign": true,
        ]
        let appInfoData = try PropertyListSerialization.data(fromPropertyList: appInfo, format: .xml, options: 0)
        try appInfoData.write(to: folder.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory))

        // A placeholder where the executable would be, so the
        // bundle reads as an app's; nothing ever runs it.
        try Data().write(to: folder.appending(path: "APKApp", directoryHint: .notDirectory))

        try fm.copyItem(at: apkURL, to: folder.appending(path: "base.apk", directoryHint: .notDirectory))

        let iconPNG = metadata.iconPNG ?? Self.placeholderIconPNG(label: metadata.label)
        for name in ["LCAppHomeScreenIconLight.png", "LCAppHomeScreenIconDark.png",
                     "LCAppIconLight.png", "LCAppIconDark.png"] {
            try? iconPNG.write(to: folder.appending(path: name, directoryHint: .notDirectory))
        }
        try? APKIconMigration.currentVersion.write(
            to: folder.appending(path: APKIconMigration.markerName, directoryHint: .notDirectory),
            atomically: true, encoding: .utf8)
    }

    /// The icon for an APK whose own couldn't be read: its
    /// label's first letter on Android green, normalized like
    /// any other APK icon.
    private static func placeholderIconPNG(label: String) -> Data {
        let size = CGSize(width: 512, height: 512)
        let image = UIGraphicsImageRenderer(size: size).image { rendererContext in
            UIColor(red: 0x3d / 255, green: 0xdc / 255, blue: 0x84 / 255, alpha: 1).setFill()
            rendererContext.fill(CGRect(origin: .zero, size: size))
            let letter = String(label.first ?? "A").uppercased() as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 256, weight: .semibold),
                .foregroundColor: UIColor(red: 0x0a / 255, green: 0x3d / 255, blue: 0x23 / 255, alpha: 1),
            ]
            let letterSize = letter.size(withAttributes: attributes)
            letter.draw(
                at: CGPoint(x: (size.width - letterSize.width) / 2, y: (size.height - letterSize.height) / 2),
                withAttributes: attributes
            )
        }
        return APKIconRenderer.normalizedPNG(image, adaptive: false) ?? image.pngData() ?? Data()
    }
}
