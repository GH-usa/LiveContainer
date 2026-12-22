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

    /// Suffixes Files treats as a package, so a data
    /// folder carrying one shows as an app instead
    /// of a folder (2.0.0.80: a bundle ID ending in
    /// ".app" named its container folder exactly
    /// that, and Files showed guest data as a
    /// 1.2 MB app).
    static let packageSuffixes = [".app", ".appex", ".framework", ".bundle", ".ipa", ".tipa"]

    /// Whether a folder name ends in a package
    /// suffix, so Files would show it as a package
    /// rather than a folder.
    static func hasPackageSuffix(_ name: String) -> Bool {
        let lower = name.lowercased()
        return packageSuffixes.contains { lower.hasSuffix($0) }
    }

    /// The folder stem for a bundle ID: its ASCII
    /// characters, as app bundle folders are named,
    /// never empty and never a path step. A bundle
    /// ID ending in a package suffix gains "-data"
    /// (com.example.app -> com.example.app-data),
    /// so the container folder reads as data in
    /// Files, never as an app package.
    static func stem(for bundleIdentifier: String) -> String {
        let cleaned = bundleIdentifier.sanitizeNonACSII()
            .replacingOccurrences(of: "/", with: "-")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "app-data"
        }
        return hasPackageSuffix(cleaned) ? cleaned + "-data" : cleaned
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
