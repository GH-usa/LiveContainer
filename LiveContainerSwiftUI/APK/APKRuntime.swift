//
//  APKRuntime.swift
//  LiveContainerSwiftUI
//
//  Opening an APK app: the APK goes to the Android runtime
//  that opens it — ZCDroid, the built-in core guest, with
//  the APK staged into its container and opened through
//  its zcdroid://run route; Husk, pre-imported into its
//  TranslationLayer library and opened through its
//  husk://open_app route, which starts the game; or
//  Andarium, with the APK in its Documents. ZCDroid is the
//  default since 2.0.0.24 and the fallback when an app's
//  set runtime isn't installed.
//

import Foundation

/// Finding and feeding the Android runtimes.
enum APKRuntimeSupport {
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

    /// The runtime that opens an APK app: the one it is set
    /// to while that runtime is installed, else ZCDroid. A
    /// Husk-set app keeps opening through Husk while Husk is
    /// installed; without Husk it falls to the ZCDroid core,
    /// as an Andarium-set app without Andarium does.
    static func resolvedRuntime(for app: LCAppModel, in sharedModel: SharedModel) -> APKRuntime {
        switch app.appInfo.apkRuntime {
        case .zcdroid:
            return .zcdroid
        case .husk:
            return huskApp(in: sharedModel) != nil ? .husk : .zcdroid
        case .andarium:
            return andariumApp(in: sharedModel) != nil ? .andarium : .zcdroid
        }
    }

    /// The guest an APK app opens through, or nil when the
    /// runtime that would open it isn't ready: the ZCDroid
    /// core guest while ZCDroid is enabled and a real core
    /// (not the placeholder) is installed, else the Husk or
    /// Andarium guest. Nil is what sends the open to the
    /// core download prompt.
    static func runtimeApp(for app: LCAppModel, in sharedModel: SharedModel) -> LCAppModel? {
        switch resolvedRuntime(for: app, in: sharedModel) {
        case .zcdroid:
            guard ZCDroidCoreManager.storedEnabled else {
                return nil
            }
            return ZCDroidCoreManager.realCoreApp(in: sharedModel)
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
    static func stageAPK(of app: LCAppModel, for runtimeApp: LCAppModel, runtime: APKRuntime) -> String? {
        guard let apkFile = app.appInfo.apkFileURL,
              let container = container(of: runtimeApp) else {
            return nil
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        if runtime == .zcdroid {
            stageForZCDroid(app, apkFile: apkFile, documents: documents, container: container, coreVersion: runtimeApp.appInfo.version())
            return nil
        }
        if runtime == .husk {
            return stageForHusk(app, apkFile: apkFile, documents: documents)
        }
        let destination = documents.appending(path: apkFile.lastPathComponent, directoryHint: .notDirectory)
        let fm = FileManager.default
        let sourceStamp = fileStamp(of: apkFile)
        guard fileStamp(of: destination) != sourceStamp else {
            return nil
        }
        do {
            try fm.createDirectory(at: documents, withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.copyItem(at: apkFile, to: destination)
            if let modified = sourceStamp?.modified {
                try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
            }
        } catch {
            LCUtils.zcLog("[ZC] APK staging failed for \(app.bundleIdentifier): \(error.localizedDescription)")
        }
        return nil
    }

    /// Every Husk library folder holding this package. Husk
    /// lists one entry per folder and never merges two
    /// folders of one package, so zContainer keeps the count
    /// at one: the registry sync's single source of truth.
    static func huskFolders(for package: String, documents: URL) -> [URL] {
        let root = documents.appending(path: "TranslationLayer", directoryHint: .isDirectory)
        let existing = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return existing.filter { dir in
            let held = (try? String(contentsOf: dir.appending(path: "package.txt", directoryHint: .notDirectory), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return held == package
        }
    }

    /// Whether a Husk folder holds more than zContainer put
    /// there: split APKs, expansion files, or an APK under
    /// another name than zContainer's base.apk. Such a
    /// folder is the person's own Husk entry and is never
    /// removed or rewritten by the sync.
    static func huskFolderHasUserData(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appending(path: "obb", directoryHint: .isDirectory).path) {
            return true
        }
        let apks = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.pathExtension.lowercased() == "apk" }
        return apks.count > 1 || apks.contains { $0.lastPathComponent != "base.apk" }
    }

    /// The marker zContainer leaves in folders it created, so
    /// the sync can tell its own entries from Husk's.
    private static let managedMarker = "zc-managed.txt"

    /// Folds duplicate folders of one package back to one:
    /// a folder with the person's own data wins, else the
    /// first; other folders zContainer created go. Returns
    /// the surviving folder, if any.
    @discardableResult
    static func dedupeHuskFolders(for package: String, documents: URL) -> URL? {
        let folders = huskFolders(for: package, documents: documents)
        guard folders.count > 1 else {
            return folders.first
        }
        let keep = folders.first { huskFolderHasUserData($0) } ?? folders[0]
        for folder in folders where folder != keep {
            if huskFolderHasUserData(folder) {
                LCUtils.zcLog("[ZC] APK husk sync \(package): keeping extra folder \(folder.lastPathComponent) (holds user data)")
            } else {
                try? FileManager.default.removeItem(at: folder)
                LCUtils.zcLog("[ZC] APK husk sync \(package): removed duplicate folder \(folder.lastPathComponent)")
            }
        }
        return keep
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
            let folder = dedupeHuskFolders(for: package, documents: documents)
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
                app.appInfo.huskLibraryID = dir.lastPathComponent
                app.appInfo.apkStagedInHusk = true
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
            try package.write(to: dir.appending(path: managedMarker, directoryHint: .notDirectory), atomically: true, encoding: .utf8)
            app.appInfo.huskLibraryID = dir.lastPathComponent
            app.appInfo.apkStagedInHusk = true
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

    /// Stages the APK for the ZCDroid core guest and
    /// reports whether it landed (2.0.0.26): the open
    /// path aborts on failure, because a launch.json
    /// left naming the previous app would open the
    /// wrong one.
    static func stageZCDroidAPK(of app: LCAppModel, for runtimeApp: LCAppModel) -> Bool {
        guard let apkFile = app.appInfo.apkFileURL,
              let container = container(of: runtimeApp) else {
            return false
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        return stageForZCDroid(app, apkFile: apkFile, documents: documents, container: container, coreVersion: runtimeApp.appInfo.version())
    }

    /// The core's own settings page as a launch target
    /// (2.0.0.47): the core provides the page (app
    /// management, clear data, font size, about); the
    /// host only names it. The package is core-internal
    /// — no APK is staged for it.
    static let coreSettingsPackage = "com.jonny.zcdroid.settings"

    /// Stages the core settings launch (2.0.0.47):
    /// launch.json names the settings package with the
    /// coreSettings marker, and the core opens its
    /// settings page instead of an APK. Reports
    /// whether it landed, like APK staging.
    static func stageCoreSettings(for runtimeApp: LCAppModel) -> Bool {
        guard let container = container(of: runtimeApp) else {
            return false
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        let zcdroidDir = documents
            .appending(path: "ZCModules", directoryHint: .isDirectory)
            .appending(path: "ZCDroid", directoryHint: .isDirectory)
        // One font-size store (2.0.0.50): adopt a
        // core-written value before staging ours.
        adoptCoreFontScale(in: zcdroidDir)
        let launch: [String: Any] = [
            "package": coreSettingsPackage,
            // Core 1.0.29's contract (2.0.0.48): the
            // settings page opens on mode "settings".
            "mode": "settings",
            "displayName": "zc.zcdroid.androidSettings".loc,
            "edgeBack": false,
            "fontScale": effectiveFontScale(),
        ]
        do {
            try FileManager.default.createDirectory(at: zcdroidDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: launch, options: [.sortedKeys])
            try data.write(
                to: zcdroidDir.appending(path: "launch.json", directoryHint: .notDirectory),
                options: .atomic
            )
            noteStagedFontScale(effectiveFontScale())
            NotificationCenter.default.post(
                name: Notification.Name("ZCDroidLaunchPackageDidChange"), object: nil,
                userInfo: ["package": coreSettingsPackage]
            )
            LCUtils.zcLog("[ZC] zcdroid core settings staged")
            return true
        } catch {
            LCUtils.zcLog("[ZC] zcdroid core settings staging failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Stages the APK for the ZCDroid core guest, the launch
    /// contract the core reads: base.apk, icon.png and the
    /// app's data folder under Android/data/<package>
    /// (2.0.0.57 — Android files no longer sit inside the
    /// core guest's container; the pre-.57 staging under
    /// ZCModules/ZCDroid/Apps/<package> migrates here on
    /// the app's first open), and ZCModules/ZCDroid/
    /// launch.json in the core guest's Documents naming
    /// them by absolute path. The core opens the package
    /// the zcdroid://run link names and reads the launch
    /// file for its files.
    /// Moves an Android app's shell from Applications to
    /// Android/Apps (2.0.0.57), once, on the
    /// app's own open. The move is a rename on the same
    /// volume; any failure leaves the shell where it
    /// was and the old staging path runs for this
    /// launch. Returns whether the shell now lives in
    /// Android/data. Needs core 1.0.40 (its settings
    /// page reads the new home); an older core keeps
    /// the shell in Applications whole.
    private static func migrateShellIfNeeded(_ app: LCAppModel, package: String, isShared: Bool, coreVersion: String?) -> Bool {
        guard let relative = app.appInfo.relativeBundlePath else { return false }
        if relative.hasPrefix("Android/Apps/") { return true }
        guard !relative.contains("/"),
              let coreVersion, ZCDroidCoreManager.compareVersions(coreVersion, "1.0.40") >= 0,
              !package.isEmpty, package != ".", package != "..", !package.contains("/") else {
            return false
        }
        let fm = FileManager.default
        let source = LCPath.bundleURL(relativePath: relative, isShared: isShared)
        let newRelative = LCPath.androidBundleRelativePath(package: package, folder: relative)
        let destination = LCPath.bundleURL(relativePath: newRelative, isShared: isShared)
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                // A shell already sits at the new home
                // (an interrupted earlier attempt finished
                // the rename but not the bookkeeping, or
                // a duplicate install): the new home is
                // authoritative only when it holds a
                // whole shell; otherwise keep the old.
                guard fm.fileExists(atPath: destination.appending(path: "base.apk", directoryHint: .notDirectory).path) else {
                    LCUtils.zcLog("[ZC] zcdroid shell: \(package) destination incomplete; keeping Applications shell")
                    return false
                }
                LCUtils.zcLog("[ZC] zcdroid shell: \(package) already at Android/Apps; adopting it")
            } else {
                try fm.moveItem(at: source, to: destination)
                guard fm.fileExists(atPath: destination.appending(path: "base.apk", directoryHint: .notDirectory).path) else {
                    throw "shell migration verify failed"
                }
                LCUtils.zcLog("[ZC] zcdroid shell migrated \(package) -> Android/data/\(package)/\(relative)")
            }
            app.appInfo.setBundlePath(destination.path)
            app.appInfo.relativeBundlePath = newRelative
            return true
        } catch {
            LCUtils.zcLog("[ZC] zcdroid shell migration failed \(package): \(error.localizedDescription); keeping Applications shell")
            return false
        }
    }

    /// Stages from a shell that lives in Android/Apps
    /// (2.0.0.57): the shell's own base.apk is the
    /// core's APK, its icon the loading icon, and the
    /// data folder Android/data/<package> — the
    /// pre-.57 in-container data migrates here on this
    /// open. launch.json carries absolute paths.
    private static func stageFromAndroidShell(_ app: LCAppModel, package: String, apkFile: URL, documents: URL, container: LCContainer, coreVersion: String?) -> Bool {
        let fm = FileManager.default
        let zcdroidDir = documents
            .appending(path: "ZCModules", directoryHint: .isDirectory)
            .appending(path: "ZCDroid", directoryHint: .isDirectory)
        adoptCoreFontScale(in: zcdroidDir)
        let appDir = zcdroidDir
            .appending(path: "Apps", directoryHint: .isDirectory)
            .appending(path: package, directoryHint: .isDirectory)
        let liveData = appDir.appending(path: "data", directoryHint: .isDirectory)
        let mirrorData = androidDataDir(package: package, isShared: container.isShared)
        do {
            try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
            // The core guest's sandbox reaches its own
            // container and the app-group area, never
            // the host's Documents/Android (2.0.0.57
            // emergency fix): launch.json names only
            // the staging copies inside the core
            // container. Android/Apps stays the host's
            // organization; the staging base.apk is a
            // hardlink to the shell's, so it costs no
            // second copy.
            let stagedAPK = appDir.appending(path: "base.apk", directoryHint: .notDirectory)
            let sourceStamp = fileStamp(of: apkFile)
            if fileStamp(of: stagedAPK) != sourceStamp {
                try? fm.removeItem(at: stagedAPK)
                do {
                    try fm.linkItem(at: apkFile, to: stagedAPK)
                } catch {
                    try fm.copyItem(at: apkFile, to: stagedAPK)
                    if let modified = sourceStamp?.modified {
                        try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: stagedAPK.path)
                    }
                }
                LCUtils.zcLog("[ZC] zcdroid staged reachable copy \(package) size=\(sourceStamp?.size ?? -1)")
            }
            // Verify the staging landed whole (2.0.0.69): a launch.json
            // naming a base.apk that is not there is the core's
            // "找不到 APK 文件" dead end. One retry as a plain copy,
            // then staging fails and the open aborts here instead.
            if fileStamp(of: stagedAPK)?.size != sourceStamp?.size {
                try? fm.removeItem(at: stagedAPK)
                try fm.copyItem(at: apkFile, to: stagedAPK)
                if let modified = sourceStamp?.modified {
                    try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: stagedAPK.path)
                }
                LCUtils.zcLog("[ZC] zcdroid staging re-copied \(package) after verify mismatch")
            }
            guard let landed = fileStamp(of: stagedAPK), landed.size > 0, landed.size == sourceStamp?.size else {
                LCUtils.zcLog("[ZC] zcdroid staging verify failed \(package): staged size=\(fileStamp(of: stagedAPK)?.size ?? -1) source size=\(sourceStamp?.size ?? -1)")
                throw "staging verify failed"
            }
            let shellIcon = URL(filePath: app.appInfo.bundlePath() ?? "")
                .appending(path: "LCAppHomeScreenIconLight.png", directoryHint: .notDirectory)
            let stagedIcon = appDir.appending(path: "icon.png", directoryHint: .notDirectory)
            if fm.fileExists(atPath: shellIcon.path), fileStamp(of: stagedIcon) != fileStamp(of: shellIcon) {
                try? fm.removeItem(at: stagedIcon)
                try? fm.copyItem(at: shellIcon, to: stagedIcon)
            }
            // Data (2.0.0.59): Android/data/<package>
            // is the data's home; the staging folder
            // inside the core container is only the
            // working copy the guest sandbox can
            // reach. Reconcile before launch: unsynced
            // staging data (a crash before the last
            // sync-back, or pre-.59 data that only
            // ever lived in staging) copies to
            // Android/data first, verified, then the
            // working copy restores from Android/data.
            // Any failed copy keeps the staging folder
            // as the launch's data — the old path.
            if !reconcileAndroidData(package: package, liveData: liveData, mirrorData: mirrorData) {
                LCUtils.zcLog("[ZC] zcdroid data reconcile failed \(package); launching on staging data")
            }
            try fm.createDirectory(at: liveData, withIntermediateDirectories: true)
            var launch: [String: Any] = [
                "package": package,
                "apkFiles": ["ZCModules/ZCDroid/Apps/\(package)/base.apk"],
                "dataDir": "ZCModules/ZCDroid/Apps/\(package)/data",
                "displayName": app.displayName,
                "edgeBack": false,
                "fontScale": Self.effectiveFontScale(),
            ]
            if fm.fileExists(atPath: stagedIcon.path) {
                launch["iconPath"] = "ZCModules/ZCDroid/Apps/\(package)/icon.png"
            }
            // Core 1.0.41+ (2.0.0.64): name the
            // /sdcard shared root so the core uses
            // the host layout directly instead of
            // deriving it. The core probes the path
            // for writability and falls back when
            // the guest sandbox cannot reach it;
            // older cores ignore the unknown field
            // (their decoder is field-tolerant), and
            // the version gate keeps it that way.
            if let coreVersion, ZCDroidCoreManager.compareVersions(coreVersion, "1.0.41") >= 0 {
                let hostRoot = container.isShared ? LCPath.lcGroupDocPath : LCPath.docPath
                launch["sharedStorageDir"] = hostRoot
                    .appending(path: "Android/Shared Storage", directoryHint: .isDirectory).path
            }
            let data = try JSONSerialization.data(withJSONObject: launch, options: [.sortedKeys])
            try data.write(
                to: zcdroidDir.appending(path: "launch.json", directoryHint: .notDirectory),
                options: .atomic
            )
            noteStagedFontScale(Self.effectiveFontScale())
            NotificationCenter.default.post(
                name: Notification.Name("ZCDroidLaunchPackageDidChange"), object: nil,
                userInfo: ["package": package]
            )
            scheduleStaleStagingCleanup(package: package, mirrorData: mirrorData)
            return true
        } catch {
            LCUtils.zcLog("[ZC] zcdroid staging failed for \(package): \(error.localizedDescription)")
            return false
        }
    }

    /// One Android data folder's shape (2.0.0.59):
    /// file count, total bytes and newest file
    /// time — enough to tell two copies apart and
    /// to verify a copy landed whole.
    struct AndroidDataStats: Equatable {
        var files: Int
        var bytes: Int64
        var newest: Date
        var isEmpty: Bool { files == 0 }
    }

    private static func androidDataStats(_ url: URL) -> AndroidDataStats? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        var stats = AndroidDataStats(files: 0, bytes: 0, newest: .distantPast)
        guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else {
            return nil
        }
        for case let file as URL in walk {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            stats.files += 1
            stats.bytes += Int64(values.fileSize ?? 0)
            if let modified = values.contentModificationDate, modified > stats.newest {
                stats.newest = modified
            }
        }
        return stats
    }

    /// The sync marker beside Android/data/<package>
    /// (2.0.0.59): the stats both copies held at the
    /// last verified sync. A staging folder whose
    /// stats still match the marker holds no new
    /// guest writes; anything else is unsynced data
    /// the guest wrote (or pre-.59 data that only
    /// ever lived in staging).
    private static func androidSyncMarker(package: String, mirrorData: URL) -> URL {
        mirrorData.deletingLastPathComponent()
            .appending(path: ".\(package).zcsync", directoryHint: .notDirectory)
    }

    private static func readSyncMarker(package: String, mirrorData: URL) -> AndroidDataStats? {
        guard let text = try? String(contentsOf: androidSyncMarker(package: package, mirrorData: mirrorData), encoding: .utf8) else {
            return nil
        }
        let parts = text.split(separator: " ").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return AndroidDataStats(files: Int(parts[0]), bytes: Int64(parts[1]),
                                newest: Date(timeIntervalSince1970: parts[2]))
    }

    private static func writeSyncMarker(package: String, mirrorData: URL, stats: AndroidDataStats) {
        let text = "\(stats.files) \(stats.bytes) \(stats.newest.timeIntervalSince1970)"
        try? text.write(to: androidSyncMarker(package: package, mirrorData: mirrorData), atomically: true, encoding: .utf8)
    }

    /// Merges `source` into `destination` file by
    /// file (2.0.0.64): a file copies when the
    /// destination lacks it or the source copy is
    /// newer; destination-only files are never
    /// deleted. The core 1.0.41 contract requires
    /// this copy-if-newer/absent semantics for the
    /// staging writeback — a whole-tree replace
    /// mirror-deletes home files whenever the
    /// staging copy is partial. Each copied file
    /// lands through a temp sibling and verifies
    /// its size; any failure returns false and the
    /// caller keeps the old path. Directories in
    /// the source are created in the destination;
    /// empty destination directories stay.
    @discardableResult
    private static func mergeCopyDirectory(from source: URL, to destination: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return false }
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            return false
        }
        var failed = 0
        guard let walk = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else {
            return false
        }
        for case let file as URL in walk {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else {
                failed += 1
                continue
            }
            let relative = String(file.path.dropFirst(source.path.count + 1))
            let target = destination.appending(path: relative, directoryHint: .notDirectory)
            if values.isDirectory == true {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard values.isRegularFile == true else { continue }
            let sourceSize = Int64(values.fileSize ?? 0)
            let sourceMtime = values.contentModificationDate ?? .distantPast
            if let targetValues = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
               fm.fileExists(atPath: target.path) {
                let targetSize = Int64(targetValues.fileSize ?? 0)
                let targetMtime = targetValues.contentModificationDate ?? .distantPast
                if targetSize == sourceSize, abs(targetMtime.timeIntervalSince(sourceMtime)) <= 1 {
                    continue
                }
                if sourceMtime.timeIntervalSince(targetMtime) <= 1 {
                    // Destination copy is newer (or the
                    // same age at a different size):
                    // newer wins, keep it.
                    continue
                }
            }
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temp = target.appendingPathExtension("zcmerge-tmp")
                try? fm.removeItem(at: temp)
                try fm.copyItem(at: file, to: temp)
                let tempSize = (try? temp.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                guard Int64(tempSize ?? -1) == sourceSize else {
                    try? fm.removeItem(at: temp)
                    failed += 1
                    continue
                }
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: temp)
                } else {
                    try fm.moveItem(at: temp, to: target)
                }
                if let modified = values.contentModificationDate {
                    try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
                }
            } catch {
                failed += 1
            }
        }
        return failed == 0
    }

    /// Before launch (2.0.0.59): Android/data is
    /// the data's home and the staging folder in
    /// the core container only its working copy.
    /// Unsynced staging data copies home first
    /// (verified), then the working copy restores
    /// from home. Returns false when a copy fails
    /// — the caller launches on the staging folder
    /// as it stands, the old path, and the next
    /// open retries.
    @discardableResult
    static func reconcileAndroidData(package: String, liveData: URL, mirrorData: URL) -> Bool {
        let liveStats = androidDataStats(liveData)
        let mirrorStats = androidDataStats(mirrorData)
        let liveHas = liveStats.map { !$0.isEmpty } ?? false
        let mirrorHas = mirrorStats.map { !$0.isEmpty } ?? false
        if liveHas, let liveStats {
            let marker = readSyncMarker(package: package, mirrorData: mirrorData)
            let liveChanged = marker == nil
                || marker!.files != liveStats.files || marker!.bytes != liveStats.bytes
            if liveChanged {
                guard mergeCopyDirectory(from: liveData, to: mirrorData) else {
                    LCUtils.zcLog("[ZC] zcdroid data sync-back failed \(package); keeping staging data")
                    return false
                }
                writeSyncMarker(package: package, mirrorData: mirrorData, stats: liveStats)
                LCUtils.zcLog("[ZC] zcdroid data synced \(package) staging -> Android/data (\(liveStats.files) files, \(liveStats.bytes) bytes)")
                return true
            }
            if mirrorHas, let mirrorStats,
               mirrorStats.files == liveStats.files, mirrorStats.bytes == liveStats.bytes {
                return true
            }
        }
        guard mirrorHas else { return true }
        guard mergeCopyDirectory(from: mirrorData, to: liveData) else {
            LCUtils.zcLog("[ZC] zcdroid data restore failed \(package); keeping staging data")
            return false
        }
        if let stats = androidDataStats(liveData) {
            writeSyncMarker(package: package, mirrorData: mirrorData, stats: stats)
        }
        LCUtils.zcLog("[ZC] zcdroid data restored \(package) Android/data -> staging")
        return true
    }

    /// After the guest stops (2.0.0.59): the
    /// working copy syncs home to Android/data,
    /// verified, and the staging folder retires —
    /// at rest an Android app's data lives only
    /// in Android/data, never in the ZCDroid
    /// folder. A failed copy keeps the staging
    /// folder whole for the next open.
    static func syncBackAndRetireAndroidData(package: String, appDir: URL, mirrorData: URL) {
        let fm = FileManager.default
        let liveData = appDir.appending(path: "data", directoryHint: .isDirectory)
        // Only the data working copy retires (2.0.0.69): base.apk and
        // icon.png stay staged. Deleting the whole folder raced the
        // next launch's staging -- a retire landing between staging
        // and the core reading launch.json left the core naming a
        // base.apk that was no longer there ("找不到 APK 文件").
        // The staged APK is a hardlink to the shell's, so keeping it
        // costs no second copy, and the next open verifies its stamp.
        guard let liveStats = androidDataStats(liveData), !liveStats.isEmpty else {
            try? fm.removeItem(at: liveData)
            return
        }
        let marker = readSyncMarker(package: package, mirrorData: mirrorData)
        let unchanged = marker.map { $0.files == liveStats.files && $0.bytes == liveStats.bytes } ?? false
        if !unchanged {
            guard mergeCopyDirectory(from: liveData, to: mirrorData) else {
                LCUtils.zcLog("[ZC] zcdroid data sync-back failed \(package); staging kept")
                return
            }
            writeSyncMarker(package: package, mirrorData: mirrorData, stats: liveStats)
            LCUtils.zcLog("[ZC] zcdroid data synced \(package) staging -> Android/data (\(liveStats.files) files, \(liveStats.bytes) bytes)")
        }
        try? fm.removeItem(at: liveData)
        LCUtils.zcLog("[ZC] zcdroid staging data retired \(package); data home is Android/data, base.apk stays staged")
    }

    /// Syncs every staged package's working copy
    /// home and retires its staging folder
    /// (2.0.0.59), called when the core guest
    /// stops and when zContainer backgrounds. A
    /// tree whose core guest is still running is
    /// skipped whole — its data may be mid-write.
    /// Only packages with a shell in Android/Apps
    /// take part, so pre-organization installs
    /// are untouched.
    /// Shared Storage mirror sync (2.0.0.61): the
    /// core's /sdcard lives in its container at
    /// Documents/Shared Storage, out of sight in
    /// the host's Android folder. A symlink from
    /// Android/ into another container's tree is
    /// not reliably traversable by the Files app
    /// and breaks when the container is recreated,
    /// so the two folders mirror each other:
    /// Android/Shared Storage is the host-visible
    /// copy, synced both ways at launch and when
    /// the core stops. A manifest of path → size
    /// + mtime decides what changed on which
    /// side; a file changed on both sides keeps
    /// the newer copy, a deletion on one side
    /// propagates, and any copy failure leaves
    /// both sides untouched for the next sync.
    static func syncSharedStorage(isShared: Bool) {
        let fm = FileManager.default
        guard let container = coreContainer(isShared: isShared) else { return }
        if MultitaskManager.isUsing(container: container.lastPathComponent) {
            return
        }
        let coreSide = container.appending(path: "Documents/Shared Storage", directoryHint: .isDirectory)
        let hostRoot = isShared ? LCPath.lcGroupDocPath : LCPath.docPath
        let hostSide = hostRoot.appending(path: "Android/Shared Storage", directoryHint: .isDirectory)
        let manifestURL = hostRoot.appending(path: "Android/.sharedstorage-manifest.json", directoryHint: .notDirectory)
        try? fm.createDirectory(at: coreSide, withIntermediateDirectories: true)
        try? fm.createDirectory(at: hostSide, withIntermediateDirectories: true)

        // Self-nesting guard + stock cleanup (2.0.0.70):
        // the shared root grew Storage/Storage/Storage
        // nesting -- a whole /sdcard tree sitting under a
        // "Storage" folder inside the root, mirrored both
        // ways by this sync so each cycle could add a
        // level. Paths are canonicalized first (the
        // /private prefix and "." segments never split
        // one root into two spellings), a sync whose two
        // roots overlap is skipped whole, and a
        // sdcard-shaped Storage tree is flattened before
        // any snapshot: its contents merge-copy one level
        // up (newer copy wins, nothing overwritten by an
        // older file), the merge is verified file by
        // file, and only then does the empty shell go.
        // A Storage folder that is not sdcard-shaped is
        // ordinary user content and syncs as before.
        func canonicalPath(_ url: URL) -> String {
            var path = url.standardizedFileURL.path
            if path.hasPrefix("/private/") { path = String(path.dropFirst(8)) }
            return path
        }
        let coreRootPath = canonicalPath(coreSide)
        let hostRootPath = canonicalPath(hostSide)
        if coreRootPath == hostRootPath
            || coreRootPath.hasPrefix(hostRootPath + "/")
            || hostRootPath.hasPrefix(coreRootPath + "/") {
            LCUtils.zcLog("[ZC] zcdroid shared storage sync skipped: roots overlap (\(coreRootPath) vs \(hostRootPath))")
            return
        }
        func isNestedStorageTree(_ storageDir: URL) -> Bool {
            let names = (try? fm.contentsOfDirectory(atPath: storageDir.path)) ?? []
            if names.contains("Storage") { return true }
            let standard: Set<String> = ["Android", "Download", "Pictures", "DCIM", "Documents", "Movies", "Music", "Podcasts", "Ringtones", "Alarms", "Notifications", "Audiobooks", "Recordings"]
            return names.filter { standard.contains($0) }.count >= 2
        }
        func mergeUpOneLevel(from source: URL, to destination: URL) -> (copied: Int, failed: Int) {
            var copied = 0
            var failed = 0
            let sourcePath = canonicalPath(source)
            guard let walker = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else { return (0, 1) }
            for case let url as URL in walker {
                let path = canonicalPath(url)
                guard path.hasPrefix(sourcePath + "/") else { continue }
                let relative = String(path.dropFirst(sourcePath.count + 1))
                // The nested Storage entry itself is
                // flattened by the recursion, never merged
                // onto its own parent.
                if relative == "Storage" || relative.hasPrefix("Storage/") { continue }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) else { continue }
                let target = destination.appending(path: relative, directoryHint: values.isDirectory == true ? .isDirectory : .notDirectory)
                if values.isDirectory == true {
                    try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let sourceMtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let sourceSize = Int64(values.fileSize ?? 0)
                if let existing = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                    let destMtime = existing.contentModificationDate?.timeIntervalSince1970 ?? 0
                    let destSize = Int64(existing.fileSize ?? 0)
                    // Newer copy wins; an identical or
                    // newer destination already holds it.
                    if destMtime >= sourceMtime - 1 && destSize == sourceSize { continue }
                    if destMtime > sourceMtime + 1 { continue }
                }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let temp = target.appendingPathExtension("zcsync-tmp")
                    try? fm.removeItem(at: temp)
                    try fm.copyItem(at: url, to: temp)
                    if fm.fileExists(atPath: target.path) {
                        _ = try fm.replaceItemAt(target, withItemAt: temp)
                    } else {
                        try fm.moveItem(at: temp, to: target)
                    }
                    copied += 1
                } catch {
                    failed += 1
                }
            }
            return (copied, failed)
        }
        func verifyMerged(from source: URL, to destination: URL) -> Bool {
            let sourcePath = canonicalPath(source)
            guard let walker = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else { return false }
            for case let url as URL in walker {
                let path = canonicalPath(url)
                guard path.hasPrefix(sourcePath + "/") else { continue }
                let relative = String(path.dropFirst(sourcePath.count + 1))
                if relative == "Storage" || relative.hasPrefix("Storage/") { continue }
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { continue }
                let target = destination.appending(path: relative, directoryHint: .notDirectory)
                guard let existing = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return false }
                let sourceMtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let destMtime = existing.contentModificationDate?.timeIntervalSince1970 ?? 0
                let sameSize = Int64(existing.fileSize ?? 0) == Int64(values.fileSize ?? 0)
                if !sameSize && destMtime <= sourceMtime + 1 { return false }
            }
            return true
        }
        func flattenStorageNesting(_ root: URL, label: String, depth: Int) {
            guard depth < 8 else { return }
            let storageDir = root.appending(path: "Storage", directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: storageDir.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  isNestedStorageTree(storageDir) else { return }
            // Deepest level first, so Storage/Storage
            // lands in Storage before Storage lands here.
            flattenStorageNesting(storageDir, label: label, depth: depth + 1)
            let result = mergeUpOneLevel(from: storageDir, to: root)
            guard result.failed == 0, verifyMerged(from: storageDir, to: root) else {
                LCUtils.zcLog("[ZC] zcdroid shared storage flatten kept shell (\(label), depth \(depth)): \(result.copied) copied, \(result.failed) failed; retry next sync")
                return
            }
            let remaining = (try? fm.contentsOfDirectory(atPath: storageDir.path)) ?? ["?"]
            if remaining.contains("Storage") {
                LCUtils.zcLog("[ZC] zcdroid shared storage flatten kept shell (\(label), depth \(depth)): inner Storage not flattened")
                return
            }
            do {
                try fm.removeItem(at: storageDir)
                LCUtils.zcLog("[ZC] zcdroid shared storage flattened one Storage level (\(label), depth \(depth)): \(result.copied) files merged up")
            } catch {
                LCUtils.zcLog("[ZC] zcdroid shared storage flatten shell removal failed (\(label), depth \(depth)): \(error.localizedDescription)")
            }
        }
        flattenStorageNesting(coreSide, label: "core", depth: 0)
        flattenStorageNesting(hostSide, label: "host", depth: 0)

        func snapshot(_ root: URL) -> (files: [String: (size: Int64, mtime: Double)], dirs: Set<String>) {
            var files: [String: (size: Int64, mtime: Double)] = [:]
            var dirs: Set<String> = []
            let rootPath = canonicalPath(root)
            // A sdcard-shaped Storage tree that could not
            // be flattened this round never mirrors: it
            // stays out of the snapshot (and so out of
            // the manifest) until the flatten lands it.
            let storageDir = root.appending(path: "Storage", directoryHint: .isDirectory)
            var storageIsDir: ObjCBool = false
            let excludeStorage = fm.fileExists(atPath: storageDir.path, isDirectory: &storageIsDir)
                && storageIsDir.boolValue && isNestedStorageTree(storageDir)
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]) else { return (files, dirs) }
            for case let url as URL in walker {
                let path = canonicalPath(url)
                guard path.hasPrefix(rootPath + "/") else { continue }
                let relative = String(path.dropFirst(rootPath.count + 1))
                if excludeStorage && (relative == "Storage" || relative.hasPrefix("Storage/")) { continue }
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey]) else { continue }
                if values.isDirectory == true {
                    dirs.insert(relative)
                } else if values.isRegularFile == true {
                    files[relative] = (Int64(values.fileSize ?? 0), values.contentModificationDate?.timeIntervalSince1970 ?? 0)
                }
            }
            return (files, dirs)
        }
        var manifest: [String: (size: Int64, mtime: Double)] = [:]
        var manifestDirs: Set<String> = []
        if let data = try? Data(contentsOf: manifestURL),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let rawFiles = raw["files"] as? [String: [String: Double]] {
                for (path, entry) in rawFiles {
                    manifest[path] = (Int64(entry["size"] ?? 0), entry["mtime"] ?? 0)
                }
                manifestDirs = Set(raw["dirs"] as? [String] ?? [])
            } else {
                // 2.0.0.61 manifest: files only.
                for (path, entry) in raw {
                    if let entry = entry as? [String: Double] {
                        manifest[path] = (Int64(entry["size"] ?? 0), entry["mtime"] ?? 0)
                    }
                }
            }
        }
        let coreSnapshot = snapshot(coreSide)
        let hostSnapshot = snapshot(hostSide)
        let coreFiles = coreSnapshot.files
        let hostFiles = hostSnapshot.files
        var changed = 0
        var failed = 0
        func copyFile(from source: URL, to destination: URL) -> Bool {
            do {
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                let temp = destination.appendingPathExtension("zcsync-tmp")
                try? fm.removeItem(at: temp)
                try fm.copyItem(at: source, to: temp)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: temp)
                } else {
                    try fm.moveItem(at: temp, to: destination)
                }
                return true
            } catch {
                return false
            }
        }
        let allPaths = Set(coreFiles.keys).union(hostFiles.keys).union(manifest.keys)
        for path in allPaths.sorted() {
            let core = coreFiles[path]
            let host = hostFiles[path]
            let known = manifest[path]
            func differs(_ a: (size: Int64, mtime: Double)?, _ b: (size: Int64, mtime: Double)?) -> Bool {
                switch (a, b) {
                case (nil, nil): return false
                case let (x?, y?): return x.size != y.size || abs(x.mtime - y.mtime) > 1
                default: return true
                }
            }
            let coreChanged = differs(core, known)
            let hostChanged = differs(host, known)
            if !coreChanged && !hostChanged { continue }
            let coreURL = coreSide.appending(path: path, directoryHint: .notDirectory)
            let hostURL = hostSide.appending(path: path, directoryHint: .notDirectory)
            if coreChanged && hostChanged, let core, let host {
                // Both sides moved: newer copy wins.
                if core.mtime >= host.mtime {
                    if copyFile(from: coreURL, to: hostURL) { changed += 1 } else { failed += 1 }
                } else {
                    if copyFile(from: hostURL, to: coreURL) { changed += 1 } else { failed += 1 }
                }
            } else if coreChanged {
                if core != nil {
                    if copyFile(from: coreURL, to: hostURL) { changed += 1 } else { failed += 1 }
                } else if host != nil {
                    if (try? fm.removeItem(at: hostURL)) != nil { changed += 1 } else { failed += 1 }
                }
            } else if hostChanged {
                if host != nil {
                    if copyFile(from: hostURL, to: coreURL) { changed += 1 } else { failed += 1 }
                } else if core != nil {
                    if (try? fm.removeItem(at: coreURL)) != nil { changed += 1 } else { failed += 1 }
                }
            }
        }
        // Directories mirror too (2.0.0.62): the
        // core's /sdcard is mostly standard empty
        // folders (DCIM, Download, ...), which a
        // files-only sync left invisible on the
        // host side. A folder new on one side is
        // created on the other; a known folder
        // deleted on one side is removed from the
        // other only while empty, so a deletion
        // never takes files with it.
        var dirsChanged = 0
        let allDirs = coreSnapshot.dirs.union(hostSnapshot.dirs).union(manifestDirs)
        for path in allDirs.sorted(by: { $0.components(separatedBy: "/").count < $1.components(separatedBy: "/").count }) {
            let inCore = coreSnapshot.dirs.contains(path)
            let inHost = hostSnapshot.dirs.contains(path)
            let known = manifestDirs.contains(path)
            if inCore && inHost { continue }
            if !known {
                let target = inCore
                    ? hostSide.appending(path: path, directoryHint: .isDirectory)
                    : coreSide.appending(path: path, directoryHint: .isDirectory)
                if (try? fm.createDirectory(at: target, withIntermediateDirectories: true)) != nil {
                    dirsChanged += 1
                } else {
                    failed += 1
                }
            } else {
                let target = inCore
                    ? coreSide.appending(path: path, directoryHint: .isDirectory)
                    : hostSide.appending(path: path, directoryHint: .isDirectory)
                // A manifest-only folder (flattened away
                // or excluded this round) is already gone
                // on both sides; removing it again would
                // only count a failure every sync.
                guard fm.fileExists(atPath: target.path) else { continue }
                let contents = (try? fm.contentsOfDirectory(atPath: target.path)) ?? []
                if contents.isEmpty {
                    if (try? fm.removeItem(at: target)) != nil {
                        dirsChanged += 1
                    } else {
                        failed += 1
                    }
                }
            }
        }
        // Rebuild the manifest from the core side
        // (the two sides agree after a clean sync;
        // on failures the stale entries simply
        // re-sync next time).
        let after = snapshot(coreSide)
        var rawFilesOut: [String: [String: Double]] = [:]
        for (path, entry) in after.files {
            rawFilesOut[path] = ["size": Double(entry.size), "mtime": entry.mtime]
        }
        let rawOut: [String: Any] = ["files": rawFilesOut, "dirs": after.dirs.sorted()]
        if let data = try? JSONSerialization.data(withJSONObject: rawOut) {
            try? data.write(to: manifestURL, options: .atomic)
        }
        LCUtils.zcLog("[ZC] zcdroid shared storage sync: \(changed) files, \(dirsChanged) dirs synced, \(failed) failed (kept for next sync)")
    }

    static func syncBackAndRetireAllAndroidData() {
        syncSharedStorage(isShared: false)
        syncSharedStorage(isShared: true)
        let fm = FileManager.default
        for isShared in [false, true] {
            let appsRoot = isShared ? LCPath.lcGroupAndroidAppsPath : LCPath.androidAppsPath
            let mirrorRoot = androidDataRoot(isShared: isShared)
            guard let shells = try? fm.contentsOfDirectory(atPath: appsRoot.path) else { continue }
            guard let container = coreContainer(isShared: isShared) else { continue }
            if MultitaskManager.isUsing(container: container.lastPathComponent) {
                continue
            }
            for shell in shells where shell.hasSuffix(".app") {
                let infoURL = appsRoot.appending(path: shell, directoryHint: .isDirectory)
                    .appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)
                guard let info = NSDictionary(contentsOf: infoURL),
                      let package = info["apkPackage"] as? String, !package.isEmpty else { continue }
                let appDir = container
                    .appending(path: "Documents/ZCModules/ZCDroid/Apps/\(package)", directoryHint: .isDirectory)
                guard fm.fileExists(atPath: appDir.path) else { continue }
                syncBackAndRetireAndroidData(package: package, appDir: appDir,
                                             mirrorData: mirrorRoot.appending(path: package, directoryHint: .isDirectory))
            }
        }
    }

    /// Launch-time batch migration (2.0.0.60):
    /// every Android app's data moves home to
    /// Android/data in one pass when zContainer
    /// starts, without opening each app first.
    /// Packages are enumerated from the staging
    /// folders themselves (plus Android/Apps
    /// shells), so apps whose shell has not
    /// migrated yet — pre-.57 installs whose data
    /// only ever lived in staging — are covered
    /// too. Each package goes through the same
    /// verified sync-back-and-retire as the
    /// stop-time path: copy to Android/data,
    /// verify file count and bytes, then retire
    /// the staging folder; a failed copy keeps
    /// the staging folder whole and the next
    /// launch retries. A tree whose core guest
    /// is running is skipped. Runs off the main
    /// thread and never blocks the launch.
    /// Launch-time shell migration (2.0.0.61):
    /// Android shells still sitting in
    /// Applications move to Android/Apps in the
    /// same launch batch as the data migration,
    /// instead of waiting for each app's first
    /// open. Copy, verify (file count and bytes,
    /// base.apk present), then delete the old
    /// shell; any failure keeps the Applications
    /// shell whole and the next launch retries.
    /// A complete shell already at the new home
    /// is adopted the same way. Needs core
    /// 1.0.40, like the per-open move.
    /// The installed core's version read from its
    /// bundle on disk (the manager's published
    /// value is main-actor isolated; the launch
    /// batch runs off the main thread).
    private static func installedCoreVersionFromDisk() -> String? {
        let fm = FileManager.default
        let roots = [LCPath.bundlePath, LCPath.lcGroupBundlePath,
                     LCPath.androidAppsPath, LCPath.lcGroupAndroidAppsPath]
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let infoURL = root.appending(path: entry, directoryHint: .isDirectory)
                    .appending(path: "Info.plist", directoryHint: .notDirectory)
                guard let info = NSDictionary(contentsOf: infoURL),
                      info["CFBundleIdentifier"] as? String == ZCDroidCoreManager.bundleID,
                      (info["ZCDroidStub"] as? NSNumber)?.boolValue != true,
                      let version = info["CFBundleShortVersionString"] as? String else { continue }
                return version
            }
        }
        return nil
    }

    static func migrateAllAndroidShellsAtLaunch() {
        guard let coreVersion = installedCoreVersionFromDisk(),
              ZCDroidCoreManager.compareVersions(coreVersion, "1.0.40") >= 0 else {
            return
        }
        let fm = FileManager.default
        var moved = 0
        var kept = 0
        func treeStats(_ root: URL) -> (files: Int, bytes: Int64)? {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return nil }
            var files = 0
            var bytes: Int64 = 0
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                files += 1
                bytes += Int64(values.fileSize ?? 0)
            }
            return (files, bytes)
        }
        for isShared in [false, true] {
            let applicationsRoot = isShared ? LCPath.lcGroupBundlePath : LCPath.bundlePath
            let androidRoot = isShared ? LCPath.lcGroupAndroidAppsPath : LCPath.androidAppsPath
            guard let entries = try? fm.contentsOfDirectory(atPath: applicationsRoot.path) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let source = applicationsRoot.appending(path: entry, directoryHint: .isDirectory)
                let infoURL = source.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)
                guard let info = NSDictionary(contentsOf: infoURL),
                      let package = info["apkPackage"] as? String,
                      !package.isEmpty, package != ".", package != "..", !package.contains("/") else { continue }
                let destination = androidRoot.appending(path: entry, directoryHint: .isDirectory)
                do {
                    try fm.createDirectory(at: androidRoot, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destination.path) {
                        guard fm.fileExists(atPath: destination.appending(path: "base.apk", directoryHint: .notDirectory).path),
                              let destStats = treeStats(destination), destStats.files > 0 else {
                            kept += 1
                            continue
                        }
                        try fm.removeItem(at: source)
                        moved += 1
                        LCUtils.zcLog("[ZC] zcdroid launch shell migration: \(package) already at Android/Apps; stale Applications shell removed")
                        continue
                    }
                    guard let sourceStats = treeStats(source), sourceStats.files > 0 else {
                        kept += 1
                        continue
                    }
                    try fm.copyItem(at: source, to: destination)
                    guard fm.fileExists(atPath: destination.appending(path: "base.apk", directoryHint: .notDirectory).path),
                          let destStats = treeStats(destination),
                          destStats.files == sourceStats.files, destStats.bytes == sourceStats.bytes else {
                        try? fm.removeItem(at: destination)
                        kept += 1
                        LCUtils.zcLog("[ZC] zcdroid launch shell migration verify failed \(package); keeping Applications shell")
                        continue
                    }
                    try fm.removeItem(at: source)
                    moved += 1
                    LCUtils.zcLog("[ZC] zcdroid launch shell migration: \(package) -> Android/Apps/\(entry)")
                } catch {
                    kept += 1
                    LCUtils.zcLog("[ZC] zcdroid launch shell migration failed \(package): \(error.localizedDescription); keeping Applications shell")
                }
            }
        }
        if moved > 0 || kept > 0 {
            LCUtils.zcLog("[ZC] zcdroid launch shell migration: \(moved) moved to Android/Apps, \(kept) kept in Applications (retry next launch)")
        }
    }

    static func migrateAllAndroidDataAtLaunch() {
        migrateAllAndroidShellsAtLaunch()
        syncSharedStorage(isShared: false)
        syncSharedStorage(isShared: true)
        let fm = FileManager.default
        var migrated = 0
        var kept = 0
        for isShared in [false, true] {
            guard let container = coreContainer(isShared: isShared) else { continue }
            if MultitaskManager.isUsing(container: container.lastPathComponent) {
                continue
            }
            let stagingRoot = container
                .appending(path: "Documents/ZCModules/ZCDroid/Apps", directoryHint: .isDirectory)
            let mirrorRoot = androidDataRoot(isShared: isShared)
            var packages = Set<String>()
            if let staged = try? fm.contentsOfDirectory(atPath: stagingRoot.path) {
                for name in staged where !name.hasPrefix(".") {
                    packages.insert(name)
                }
            }
            let appsRoot = isShared ? LCPath.lcGroupAndroidAppsPath : LCPath.androidAppsPath
            if let shells = try? fm.contentsOfDirectory(atPath: appsRoot.path) {
                for shell in shells where shell.hasSuffix(".app") {
                    let infoURL = appsRoot.appending(path: shell, directoryHint: .isDirectory)
                        .appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)
                    if let info = NSDictionary(contentsOf: infoURL),
                       let package = info["apkPackage"] as? String, !package.isEmpty {
                        packages.insert(package)
                    }
                }
            }
            for package in packages.sorted() {
                let appDir = stagingRoot.appending(path: package, directoryHint: .isDirectory)
                guard fm.fileExists(atPath: appDir.path) else { continue }
                let mirrorData = mirrorRoot.appending(path: package, directoryHint: .isDirectory)
                syncBackAndRetireAndroidData(package: package, appDir: appDir, mirrorData: mirrorData)
                if fm.fileExists(atPath: appDir.path) {
                    kept += 1
                } else {
                    migrated += 1
                }
            }
        }
        if migrated > 0 || kept > 0 {
            LCUtils.zcLog("[ZC] zcdroid launch data migration: \(migrated) migrated to Android/data, \(kept) kept on staging (retry next launch)")
        }
        cleanupLegacyAPKContainersAtLaunch()
    }

    /// Launch-time cleanup of the legacy per-APK
    /// containers (2.0.0.65): installing an APK used
    /// to make it an iOS data container under
    /// Data/Application/<package>, but an Android
    /// app's data lives at Android/data/<package> —
    /// the container only ever held its info plist
    /// and empty scaffolding, and the folders sat in
    /// Files as litter beside the real containers.
    /// Each installed APK app's containers retire
    /// here: real files (anything past the plist)
    /// first merge-copy into Android/data/<package>/
    /// legacy-container/, verified by file count
    /// and bytes, then the folder goes — its
    /// registration and keychain items with it, so
    /// nothing recreates it. A folder whose shell
    /// is gone retires the same way only when
    /// Android/data/<package> proves it was an
    /// Android app's; a wholly empty folder no app
    /// claims is litter and goes. Everything else
    /// is untouched. A tree whose core guest is
    /// running is skipped whole, and any failed
    /// copy keeps its folder for the next launch.
    static func cleanupLegacyAPKContainersAtLaunch() {
        let fm = FileManager.default
        var removed = 0
        var kept = 0
        var removedNames: [String] = []
        for isShared in [false, true] {
            if let container = coreContainer(isShared: isShared),
               MultitaskManager.isUsing(container: container.lastPathComponent) {
                continue
            }
            let dataRoot = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            // The installed shells, read off disk like
            // the other launch batches: APK packages
            // with their shell paths (for the
            // deregistration), and every installed
            // bundle ID, so an iOS guest's container
            // is never mistaken for an Android one.
            var apkShells: [String: URL] = [:]
            var installedBIDs = Set<String>()
            let shellRoots = isShared
                ? [LCPath.lcGroupAndroidAppsPath, LCPath.lcGroupBundlePath]
                : [LCPath.androidAppsPath, LCPath.bundlePath]
            for root in shellRoots {
                guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
                for entry in entries where entry.hasSuffix(".app") {
                    let shell = root.appending(path: entry, directoryHint: .isDirectory)
                    if let info = NSDictionary(contentsOf: shell.appending(path: "Info.plist", directoryHint: .notDirectory)),
                       let bid = info["CFBundleIdentifier"] as? String {
                        installedBIDs.insert(bid)
                    }
                    if let info = NSDictionary(contentsOf: shell.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)),
                       let package = info["apkPackage"] as? String, !package.isEmpty {
                        apkShells[package] = shell
                    }
                }
            }
            guard let folders = try? fm.contentsOfDirectory(atPath: dataRoot.path) else { continue }
            for folderName in folders.sorted() where !folderName.hasPrefix(".") {
                // The core guest's own container is never a legacy APK
                // container (2.0.0.69): its staging (ZCModules/ZCDroid)
                // lives inside, and no cleanup path may touch it.
                if folderName == "com.jonny.zcdroid" { continue }
                let folder = dataRoot.appending(path: folderName, directoryHint: .isDirectory)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                let plist = NSDictionary(contentsOf: folder.appending(path: "LCContainerInfo.plist", directoryHint: .notDirectory))
                let owner = plist?["appIdentifier"] as? String
                // Whose folder this is: the plist's
                // owner first, the folder name second
                // (a folder the container loader made
                // before any plist landed).
                let package: String?
                if let owner, apkShells[owner] != nil {
                    package = owner
                } else if apkShells[folderName] != nil {
                    package = folderName
                } else if let owner, !installedBIDs.contains(owner),
                          fm.fileExists(atPath: androidDataDir(package: owner, isShared: isShared).path) {
                    package = owner
                } else if !installedBIDs.contains(folderName),
                          fm.fileExists(atPath: androidDataDir(package: folderName, isShared: isShared).path) {
                    package = folderName
                } else {
                    package = nil
                }
                guard let package else {
                    // No Android claim on it: only a
                    // wholly empty folder no installed
                    // app owns is litter; anything with
                    // contents or an owner stays.
                    let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? ["?"]
                    if names.isEmpty, owner == nil, !installedBIDs.contains(folderName) {
                        if (try? fm.removeItem(at: folder)) != nil {
                            removed += 1
                            LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: removed empty folder \(folderName)")
                        } else {
                            kept += 1
                        }
                    }
                    continue
                }
                guard !package.contains("/"), package != ".", package != ".." else { continue }
                // Real files first: anything past the
                // container's own plist migrates home
                // before the folder goes.
                let realStats = legacyContainerStats(folder)
                if let realStats, !realStats.isEmpty {
                    let home = androidDataDir(package: package, isShared: isShared)
                        .appending(path: "legacy-container", directoryHint: .isDirectory)
                    guard mergeCopyDirectory(from: folder, to: home) else {
                        kept += 1
                        LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: migration failed \(package) (\(folderName)); keeping folder")
                        continue
                    }
                    try? fm.removeItem(at: home.appending(path: "LCContainerInfo.plist", directoryHint: .notDirectory))
                    let homeStats = legacyContainerStats(home)
                    guard let homeStats, homeStats.files >= realStats.files, homeStats.bytes >= realStats.bytes else {
                        kept += 1
                        LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: migration verify failed \(package) (\(folderName)); keeping folder")
                        continue
                    }
                    LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: migrated \(package) (\(folderName)) \(realStats.files) files, \(realStats.bytes) bytes -> Android/data/\(package)/legacy-container")
                }
                do {
                    try fm.removeItem(at: folder)
                } catch {
                    kept += 1
                    LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: remove failed \(package) (\(folderName)): \(error.localizedDescription); keeping folder")
                    continue
                }
                removed += 1
                removedNames.append(folderName)
                LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: removed \(package) container \(folderName)")
                // The registration goes with the
                // folder, or the container loader
                // recreates the folder on next access.
                // Written through containerInfo
                // directly: the containers getter
                // would rebuild the folder it names.
                if let shell = apkShells[package], let appInfo = LCAppInfo(bundlePath: shell.path) {
                    if var info = appInfo.containerInfo as? [[String: Any]] {
                        info.removeAll { ($0["folderName"] as? String) == folderName }
                        appInfo.containerInfo = info
                    }
                    if appInfo.dataUUID == folderName {
                        appInfo.dataUUID = nil
                    }
                }
                LCUtils.removeAppKeychain(dataUUID: folderName)
            }
        }
        if !removedNames.isEmpty {
            DispatchQueue.main.async {
                DataManager.shared.model.appDataFolderNames.removeAll { removedNames.contains($0) }
            }
        }
        if removed > 0 || kept > 0 {
            LCUtils.zcLog("[ZC] zcdroid legacy container cleanup: \(removed) removed, \(kept) kept (retry next launch)")
        }
    }

    /// A legacy container folder's real contents
    /// (2.0.0.65): file count and bytes past the
    /// container's own LCContainerInfo.plist —
    /// empty scaffolding folders count for nothing.
    private static func legacyContainerStats(_ url: URL) -> AndroidDataStats? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        var stats = AndroidDataStats(files: 0, bytes: 0, newest: .distantPast)
        guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else {
            return nil
        }
        for case let file as URL in walk {
            if file.lastPathComponent == "LCContainerInfo.plist",
               file.deletingLastPathComponent().path == url.path {
                continue
            }
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { continue }
            stats.files += 1
            stats.bytes += Int64(values.fileSize ?? 0)
            if let modified = values.contentModificationDate, modified > stats.newest {
                stats.newest = modified
            }
        }
        return stats
    }

    /// The core guest's container root for the
    /// mirror sync: the container holding
    /// Documents/ZCModules/ZCDroid.
    private static func coreContainer(isShared: Bool) -> URL? {
        let apps = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: apps.path) else { return nil }
        for name in names {
            let candidate = apps.appending(path: name, directoryHint: .isDirectory)
            let marker = candidate.appending(path: "Documents/ZCModules/ZCDroid/launch.json", directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: marker.path) {
                return candidate
            }
        }
        return nil
    }

    /// Removes the unreachable staged copies the
    /// first 2.0.0.57 layout left under
    /// Android/data/<package> (base.apk, icon.png),
    /// but only once the core has confirmed a
    /// launch: thirty seconds after staging, with
    /// no death marker written, the launch took.
    /// Until then the copies stay, so a failed
    /// launch loses nothing (2.0.0.57).
    private static func scheduleStaleStagingCleanup(package: String, mirrorData: URL) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
            guard ZCDroidCoreManager.shared.deathMarkerText() == nil else {
                LCUtils.zcLog("[ZC] zcdroid stale staging kept for \(package): launch unconfirmed")
                return
            }
            let fm = FileManager.default
            for name in ["base.apk", "icon.png"] {
                try? fm.removeItem(at: mirrorData.appending(path: name, directoryHint: .notDirectory))
            }
            LCUtils.zcLog("[ZC] zcdroid stale staging cleaned for \(package) after confirmed launch")
        }
    }

    private static func stageForZCDroid(_ app: LCAppModel, apkFile: URL, documents: URL, container: LCContainer, coreVersion: String?) -> Bool {
        guard let package = app.appInfo.apkPackage else {
            return false
        }
        let fm = FileManager.default
        // The shell move (2.0.0.57): an Android app still
        // sitting in Applications moves to Android/Apps
        // on this, its own open — the launch batch
        // (2.0.0.61) normally moves it first, and this
        // path then just adopts the new home. After
        // the move the shell's own
        // base.apk is what the core opens; no staging
        // copy is made.
        let shellInAndroid = migrateShellIfNeeded(app, package: package, isShared: container.isShared, coreVersion: coreVersion)
        let apkFile = app.appInfo.apkFileURL ?? apkFile
        if shellInAndroid {
            return stageFromAndroidShell(app, package: package, apkFile: apkFile, documents: documents, container: container, coreVersion: coreVersion)
        }
        let zcdroidDir = documents
            .appending(path: "ZCModules", directoryHint: .isDirectory)
            .appending(path: "ZCDroid", directoryHint: .isDirectory)
        let appDir = zcdroidDir
            .appending(path: "Apps", directoryHint: .isDirectory)
            .appending(path: package, directoryHint: .isDirectory)
        // One font-size store (2.0.0.50): adopt a
        // core-written value before staging ours.
        adoptCoreFontScale(in: zcdroidDir)
        // Pre-.25 staging sat in ZCDroidApps/<package>; move
        // it (data included) rather than staging afresh.
        let legacyAppDir = documents
            .appending(path: "ZCDroidApps", directoryHint: .isDirectory)
            .appending(path: package, directoryHint: .isDirectory)
        if fm.fileExists(atPath: legacyAppDir.path), !fm.fileExists(atPath: appDir.path) {
            try? fm.createDirectory(at: appDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: legacyAppDir, to: appDir)
            LCUtils.zcLog("[ZC] zcdroid staged data migrated \(package) -> ZCModules/ZCDroid/Apps")
        }
        // The Android/data layout (2.0.0.57): APK, icon
        // and data together under Android/data/<package>,
        // migrated lazily right here on the app's own
        // open — never at zContainer startup, where the
        // .52 container migration deadlocked the launch.
        // Needs core 1.0.40's settings page to see it; an
        // older core keeps the old layout whole.
        let layout = resolveZCDroidLayout(package: package, appDir: appDir, isShared: container.isShared, coreVersion: coreVersion)
        let destination = layout.stageDir.appending(path: "base.apk", directoryHint: .notDirectory)
        do {
            try fm.createDirectory(at: layout.dataDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: layout.stageDir, withIntermediateDirectories: true)
            // Size alone can't tell an updated APK from
            // the staged one (2.0.0.26): the stamp pairs
            // size with modification time, and staging
            // carries the source's time over, so an
            // update of the same size still re-stages.
            let sourceStamp = fileStamp(of: apkFile)
            if fileStamp(of: destination) != sourceStamp {
                try? fm.removeItem(at: destination)
                do {
                    try fm.linkItem(at: apkFile, to: destination)
                } catch {
                    try fm.copyItem(at: apkFile, to: destination)
                    if let modified = sourceStamp?.modified {
                        try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
                    }
                }
                LCUtils.zcLog("[ZC] zcdroid staged \(package) size=\(sourceStamp?.size ?? -1)")
            }
            // Verify the staging landed whole (2.0.0.69), as the
            // Android-shell path does: never write a launch.json
            // naming a base.apk that is not there.
            if fileStamp(of: destination)?.size != sourceStamp?.size {
                try? fm.removeItem(at: destination)
                try fm.copyItem(at: apkFile, to: destination)
                if let modified = sourceStamp?.modified {
                    try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: destination.path)
                }
                LCUtils.zcLog("[ZC] zcdroid staging re-copied \(package) after verify mismatch")
            }
            guard let landed = fileStamp(of: destination), landed.size > 0, landed.size == sourceStamp?.size else {
                LCUtils.zcLog("[ZC] zcdroid staging verify failed \(package): staged size=\(fileStamp(of: destination)?.size ?? -1) source size=\(sourceStamp?.size ?? -1)")
                throw "staging verify failed"
            }
            // The app's own icon rides beside base.apk
            // (2.0.0.27), so the core's loading screen
            // shows the app being opened, not a generic
            // mark. The staged copy is the desktop's
            // normalized icon file itself, byte for byte
            // (2.0.0.44): the dock and the loading screen
            // read it, and the desktop reads the bundle
            // file, so the two can only differ if the
            // copy goes stale. Freshness is the bundle
            // icon's own stamp — a re-normalized icon
            // (2.0.0.35) rewrites the bundle file without
            // touching the APK, and the old check, keyed
            // to the APK's stamp, kept the pre-normalized
            // icon in the dock. The copy carries the
            // bundle file's time over, so equal stamps
            // mean the same icon.
            let iconDestination = layout.stageDir.appending(path: "icon.png", directoryHint: .notDirectory)
            let bundleIcon = app.appInfo.bundlePath().map {
                URL(filePath: $0).appending(path: "LCAppHomeScreenIconLight.png", directoryHint: .notDirectory)
            }
            let bundleIconStamp = bundleIcon.flatMap { fileStamp(of: $0) }
            if fileStamp(of: iconDestination) != bundleIconStamp {
                let png = bundleIcon.flatMap { try? Data(contentsOf: $0) }
                    ?? app.appInfo.homeScreenIconIsDarkIcon(false)?.pngData()
                if let png {
                    try? png.write(to: iconDestination, options: .atomic)
                    if let modified = bundleIconStamp?.modified {
                        try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: iconDestination.path)
                    }
                }
            }
            var launch: [String: Any] = [
                "package": package,
                // Absolute paths under Android/data since
                // 2.0.0.57 (the core has taken absolute
                // paths as-is since 1.0.0); the old
                // relative values are written only when
                // the layout fell back to the core
                // container.
                "apkFiles": [layout.apkLaunchValue],
                "dataDir": layout.dataLaunchValue,
                "displayName": app.displayName,
                // Edge-swipe back is gone everywhere
                // (Jonny, 2026-12-20): launch.json always
                // says false so an old core that still
                // reads the field (1.0.7, absent means on)
                // keeps it off too.
                "edgeBack": false,
                // Font size (2.0.0.47): the core scales
                // Android text by this at APK launch.
                // Manual option wins; the default follows
                // iOS Dynamic Type.
                "fontScale": Self.effectiveFontScale(),
            ]
            if fm.fileExists(atPath: iconDestination.path) {
                launch["iconPath"] = layout.iconLaunchValue
            }
            let data = try JSONSerialization.data(withJSONObject: launch, options: [.sortedKeys])
            try data.write(
                to: zcdroidDir.appending(path: "launch.json", directoryHint: .notDirectory),
                options: .atomic
            )
            noteStagedFontScale(Self.effectiveFontScale())
            // The switch's instant (2.0.0.47): the nav
            // bar drops the previous app's immersive
            // colors now, before the core switches,
            // instead of a poll later.
            NotificationCenter.default.post(
                name: Notification.Name("ZCDroidLaunchPackageDidChange"), object: nil,
                userInfo: ["package": package]
            )
            return true
        } catch {
            LCUtils.zcLog("[ZC] zcdroid staging failed for \(package): \(error.localizedDescription)")
            return false
        }
    }

    /// The Android data root beside Data/Application
    /// (2.0.0.57): Android/data, under the same document
    /// root the core container lives in, so a shared core
    /// keeps its Android data in the shared tree too.
    static func androidDataRoot(isShared: Bool) -> URL {
        isShared ? LCPath.lcGroupAndroidDataPath : LCPath.androidDataPath
    }

    /// One package's Android data folder (2.0.0.57):
    /// Android/data/<package>. The package names the
    /// folder directly — it is the app's data root, the
    /// folder the old layout kept at Apps/<package>/data.
    static func androidDataDir(package: String, isShared: Bool) -> URL {
        androidDataRoot(isShared: isShared).appending(path: package, directoryHint: .isDirectory)
    }

    /// Whether a directory holds nothing (2.0.0.57): the
    /// migration's both-folders-exist tiebreak. A folder
    /// that cannot be listed counts as holding something —
    /// never treat unreadable data as empty.
    private static func directoryIsEmpty(_ url: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else {
            return false
        }
        return names.isEmpty
    }

    /// Where one APK app's files live for this launch
    /// (2.0.0.57): the shell under Android/Apps, the
    /// data under Android/data/<package> — Android
    /// files no longer sit inside the core guest's
    /// container or among the iOS guests.
    /// The pre-.57 staging (ZCModules/ZCDroid/Apps/
    /// <package> in the core container) migrates here
    /// on the app's own open.
    ///
    /// The migration is deliberately boring: old and
    /// new sit on the same volume, so the data move is
    /// a rename — atomic, instant, nothing to
    /// half-finish; base.apk and icon.png simply
    /// re-stage from their sources at the new home.
    /// It runs only here, inside one app's staging,
    /// never at startup (the .52 startup migration is
    /// the cautionary tale), and any failure falls
    /// back to the old layout for this launch and
    /// retries on the next open: data is never
    /// deleted, never stranded. A fresh app starts
    /// directly in Android/data. The layout needs
    /// core 1.0.40's settings page to see it; an older
    /// core keeps the old layout whole.
    struct ZCDroidLayout {
        var stageDir: URL
        var dataDir: URL
        var apkLaunchValue: String
        var dataLaunchValue: String
        var iconLaunchValue: String
    }

    private static func resolveZCDroidLayout(package: String, appDir: URL, isShared: Bool, coreVersion: String?) -> ZCDroidLayout {
        let oldData = appDir.appending(path: "data", directoryHint: .isDirectory)
        let reachableLayout = ZCDroidLayout(
            stageDir: appDir,
            dataDir: oldData,
            apkLaunchValue: "ZCModules/ZCDroid/Apps/\(package)/base.apk",
            dataLaunchValue: "ZCModules/ZCDroid/Apps/\(package)/data",
            iconLaunchValue: "ZCModules/ZCDroid/Apps/\(package)/icon.png"
        )
        // The package names a folder under Android/data;
        // anything that is not a plain folder name keeps
        // the old layout rather than escaping it.
        guard !package.isEmpty, package != ".", package != "..", !package.contains("/") else {
            LCUtils.zcLog("[ZC] zcdroid layout: package \(package) cannot name an Android/data folder; keeping old layout")
            return reachableLayout
        }
        // The launch files always live in the core
        // container's staging (2.0.0.57 emergency
        // fix): the core guest's sandbox cannot reach
        // the host's Documents/Android, so naming
        // those paths in launch.json failed every
        // launch at the core's file check. The
        // Android/Apps + Android/data organization
        // is the host's; the data mirror syncs with
        // the live staging folder. The new
        // organization needs core 1.0.40's settings
        // page; an older core keeps the old
        // organization, and a shell already migrated
        // still opens through the reachable staging.
        guard let coreVersion, ZCDroidCoreManager.compareVersions(coreVersion, "1.0.40") >= 0 else {
            LCUtils.zcLog("[ZC] zcdroid layout: core \(coreVersion ?? "?") predates the Android organization; reachable staging for \(package)")
            return reachableLayout
        }
        let mirrorData = androidDataDir(package: package, isShared: isShared)
        if !reconcileAndroidData(package: package, liveData: oldData, mirrorData: mirrorData) {
            LCUtils.zcLog("[ZC] zcdroid data reconcile failed \(package); launching on staging data")
        }
        scheduleStaleStagingCleanup(package: package, mirrorData: mirrorData)
        return reachableLayout
    }

    private static func retireOldStaging(appDir: URL, package: String) {
        let fm = FileManager.default
        for name in ["base.apk", "icon.png"] {
            try? fm.removeItem(at: appDir.appending(path: name, directoryHint: .notDirectory))
        }
        if directoryIsEmpty(appDir) {
            try? fm.removeItem(at: appDir)
        }
        LCUtils.zcLog("[ZC] zcdroid layout: old staging retired for \(package)")
    }

    /// The fontScale launch.json carries (2.0.0.47): the
    /// ZCDroid settings option — a manual step wins; the
    /// default, "system", follows iOS Dynamic Type.
    /// launch.json is the one shared store (2.0.0.50):
    /// the core's settings page writes its font size
    /// back into the same file, and staging adopts a
    /// value the host didn't write, so the two entries
    /// can never disagree — the host picker then shows
    /// the core's choice.
    static func effectiveFontScale() -> Double {
        let option = LCUtils.appGroupUserDefault.string(forKey: "ZCDroidFontScaleOption") ?? "system"
        switch option {
        case "small": return 0.85
        case "standard": return 1.0
        case "large": return 1.15
        case "xlarge": return 1.3
        default:
            switch UIApplication.shared.preferredContentSizeCategory {
            case .extraSmall: return 0.85
            case .small: return 0.9
            case .medium: return 0.95
            case .large: return 1.0
            case .extraLarge: return 1.12
            case .extraExtraLarge: return 1.24
            case .extraExtraExtraLarge: return 1.36
            case .accessibilityMedium: return 1.5
            case .accessibilityLarge: return 1.65
            case .accessibilityExtraLarge: return 1.8
            case .accessibilityExtraExtraLarge: return 2.0
            case .accessibilityExtraExtraExtraLarge: return 2.2
            default: return 1.0
            }
        }
    }

    /// The fontScale the host last staged, so a
    /// different value found in launch.json is known
    /// to be the core's write-back (2.0.0.50).
    private static let lastStagedFontScaleKey = "ZCDroidLastStagedFontScale"

    /// Adopts a core-written fontScale from the
    /// launch.json in `zcdroidDir` (2.0.0.50): when
    /// the file's value differs from what the host
    /// last staged, the core's settings page wrote
    /// it, and the host option takes the nearest
    /// step — one store, two entries, no fight.
    static func adoptCoreFontScale(in zcdroidDir: URL) {        let url = zcdroidDir.appending(path: "launch.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: url),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let scale = (json["fontScale"] as? NSNumber)?.doubleValue else {
            return
        }
        let defaults = LCUtils.appGroupUserDefault
        guard defaults.object(forKey: lastStagedFontScaleKey) != nil else {
            // Nothing staged yet this install: the
            // file's value is the core's, adopt it.
            adoptFontScale(scale)
            return
        }
        let lastStaged = defaults.double(forKey: lastStagedFontScaleKey)
        if abs(scale - lastStaged) > 0.01 {
            adoptFontScale(scale)
        }
    }

    private static func adoptFontScale(_ scale: Double) {
        let steps: [(String, Double)] = [
            ("small", 0.85), ("standard", 1.0), ("large", 1.15), ("xlarge", 1.3),
        ]
        let nearest = steps.min { abs($0.1 - scale) < abs($1.1 - scale) } ?? ("standard", 1.0)
        LCUtils.appGroupUserDefault.set(nearest.0, forKey: "ZCDroidFontScaleOption")
        LCUtils.zcLog("[ZC] zcdroid fontScale adopted from core: \(scale) -> \(nearest.0)")
    }

    /// Records the fontScale staging is about to
    /// write (2.0.0.50), so the next adoption check
    /// can tell the host's value from the core's.
    static func noteStagedFontScale(_ scale: Double) {
        LCUtils.appGroupUserDefault.set(scale, forKey: lastStagedFontScaleKey)
    }

    /// A file's size and modification time, the pair the
    /// staging freshness checks compare (2.0.0.26).
    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date
    }

    private static func fileStamp(of url: URL) -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int,
              let modified = attributes[.modificationDate] as? Date else {
            return nil
        }
        return FileStamp(size: size, modified: modified)
    }

    /// The link an APK app opens the ZCDroid core with.
    static func zcdroidLaunchURLString(for app: LCAppModel) -> String? {
        guard let package = app.appInfo.apkPackage else {
            return nil
        }
        let encoded = package.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? package
        return "zcdroid://run?package=\(encoded)"
    }

    /// Points Husk's JIT method at its built-in StikJIT when
    /// zContainer's own built-in JIT will attach: Husk then
    /// never opens external StikDebug, and zContainer's
    /// pre-attach (CS_DEBUGGED set before Husk's main) is
    /// what its ready check accepts. Husk's own helper
    /// cannot run inside a container (it gates on
    /// LC_HOME_PATH), so the method only steers Husk away
    /// from the StikDebug hand-off; the attach is ours.
    /// A method the person chose beyond automatic/StikDebug
    /// is left alone.
    static func seedHuskJITMethod(for husk: LCAppModel) {
        guard let container = container(of: husk) else {
            return
        }
        let preferences = container.containerURL
            .appending(path: "Library/Preferences", directoryHint: .isDirectory)
            .appending(path: "\(husk.bundleIdentifier).plist", directoryHint: .notDirectory)
        let fm = FileManager.default
        var defaults = (NSDictionary(contentsOf: preferences) as? [String: Any]) ?? [:]
        let current = defaults["husk.jitMethod"] as? String
        guard current == nil || current == "automatic" || current == "stikDebug" else {
            return
        }
        defaults["husk.jitMethod"] = "builtIn"
        do {
            try fm.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: defaults, format: .binary, options: 0)
            try data.write(to: preferences, options: .atomic)
            LCUtils.zcLog("[ZC] APK husk JIT method seeded builtIn (was \(current ?? "unset"))")
        } catch {
            LCUtils.zcLog("[ZC] APK husk JIT method seed failed: \(error.localizedDescription)")
        }
    }

    /// Whether uninstalling this APK app would leave a Husk
    /// entry behind because it holds the person's own splits
    /// or expansion files. The removal question says so.
    static func huskEntryHasUserData(for app: LCAppModel, in sharedModel: SharedModel) -> Bool {
        guard app.appInfo.apkRuntime == .husk, let package = app.appInfo.apkPackage,
              let husk = huskApp(in: sharedModel), let container = container(of: husk) else {
            return false
        }
        let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
        return huskFolders(for: package, documents: documents).contains { huskFolderHasUserData($0) }
    }

    /// Takes an uninstalled APK app out of its runtime's
    /// library: the Husk folders zContainer created for the
    /// package go; a folder holding the person's own splits
    /// or expansion files stays whole, as Husk's entry, and
    /// the Andarium Documents copy goes too.
    static func removeRuntimeEntry(for app: LCAppModel, in sharedModel: SharedModel) {
        let fm = FileManager.default
        if let husk = huskApp(in: sharedModel), let package = app.appInfo.apkPackage,
           let container = container(of: husk) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            for folder in huskFolders(for: package, documents: documents) {
                if huskFolderHasUserData(folder) {
                    LCUtils.zcLog("[ZC] APK husk sync \(package): uninstall kept folder \(folder.lastPathComponent) (holds user data)")
                } else {
                    try? fm.removeItem(at: folder)
                    LCUtils.zcLog("[ZC] APK husk sync \(package): uninstall removed folder \(folder.lastPathComponent)")
                }
            }
        }
        if let andarium = andariumApp(in: sharedModel), let apkFile = app.appInfo.apkFileURL,
           let container = container(of: andarium) {
            let staged = container.containerURL
                .appending(path: "Documents", directoryHint: .isDirectory)
                .appending(path: apkFile.lastPathComponent, directoryHint: .notDirectory)
            if fm.fileExists(atPath: staged.path) {
                try? fm.removeItem(at: staged)
                LCUtils.zcLog("[ZC] APK andarium sync \(app.bundleIdentifier): uninstall removed staged copy")
            }
        }
        // The ZCDroid core's staged copy and the app's data
        // go with the app (2.0.0.24; ZCModules layout since
        // 2.0.0.25, legacy folder swept too; the data itself
        // at Android/data/<package> since 2.0.0.57, swept
        // with the staged copy so an uninstall leaves no
        // orphaned Android data behind).
        if let core = ZCDroidCoreManager.guestApp(in: sharedModel), let package = app.appInfo.apkPackage,
           let container = container(of: core) {
            let documents = container.containerURL.appending(path: "Documents", directoryHint: .isDirectory)
            let stagedDirs = [
                documents
                    .appending(path: "ZCModules", directoryHint: .isDirectory)
                    .appending(path: "ZCDroid", directoryHint: .isDirectory)
                    .appending(path: "Apps", directoryHint: .isDirectory)
                    .appending(path: package, directoryHint: .isDirectory),
                documents
                    .appending(path: "ZCDroidApps", directoryHint: .isDirectory)
                    .appending(path: package, directoryHint: .isDirectory),
                androidDataDir(package: package, isShared: container.isShared),
            ]
            for staged in stagedDirs where fm.fileExists(atPath: staged.path) {
                try? fm.removeItem(at: staged)
                LCUtils.zcLog("[ZC] zcdroid sync \(package): uninstall removed staged app and data")
            }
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

    /// The Husk guest's data container, for the registry sync.
    static func huskContainer(of app: LCAppModel) -> LCContainer? {
        container(of: app)
    }

    /// The runtime guest's data container, made when it has none
    /// yet (it was installed but never opened). The ZCDroid
    /// core manager and the APK settings page read the core's
    /// container through here too.
    static func container(of app: LCAppModel) -> LCContainer? {
        if let selected = app.uiSelectedContainer {
            return selected
        }
        if let first = app.uiContainers.first {
            return first
        }
        let folderName = ContainerNaming.uniqueFolderName(bundleIdentifier: app.bundleIdentifier, isShared: app.uiIsShared)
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
    /// Stops the running ZCDroid core guest before another
    /// APK opens (2.0.0.35): the core runs one app at a
    /// time, so the switch is serialized — close the core
    /// window (a manual termination, which the death
    /// relaunch leaves alone), wait for the dock and the
    /// native-window registry to drop it, then let the
    /// caller stage and launch the new app into a fresh
    /// guest. Reopening the same APK leaves the guest
    /// alone; bringing its window forward is the whole
    /// job there.
    private func stopRunningCoreGuest(for runtimeApp: LCAppModel, switchingTo app: LCAppModel) async {
        guard #available(iOS 16.0, *) else { return }
        guard let container = runtimeApp.uiSelectedContainer?.folderName
                ?? runtimeApp.uiContainers.first?.folderName else { return }
        let dock = MultitaskDockManager.shared
        let dockHas = dock.hasWindow(container: container)
        let nativeHas = MultitaskWindowManager.hasWindowRemains(dataUUID: container)
        let registered = MultitaskManager.isUsing(container: container)
        guard dockHas || nativeHas || registered else { return }
        // The record was already moved to the new app;
        // the guest still running is the previous one
        // whenever its window is up and this open is not
        // a plain bring-forward of the same app. The
        // caller sets previousAPKBundleID before moving
        // the record (see openAPKApp).
        let wasSameApp = LCUtils.appGroupUserDefault.string(forKey: "zc.zcdroid.previousAPKBundleID") == app.bundleIdentifier
        if wasSameApp { return }
        LCUtils.zcLog("[ZC] APK switch: stopping core guest for \(app.bundleIdentifier)")
        await stopCoreGuest(container: container)
    }

    /// Closes the core guest's window and waits for it
    /// to be gone (2.0.0.35's switch discipline,
    /// factored out in 2.0.0.47 for the core settings
    /// open, which always switches): launching into a
    /// half-dead guest is what crashed.
    private func stopCoreGuest(container: String) async {
        let dock = MultitaskDockManager.shared
        // Wait for every trace, the self-update
        // relaunch's discipline (2.0.0.51): the dock
        // entry, the window session's remains, and
        // the container registration. A launch that
        // races any of them reconnects the dying
        // guest's scene and hands the JIT attach a
        // dead pid (E96) — the settings open hit
        // exactly that. Session destruction is the
        // slow trace, so give it ten seconds and
        // keep asking while anything remains.
        func remains() async -> Bool {
            await MainActor.run {
                MultitaskManager.isUsing(container: container)
                    || dock.hasWindow(container: container)
                    || MultitaskWindowManager.hasWindowRemains(dataUUID: container)
            }
        }
        for _ in 0..<200 {
            await MainActor.run {
                dock.forceCloseWindow(container: container)
                MultitaskWindowManager.closeAppWindow(dataUUID: container)
            }
            if !(await remains()) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        LCUtils.zcLog("[ZC] APK switch: core guest stopped remains=\(await remains())")
        // The guest is gone: sync the working copy
        // home to Android/data and retire the
        // staging folder (2.0.0.59), so at rest the
        // app's data lives only in Android/data.
        APKRuntimeSupport.syncBackAndRetireAllAndroidData()
    }

    /// Opens the core's Android settings page
    /// (2.0.0.47) from ZCDroid settings: the same
    /// one-at-a-time discipline as an APK switch —
    /// stop the running guest, stage the settings
    /// launch, open the core guest on it. The
    /// last-APK record stays where it was: settings
    /// is not an APK, and a death relaunch belongs to
    /// the last APK opened.
    func openCoreSettings() async -> Bool {
        guard ZCDroidCoreManager.storedEnabled,
              let runtimeApp = ZCDroidCoreManager.realCoreApp(in: sharedModel) else {
            errorMessage = "zc.zcdroid.coreMissing".loc
            return false
        }
        ZCDroidCoreManager.shared.clearDeathMarker()
        if #available(iOS 16.0, *),
           let container = runtimeApp.uiSelectedContainer?.folderName
                ?? runtimeApp.uiContainers.first?.folderName {
            let dock = MultitaskDockManager.shared
            if MultitaskManager.isUsing(container: container)
                || dock.hasWindow(container: container)
                || MultitaskWindowManager.hasWindowRemains(dataUUID: container) {
                LCUtils.zcLog("[ZC] core settings: stopping core guest")
                await stopCoreGuest(container: container)
                // The stop must land before the launch
                // (2.0.0.58): a guest still settling
                // makes runApp bring the old window
                // forward and return, the core then
                // exits cleanly on the switch and
                // nobody relaunches it — the settings
                // page never opens. Wait for every
                // trace to clear, bounded.
                for _ in 0..<100 {
                    let remains = await MainActor.run {
                        MultitaskManager.isUsing(container: container)
                            || dock.hasWindow(container: container)
                            || MultitaskWindowManager.hasWindowRemains(dataUUID: container)
                    }
                    if !remains { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                let stillRemains = await MainActor.run {
                    MultitaskManager.isUsing(container: container)
                        || dock.hasWindow(container: container)
                        || MultitaskWindowManager.hasWindowRemains(dataUUID: container)
                }
                LCUtils.zcLog("[ZC] core settings: guest stopped remains=\(stillRemains)")
            }
        }
        guard APKRuntimeSupport.stageCoreSettings(for: runtimeApp) else {
            errorMessage = "zc.zcdroid.stagingFailed".loc
            return false
        }
        // Open exactly like an APK does (2.0.0.57):
        // the settings page is the core guest, and
        // the core guest only survives its launch
        // with the JIT attach an APK open gets —
        // the .51 no-JIT route let the guest die
        // before its first frame, so the page
        // never opened, while a Settings intent
        // inside a running core (already attached)
        // opened it fine. The zcdroid:// URL rides
        // launchAppUrlScheme into the guest the
        // same way an APK's does, naming the
        // settings package the staged launch.json
        // carries.
        LCUtils.zcLog("[ZC] core settings open direct mode=settings")
        do {
            try await runtimeApp.runApp(
                multitask: nil,
                urlStr: "zcdroid://run?package=\(APKRuntimeSupport.coreSettingsPackage)",
                forceJIT: JITEnablerType.current == .BuiltIn ? true : nil,
                willLaunch: nil
            )
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Opens an APK app through its runtime guest, with the same
    /// zoom hand-off as any app. The caller has already asked
    /// Face ID when the app is locked, and checked the runtime
    /// is installed.
    func openAPKApp(_ app: LCAppModel, willLaunch: (@MainActor () async -> Void)?) async -> Bool {
        // Opening clears the new-app dot (2.0.0.52).
        UnopenedApps.shared.clear(app)
        let runtime = APKRuntimeSupport.resolvedRuntime(for: app, in: sharedModel)
        guard let runtimeApp = APKRuntimeSupport.runtimeApp(for: app, in: sharedModel) else {
            errorMessage = "zc.zcdroid.coreMissing".loc
            return false
        }
        // One APK at a time (2.0.0.35): opening another
        // APK while the core guest runs one must stop the
        // running guest cleanly first and wait for it to
        // be gone — handing the live core a new launch
        // crashed it outright. The last-APK record moves
        // first, so a death-relaunch racing the switch
        // reopens the new app, not the old one.
        if runtime == .zcdroid {
            // A manual open clears the death marker
            // (2.0.0.37): after a fatal crash the marker
            // blocks auto-relaunch, and the person's own
            // tap is the fresh start that lifts it. The
            // auto-relaunch reaches this same open only
            // for non-fatal deaths, whose marker the core
            // rewrites as the new run begins.
            ZCDroidCoreManager.shared.clearDeathMarker()
            let previousAPK = LCUtils.appGroupUserDefault.string(forKey: "zc.zcdroid.lastAPKBundleID")
            LCUtils.appGroupUserDefault.set(previousAPK, forKey: "zc.zcdroid.previousAPKBundleID")
            LCUtils.appGroupUserDefault.set(app.bundleIdentifier, forKey: "zc.zcdroid.lastAPKBundleID")
            LCUtils.appGroupUserDefault.set(Date().timeIntervalSince1970, forKey: "zc.zcdroid.lastAPKOpenedAt")
            await stopRunningCoreGuest(for: runtimeApp, switchingTo: app)
        }
        // A ZCDroid staging failure aborts the open
        // (2.0.0.26): the core reads launch.json, and a
        // stale one would open the previous app.
        if runtime == .zcdroid, !APKRuntimeSupport.stageZCDroidAPK(of: app, for: runtimeApp) {
            errorMessage = "zc.zcdroid.stagingFailed".loc
            return false
        }
        let huskLibraryID = APKRuntimeSupport.stageAPK(of: app, for: runtimeApp, runtime: runtime)
        if runtime == .husk, JITEnablerType.current == .BuiltIn {
            APKRuntimeSupport.seedHuskJITMethod(for: runtimeApp)
        }
        // The last-APK record for the guest-death relaunch
        // (2.0.0.31) is written above, before the switch.
        LCUtils.zcLog("[ZC] APK open \(app.bundleIdentifier) via \(runtime.rawValue)")
        let urlStr: String?
        switch runtime {
        case .zcdroid:
            urlStr = APKRuntimeSupport.zcdroidLaunchURLString(for: app)
        case .husk:
            urlStr = APKRuntimeSupport.launchURLString(for: app, huskLibraryID: huskLibraryID)
        case .andarium:
            urlStr = nil
        }
        do {
            try await runtimeApp.runApp(
                multitask: nil,
                urlStr: urlStr,
                // Built-in JIT: the runtime gets JIT from
                // zContainer itself (the core's pre-attach,
                // Husk's seeded method), so the APK tap runs
                // the app directly instead of jumping to
                // StikDebug.
                forceJIT: JITEnablerType.current == .BuiltIn ? true : nil,
                willLaunch: willLaunch
            )
            // The APK app's own launch record, as a
            // guest's runApp keeps (2.0.0.51): the
            // desktop interface sorts by these.
            app.appInfo.lastLaunched = Date()
            AppLaunchCounts.recordLaunch(homeKey: app.homeKey)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
