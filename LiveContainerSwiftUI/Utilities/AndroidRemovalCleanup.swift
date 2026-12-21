//
//  AndroidRemovalCleanup.swift
//  LiveContainer
//
//  The Android line retired in 2.0.0.71. On the first
//  launch of that version the installed Android apps,
//  the ZCDroid core guest and everything they kept are
//  removed. Only paths on the Android list below are
//  ever touched, each one checked against the list
//  before it goes; iOS guests and signing data are
//  never on it. Every step is written to ZCSS.log,
//  a failure is recorded and the rest still runs, and
//  the done mark lands only when nothing failed, so
//  a later launch retries what is left.
//

import Foundation

enum AndroidRemovalCleanup {

    private static let doneKey = "zc.androidRemoval2071.done"
    private static let coreBundleID = "com.jonny.zcdroid"

    static func runIfNeeded() {
        let defaults = LCUtils.appGroupUserDefault
        if defaults.bool(forKey: doneKey) {
            return
        }
        let fm = FileManager.default
        var failures: [String] = []
        var removed = 0

        func log(_ message: String) {
            LCUtils.zcLog("[ZC] android-cleanup \(message)")
        }
        log("start")

        // The only roots a deletion may live under.
        var roots = [LCPath.docPath]
        if LCPath.lcGroupDocPath != LCPath.docPath {
            roots.append(LCPath.lcGroupDocPath)
        }

        func guardedRemove(_ url: URL, why: String) {
            let path = url.standardizedFileURL.path
            guard roots.contains(where: { path.hasPrefix($0.standardizedFileURL.path + "/") }) else {
                log("skip outside roots: \(path)")
                return
            }
            guard fm.fileExists(atPath: path) else {
                return
            }
            do {
                try fm.removeItem(atPath: path)
                removed += 1
                log("removed \(why): \(path)")
            } catch {
                failures.append(path)
                log("FAILED \(why): \(path) \(error.localizedDescription)")
            }
        }

        // 1. Learn which bundles and containers belong to
        //    the Android line before anything is deleted:
        //    APK shells carry isAPKApp in their
        //    LCAppInfo.plist, the core guest is known by
        //    its bundle ID.
        var androidBundleIDs: Set<String> = [coreBundleID]
        var androidContainerFolders: Set<String> = []
        var shellFolders: [URL] = []

        func plist(_ url: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        }

        // APK shells sit under Android/Apps as well as
        // the ordinary bundle folders; both are read
        // here so their containers are known before the
        // Android tree goes.
        var shellRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath]
        for root in roots {
            shellRoots.append(root.appendingPathComponent("Android/Apps"))
        }
        for bundleRoot in shellRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: bundleRoot.path) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let folder = bundleRoot.appendingPathComponent(entry)
                let info = plist(folder.appendingPathComponent("LCAppInfo.plist"))
                let bundleID = info?["bundleIdentifier"] as? String
                    ?? plist(folder.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String
                let isAPK = (info?["isAPKApp"] as? Bool) == true
                guard isAPK || bundleID == coreBundleID else { continue }
                shellFolders.append(folder)
                if let bundleID {
                    androidBundleIDs.insert(bundleID)
                }
                if let dataUUID = info?["LCDataUUID"] as? String {
                    androidContainerFolders.insert(dataUUID)
                }
                if let containers = info?["LCContainers"] as? [[String: Any]] {
                    for container in containers {
                        if let folderName = container["folderName"] as? String {
                            androidContainerFolders.insert(folderName)
                        }
                    }
                }
            }
        }

        // 2. Their data containers, keychain included.
        //    A container also counts when its own
        //    LCContainerInfo.plist names an Android
        //    bundle ID, so a shell already gone cannot
        //    orphan its data.
        for dataRoot in [LCPath.dataPath, LCPath.lcGroupDataPath] {
            guard let entries = try? fm.contentsOfDirectory(atPath: dataRoot.path) else { continue }
            for entry in entries {
                let folder = dataRoot.appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let appIdentifier = plist(folder.appendingPathComponent("LCContainerInfo.plist"))?["appIdentifier"] as? String
                guard androidContainerFolders.contains(entry)
                        || (appIdentifier.map { androidBundleIDs.contains($0) } ?? false) else { continue }
                LCUtils.removeAppKeychain(dataUUID: entry)
                guardedRemove(folder, why: "data container")
            }
        }

        // 3. The shells themselves.
        for folder in shellFolders {
            guardedRemove(folder, why: "android bundle")
        }

        // 4. The Android trees and the core's host side.
        for root in roots {
            guardedRemove(root.appendingPathComponent("Android"), why: "android tree")
            guardedRemove(root.appendingPathComponent("ZCDroidApps"), why: "legacy android tree")
            guardedRemove(root.appendingPathComponent("ZCModules/ZCDroid"), why: "core host side")
            guardedRemove(root.appendingPathComponent("zcdroid-launch.json"), why: "legacy launch file")
            for logName in ["zcdroid.log", "zcdroid-prev.log", "zcdroid-native.log", "zcdroid-native-prev.log"] {
                guardedRemove(root.appendingPathComponent("Logs/\(logName)"), why: "core log")
            }
        }

        // 5. Library folders zContainer pre-imported into
        //    a guest's TranslationLayer, known by the
        //    marker file it wrote beside them. Anything
        //    without the marker is the guest's own.
        for dataRoot in [LCPath.dataPath, LCPath.lcGroupDataPath] {
            guard let entries = try? fm.contentsOfDirectory(atPath: dataRoot.path) else { continue }
            for entry in entries {
                let layer = dataRoot.appendingPathComponent("\(entry)/Documents/TranslationLayer")
                guard let items = try? fm.contentsOfDirectory(atPath: layer.path) else { continue }
                for item in items {
                    let folder = layer.appendingPathComponent(item)
                    if fm.fileExists(atPath: folder.appendingPathComponent("zc-managed.txt").path) {
                        guardedRemove(folder, why: "pre-imported library entry")
                    }
                }
            }
        }

        // 6. The Android line's preferences.
        for store in [LCUtils.appGroupUserDefault, UserDefaults.standard] {
            for key in store.dictionaryRepresentation().keys where key.hasPrefix("zc.zcdroid.") {
                store.removeObject(forKey: key)
                log("removed defaults key: \(key)")
            }
        }

        if failures.isEmpty {
            defaults.set(true, forKey: doneKey)
            log("done removed=\(removed)")
        } else {
            log("incomplete removed=\(removed) failures=\(failures.count), will retry next launch")
        }
    }
}
