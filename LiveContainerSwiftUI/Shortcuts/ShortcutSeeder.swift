//
//  ShortcutSeeder.swift
//  LiveContainerSwiftUI
//
//  The built-in shortcuts arrive with zContainer: on the first
//  launch that finds no seeding mark, their folders are made
//  in the Applications folder, so they stand on the Home
//  Screen like installed apps and can be removed like them.
//  The mark stays once set, so a removed shortcut stays gone
//  across updates; only a fresh install, whose defaults are
//  new, seeds them again.
//

import Foundation

enum ShortcutSeeder {
    /// Whether this launch seeded the shortcuts, which the
    /// Home Screen reads to put them in the dock of a layout
    /// saved before they existed.
    private(set) static var seededThisLaunch = false

    /// The defaults key that says the shortcuts were seeded.
    private static let seededKey = "zc.shortcutsSeeded.v1"

    /// Makes the shortcuts' folders when they were never
    /// seeded. Runs before the apps are loaded, so the Home
    /// Screen finds them installed.
    static func seedIfNeeded() {
        refreshDarkIconsIfNeeded()
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: seededKey) else {
            return
        }
        var seeded = false
        for definition in ShortcutDefinition.dockOrder {
            seeded = seed(definition) || seeded
        }
        // The mark is set even when a folder couldn't be made:
        // a shortcut that failed to arrive must not retry on
        // every launch, and one the person removed in the
        // meantime stays removed.
        defaults.set(true, forKey: seededKey)
        seededThisLaunch = seeded
        LCUtils.zcLog("[ZC] shortcuts seeded=\(seeded)")
    }

    /// Makes the shortcuts that are missing again, for
    /// Settings > General > Restore (2.0.0.26): the ones
    /// the person removed come back, the ones still there
    /// stay. Returns the definitions whose folders were
    /// made, so the caller can put their models back on
    /// the Home Screen.
    static func reseedMissing() -> [ShortcutDefinition] {
        let fm = FileManager.default
        var made: [ShortcutDefinition] = []
        for definition in ShortcutDefinition.dockOrder {
            let folder = LCPath.bundlePath.appending(path: "\(definition.bundleID).app", directoryHint: .isDirectory)
            if fm.fileExists(atPath: folder.path) {
                continue
            }
            if seed(definition) {
                made.append(definition)
            }
        }
        UserDefaults.standard.set(true, forKey: seededKey)
        if !made.isEmpty {
            LCUtils.zcLog("[ZC] shortcuts reseeded=\(made.map { $0.id }.joined(separator: ","))")
        }
        return made
    }

    /// Makes one shortcut's folder, unless it is there already.
    /// Returns whether the folder stands when it returns.
    private static func seed(_ definition: ShortcutDefinition) -> Bool {
        let fm = FileManager.default
        let folder = LCPath.bundlePath.appending(path: "\(definition.bundleID).app", directoryHint: .isDirectory)
        if fm.fileExists(atPath: folder.path) {
            return true
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try writeBundle(definition, to: folder)
            makeContainer(for: definition, in: folder)
            return true
        } catch {
            LCUtils.zcLog("[ZC] shortcut seed failed \(definition.id): \(error.localizedDescription)")
            try? fm.removeItem(at: folder)
            return false
        }
    }

    /// Writes a shortcut's bundle folder: the Info.plist that
    /// names it and carries its icon the way an app's does,
    /// the settings file that marks it a shortcut, and the
    /// icon in the files the icon pipeline reads first. A
    /// shortcut carrying a dark icon (2.0.0.23) gets the
    /// dark files too; without them IconServices draws the
    /// dark variant from the official artwork, as it does
    /// for an app that ships no dark icon of its own.
    private static func writeBundle(_ definition: ShortcutDefinition, to folder: URL) throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": definition.bundleID,
            "CFBundleName": definition.displayName,
            "CFBundleDisplayName": definition.displayName,
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "CFBundleExecutable": "ShortcutApp",
            "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleDevelopmentRegion": "en",
            "MinimumOSVersion": "17.0",
            "UIDeviceFamily": [1, 2],
            "CFBundleIconFile": "AppIcon60x60",
            "CFBundleIcons": [
                "CFBundlePrimaryIcon": [
                    "CFBundleIconFiles": ["AppIcon60x60"],
                ],
            ],
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: folder.appending(path: "Info.plist", directoryHint: .notDirectory))

        let appInfo: [String: Any] = [
            "isShortcutApp": true,
            "shortcutID": definition.id,
            "dontSign": true,
        ]
        let appInfoData = try PropertyListSerialization.data(fromPropertyList: appInfo, format: .xml, options: 0)
        try appInfoData.write(to: folder.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory))

        // A placeholder where the executable would be, so the
        // bundle reads as an app's; nothing ever runs it.
        try Data().write(to: folder.appending(path: "ShortcutApp", directoryHint: .notDirectory))

        guard let iconURL = Bundle.main.url(forResource: definition.iconResource, withExtension: "png"),
              let iconPNG = try? Data(contentsOf: iconURL) else {
            LCUtils.zcLog("[ZC] shortcut icon missing \(definition.iconResource)")
            return
        }
        for name in ["AppIcon60x60@2x.png", "AppIcon60x60@3x.png",
                     "LCAppIconLight.png", "LCAppHomeScreenIconLight.png"] {
            try? iconPNG.write(to: folder.appending(path: name, directoryHint: .notDirectory))
        }
        writeDarkIcon(definition, to: folder)
    }

    /// The defaults key that says the carried dark icons
    /// were written into shortcut folders seeded before
    /// they existed (2.0.0.23).
    private static let darkIconsKey = "zc.shortcutDarkIcons.v1"

    /// Writes the carried dark icons into shortcut folders
    /// seeded before they existed, once. The files replace
    /// whatever dark icon IconServices drew and saved there,
    /// which for Muse's white artwork is the light icon
    /// again. Runs before the apps load, like seeding, so
    /// no in-memory icon cache holds the old drawing.
    private static func refreshDarkIconsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: darkIconsKey) else {
            return
        }
        defaults.set(true, forKey: darkIconsKey)
        for definition in ShortcutDefinition.dockOrder where definition.darkIconResource != nil {
            let folder = LCPath.bundlePath.appending(path: "\(definition.bundleID).app", directoryHint: .isDirectory)
            guard FileManager.default.fileExists(atPath: folder.path) else {
                continue
            }
            writeDarkIcon(definition, to: folder)
            LCUtils.zcLog("[ZC] shortcut dark icon written \(definition.id)")
        }
    }

    /// Writes a shortcut's carried dark icon into its
    /// folder, in the files the icon pipeline reads for
    /// the dark version.
    private static func writeDarkIcon(_ definition: ShortcutDefinition, to folder: URL) {
        guard let resource = definition.darkIconResource,
              let iconURL = Bundle.main.url(forResource: resource, withExtension: "png"),
              let iconPNG = try? Data(contentsOf: iconURL) else {
            return
        }
        for name in ["LCAppIconDark.png", "LCAppHomeScreenIconDark.png"] {
            try? iconPNG.write(to: folder.appending(path: name, directoryHint: .notDirectory))
        }
    }

    /// Makes a shortcut's data container at seeding, so its
    /// settings and removal work before it's ever opened, as
    /// an APK app's does.
    private static func makeContainer(for definition: ShortcutDefinition, in folder: URL) {
        guard let appInfo = LCAppInfo(bundlePath: folder.path) else {
            return
        }
        appInfo.relativeBundlePath = folder.lastPathComponent
        let folderName = ContainerNaming.uniqueFolderName(bundleIdentifier: definition.bundleID, isShared: false)
        let container = LCContainer(folderName: folderName, name: folderName, isShared: false)
        container.makeLCContainerInfoPlist(
            appIdentifier: definition.bundleID,
            keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount)
        )
        try? FileManager.default.createDirectory(
            at: container.containerURL.appending(path: "Documents", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        appInfo.containers = [container]
        appInfo.dataUUID = folderName
    }
}
