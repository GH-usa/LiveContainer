//
//  ContainerBIDMigration.swift
//  LiveContainerSwiftUI
//
//  The launch-time migration that renames UUID
//  container folders to their app's bundle ID
//  (2.0.0.52), one container at a time, checking
//  before and after:
//
//  - Before: the folder's LCContainerInfo.plist must
//    name this app as its owner — a folder whose
//    data belongs to another app is never moved.
//    A folder in use, or one that can't be checked,
//    keeps its UUID name and is retried next launch.
//  - The move is a rename on the same volume, so
//    the data is the same bytes; the container's
//    keychain label follows the folder, and the
//    keychain group in the plist is untouched.
//  - After: the folder must be readable at its new
//    home with the same top-level contents and a
//    plist naming this app. Anything short of that
//    rolls the rename back and keeps the UUID
//    folder.
//
//  Every outcome is written to the host log
//  (Documents/Logs/). A container whose folder
//  stays a UUID still shows the bundle ID name:
//  display and folder are separate, and only the
//  folder needs the checks.
//

import Foundation

enum ContainerBIDMigration {
    /// Runs the migration behind the first frame
    /// (2.0.0.53): one app at a time on a background
    /// queue, inside a per-launch time budget, so a
    /// slow folder or keychain can never freeze the
    /// launch again. Apps that run out of budget —
    /// or are running — keep their UUID folders and
    /// are retried next launch. Each migrated app's
    /// model is refreshed on the main actor so the
    /// desktop and settings read the new names.
    static func runInBackground(models: [LCAppModel]) {
        let work = models.filter { !($0.appInfo is BuiltInSideStoreAppInfo) && !$0.uiIsAPKApp && !$0.uiIsShortcutApp }
        guard !work.isEmpty else {
            return
        }
        Task.detached(priority: .utility) {
            // Let the desktop settle first.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let deadline = Date().addingTimeInterval(45)
            var done = 0
            for model in work {
                if Date() > deadline {
                    log("budget spent after \(done)/\(work.count) apps; the rest retry next launch")
                    return
                }
                let running = await MainActor.run { model.isAppRunning }
                if running {
                    continue
                }
                let changed = migrate(model.appInfo, deadline: deadline)
                done += 1
                if changed {
                    await MainActor.run {
                        guard !model.isAppRunning else {
                            return
                        }
                        let selectedFolder = model.uiSelectedContainer?.folderName
                        model.uiContainers = model.appInfo.containers
                        model.uiDefaultDataFolder = model.appInfo.dataUUID
                        model.uiSelectedContainer = model.uiContainers.first { $0.folderName == model.uiDefaultDataFolder }
                            ?? model.uiContainers.first { $0.folderName == selectedFolder }
                            ?? model.uiContainers.first
                    }
                }
            }
            log("background pass finished (\(done)/\(work.count) apps checked)")
        }
    }

    /// Migrates one app's containers, stopping when
    /// the deadline passes; whatever is left keeps
    /// its UUID name for the next launch. Returns
    /// whether any mapping changed.
    @discardableResult
    static func migrate(_ appInfo: LCAppInfo, deadline: Date = .distantFuture) -> Bool {
        guard !(appInfo is BuiltInSideStoreAppInfo) else {
            return false
        }
        let bundleIdentifier = appInfo.bundleIdentifier() ?? ""
        guard !bundleIdentifier.isEmpty, bundleIdentifier != "Unknown" else {
            return false
        }
        // Materialize the container list the way the
        // getter does (the old dataUUID upgrade), then
        // work on the raw dictionaries so no container
        // object creates folders as a side effect.
        _ = appInfo.containers
        guard var dicts = appInfo.containerInfo as? [[String: Any]], !dicts.isEmpty else {
            return false
        }
        let isShared = appInfo.isShared
        let dataFolder = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        var reserved: Set<String> = []
        var changed = false

        // Persist after every container, not just at
        // the end: if the process dies mid-app, the
        // mappings already saved match the folders
        // already renamed (2.0.0.53).
        func persist() {
            appInfo.containerInfo = dicts
            appInfo.save()
        }

        for index in dicts.indices {
            if Date() > deadline {
                log("\(bundleIdentifier): deadline reached, remaining containers retry next launch")
                break
            }
            let folderName = dicts[index]["folderName"] as? String ?? ""
            let shownName = dicts[index]["name"] as? String ?? folderName
            guard ContainerNaming.isUUIDName(folderName) else {
                reserved.insert(folderName)
                continue
            }
            let shownDisplay = ContainerNaming.isDefaultName(shownName, folderName: folderName) ? nil : shownName
            // Repair a half-finished earlier pass
            // (2.0.0.53): a bundle-ID folder already on
            // disk whose plist names this app, with no
            // mapping pointing at it, is this
            // container's data — adopt it instead of
            // orphaning it behind a fresh empty
            // folder. A stray file at that path that
            // parses as this app's container plist is
            // a misplaced LCContainerInfo.plist: it
            // becomes the folder's plist.
            if let adopted = adoptExistingFolder(bundleIdentifier: bundleIdentifier, dataFolder: dataFolder, mapped: Set(dicts.compactMap { $0["folderName"] as? String }).union(reserved)) {
                reserved.insert(adopted)
                dicts[index]["folderName"] = adopted
                dicts[index]["name"] = shownDisplay ?? adopted
                if appInfo.dataUUID == folderName {
                    appInfo.dataUUID = adopted
                }
                changed = true
                persist()
                log("\(bundleIdentifier) container \(folderName): adopted existing folder \(adopted) from an earlier pass")
                continue
            }
            let target = ContainerNaming.uniqueFolderName(
                bundleIdentifier: bundleIdentifier, isShared: isShared, reserved: reserved
            )
            reserved.insert(target)
            let displayName = ContainerNaming.isDefaultName(shownName, folderName: folderName) ? target : shownName

            // A bookmarked container lives outside the
            // data folder; its folder is the person's
            // pick and stays. Only the display follows.
            if dicts[index]["bookmarkData"] != nil {
                if displayName != shownName {
                    dicts[index]["name"] = displayName
                    changed = true
                }
                log("\(bundleIdentifier) container \(folderName): bookmarked storage, folder kept, display \(displayName)")
                continue
            }

            let source = dataFolder.appending(path: folderName)
            let destination = dataFolder.appending(path: target)
            let fileManager = FileManager.default

            guard fileManager.fileExists(atPath: source.path) else {
                // No folder on disk: nothing to lose.
                // Point the mapping at the BID name;
                // the folder is made when the app runs.
                dicts[index]["folderName"] = target
                dicts[index]["name"] = displayName
                if appInfo.dataUUID == folderName {
                    appInfo.dataUUID = target
                }
                changed = true
                persist()
                log("\(bundleIdentifier) container \(folderName): no folder on disk, mapping renamed to \(target)")
                continue
            }

            // The folder must name this app as its
            // owner before anything moves.
            let plistURL = source.appending(path: "LCContainerInfo.plist")
            let plist = NSDictionary(contentsOf: plistURL) as? [String: Any]
            guard let owner = plist?["appIdentifier"] as? String else {
                if displayName != shownName {
                    dicts[index]["name"] = displayName
                    changed = true
                }
                log("\(bundleIdentifier) container \(folderName): no readable owner plist, folder kept, display \(displayName)")
                continue
            }
            guard owner == bundleIdentifier else {
                if displayName != shownName {
                    dicts[index]["name"] = displayName
                    changed = true
                }
                log("\(bundleIdentifier) container \(folderName): folder belongs to \(owner), not moved, display \(displayName)")
                continue
            }
            if LCSharedUtils.getContainerUsingLCScheme(withFolderName: folderName) != nil {
                log("\(bundleIdentifier) container \(folderName): in use, migration deferred to next launch")
                continue
            }

            let before = topLevelNames(of: source)
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                if displayName != shownName {
                    dicts[index]["name"] = displayName
                    changed = true
                }
                log("\(bundleIdentifier) container \(folderName): move to \(target) failed (\(error.localizedDescription)), folder kept")
                continue
            }

            // The plist's shown name follows; its
            // keychain group and flags stay as read.
            var newPlist = plist ?? [:]
            newPlist["name"] = displayName
            let plistWritten = writePlist(newPlist, to: destination.appending(path: "LCContainerInfo.plist"))

            // After: the data must open at its new
            // home — same top-level contents, plist
            // naming this app.
            let after = topLevelNames(of: destination)
            let verifiedPlist = NSDictionary(contentsOf: destination.appending(path: "LCContainerInfo.plist")) as? [String: Any]
            let verifiedOwner = (verifiedPlist?["appIdentifier"] as? String) ?? ""
            let verifiedContents = before != nil && before == after
            let verified = plistWritten && verifiedContents && verifiedOwner == bundleIdentifier
            guard verified else {
                // Roll back: the UUID folder and its
                // mapping come back exactly as they were.
                try? fileManager.moveItem(at: destination, to: source)
                if var restored = plist {
                    restored["name"] = shownName
                    _ = writePlist(restored, to: plistURL)
                }
                log("\(bundleIdentifier) container \(folderName): verification after move to \(target) failed, rolled back, folder kept")
                continue
            }

            relabelKeychain(from: folderName, to: target)
            dicts[index]["folderName"] = target
            dicts[index]["name"] = displayName
            if appInfo.dataUUID == folderName {
                appInfo.dataUUID = target
            }
            changed = true
            persist()
            log("\(bundleIdentifier) container \(folderName) -> \(target): migrated and verified (\(after?.count ?? 0) top-level entries)")
        }

        if changed {
            persist()
        }
        return changed
    }

    /// A bundle-ID folder from an earlier, interrupted
    /// pass that no mapping points at yet, proven by
    /// its plist naming this app (2.0.0.53). A stray
    /// regular file at that path whose bytes parse
    /// as this app's container plist is repaired in
    /// place: the folder is made and the file becomes
    /// its LCContainerInfo.plist. Anything else at
    /// the path is left alone and logged.
    private static func adoptExistingFolder(bundleIdentifier: String, dataFolder: URL, mapped: Set<String>) -> String? {
        let fileManager = FileManager.default
        let base = ContainerNaming.stem(for: bundleIdentifier)
        for suffix in 1...8 {
            let candidate = suffix == 1 ? base : "\(base)\(suffix)"
            if mapped.contains(candidate) {
                continue
            }
            let url = dataFolder.appending(path: candidate)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                continue
            }
            if isDirectory.boolValue {
                let plist = NSDictionary(contentsOf: url.appending(path: "LCContainerInfo.plist")) as? [String: Any]
                if (plist?["appIdentifier"] as? String) == bundleIdentifier {
                    return candidate
                }
                continue
            }
            // A file where the folder belongs.
            let plist = NSDictionary(contentsOf: url) as? [String: Any]
            guard (plist?["appIdentifier"] as? String) == bundleIdentifier else {
                log("\(bundleIdentifier): stray file at \(candidate) is not a container plist, left in place")
                continue
            }
            do {
                let staging = dataFolder.appending(path: "\(candidate).plist-staging")
                try fileManager.moveItem(at: url, to: staging)
                try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
                try fileManager.moveItem(at: staging, to: url.appending(path: "LCContainerInfo.plist"))
                log("\(bundleIdentifier): repaired misplaced container plist at \(candidate) into its folder")
                return candidate
            } catch {
                log("\(bundleIdentifier): repairing misplaced plist at \(candidate) failed (\(error.localizedDescription))")
                return nil
            }
        }
        return nil
    }

    /// The names directly inside a folder, sorted, or
    /// nil when it can't be read.
    private static func topLevelNames(of folder: URL) -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return nil
        }
        return names.sorted()
    }

    private static func writePlist(_ plist: [String: Any], to url: URL) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0) else {
            return false
        }
        return (try? data.write(to: url)) != nil
    }

    /// Keychain items carry the container's folder
    /// name as their label (alis), which is how a
    /// deleted container's items are found. The label
    /// follows the folder so cleanup keeps working;
    /// the items themselves sit in the container's
    /// keychain group, which does not change.
    private static func relabelKeychain(from oldLabel: String, to newLabel: String) {
        for secClass in [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity] {
            let query: [String: Any] = [
                kSecClass as String: secClass,
                "alis": oldLabel,
            ]
            let update: [String: Any] = ["alis": newLabel]
            let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                log("keychain relabel \(oldLabel) -> \(newLabel) class \(secClass): status \(status)")
            }
        }
    }

    private static func log(_ message: String) {
        LCUtils.zcLog("[ZC] container migration: \(message)")
    }
}
