//
//  HomeBadgeCenter.swift
//  LiveContainerSwiftUI
//

import Foundation
import Observation

/// The guest badge counts the Home Screen draws, read from the
/// Zeus group's Badges folder (see ZeusGroup.guestBadges for the
/// validation every file passes before its count is trusted).
/// Refreshed at launch, whenever the scene becomes active, and
/// live while the folder changes under a running guest.
@MainActor
@Observable
final class HomeBadgeCenter {
    static let shared = HomeBadgeCenter()

    /// Badge counts by bundle ID; absent means no badge.
    private(set) var badges: [String: Int] = [:]

    private var watchSource: DispatchSourceFileSystemObject?
    private var watchedPath: String?

    func badge(for bundleIdentifier: String) -> Int {
        badges[bundleIdentifier] ?? 0
    }

    /// A folder wears the sum of its apps' badges, as iOS sums a
    /// folder's notifications onto its icon.
    func badge(forFolder folder: HomeFolder?) -> Int {
        guard let folder else { return 0 }
        return folder.items.reduce(0) { sum, item in
            switch item {
            case .app(let key):
                guard let bundleIdentifier = key.split(separator: ":").first else {
                    return sum
                }
                return sum + badge(for: String(bundleIdentifier))
            case .sourcebox:
                // The alias wears the guest's count
                // into the folder sum (2.0.0.114).
                return sum + badge(for: BundledSourceBox.bundleID)
            case .settings, .sidestore, .folder, .widget:
                return sum
            }
        }
    }

    /// Re-reads the Badges folder off the main actor and publishes
    /// what changed. Also (re)arms the folder watch, since the
    /// folder may only appear once a guest first badges itself.
    func refresh() {
        Task.detached(priority: .utility) {
            let fresh = ZeusGroup.guestBadges()
            await MainActor.run {
                if HomeBadgeCenter.shared.badges != fresh {
                    HomeBadgeCenter.shared.badges = fresh
                }
                HomeBadgeCenter.shared.startWatching()
            }
        }
    }

    /// Watches the Badges folder for writes, so a guest updating
    /// its count while the Home Screen is up rebadges at once.
    /// Safe to call repeatedly; re-arms only when the watched
    /// folder changes or was missing.
    func startWatching() {
        guard let root = ZeusGroup.root else { return }
        let folder = ZeusGroup.badgesFolder(in: root)
        guard watchedPath != folder.path else { return }
        watchSource?.cancel()
        watchSource = nil
        watchedPath = nil
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.refresh()
        }
        source.setCancelHandler {
            close(fd)
        }
        watchSource = source
        watchedPath = folder.path
        source.resume()
    }
}
