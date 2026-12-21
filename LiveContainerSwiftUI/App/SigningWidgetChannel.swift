//
//  SigningWidgetChannel.swift
//  LiveContainerSwiftUI
//
//  The Widget app's host channel (2.0.0.51): the
//  signing widget is its own app, and the host
//  provides the framework under it — the desktop
//  places its tile spans, the signed-apps data it
//  reads, and the refresh channel its button uses.
//  The app asks through files in the Zeus group,
//  as DeskTidy does:
//
//  - listSignedApps: the host re-reads SideStore's
//    store and writes SigningWidget/apps.json.
//  - refreshAll: the host runs the background
//    refresh and answers when it finishes.
//  - addWidget: the host puts the tile on the
//    desktop (2 by 2, or 4 by 2 across).
//
//  Results land in SigningWidget/result.json, once
//  per request id. Signing stays SideStore's.
//

import Foundation

@MainActor
final class SigningWidgetChannel {
    static let shared = SigningWidgetChannel()

    private weak var model: HomeScreenModel?
    private var watchSource: DispatchSourceFileSystemObject?
    private var watchedPath: String?
    private var lastHandledID: String? {
        get { LCUtils.appGroupUserDefault.string(forKey: "ZCSigningWidgetLastRequestID") }
        set { LCUtils.appGroupUserDefault.set(newValue, forKey: "ZCSigningWidgetLastRequestID") }
    }
    /// The refresh request waiting on the refresh to finish.
    private var pendingRefreshID: String?
    /// A slow re-check behind the file watch (2.0.0.73):
    /// a missed vnode event must not leave the Widget
    /// app waiting on a request nobody runs.
    private var pollTimer: Timer?

    /// Starts watching for the Widget app's requests.
    /// Safe to call repeatedly.
    func start(model: HomeScreenModel) {
        self.model = model
        SigningWidgetState.shared.onRefreshFinished = { [weak self] error in
            self?.refreshFinished(error: error)
        }
        // The Widget app's snapshot icons come from
        // the desktop's own drawings (2.0.0.73).
        SigningWidgetState.shared.iconImageProvider = { [weak model] bundleID in
            model?.apps.values.first(where: { $0.bundleIdentifier == bundleID })?.homeScreenIcon(isDark: false)
        }
        SigningWidgetState.shared.reload()
        checkForRequest()
        startWatching()
        startPolling()
    }

    private func startPolling() {
        guard pollTimer == nil else {
            return
        }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkForRequest()
            }
        }
    }

    // MARK: Requests

    private func checkForRequest() {
        guard let request = readRequest(), request.id != lastHandledID else {
            return
        }
        lastHandledID = request.id
        switch request.op {
        case "listSignedApps":
            SigningWidgetState.shared.reload()
            publishResult(id: request.id, ok: true, message: "ok")
        case "refreshAll":
            pendingRefreshID = request.id
            SigningWidgetState.shared.refreshAll()
            if !SigningWidgetState.shared.isRefreshing {
                // The refresh could not start; answer now.
                pendingRefreshID = nil
                publishResult(id: request.id, ok: false, message: SigningWidgetState.shared.refreshError ?? "续签未能开始")
            }
        case "addWidget":
            guard let model else {
                publishResult(id: request.id, ok: false, message: "桌面尚未就绪")
                return
            }
            model.addSigningWidget(wide: request.wide)
            publishResult(id: request.id, ok: true, message: "已添加到桌面，回到桌面看看")
        default:
            publishResult(id: request.id, ok: false, message: "不支持的请求")
        }
    }

    private func refreshFinished(error: String?) {
        guard let id = pendingRefreshID else {
            return
        }
        pendingRefreshID = nil
        publishResult(id: id, ok: error == nil, message: error ?? "续签完成")
    }

    private struct Request {
        var id: String
        var op: String
        var wide: Bool
    }

    private func readRequest() -> Request? {
        guard let root = ZeusGroup.root else {
            return nil
        }
        let file = channelFolder(in: root)
            .appending(path: "request.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            return nil
        }
        return Request(id: id, op: json["op"] as? String ?? "", wide: json["wide"] as? Bool ?? false)
    }

    private func publishResult(id: String, ok: Bool, message: String) {
        guard let root = ZeusGroup.root else {
            return
        }
        let directory = channelFolder(in: root)
        let payload: [String: Any] = [
            "id": id,
            "ok": ok,
            "message": message,
            "ts": Date().timeIntervalSince1970,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appending(path: "result.json", directoryHint: .notDirectory), options: [.atomic])
        LCUtils.zcLog("[ZC] signing widget result id=\(id) ok=\(ok)")
    }

    private func channelFolder(in root: URL) -> URL {
        root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "SigningWidget", directoryHint: .isDirectory)
    }

    // MARK: Watching

    private func startWatching() {
        guard let root = ZeusGroup.root else {
            return
        }
        let folder = channelFolder(in: root)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard watchedPath != folder.path else {
            return
        }
        watchSource?.cancel()
        watchSource = nil
        watchedPath = nil
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else {
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.checkForRequest()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        watchSource = source
        watchedPath = folder.path
        source.resume()
    }
}
