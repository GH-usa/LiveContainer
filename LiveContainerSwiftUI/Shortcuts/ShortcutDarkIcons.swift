//
//  ShortcutDarkIcons.swift
//  LiveContainerSwiftUI
//
//  The AltStore, Muse and WeChat shortcuts an earlier
//  build seeded are no longer made (2.0.0.100): a fresh
//  install starts without them, and Restore Home Screen
//  doesn't bring removed ones back. Ones still installed
//  stay as they are, removable like any app; only their
//  carried dark icons are still written back here.
//

import Foundation

enum ShortcutDarkIcons {
    /// Writes the carried dark icons into the shortcut
    /// folders, on every launch (2.0.0.76; once only in
    /// 2.0.0.23). The files replace whatever dark icon
    /// IconServices drew and saved there, which for
    /// Muse's white artwork is the light icon again:
    /// clearing the icon cache deletes the carried files
    /// and the redraw saves that light drawing over the
    /// dark one, so a once-only write left Muse white
    /// in the dock for good. Runs before the apps load,
    /// so no in-memory icon cache holds the old drawing;
    /// Settings calls it again after clearing the icon
    /// cache. A shortcut that isn't installed is skipped,
    /// never made.
    static func refresh() {
        for definition in ShortcutDefinition.all where definition.darkIconResource != nil {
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
        for name in ["LCAppIconDark-v2.png", "LCAppHomeScreenIconDark-v2.png"] {
            try? iconPNG.write(to: folder.appending(path: name, directoryHint: .notDirectory))
        }
    }
}
