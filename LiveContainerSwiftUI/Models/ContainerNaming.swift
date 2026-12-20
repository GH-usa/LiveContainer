//
//  ContainerNaming.swift
//  LiveContainerSwiftUI
//
//  Containers are named for their app's bundle ID
//  (2.0.0.52): the first container of an app is
//  `com.example.app`, the next `com.example.app2`,
//  and so on — the folder on disk and the name shown
//  alike, so a data folder says whose it is. Names a
//  person chose themselves are never overwritten;
//  only the old defaults (a UUID, or "Container N")
//  count as defaults.
//

import Foundation

enum ContainerNaming {
    /// Whether a folder name is a UUID, as containers
    /// were named before 2.0.0.52.
    static func isUUIDName(_ name: String) -> Bool {
        UUID(uuidString: name) != nil
    }

    /// The folder stem for a bundle ID: its ASCII
    /// characters, as app bundle folders are named,
    /// never empty and never a path step.
    static func stem(for bundleIdentifier: String) -> String {
        let cleaned = bundleIdentifier.sanitizeNonACSII()
            .replacingOccurrences(of: "/", with: "-")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "app"
        }
        return cleaned
    }

    /// A folder name for a new container of this app
    /// that nothing in the data folder uses yet: the
    /// bundle ID, then the bundle ID with 2, 3, …
    /// right after it ("com.example.app2", 2.0.0.52).
    /// `reserved` holds names already promised in this
    /// run (a migration assigning several at once).
    static func uniqueFolderName(bundleIdentifier: String, isShared: Bool, reserved: Set<String> = []) -> String {
        let base = stem(for: bundleIdentifier)
        let folder = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        var candidate = base
        var suffix = 1
        while reserved.contains(candidate)
            || FileManager.default.fileExists(atPath: folder.appending(path: candidate).path) {
            suffix += 1
            candidate = "\(base)\(suffix)"
        }
        return candidate
    }

    /// Whether a container's shown name is one of the
    /// old defaults — its UUID folder name, or
    /// "Container N" — rather than a name the person
    /// chose, so migration may replace it with the
    /// bundle ID name.
    static func isDefaultName(_ name: String, folderName: String) -> Bool {
        if name == folderName {
            return true
        }
        for number in 1...32 {
            if name == "zc.home.containerName %lld".localizeWithFormat(number) {
                return true
            }
        }
        return false
    }
}
