//
//  TranslatorBuiltIn.swift
//  LiveContainerSwiftUI
//
//  The built-in SideStoreTranslator (2.0.0.29): the
//  payload ships in the app bundle's Frameworks and the
//  host assist loads it into the SideStore guest
//  directly, so no module file stands in Tweaks and
//  module management carries no translator row. The
//  Settings > General toggle below is the one switch;
//  the table keeps its JSON channel and its home under
//  ZCModules/SideStoreTranslator, untouched. Only the
//  combined build has a translator at all.
//

import Foundation

enum TranslatorBuiltIn {
    static let enabledKey = "zc.translatorEnabled"

    /// Whether the host assist loads the translator into
    /// SideStore. On unless turned off in settings.
    static var isEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
        }
    }

    /// One-time shell migration (2.0.0.29): the seeded
    /// Tweaks copy from earlier builds goes away. A copy
    /// the person had disabled keeps the translator off
    /// through the settings toggle; an enabled copy means
    /// the default on. The table and its backups under
    /// ZCModules are not touched.
    static func migrateShellIfNeeded() {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        let fm = FileManager.default
        let seeded = LCPath.tweakPath.appendingPathComponent("SideStoreTranslator.dylib")
        let disabled = LCPath.tweakPath.appendingPathComponent("SideStoreTranslator.dylib\(LCTweakItem.disabledSuffix)")
        let hadDisabled = fm.fileExists(atPath: disabled.path)
        let hadSeeded = fm.fileExists(atPath: seeded.path)
        guard hadSeeded || hadDisabled else {
            return
        }
        if hadDisabled {
            isEnabled = false
        }
        try? fm.removeItem(at: seeded)
        try? fm.removeItem(at: disabled)
        LCUtils.zcLog("[ZC] translator shell migrated: Tweaks copy removed, enabled=\(isEnabled)")
    }

    /// Keeps SideStoreTranslator.log in the host's
    /// Documents/Logs (2.0.0.29): the module resolves its
    /// home from LC_HOME_PATH and writes there directly,
    /// but if a copy ever lands in a guest container
    /// instead, the newest one wins its way back. The
    /// filename stays the one logs have always used.
    static func syncLogToHostLogs() {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        let fm = FileManager.default
        let name = "SideStoreTranslator.log"
        let hostLogs = LCPath.docPath.appending(path: "Logs", directoryHint: .isDirectory)
        let destination = hostLogs.appending(path: name, directoryHint: .notDirectory)
        var best: (url: URL, date: Date)?
        var candidates: [URL] = [
            LCPath.docPath.appending(path: "SideStore", directoryHint: .isDirectory)
                .appending(path: "Documents/Logs", directoryHint: .isDirectory)
                .appending(path: name, directoryHint: .notDirectory)
        ]
        for container in (try? fm.contentsOfDirectory(atPath: LCPath.dataPath.path)) ?? [] {
            candidates.append(
                LCPath.dataPath.appending(path: container, directoryHint: .isDirectory)
                    .appending(path: "Documents/Logs", directoryHint: .isDirectory)
                    .appending(path: name, directoryHint: .notDirectory)
            )
        }
        for candidate in candidates {
            guard let attrs = try? fm.attributesOfItem(atPath: candidate.path),
                  let date = attrs[.modificationDate] as? Date,
                  (attrs[.size] as? Int64 ?? 0) > 0 else {
                continue
            }
            if best == nil || date > best!.date {
                best = (candidate, date)
            }
        }
        guard let best else {
            return
        }
        if let destDate = (try? fm.attributesOfItem(atPath: destination.path))?[.modificationDate] as? Date,
           destDate >= best.date {
            return
        }
        try? fm.createDirectory(at: hostLogs, withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        do {
            try fm.copyItem(at: best.url, to: destination)
            LCUtils.zcLog("[ZC] translator log synced to Documents/Logs")
        } catch {
            LCUtils.zcLog("[ZC] translator log sync failed: \(error.localizedDescription)")
        }
    }
}
