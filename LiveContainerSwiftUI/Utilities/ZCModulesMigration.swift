//
//  ZCModulesMigration.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Moves zContainer's own module data under ZCModules/
/// (2.0.0.25): the StikJIT DDI cache, pairing file and
/// settings, the 汉化词表, host-stored module settings and
/// ZC Droid's staged apps used to sit loose in the
/// Documents root. The move never deletes: a file whose
/// new home is taken keeps its bytes beside it with a
/// .pre-zcmodules suffix, and a legacy folder only goes
/// away once it is empty.
///
/// The translator module reads its table from the legacy
/// Documents/SideStoreTranslator/zh-Hans.json (its own
/// hardcoded path, which zContainer must not break), so
/// that folder becomes a link into ZCModules: the module
/// keeps reading the same bytes, and a table dropped at
/// the legacy path by hand lands in the canonical folder.
enum ZCModulesMigration {
    static func runIfNeeded() {
        let fm = FileManager.default
        let documents = LCPath.docPath
        try? fm.createDirectory(at: LCPath.zcModulesPath, withIntermediateDirectories: true)

        // StikJIT: DDI cache and settings lived in ZCJIT/,
        // the pairing file in StikJIT/.
        moveChildren(
            of: documents.appendingPathComponent("ZCJIT"),
            into: LCPath.stikJITPath
        )
        moveChildren(
            of: documents.appendingPathComponent("StikJIT"),
            into: LCPath.stikJITPath
        )

        // Host-stored module settings.
        moveChildren(
            of: documents.appendingPathComponent("ModuleSettings"),
            into: LCPath.moduleSettingsPath
        )

        // ZC Droid's staged apps live in the core guest's
        // own Documents under the same ZCModules layout;
        // staging migrates them there (APKRuntime), so the
        // host root has nothing of ZCDroid's to move.

        migrateTranslatorTable()
        sweepStaleCaches()
    }

    /// Bounded retention for our modules' caches (2.0.0.25):
    /// StikJIT's per-attach result/progress scratch keeps
    /// only the newest few and nothing older than a day;
    /// stray temp/partial files under our module folders go
    /// after a day. Settings, the translator table and its
    /// backup, the DDI cache and Logs are never swept.
    private static func sweepStaleCaches() {
        let fm = FileManager.default
        let cutoff = Date(timeIntervalSinceNow: -86_400)

        let stikJIT = LCPath.stikJITPath
        if let names = try? fm.contentsOfDirectory(atPath: stikJIT.path) {
            var results: [(url: URL, modified: Date)] = []
            for name in names {
                let url = stikJIT.appendingPathComponent(name)
                let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
                if name.hasPrefix("result-"), name.hasSuffix(".json") {
                    results.append((url, modified))
                } else if name.hasSuffix(".progress") || name.hasSuffix(".tmp") || name.hasSuffix(".partial"),
                          modified < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
            results.sort { $0.modified > $1.modified }
            for (index, entry) in results.enumerated() where index >= 3 || entry.modified < cutoff {
                try? fm.removeItem(at: entry.url)
                try? fm.removeItem(at: URL(filePath: entry.url.path + ".progress"))
            }
        }

        let translator = LCPath.translatorTablePath
        if let names = try? fm.contentsOfDirectory(atPath: translator.path) {
            for name in names where name.hasSuffix(".tmp") || name.hasSuffix(".partial") {
                let url = translator.appendingPathComponent(name)
                let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// The table's canonical home moves under ZCModules;
    /// the legacy folder becomes a link to it so the
    /// module's hardcoded read path keeps working. A real
    /// table found at the legacy path (dropped by hand, or
    /// left by an older zContainer) is adopted into the
    /// canonical folder first — its bytes are the DIY
    /// override and must survive.
    static func migrateTranslatorTable() {
        let fm = FileManager.default
        let legacy = LCPath.docPath.appendingPathComponent("SideStoreTranslator")
        let canonical = LCPath.translatorTablePath
        try? fm.createDirectory(at: canonical, withIntermediateDirectories: true)

        var isDirectory: ObjCBool = false
        let legacyExists = fm.fileExists(atPath: legacy.path, isDirectory: &isDirectory)
        if legacyExists, !isSymlink(legacy) {
            // Adopt whatever the legacy folder holds, then
            // clear it for the link.
            moveChildren(of: legacy, into: canonical)
        }
        ensureTranslatorLink()
    }

    /// Points Documents/SideStoreTranslator at the canonical
    /// folder. When the link cannot be made, the canonical
    /// table is mirrored into a real legacy folder instead,
    /// so the module still reads a current table.
    static func ensureTranslatorLink() {
        let fm = FileManager.default
        let legacy = LCPath.docPath.appendingPathComponent("SideStoreTranslator")
        let canonical = LCPath.translatorTablePath
        try? fm.createDirectory(at: canonical, withIntermediateDirectories: true)

        if isSymlink(legacy) {
            return
        }
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: legacy.path, isDirectory: &isDirectory) {
            // A real folder or file sits where the link
            // belongs: adopt its contents, then clear it.
            if isDirectory.boolValue {
                moveChildren(of: legacy, into: canonical)
                try? fm.removeItem(at: legacy)
            } else {
                moveItem(legacy, to: canonical.appendingPathComponent("zh-Hans.json"))
            }
        }
        do {
            try fm.createSymbolicLink(
                atPath: legacy.path,
                withDestinationPath: "ZCModules/SideStoreTranslator"
            )
            LCUtils.zcLog("[ZC] zcmodules translator link ready")
        } catch {
            LCUtils.zcLog("[ZC] zcmodules translator link failed: \(error.localizedDescription); mirroring table")
            mirrorTranslatorTable()
        }
    }

    /// Fallback when the link cannot be created: a real
    /// legacy folder holding a copy of the canonical table.
    static func mirrorTranslatorTable() {
        let fm = FileManager.default
        let legacy = LCPath.docPath.appendingPathComponent("SideStoreTranslator")
        try? fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        let source = LCPath.translatorTablePath.appendingPathComponent("zh-Hans.json")
        let destination = legacy.appendingPathComponent("zh-Hans.json")
        guard fm.fileExists(atPath: source.path) else {
            return
        }
        try? fm.removeItem(at: destination)
        try? fm.copyItem(at: source, to: destination)
    }

    // MARK: - Move helpers (never delete)

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// Moves every child of `source` into `destination`,
    /// then removes `source` when it ends up empty.
    private static func moveChildren(of source: URL, into destination: URL) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return
        }
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let children = (try? fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
        for child in children {
            moveItem(child, to: destination.appendingPathComponent(child.lastPathComponent))
        }
        if ((try? fm.contentsOfDirectory(atPath: source.path)) ?? []).isEmpty {
            try? fm.removeItem(at: source)
            LCUtils.zcLog("[ZC] zcmodules migrated \(source.lastPathComponent) -> \(destination.path)")
        }
    }

    /// Moves one item; when the destination is taken, the
    /// incoming bytes are kept beside it instead of
    /// overwriting or vanishing.
    private static func moveItem(_ source: URL, to destination: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            return
        }
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var target = destination
        if fm.fileExists(atPath: target.path) {
            var suffix = 0
            repeat {
                suffix += 1
                target = destination.appendingPathExtension(suffix == 1 ? "pre-zcmodules" : "pre-zcmodules-\(suffix)")
            } while fm.fileExists(atPath: target.path)
        }
        do {
            try fm.moveItem(at: source, to: target)
        } catch {
            LCUtils.zcLog("[ZC] zcmodules move failed \(source.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
