//
//  APKRuntime.swift
//  LiveContainerSwiftUI
//
//  Opening an APK app: the APK goes to the Android runtime the
//  app is set to open with — Husk, pre-imported into its
//  TranslationLayer library and opened through its
//  husk://open_app route, which starts the game; or Andarium,
//  with the APK in its Documents. Step one of APK support:
//  the runtime's own interface does the rest.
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

    /// Puts the APK where the runtime guest can import it:
    /// pre-imported into Husk's TranslationLayer library (the
    /// folder Husk itself makes for an added game), or into
    /// Andarium's Documents. For Husk this returns the library
    /// folder's name — the id its open_app route starts a game
    /// by — or nil when the pre-import failed, and the caller
    /// falls back to the package link.
    ///
    /// Husk never adopts files left in its Inbox, and its
    /// husk://game/<package> route only opens a game's page
    /// when the game is already in its library (else the
    /// Store), without starting it. Pre-importing the way
    /// Husk's own add does — a folder holding the APK with
    /// package.txt, label.txt and icon.png beside it — makes
    /// the lookup hit at cold start, and open_app then starts
    /// the game (2.0.0.18).
    @discardableResult
    static func stageAPK(of app: LCAppModel, for runtimeApp: LCAppModel) -> String? {
        guard let apkFile = app.appInfo.apkFileURL,
              let container = container(of: runtimeApp) else {
            return nil
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        if app.appInfo.apkRuntime == .husk {
            return stageForHusk(app, apkFile: apkFile, documents: documents)
        }
        let destination = documents.appending(path: apkFile.lastPathComponent, directoryHint: .notDirectory)
        let fm = FileManager.default
        let sourceSize = (try? fm.attributesOfItem(atPath: apkFile.path))?[.size] as? Int
        let stagedSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int
        guard sourceSize != stagedSize else {
            return nil
        }
        do {
            try fm.createDirectory(at: documents, withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: apkFile, to: destination)
        } catch {
            LCUtils.zcLog("[ZC] APK staging failed for \(app.bundleIdentifier): \(error.localizedDescription)")
        }
        return nil
    }

    /// The Husk library folder for this app's package, made
    /// when Husk holds none for it yet. A folder the user
    /// added inside Husk is reused as it stands when it holds
    /// splits or expansion files zContainer didn't install;
    /// a single-APK folder is refreshed to zContainer's copy
    /// when the APK changed (an update replaced it), and
    /// Husk's scan of it is dropped so it reads the new APK
    /// again on its next launch.
    private static func stageForHusk(_ app: LCAppModel, apkFile: URL, documents: URL) -> String? {
        guard let package = app.appInfo.apkPackage else {
            return nil
        }
        let fm = FileManager.default
        let root = documents.appending(path: "TranslationLayer", directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let existing = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            let folder = existing.first { dir in
                let held = (try? String(contentsOf: dir.appending(path: "package.txt", directoryHint: .notDirectory), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return held == package
            }
            let dir = folder ?? root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)

            let heldAPKs = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
                .filter { $0.pathExtension.lowercased() == "apk" }
            let hasOBB = fm.fileExists(atPath: dir.appending(path: "obb", directoryHint: .isDirectory).path)
            let sourceSize = (try? fm.attributesOfItem(atPath: apkFile.path))?[.size] as? Int
            let destination = dir.appending(path: apkFile.lastPathComponent, directoryHint: .notDirectory)
            let stagedSize = (try? fm.attributesOfItem(atPath: destination.path))?[.size] as? Int
            // The same APK already held under another name (the
            // user added it inside Husk): leave Husk's folder
            // exactly as it is and just open the game.
            let heldSameSize = heldAPKs.contains {
                ((try? fm.attributesOfItem(atPath: $0.path))?[.size] as? Int) == sourceSize
            }
            if heldAPKs.count > 1 || hasOBB || (folder != nil && heldSameSize && stagedSize == nil) {
                LCUtils.zcLog("[ZC] APK husk library \(package) id=\(dir.lastPathComponent) kept as Husk holds it")
                return dir.lastPathComponent
            }
            if stagedSize != sourceSize {
                // A single held APK of another size is this
                // package's older copy: it goes, so Husk never
                // reads ours and it as a base with splits.
                for held in heldAPKs {
                    try? fm.removeItem(at: held)
                }
                try? fm.removeItem(at: destination)
                // A hard link where the filesystem allows it:
                // the APK then costs no second copy, and Husk
                // removing its folder never touches ours.
                do {
                    try fm.linkItem(at: apkFile, to: destination)
                } catch {
                    try fm.copyItem(at: apkFile, to: destination)
                }
                // Husk reads a folder's report again when its
                // scan stamp is missing, so the new APK is
                // scanned afresh instead of played by the old
                // report.
                try? fm.removeItem(at: dir.appending(path: "report.json", directoryHint: .notDirectory))
                try? fm.removeItem(at: dir.appending(path: "scan-version.txt", directoryHint: .notDirectory))
            }
            try package.write(to: dir.appending(path: "package.txt", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
            let labelURL = dir.appending(path: "label.txt", directoryHint: .notDirectory)
            if !fm.fileExists(atPath: labelURL.path) {
                try (app.appInfo.displayName() ?? package).write(to: labelURL, atomically: true, encoding: .utf8)
            }
            if let bundlePath = app.appInfo.bundlePath(),
               let icon = try? Data(contentsOf: URL(filePath: bundlePath).appending(path: "LCAppIconLight.png", directoryHint: .notDirectory)) {
                try icon.write(to: dir.appending(path: "icon.png", directoryHint: .notDirectory))
                // Husk redraws icons whose version stamp is
                // older than its current drawing (3 in Husk
                // 3.4); ours is already composed, so stamp it
                // current.
                try "3".write(to: dir.appending(path: "icon-version.txt", directoryHint: .notDirectory), atomically: true, encoding: .utf8)
            }
            LCUtils.zcLog("[ZC] APK husk library \(package) id=\(dir.lastPathComponent) \(folder == nil ? "created" : "refreshed")")
            return dir.lastPathComponent
        } catch {
            LCUtils.zcLog("[ZC] APK husk staging failed for \(package): \(error.localizedDescription)")
            return nil
        }
    }

    /// The link an APK app opens its runtime with. Husk's
    /// open_app route opens the game's page and starts it;
    /// the package route is the fallback when the game
    /// couldn't be pre-imported (it opens the page, or the
    /// Store when Husk doesn't hold the game).
    static func launchURLString(for app: LCAppModel, huskLibraryID: String? = nil) -> String? {
        guard app.appInfo.apkRuntime == .husk, let package = app.appInfo.apkPackage else {
            return nil
        }
        if let huskLibraryID {
            return "husk://open_app?unique_identifier=\(huskLibraryID)"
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
        let huskLibraryID = APKRuntimeSupport.stageAPK(of: app, for: runtimeApp)
        LCUtils.zcLog("[ZC] APK open \(app.bundleIdentifier) via \(app.appInfo.apkRuntime.rawValue)")
        do {
            try await runtimeApp.runApp(
                multitask: nil,
                urlStr: APKRuntimeSupport.launchURLString(for: app, huskLibraryID: huskLibraryID),
                // Built-in JIT: Husk gets JIT from zContainer
                // itself, so the APK tap runs the game directly
                // instead of jumping to StikDebug.
                forceJIT: JITEnablerType.current == .BuiltIn ? true : nil,
                willLaunch: willLaunch
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
