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
//  Protocol v2 (2.0.0.51) opens the desktop up as a
//  generic interface instead: listApps reports the
//  apps (install time, launch count and all) and
//  the layout, applyLayout sets a whole layout —
//  folder creation and member moves included — and
//  every organizing rule lives in DeskTidy, so it
//  can grow without waiting on a zContainer build.
//  The v1 mode stays for DeskTidy 1.0.0.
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
        // Protocol v2 (2.0.0.51): the generic desktop
        // interface. listApps reports the apps and the
        // layout; applyLayout sets a whole layout the
        // organizer worked out (folder creation and
        // member moves included). The v1 mode stays
        // for DeskTidy 1.0.0.
        switch request.op {
        case "listApps":
            guard let model else {
                publishResult(id: request.id, ok: false, message: "桌面尚未就绪")
                return
            }
            publishResult(id: request.id, ok: true, message: "ok", data: model.desktopInterfaceSnapshot())
        case "applyLayout":
            guard let model else {
                publishResult(id: request.id, ok: false, message: "桌面尚未就绪")
                return
            }
            guard let layout = request.layout else {
                publishResult(id: request.id, ok: false, message: "布局数据不完整")
                return
            }
            let outcome = model.applyDesktopLayout(pages: layout.pages, folders: layout.folders)
            publishResult(id: request.id, ok: outcome.ok, message: outcome.message)
        case "":
            guard request.mode == "iosFirstByName" else {
                publishResult(id: request.id, ok: false, message: "不支持的整理方式")
                return
            }
            run(id: request.id)
        default:
            publishResult(id: request.id, ok: false, message: "不支持的请求")
        }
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
        var op: String
        var layout: (pages: [[String]], folders: [String: (name: String, items: [String])])?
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
        var layout: (pages: [[String]], folders: [String: (name: String, items: [String])])?
        if let raw = json["layout"] as? [String: Any],
           let pages = raw["pages"] as? [[String]] {
            var folders: [String: (name: String, items: [String])] = [:]
            var foldersOK = true
            for (folderID, value) in raw["folders"] as? [String: Any] ?? [:] {
                guard let folder = value as? [String: Any],
                      let items = folder["items"] as? [String] else {
                    foldersOK = false
                    break
                }
                folders[folderID] = (name: folder["name"] as? String ?? "", items: items)
            }
            if foldersOK {
                layout = (pages: pages, folders: folders)
            }
        }
        return Request(id: id, mode: json["mode"] as? String ?? "", op: json["op"] as? String ?? "", layout: layout)
    }

    private func publishResult(id: String, ok: Bool, message: String, data: [String: Any]? = nil) {
        guard let root = ZeusGroup.root else {
            return
        }
        let directory = organizeFolder(in: root)
        var payload: [String: Any] = [
            "id": id,
            "ok": ok,
            "message": message,
            "ts": Date().timeIntervalSince1970,
        ]
        if let data {
            payload["data"] = data
        }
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
