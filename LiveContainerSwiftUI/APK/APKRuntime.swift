//
//  APKRuntime.swift
//  LiveContainerSwiftUI
//
//  Opening an APK app: the APK goes to the Android runtime the
//  app is set to open with — Husk, through its husk:// route for
//  the package, with the APK waiting in Husk's Inbox to import;
//  or Andarium, with the APK in its Documents. Step one of APK
//  support: the runtime's own interface does the rest.
//

import Foundation

/// Finding and feeding the Android runtimes.
enum APKRuntimeSupport {
    /// Where Husk's IPA lives, for the prompt when it isn't
    /// installed yet.
    static let huskDownloadURL = URL(string: "https://github.com/Leviidev/Husk/releases/download/3.4/Husk.ipa")!

    /// The installed Husk guest, found by the scheme it declares.
    static func huskApp(in sharedModel: SharedModel) -> LCAppModel? {
        (sharedModel.apps + sharedModel.hiddenApps).first { app in
            !app.uiIsAPKApp
                && ((app.appInfo.urlSchemes() as? [String])?.contains("husk") ?? false
                    || app.bundleIdentifier.lowercased().contains("husk"))
        }
    }

    /// The installed Andarium guest.
    static func andariumApp(in sharedModel: SharedModel) -> LCAppModel? {
        (sharedModel.apps + sharedModel.hiddenApps).first {
            $0.bundleIdentifier == "com.imxieyi.andarium"
        }
    }

    /// The guest an APK app opens through, or nil when it isn't
    /// installed.
    static func runtimeApp(for app: LCAppModel, in sharedModel: SharedModel) -> LCAppModel? {
        switch app.appInfo.apkRuntime {
        case .husk:
            return huskApp(in: sharedModel)
        case .andarium:
            return andariumApp(in: sharedModel)
        }
    }

    /// Puts the APK where the runtime guest can import it: Husk's
    /// Inbox, Andarium's Documents. The copy is refreshed when
    /// the APK changed (an update replaced it).
    static func stageAPK(of app: LCAppModel, for runtimeApp: LCAppModel) {
        guard let apkFile = app.appInfo.apkFileURL,
              let container = container(of: runtimeApp) else {
            return
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        let folder = app.appInfo.apkRuntime == .husk
            ? documents.appending(path: "Inbox", directoryHint: .isDirectory)
            : documents
        let destination = folder.appending(path: apkFile.lastPathComponent, directoryHint: .notDirectory)
        let fm = FileManager.default
        let sourceSize = (try? fm.attributesOfItem(atPath: apkFile.path))?[.size] as? Int
        let stagedSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int
        guard sourceSize != stagedSize else {
            return
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: apkFile, to: destination)
        } catch {
            LCUtils.zcLog("[ZC] APK staging failed for \(app.bundleIdentifier): \(error.localizedDescription)")
        }
    }

    /// The link an APK app opens its runtime with.
    static func launchURLString(for app: LCAppModel) -> String? {
        guard app.appInfo.apkRuntime == .husk, let package = app.appInfo.apkPackage else {
            return nil
        }
        return "husk://game/\(package)"
    }

    /// The runtime guest's data container, made when it has none
    /// yet (it was installed but never opened).
    private static func container(of app: LCAppModel) -> LCContainer? {
        if let selected = app.uiSelectedContainer {
            return selected
        }
        if let first = app.uiContainers.first {
            return first
        }
        let folderName = UUID().uuidString
        let container = LCContainer(folderName: folderName, name: folderName, isShared: app.uiIsShared)
        container.makeLCContainerInfoPlist(
            appIdentifier: app.bundleIdentifier,
            keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount)
        )
        app.uiContainers.append(container)
        app.uiSelectedContainer = container
        app.appInfo.containers = app.uiContainers
        app.appInfo.dataUUID = folderName
        return container
    }
}

extension AppLaunchCoordinator {
    /// Opens an APK app through its runtime guest, with the same
    /// zoom hand-off as any app. The caller has already asked
    /// Face ID when the app is locked, and checked the runtime
    /// is installed.
    func openAPKApp(_ app: LCAppModel, willLaunch: (@MainActor () async -> Void)?) async -> Bool {
        guard let runtimeApp = APKRuntimeSupport.runtimeApp(for: app, in: sharedModel) else {
            errorMessage = app.appInfo.apkRuntime == .husk
                ? "zc.apk.huskMissing".loc
                : "zc.apk.andariumMissing".loc
            return false
        }
        APKRuntimeSupport.stageAPK(of: app, for: runtimeApp)
        LCUtils.zcLog("[ZC] APK open \(app.bundleIdentifier) via \(app.appInfo.apkRuntime.rawValue)")
        do {
            try await runtimeApp.runApp(
                multitask: nil,
                urlStr: APKRuntimeSupport.launchURLString(for: app),
                willLaunch: willLaunch
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
