//
//  ZeusGroup+Badges.swift
//  LiveContainerSwiftUI
//

import Foundation

extension ZeusGroup {
    /// Zeus/Badges, where guest apps publish the badge count for
    /// their Home Screen icon, one file per app.
    static func badgesFolder(in root: URL) -> URL {
        zeusFolder(in: root).appending(path: ZeusGroupLayout.badgesFolderName, directoryHint: .isDirectory)
    }

    /// One guest's badge file: what it holds, as written.
    private struct GuestBadge: Decodable {
        var format: Int?
        var bundleIdentifier: String?
        var count: Int?
    }

    /// The badge counts guests asked for, by bundle ID. Nothing in
    /// the group is trusted (see ZeusGroup): a badge file counts
    /// only when it is a regular file within its size limit, named
    /// `<bundleIdentifier>.json`, and the bundle ID inside matches
    /// the name — a guest badges its own icon, never another's.
    /// Counts are clamped to the layout's range; zero clears.
    static func guestBadges() -> [String: Int] {
        guard let root else {
            return [:]
        }
        let folder = badgesFolder(in: root)
        guard itemType(at: folder) == .typeDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return [:]
        }
        var badges: [String: Int] = [:]
        for name in names.sorted().prefix(ZeusGroupLayout.maxBadgeFiles) {
            guard name.hasSuffix("." + ZeusGroupLayout.badgeFileExtension) else {
                continue
            }
            let bundleIdentifier = String(name.dropLast(ZeusGroupLayout.badgeFileExtension.count + 1))
            guard !bundleIdentifier.isEmpty,
                  bundleIdentifier.count <= ZeusGroupLayout.maxBundleIdentifierLength,
                  !bundleIdentifier.contains("/"),
                  !bundleIdentifier.hasPrefix(".") else {
                continue
            }
            let file = folder.appending(path: name, directoryHint: .notDirectory)
            guard let data = try? readZeusFile(at: file, limit: ZeusGroupLayout.maxBadgeSize),
                  let badge = try? JSONDecoder().decode(GuestBadge.self, from: data),
                  badge.bundleIdentifier == bundleIdentifier,
                  let count = badge.count else {
                continue
            }
            let clamped = min(max(count, 0), ZeusGroupLayout.maxBadgeCount)
            if clamped > 0 {
                badges[bundleIdentifier] = clamped
            }
        }
        return badges
    }
}
