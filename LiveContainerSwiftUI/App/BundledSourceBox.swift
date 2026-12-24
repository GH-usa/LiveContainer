//
//  BundledSourceBox.swift
//  LiveContainerSwiftUI
//
//  SourceBox as a bundled seed IPA (2.0.0.114, J2):
//  the box is no longer compiled into the host. The
//  standalone SourceBox IPA rides in the bundle
//  (Resources/SourceBox/SourceBox.ipa, copied to the
//  bundle root like the box icons) and installs as an
//  ordinary guest — the same guest the box is in
//  LiveContainer, Zeus requests, self-update and all.
//  The desktop keeps its `.sourcebox` layout item as
//  an alias for that guest: the icon's place survives
//  the guest being hidden, uninstalled and reseeded,
//  and reconcile never places the guest beside it.
//
//  First launch with no guest installs the seed
//  silently; a guest already installed is never
//  replaced or overwritten. Before the guest first
//  opens, the built-in box's host data (its state,
//  caches, downloads and `sourcebox.*` defaults)
//  migrates into the guest's container, filling in
//  only what the guest doesn't already have — the
//  GitHub token stays behind in the host keychain,
//  it never migrates. The marker
//  `sourcebox.bundledInstall.v1` records that the
//  seed and the migration both landed: while it is
//  absent every launch retries, and once it is set
//  an uninstalled box stays uninstalled until its
//  icon is tapped, which reseeds it.
//

import Foundation

@MainActor
enum BundledSourceBox {
    /// The box guest's bundle ID, the seed IPA's own.
    nonisolated static let bundleID = "com.jonny.sourcebox"

    /// Host defaults marker: the seed installed and
    /// the host data migrated (2.0.0.114). Absent
    /// means retry on the next launch or icon tap.
    static let markerKey = "sourcebox.bundledInstall.v1"

    /// Why the seed is being ensured: the launch
    /// check, which respects a deliberate uninstall,
    /// or the icon tap, which reseeds after one.
    enum Reason {
        case launch
        case iconTap
    }

    /// The one seed/migration run in flight, so a
    /// tap during the launch seed waits for it
    /// instead of starting a second install.
    private static var inFlight: Task<LCAppModel?, Never>?
    private static var inFlightGeneration = 0

    /// Whether an app is the box guest.
    static func isGuest(_ app: LCAppModel) -> Bool {
        app.bundleIdentifier == bundleID
    }

    /// Whether a Home Screen key names the box
    /// guest (`bundleId:relativeBundlePath`).
    nonisolated static func isGuestKey(_ key: String) -> Bool {
        key.hasPrefix(bundleID + ":")
    }

    /// The installed box guest, hidden or not: the
    /// visible copy when there are several, else the
    /// hidden one. Several copies are the person's
    /// own doing; the alias opens the first and the
    /// seed never adds another.
    static func guest(in sharedModel: SharedModel) -> LCAppModel? {
        let visible = sharedModel.apps.filter(isGuest)
        let hidden = sharedModel.hiddenApps.filter(isGuest)
        if visible.count + hidden.count > 1 {
            LCUtils.zcLog("[ZC] bundled sourcebox: \(visible.count + hidden.count) guest copies, alias opens the first")
        }
        return visible.first ?? hidden.first
    }

    /// Makes sure the box guest exists and the host
    /// data has migrated into it, installing the
    /// seed silently when there is no guest. Returns
    /// the guest to open, or nil when there is none
    /// to open: a deliberate uninstall at launch, a
    /// secondary zContainer, or a seed install that
    /// failed (the marker stays absent, so the next
    /// launch or tap retries).
    static func ensureSeeded(coordinator: AppLaunchCoordinator,
                             reason: Reason) async -> LCAppModel? {
        if let running = inFlight {
            let result = await running.value
            if result != nil || reason == .launch {
                return result
            }
            // The launch check found a deliberate
            // uninstall (or failed); a tap still
            // reseeds, so fall through and run again.
        }
        inFlightGeneration += 1
        let generation = inFlightGeneration
        let task = Task { @MainActor in
            await run(coordinator: coordinator, reason: reason)
        }
        inFlight = task
        let result = await task.value
        if inFlightGeneration == generation {
            inFlight = nil
        }
        return result
    }

    private static func run(coordinator: AppLaunchCoordinator,
                            reason: Reason) async -> LCAppModel? {
        let sharedModel = coordinator.sharedModel
        // Another install may be putting the box (or
        // anything else) in right now; wait for it
        // and re-read the guest list rather than
        // racing it into a silent replace.
        while coordinator.isInstalling {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if let guest = guest(in: sharedModel) {
            await migrateIfNeeded(into: guest)
            return guest
        }
        let defaults = UserDefaults.standard
        if reason == .launch, defaults.bool(forKey: markerKey) {
            // Seeded once and uninstalled since: the
            // alias icon stays, tapping it reseeds.
            LCUtils.zcLog("[ZC] bundled sourcebox: no guest, marker set, launch seed skipped")
            return nil
        }
        guard sharedModel.multiLCStatus != 2 else {
            LCUtils.zcLog("[ZC] bundled sourcebox: secondary zContainer, seed skipped")
            return nil
        }
        guard let ipa = Bundle.main.url(forResource: "SourceBox", withExtension: "ipa")
            ?? Bundle.main.url(forResource: "SourceBox", withExtension: "ipa",
                               subdirectory: "SourceBox") else {
            LCUtils.zcLog("[ZC] bundled sourcebox: seed IPA missing from bundle")
            if reason == .iconTap {
                coordinator.errorMessage = "SourceBox 安装包缺失，请更新 zContainer 后重试"
            }
            return nil
        }
        // A reseed starts the marker over, so a
        // migration that fails after the install is
        // retried by the next launch instead of
        // being stranded behind the old marker.
        defaults.removeObject(forKey: markerKey)
        LCUtils.zcLog("[ZC] bundled sourcebox: seeding guest from bundled IPA reason=\(reason)")
        let outcome: AppInstallOutcome?
        do {
            // The fromZeus policy names the bundle ID
            // the IPA must hold, so a wrong package
            // in the bundle is turned away, and silent
            // skips the replace question — there is
            // no copy to replace; one appearing
            // meanwhile still asks Face ID when it is
            // locked or hidden.
            outcome = try await coordinator.installReceivedIPA(
                at: ipa, isOwnCopy: true,
                policy: .fromZeus(bundleIdentifier: bundleID,
                                  replacesFolder: nil,
                                  silent: true,
                                  terminateRunning: false))
        } catch {
            LCUtils.zcLog("[ZC] bundled sourcebox: seed install failed error=\(error.localizedDescription)")
            if reason == .iconTap {
                coordinator.errorMessage = error.localizedDescription
            }
            return nil
        }
        guard let guest = outcome?.app else {
            LCUtils.zcLog("[ZC] bundled sourcebox: seed install cancelled")
            if reason == .launch {
                coordinator.errorMessage = nil
            }
            return nil
        }
        if reason == .launch {
            // A signing complaint from the silent
            // seed doesn't greet the person at cold
            // start; it is in ZCSS.log, and tapping
            // the icon surfaces what opening says.
            if let message = coordinator.errorMessage {
                LCUtils.zcLog("[ZC] bundled sourcebox: seed install note suppressed at launch: \(message)")
                coordinator.errorMessage = nil
            }
        }
        LCUtils.zcLog("[ZC] bundled sourcebox: guest seeded folder=\(guest.appInfo.relativeBundlePath ?? "-") version=\(guest.version)")
        await migrateIfNeeded(into: guest)
        return guest
    }

    // MARK: Migration

    /// The built-in box's folders under the host's
    /// Application Support, migrated into the
    /// guest's own Application Support.
    private static let migratedFolders = [
        "SourceBoxState", "SourceCache", "Downloads", "IconCache",
    ]

    /// Copies the built-in box's host data into the
    /// guest before it first opens, once: while the
    /// marker is absent. Existing guest files and
    /// defaults always win; nothing is overwritten
    /// and the host copies stay where they are, so
    /// a failure retries whole on the next launch
    /// or tap. The marker is set only when every
    /// folder and the defaults landed.
    private static func migrateIfNeeded(into guest: LCAppModel) async {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: markerKey) else {
            return
        }
        // A guest already running (its window
        // restored ahead of this check) owns its
        // files; merging under it races its own
        // writes, so the migration waits for a
        // launch or tap with the box closed.
        if guest.uiContainers.contains(where: {
            MultitaskManager.isUsing(container: $0.folderName)
        }) {
            LCUtils.zcLog("[ZC] bundled sourcebox: migration deferred, guest running")
            return
        }
        guard let container = ensureContainer(for: guest) else {
            LCUtils.zcLog("[ZC] bundled sourcebox: migration failed, no container")
            return
        }
        let hostSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let guestHome = container.containerURL
        let guestSupport = guestHome
            .appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let guestPreferences = guestHome
            .appending(path: "Library/Preferences/\(bundleID).plist",
                       directoryHint: .notDirectory)
        // The host's box defaults, token-bearing
        // keys and the marker itself left behind:
        // the GitHub token lives in the host
        // keychain and never migrates, and neither
        // does any defaults key naming one.
        let hostDefaults = defaults.dictionaryRepresentation().filter { key, _ in
            key.hasPrefix("sourcebox.")
                && key != markerKey
                && !key.lowercased().contains("token")
        }
        // Serialized here so the detached copy below
        // carries Data, not the defaults' Any values.
        guard let hostDefaultsData = try? PropertyListSerialization.data(
            fromPropertyList: hostDefaults, format: .binary, options: 0) else {
            LCUtils.zcLog("[ZC] bundled sourcebox: migration failed, host defaults unreadable")
            return
        }
        let summary = await Task.detached(priority: .utility) {
            migrateFiles(hostSupport: hostSupport,
                         guestSupport: guestSupport,
                         guestPreferences: guestPreferences,
                         hostDefaultsData: hostDefaultsData)
        }.value
        LCUtils.zcLog("[ZC] bundled sourcebox: migration copied=\(summary.copied) skipped=\(summary.skipped) failed=\(summary.failed) defaultsAdded=\(summary.defaultsAdded) container=\(container.folderName)")
        guard summary.failed == 0 else {
            LCUtils.zcLog("[ZC] bundled sourcebox: migration incomplete, marker left absent for retry")
            return
        }
        defaults.set(true, forKey: markerKey)
    }

    /// The guest's container, created the way its
    /// first launch would create it when the seed
    /// has never opened: without this the migrated
    /// data would sit in a folder the first launch
    /// then steps around for a fresh container.
    private static func ensureContainer(for guest: LCAppModel) -> LCContainer? {
        if guest.uiContainers.isEmpty {
            let name = ContainerNaming.uniqueFolderName(
                bundleIdentifier: guest.appInfo.bundleIdentifier(),
                isShared: guest.uiIsShared)
            let container = LCContainer(folderName: name, name: name,
                                        isShared: guest.uiIsShared)
            guest.uiContainers.append(container)
            guest.uiSelectedContainer = container
            guest.appInfo.containers = guest.uiContainers
            container.makeLCContainerInfoPlist(
                appIdentifier: bundleID,
                keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount))
            guest.appInfo.dataUUID = name
            guest.uiDefaultDataFolder = name
            LCUtils.zcLog("[ZC] bundled sourcebox: container created \(name)")
            return container
        }
        if guest.uiSelectedContainer == nil {
            guest.uiSelectedContainer =
                guest.uiContainers.first { $0.folderName == guest.uiDefaultDataFolder }
                ?? guest.uiContainers.first
        }
        return guest.uiSelectedContainer
    }

    private struct MigrationSummary: Sendable {
        var copied = 0
        var skipped = 0
        var failed = 0
        var defaultsAdded = 0
    }

    /// The file half of the migration, off the main
    /// actor: Downloads can hold whole IPAs, and
    /// copying them must not freeze the desktop.
    private nonisolated static func migrateFiles(
        hostSupport: URL, guestSupport: URL,
        guestPreferences: URL,
        hostDefaultsData: Data
    ) -> MigrationSummary {
        var summary = MigrationSummary()
        let fm = FileManager.default
        for folder in migratedFolders {
            let source = hostSupport.appending(path: folder, directoryHint: .isDirectory)
            guard fm.fileExists(atPath: source.path) else {
                continue
            }
            let destination = guestSupport.appending(path: folder, directoryHint: .isDirectory)
            copyMissing(from: source, to: destination, summary: &summary)
        }
        // Defaults: the guest's own plist wins key
        // by key; a plist that exists but won't read
        // fails the migration rather than being
        // overwritten, so the retry sees it whole.
        do {
            let hostDefaults = try PropertyListSerialization
                .propertyList(from: hostDefaultsData, format: nil)
                as? [String: Any] ?? [:]
            var guestDefaults: [String: Any] = [:]
            if fm.fileExists(atPath: guestPreferences.path) {
                let data = try Data(contentsOf: guestPreferences)
                guard let parsed = try PropertyListSerialization
                    .propertyList(from: data, format: nil) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guestDefaults = parsed
            }
            var added = 0
            for (key, value) in hostDefaults where guestDefaults[key] == nil {
                guestDefaults[key] = value
                added += 1
            }
            if added > 0 {
                try fm.createDirectory(
                    at: guestPreferences.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(
                    fromPropertyList: guestDefaults, format: .binary, options: 0)
                try data.write(to: guestPreferences, options: [.atomic])
            }
            summary.defaultsAdded = added
        } catch {
            summary.failed += 1
        }
        return summary
    }

    /// Copies every file under `source` that
    /// `destination` doesn't already hold. A file
    /// lands through a temporary sibling and a
    /// rename, so a copy cut short never leaves a
    /// partial file the retry would then skip as
    /// already migrated. Symbolic links are not
    /// followed or copied: the box's data holds
    /// none it needs, and one pointing outside its
    /// folder must not pull host files into the
    /// guest.
    private nonisolated static func copyMissing(
        from source: URL, to destination: URL,
        summary: inout MigrationSummary
    ) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            summary.failed += 1
            return
        }
        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []) else {
            summary.failed += 1
            return
        }
        for case let file as URL in enumerator {
            let relative = file.path.dropFirst(source.path.count + 1)
            let target = destination.appending(path: String(relative))
            let values = try? file.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                summary.skipped += 1
                continue
            }
            if values?.isDirectory == true {
                do {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                } catch {
                    summary.failed += 1
                }
                continue
            }
            if fm.fileExists(atPath: target.path) {
                summary.skipped += 1
                continue
            }
            let staging = target.deletingLastPathComponent()
                .appending(path: ".zc-migrate-\(UUID().uuidString)")
            do {
                try fm.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try fm.copyItem(at: file, to: staging)
                if fm.fileExists(atPath: target.path) {
                    // The guest wrote its own meanwhile;
                    // its file wins.
                    try? fm.removeItem(at: staging)
                    summary.skipped += 1
                } else {
                    try fm.moveItem(at: staging, to: target)
                    summary.copied += 1
                }
            } catch {
                try? fm.removeItem(at: staging)
                if fm.fileExists(atPath: target.path) {
                    summary.skipped += 1
                } else {
                    summary.failed += 1
                }
            }
        }
    }
}
