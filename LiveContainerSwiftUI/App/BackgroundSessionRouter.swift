//
//  BackgroundSessionRouter.swift
//  LiveContainerSwiftUI
//
//  Guest background downloads (2.0.0.10). A guest's background
//  URLSession transfers run in nsurlsessiond under zContainer's
//  identity and survive the guest process, but their events are
//  delivered to zContainer's app delegate — the desktop process,
//  which knows nothing about the guest's sessions. The guest
//  hooks record each background session's owner in the shared
//  defaults; this router sends a background relaunch back to
//  that guest (a multitasking window wakes, a classic guest is
//  re-entered) so its download chain continues unattended.
//  When no guest can take the events — the person is using
//  zContainer in the foreground, or the owner is unknown — the
//  host receives the finished files itself and leaves them in
//  the app group's BackgroundDownloads inbox for the guest to
//  pick up, rather than stranding them in nsurlsessiond.
//

import Darwin
import Foundation
import UIKit

@MainActor
final class BackgroundSessionRouter {
    static let shared = BackgroundSessionRouter()

    private struct Pending {
        var handler: () -> Void
        var requestedAt: Date
        var courierSession: URLSession?
    }

    private var pending: [String: Pending] = [:]
    private var observerInstalled = false

    private static let ownersKey = "LCBackgroundSessionOwners"
    private static let finishedKey = "LCBackgroundSessionFinished"
    private static let relaunchKey = "LCBackgroundSessionRelaunchAt"
    private static let finishedNotification = "com.kdt.livecontainer.backgroundSessionEventsFinished"
    private static let hostDownloadPrefix = "com.livecontainer.download."
    private static let wakeTimeout: TimeInterval = 25
    private static let relaunchGuardWindow: TimeInterval = 120

    private init() {}

    /// Watches for guests reporting finished background-session
    /// events, so their held completion handlers can run.
    func install() {
        guard !observerInstalled else { return }
        observerInstalled = true
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in
                Task { @MainActor in BackgroundSessionRouter.shared.checkFinished() }
            },
            Self.finishedNotification as CFString, nil,
            .deliverImmediately)
    }

    /// The system's background-session wake-up. The completion
    /// handler runs once the owning guest (or the host courier)
    /// has taken the session's events.
    func handleEvents(sessionID: String, completionHandler: @escaping () -> Void) {
        LCUtils.zcLog("[ZC] background session events id=\(sessionID) state=\(UIApplication.shared.applicationState.rawValue)")

        // zContainer's own install downloads keep their delegate.
        if sessionID.hasPrefix(Self.hostDownloadPrefix) {
            if DownloadHelper.registerBackgroundCompletion(sessionID: sessionID, handler: completionHandler) {
                LCUtils.zcLog("[ZC] background session id=\(sessionID) routed to host download")
                return
            }
            courier(sessionID: sessionID, completionHandler: completionHandler)
            return
        }

        guard let owner = owner(of: sessionID) else {
            LCUtils.zcLog("[ZC] background session id=\(sessionID) has no recorded guest owner, host courier takes it")
            courier(sessionID: sessionID, completionHandler: completionHandler)
            return
        }

        if owner.liveProcess {
            pending[sessionID] = Pending(handler: completionHandler, requestedAt: .now, courierSession: nil)
            wakeMultitaskGuest(owner: owner, sessionID: sessionID)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.wakeTimeout))
                if self.pending[sessionID]?.courierSession == nil, self.pending[sessionID] != nil {
                    LCUtils.zcLog("[ZC] background session id=\(sessionID) guest wake timed out, completing")
                    self.finish(sessionID: sessionID)
                }
            }
            return
        }

        // Classic guest. In the foreground the person is using
        // zContainer; re-entering the guest would yank them into
        // it, so the courier preserves the files instead. In the
        // background the process re-enters the guest the classic
        // way — write the launch keys and die, and the system
        // relaunches zContainer for the still-pending events,
        // which bootstrap then routes into the guest. A guard
        // keeps a crashing guest from looping the relaunch.
        if UIApplication.shared.applicationState == .active {
            LCUtils.zcLog("[ZC] background session id=\(sessionID) owner=\(owner.folder) foreground, host courier takes it")
            courier(sessionID: sessionID, completionHandler: completionHandler)
            return
        }
        if relaunchGuardTripped(sessionID: sessionID) {
            LCUtils.zcLog("[ZC] background session id=\(sessionID) owner=\(owner.folder) relaunch guard tripped, host courier takes it")
            courier(sessionID: sessionID, completionHandler: completionHandler)
            return
        }
        markRelaunch(sessionID: sessionID)
        UserDefaults.standard.set(owner.folder, forKey: "selected")
        UserDefaults.standard.set(owner.container, forKey: "selectedContainer")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "selectedWrittenAt")
        LCUtils.zcLog("[ZC] background session id=\(sessionID) re-entering classic guest \(owner.folder) for download events")
        raise(SIGKILL)
    }

    // MARK: Owners

    private struct Owner {
        var folder: String
        var container: String
        var liveProcess: Bool
    }

    private func owner(of sessionID: String) -> Owner? {
        let owners = LCUtils.appGroupUserDefault.dictionary(forKey: Self.ownersKey) ?? [:]
        guard let record = owners[sessionID] as? [String: Any],
              let folder = record["folder"] as? String, !folder.isEmpty,
              let container = record["container"] as? String, !container.isEmpty else {
            return nil
        }
        return Owner(folder: folder, container: container, liveProcess: record["liveProcess"] as? Bool ?? false)
    }

    private func relaunchGuardTripped(sessionID: String) -> Bool {
        let marks = LCUtils.appGroupUserDefault.dictionary(forKey: Self.relaunchKey) ?? [:]
        guard let last = marks[sessionID] as? Double else { return false }
        return Date().timeIntervalSince1970 - last < Self.relaunchGuardWindow
    }

    private func markRelaunch(sessionID: String) {
        var marks = LCUtils.appGroupUserDefault.dictionary(forKey: Self.relaunchKey) ?? [:]
        marks[sessionID] = Date().timeIntervalSince1970
        LCUtils.appGroupUserDefault.set(marks, forKey: Self.relaunchKey)
    }

    // MARK: Multitask wake

    private func wakeMultitaskGuest(owner: Owner, sessionID: String) {
        let model = DataManager.shared.model
        guard let app = (model.apps + model.hiddenApps).first(where: { $0.appInfo.relativeBundlePath == owner.folder }) else {
            LCUtils.zcLog("[ZC] background session id=\(sessionID) owner \(owner.folder) not installed, host courier takes it")
            if let pending = pending.removeValue(forKey: sessionID) {
                courier(sessionID: sessionID, completionHandler: pending.handler)
            }
            return
        }
        if MultitaskManager.isUsing(container: owner.container) {
            var brought = false
            if #available(iOS 16.1, *) {
                brought = MultitaskWindowManager.openExistingAppWindow(dataUUID: owner.container)
            }
            if !brought {
                brought = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: owner.container)
            }
            LCUtils.zcLog("[ZC] background session id=\(sessionID) woke multitask guest \(owner.folder) brought=\(brought)")
            if brought { return }
        }
        Task { @MainActor in
            do {
                try await app.runApp(multitask: true, containerFolderName: owner.container)
                LCUtils.zcLog("[ZC] background session id=\(sessionID) relaunched multitask guest \(owner.folder)")
            } catch {
                LCUtils.zcLog("[ZC] background session id=\(sessionID) multitask relaunch failed: \(error.localizedDescription), host courier takes it")
                if let pending = self.pending.removeValue(forKey: sessionID) {
                    self.courier(sessionID: sessionID, completionHandler: pending.handler)
                }
            }
        }
    }

    // MARK: Completion

    private func checkFinished() {
        let finished = LCUtils.appGroupUserDefault.dictionary(forKey: Self.finishedKey) ?? [:]
        for (sessionID, pending) in pending where pending.courierSession == nil {
            if let at = finished[sessionID] as? Double, at >= pending.requestedAt.timeIntervalSince1970 {
                LCUtils.zcLog("[ZC] background session id=\(sessionID) guest finished handling events")
                finish(sessionID: sessionID)
            }
        }
    }

    private func finish(sessionID: String) {
        guard let pending = pending.removeValue(forKey: sessionID) else { return }
        pending.courierSession?.invalidateAndCancel()
        pending.handler()
    }

    // MARK: Host courier

    /// Receives a session's events in the host process and
    /// leaves finished downloads in the app group's
    /// BackgroundDownloads inbox, with a manifest the owning
    /// guest picks up on its next launch.
    private func courier(sessionID: String, completionHandler: @escaping () -> Void) {
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionID)
        configuration.sessionSendsLaunchEvents = true
        let session = URLSession(configuration: configuration, delegate: CourierDelegate(router: self), delegateQueue: nil)
        pending[sessionID] = Pending(handler: completionHandler, requestedAt: .now, courierSession: session)
        LCUtils.zcLog("[ZC] background session id=\(sessionID) host courier session created")
    }

    fileprivate func courierFinished(sessionID: String) {
        LCUtils.zcLog("[ZC] background session id=\(sessionID) host courier finished")
        finish(sessionID: sessionID)
    }

    // The courier delegate calls these on its own queue; the
    // downloaded file must move before didFinishDownloadingTo
    // returns, so they stay off the main actor.
    nonisolated fileprivate func courierDownloadFinished(sessionID: String, taskID: Int, url: String, statusCode: Int, file: URL) {
        let inbox = Self.inboxFolder(sessionID: sessionID)
        let fileName = "\(taskID)-\(file.lastPathComponent)"
        let destination = inbox.appending(path: fileName, directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: destination)
            Self.appendManifest([
                "sessionID": sessionID,
                "taskID": taskID,
                "url": url,
                "file": "BackgroundDownloads/\(Self.sanitized(sessionID))/\(fileName)",
                "statusCode": statusCode,
                "finishedAt": Date().timeIntervalSince1970,
            ])
            LCUtils.zcLog("[ZC] background session id=\(sessionID) courier stored download task=\(taskID) status=\(statusCode)")
        } catch {
            LCUtils.zcLog("[ZC] background session id=\(sessionID) courier couldn't store download task=\(taskID): \(error.localizedDescription)")
        }
    }

    nonisolated fileprivate func courierTaskFailed(sessionID: String, taskID: Int, url: String, error: String) {
        Self.appendManifest([
            "sessionID": sessionID,
            "taskID": taskID,
            "url": url,
            "error": error,
            "finishedAt": Date().timeIntervalSince1970,
        ])
        LCUtils.zcLog("[ZC] background session id=\(sessionID) courier task=\(taskID) failed: \(error)")
    }

    nonisolated private static func sanitized(_ sessionID: String) -> String {
        String(sessionID.map { character in
            character.isLetter || character.isNumber || character == "." || character == "-" || character == "_" ? character : "_"
        })
    }

    nonisolated private static func inboxRoot() -> URL? {
        let groupID: String? = LCSharedUtils.appGroupID()
        guard let groupID else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appending(path: "BackgroundDownloads", directoryHint: .isDirectory)
    }

    nonisolated private static func inboxFolder(sessionID: String) -> URL {
        (inboxRoot() ?? FileManager.default.temporaryDirectory)
            .appending(path: sanitized(sessionID), directoryHint: .isDirectory)
    }

    nonisolated private static func appendManifest(_ entry: [String: Any]) {
        guard let root = inboxRoot() else { return }
        let manifestURL = root.appending(path: "manifest.json", directoryHint: .notDirectory)
        var entries: [[String: Any]] = []
        if let data = try? Data(contentsOf: manifestURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            entries = existing
        }
        entries.append(entry)
        if entries.count > 200 {
            entries.removeFirst(entries.count - 200)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? data.write(to: manifestURL, options: .atomic)
    }

    private final class CourierDelegate: NSObject, URLSessionDownloadDelegate {
        private weak var router: BackgroundSessionRouter?

        init(router: BackgroundSessionRouter) {
            self.router = router
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let sessionID = session.configuration.identifier ?? ""
            let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            let url = downloadTask.originalRequest?.url?.absoluteString ?? ""
            let taskID = downloadTask.taskIdentifier
            // The file is deleted when this call returns, so it
            // moves into the inbox synchronously.
            router?.courierDownloadFinished(sessionID: sessionID, taskID: taskID, url: url, statusCode: statusCode, file: location)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let error else { return }
            let sessionID = session.configuration.identifier ?? ""
            let url = task.originalRequest?.url?.absoluteString ?? ""
            let taskID = task.taskIdentifier
            let description = error.localizedDescription
            router?.courierTaskFailed(sessionID: sessionID, taskID: taskID, url: url, error: description)
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            let sessionID = session.configuration.identifier ?? ""
            Task { @MainActor in
                router?.courierFinished(sessionID: sessionID)
            }
        }
    }
}
