//
//  SourceBoxColdCheck.swift
//  LiveContainerSwiftUI
//
//  The SourceBox cold-start update check (2.0.0.48):
//  zContainer's cold start checks its own and the
//  core's updates, and gives SourceBox the same turn
//  through the box's contract (1.0.53): once the
//  desktop is ready, the box guest opens
//  sourcebox://check-updates in the background, runs
//  its check, and publishes its badge count into
//  Zeus/Badges/com.jonny.sourcebox.json, which
//  HomeBadgeCenter already watches live — so the box
//  icon's badge is current without anyone opening
//  the box. Zeus/UpdateChecks/com.jonny.sourcebox.json
//  says whether the check is still running.
//

import Foundation
import UIKit

@MainActor
enum SourceBoxColdCheck {
    private static let bundleID = "com.jonny.sourcebox"
    private static let checkURL = "sourcebox://check-updates"

    /// Triggers the box's update check once per cold
    /// start: skipped when the box isn't installed,
    /// or published a badge in the last five minutes
    /// — the box's own freshness window, and its URL
    /// wake reuses results inside it anyway. A box
    /// already running gets the URL in place; a
    /// sleeping one launches in the background, runs
    /// the check, and closes again.
    static func runIfNeeded() async {
        let model = DataManager.shared.model
        guard let box = (model.apps + model.hiddenApps).first(where: {
            $0.bundleIdentifier == bundleID && !$0.uiIsAPKApp
        }) else {
            return
        }
        guard let container = box.uiSelectedContainer?.folderName
                ?? box.uiContainers.first?.folderName else {
            return
        }
        if let modified = modificationDate(of: badgeFileURL()),
           Date().timeIntervalSince(modified) < 300 {
            LCUtils.zcLog("[ZC] sourcebox cold check skipped: badge fresh")
            return
        }
        let dock = MultitaskDockManager.shared
        if dock.hasWindow(container: container) {
            // Already running: hand it the check URL
            // where it sits, no window raised.
            LCUtils.zcLog("[ZC] sourcebox cold check: waking running box")
            boxWindowController()?.appSceneVC.openURLScheme(checkURL)
            await waitForCheckDone()
            HomeBadgeCenter.shared.refresh()
            return
        }
        LCUtils.zcLog("[ZC] sourcebox cold check: launching box guest")
        do {
            try await box.runApp(multitask: true, urlStr: checkURL)
        } catch {
            LCUtils.zcLog("[ZC] sourcebox cold check launch failed: \(error.localizedDescription)")
            return
        }
        // The window goes straight to its background
        // card: the check runs, the desktop stays.
        await minimizeBoxWindow()
        await waitForCheckDone()
        if boxWindowIsVisible() {
            // The person opened the box during the
            // run: it is theirs now.
            LCUtils.zcLog("[ZC] sourcebox cold check: box opened by hand, leaving it")
            return
        }
        // Close the guest the way a switch closes the
        // core: window first, then the native session.
        dock.forceCloseWindow(container: container)
        MultitaskWindowManager.closeAppWindow(dataUUID: container)
        HomeBadgeCenter.shared.refresh()
        LCUtils.zcLog("[ZC] sourcebox cold check done: badge=\(HomeBadgeCenter.shared.badge(for: bundleID))")
    }

    /// Waits for the box's check to land: the
    /// UpdateChecks state file reaching done, with
    /// the badge file's quiet as the fallback for a
    /// box that writes no state. Sixty seconds at
    /// the outside either way.
    private static func waitForCheckDone() async {
        let deadline = Date().addingTimeInterval(60)
        var lastBadgeMtime = modificationDate(of: badgeFileURL())
        var quietSince = Date()
        while Date() < deadline {
            // One-second polls (2.0.0.49): the state
            // file moves at most a few times a run,
            // and half-second wakeups bought nothing.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if let state = updateCheckState() {
                if state == .done {
                    return
                }
                continue
            }
            let mtime = modificationDate(of: badgeFileURL())
            if mtime != lastBadgeMtime {
                lastBadgeMtime = mtime
                quietSince = Date()
            } else if Date().timeIntervalSince(quietSince) >= 8 {
                return
            }
        }
        LCUtils.zcLog("[ZC] sourcebox cold check: wait timed out")
    }

    private enum CheckState {
        case checking
        case done
    }

    /// The box's check state from
    /// Zeus/UpdateChecks/com.jonny.sourcebox.json
    /// (1.0.53), read tolerantly: a state/status
    /// string naming done, or a finished flag.
    private static func updateCheckState() -> CheckState? {
        guard let root = ZeusGroup.root else { return nil }
        let file = ZeusGroup.zeusFolder(in: root)
            .appending(path: "UpdateChecks", directoryHint: .isDirectory)
            .appending(path: "\(bundleID).json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let finished = json["finished"] as? Bool {
            return finished ? .done : .checking
        }
        let text = ((json["state"] as? String) ?? (json["status"] as? String) ?? "").lowercased()
        if text.contains("done") || text.contains("complete") || text.contains("finish") || text.contains("idle") {
            return .done
        }
        if text.contains("check") || text.contains("running") || text.contains("progress") {
            return .checking
        }
        return nil
    }

    private static func badgeFileURL() -> URL? {
        guard let root = ZeusGroup.root else { return nil }
        return ZeusGroup.badgesFolder(in: root)
            .appending(path: "\(bundleID).json", directoryHint: .notDirectory)
    }

    private static func modificationDate(of url: URL?) -> Date? {
        guard let url else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The box window's decorated controller, found
    /// the way the core pid read finds the core's.
    private static func boxWindowController() -> DecoratedAppSceneViewController? {
        guard #available(iOS 16.0, *) else { return nil }
        let hostView = MultitaskDockManager.shared.windowHostingView
        for subview in hostView.subviews.reversed() {
            guard let decorated = subview._viewDelegate() as? DecoratedAppSceneViewController,
                  decorated.appSceneVC.bundleId == bundleID else {
                continue
            }
            return decorated
        }
        return nil
    }

    private static func minimizeBoxWindow() async {
        for _ in 0..<50 {
            if let decorated = boxWindowController() {
                decorated.minimizeWindow()
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private static func boxWindowIsVisible() -> Bool {
        guard let decorated = boxWindowController(), let view = decorated.view else {
            return false
        }
        return !view.isHidden && view.alpha > 0.1
    }
}
