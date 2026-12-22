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
    /// Renames only this app's container folders
    /// whose names end in a package suffix (.app
    /// and kin, 2.0.0.80), so Files shows them as
    /// the data folders they are. UUID folders are
    /// untouched here: their automatic rename stays
    /// off (2.0.0.53).
    static func migratePackageSuffixFolders(_ appInfo: LCAppInfo) {
        migrate(appInfo, packageSuffixOnly: true)
    }

    /// Migrates one app's containers. Runs at launch,
    /// before the app's model is made, so nothing
    /// holds the old folder names yet. With
    /// `packageSuffixOnly`, only folders Files would
    /// show as a package are renamed.
    static func migrate(_ appInfo: LCAppInfo, packageSuffixOnly: Bool = false) {
        guard !(appInfo is BuiltInSideStoreAppInfo) else {
            return
        }
        let bundleIdentifier = appInfo.bundleIdentifier() ?? ""
        guard !bundleIdentifier.isEmpty, bundleIdentifier != "Unknown" else {
            return
        }
        // Fast path (2.0.0.80): an app with no
        // package-suffix folder — nearly every app,
        // every launch — returns before anything is
        // materialized, so this costs launch nothing.
        if packageSuffixOnly {
            let rawNames = (appInfo.containerInfo as? [[String: Any]])?
                .compactMap { $0["folderName"] as? String } ?? []
            let names = rawNames.isEmpty ? [appInfo.dataUUID ?? ""] : rawNames
            guard names.contains(where: ContainerNaming.hasPackageSuffix) else {
                return
            }
        }
        // Materialize the container list the way the
        // getter does (the old dataUUID upgrade), then
        // work on the raw dictionaries so no container
        // object creates folders as a side effect.
        _ = appInfo.containers
        guard var dicts = appInfo.containerInfo as? [[String: Any]], !dicts.isEmpty else {
            return
        }
        let isShared = appInfo.isShared
        let dataFolder = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        var reserved: Set<String> = []
        var changed = false

        for index in dicts.indices {
            let folderName = dicts[index]["folderName"] as? String ?? ""
            let shownName = dicts[index]["name"] as? String ?? folderName
            let needsRename = packageSuffixOnly
                ? ContainerNaming.hasPackageSuffix(folderName)
                : ContainerNaming.isUUIDName(folderName)
            guard needsRename else {
                reserved.insert(folderName)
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
            log("\(bundleIdentifier) container \(folderName) -> \(target): migrated and verified (\(after?.count ?? 0) top-level entries)")
        }

        if changed {
            appInfo.containerInfo = dicts
            appInfo.save()
        }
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
