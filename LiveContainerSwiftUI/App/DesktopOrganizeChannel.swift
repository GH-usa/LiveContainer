//
//  DesktopOrganizeChannel.swift
//  LiveContainerSwiftUI
//
//  The DeskTidy host channel (2.0.0.50, protocol v1
//  in the Source repo's DeskTidy/HOST-PROTOCOL.md):
//  DeskTidy asks zContainer to tidy the desktop —
//  iOS apps by name first, Android apps by name
//  after, filled from the first page's first cell,
//  the dock and folders untouched — and the host
//  does it here, where the layout lives.
//
//  Two ways to ask, one execution:
//  - File (the protocol): DeskTidy writes
//    <group>/zContainer/DesktopOrganize/request.json
//    ({"id":"<uuid>","mode":"iosFirstByName","ts":...})
//    in the Zeus group; the host watches the folder,
//    organizes once per id, and answers in
//    result.json ({"id":...,"ok":true,
//    "message":"整理完成","ts":...}). Works while
//    DeskTidy sits in a window and after it closes.
//  - Link: zcontainer://organize-desktop, routed
//    through AppLink like every other app link.
//

import Foundation

@MainActor
final class DesktopOrganizeChannel {
    static let shared = DesktopOrganizeChannel()

    private weak var model: HomeScreenModel?
    private var watchSource: DispatchSourceFileSystemObject?
    private var watchedPath: String?
    private var lastHandledID: String? {
        get { LCUtils.appGroupUserDefault.string(forKey: "ZCOrganizeLastRequestID") }
        set { LCUtils.appGroupUserDefault.set(newValue, forKey: "ZCOrganizeLastRequestID") }
    }

    /// Starts watching for organize requests. Safe to
    /// call repeatedly.
    func start(model: HomeScreenModel) {
        self.model = model
        checkForRequest()
        startWatching()
    }

    /// Organizes now, for the link route, and answers
    /// in the result file like a file request.
    func organizeFromLink() {
        let id = UUID().uuidString
        lastHandledID = id
        run(id: id)
    }

    // MARK: Requests

    private func checkForRequest() {
        guard let request = readRequest(), request.id != lastHandledID else {
            return
        }
        lastHandledID = request.id
        guard request.mode == "iosFirstByName" else {
            publishResult(id: request.id, ok: false, message: "不支持的整理方式")
            return
        }
        run(id: request.id)
    }

    private func run(id: String) {
        guard let model else {
            publishResult(id: id, ok: false, message: "桌面尚未就绪")
            return
        }
        let moved = model.organizeDesktop()
        publishResult(id: id, ok: true, message: moved > 0 ? "整理完成，\(moved) 个图标已归位" : "已经是整理好的顺序")
    }

    private struct Request {
        var id: String
        var mode: String
    }

    private func readRequest() -> Request? {
        guard let root = ZeusGroup.root else {
            return nil
        }
        let file = organizeFolder(in: root)
            .appending(path: "request.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else {
            return nil
        }
        return Request(id: id, mode: json["mode"] as? String ?? "")
    }

    private func publishResult(id: String, ok: Bool, message: String) {
        guard let root = ZeusGroup.root else {
            return
        }
        let directory = organizeFolder(in: root)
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
        LCUtils.zcLog("[ZC] desktop organize result id=\(id) ok=\(ok)")
    }

    private func organizeFolder(in root: URL) -> URL {
        root
            .appending(path: "zContainer", directoryHint: .isDirectory)
            .appending(path: "DesktopOrganize", directoryHint: .isDirectory)
    }

    // MARK: Watching

    private func startWatching() {
        guard let root = ZeusGroup.root else {
            return
        }
        let folder = organizeFolder(in: root)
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
