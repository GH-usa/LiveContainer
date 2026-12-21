//
//  FontRemovalCleanup.swift
//  LiveContainer
//
//  The font module retired in 2.0.0.73: the host
//  interface font and the per-app guest fonts are
//  gone, and every surface is back on the system
//  font. On the first launch of that version the
//  choices the module applied are cleared — the
//  host choice in the shared defaults, each app's
//  choice in its LCAppInfo.plist, and the crash
//  guard markers the engine left behind. The font
//  files the user imported are kept untouched.
//  Every step is written to ZCSS.log, a failure is
//  recorded and the rest still runs, and the done
//  mark lands only when nothing failed, so a later
//  launch retries what is left.
//

import Foundation

enum FontRemovalCleanup {

    private static let doneKey = "zc.fontRemoval2073.done"

    static func runIfNeeded() {
        let defaults = LCUtils.appGroupUserDefault
        if defaults.bool(forKey: doneKey) {
            return
        }
        let fm = FileManager.default
        var failures: [String] = []
        var cleared = 0

        func log(_ message: String) {
            LCUtils.zcLog("[ZC] font-removal \(message)")
        }
        log("start")

        // 1. The host interface font choice, wherever
        //    the settings wrote it.
        for store in [LCUtils.appGroupUserDefault, UserDefaults.standard] {
            for key in ["ZCFontHostName", "ZCFontHostFile", "ZCFontHostChoice"] {
                if store.object(forKey: key) != nil {
                    store.removeObject(forKey: key)
                    cleared += 1
                    log("removed defaults key: \(key)")
                }
            }
        }

        // 2. Each app's font choice in its
        //    LCAppInfo.plist, in both bundle roots.
        //    The plist keeps its own format; only the
        //    two font keys come out.
        let bundleRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath]
        for root in bundleRoots {
            guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let plistURL = root.appendingPathComponent(entry)
                    .appendingPathComponent("LCAppInfo.plist")
                guard plistURL.standardizedFileURL.path
                        .hasPrefix(root.standardizedFileURL.path + "/") else {
                    log("skip outside roots: \(plistURL.path)")
                    continue
                }
                guard let data = try? Data(contentsOf: plistURL) else { continue }
                var format = PropertyListSerialization.PropertyListFormat.xml
                guard var info = (try? PropertyListSerialization
                        .propertyList(from: data, format: &format)) as? [String: Any] else {
                    failures.append(plistURL.path)
                    log("FAILED unreadable app info: \(plistURL.path)")
                    continue
                }
                let hadKeys = info["ZCFontName"] != nil || info["ZCFontFile"] != nil
                guard hadKeys else { continue }
                info.removeValue(forKey: "ZCFontName")
                info.removeValue(forKey: "ZCFontFile")
                do {
                    let out = try PropertyListSerialization
                        .data(fromPropertyList: info, format: format, options: 0)
                    try out.write(to: plistURL, options: .atomic)
                    cleared += 1
                    log("cleared app font choice: \(entry)")
                } catch {
                    failures.append(plistURL.path)
                    log("FAILED app font choice: \(plistURL.path) \(error.localizedDescription)")
                }
            }
        }

        // 3. The engine's crash guard markers: the
        //    host's, and one in each guest container.
        func removeGuard(at url: URL) {
            guard fm.fileExists(atPath: url.path) else { return }
            do {
                try fm.removeItem(at: url)
                cleared += 1
                log("removed guard marker: \(url.path)")
            } catch {
                failures.append(url.path)
                log("FAILED guard marker: \(url.path) \(error.localizedDescription)")
            }
        }
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            removeGuard(at: caches.appendingPathComponent("ZCFontGuard.plist"))
        }
        for dataRoot in [LCPath.dataPath, LCPath.lcGroupDataPath] {
            guard let entries = try? fm.contentsOfDirectory(atPath: dataRoot.path) else { continue }
            for entry in entries {
                removeGuard(at: dataRoot.appendingPathComponent(entry)
                    .appendingPathComponent("Library/Caches/ZCFontGuard.plist"))
            }
        }

        // The imported font files stay where they are;
        // only what applied them is gone.
        log("imported font files kept")
        if failures.isEmpty {
            defaults.set(true, forKey: doneKey)
            log("done cleared=\(cleared)")
        } else {
            log("incomplete cleared=\(cleared) failures=\(failures.count), will retry next launch")
        }
    }
}
