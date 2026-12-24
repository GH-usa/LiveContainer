import Foundation

/// One shared payload parked by the share extension.
/// Mirrored in ShareExtension/ShareViewController.swift —
/// keep the shape in sync.
struct SharedItem: Codable {
    var type: String
    var value: String
}

/// Drains the share extension's app-group queue (1.0.57):
/// shared IPA files enter the batch import-install queue
/// on the downloads page; shared links/text go through the
/// same link handling as sourcebox:// deep links (download
/// links download, source links are added as sources).
/// The extension parks files under SourceBoxShareInbox in the
/// Zeus group container; the engine deletes each parked copy
/// after its import finishes. Parked APK files from older
/// extension builds are dropped here (1.0.70).
enum ShareInbox {
    static let appGroup = "group.app.reiko.zeus"
    static let pendingQueueKey = "sourcebox.shareQueue"
    static let inboxFolder = "SourceBoxShareInbox"

    /// Returns the tab to surface, or nil when the queue was
    /// empty. Files win over links for the landing tab.
    @MainActor
    static func drain(store: SourceStore, downloads: DownloadEngine) -> SourceBoxTab? {
        guard let defaults = UserDefaults(suiteName: appGroup),
              let data = defaults.data(forKey: pendingQueueKey),
              let queue = try? JSONDecoder().decode([SharedItem].self, from: data),
              !queue.isEmpty else { return nil }
        defaults.removeObject(forKey: pendingQueueKey)
        defaults.synchronize()

        var landing: SourceBoxTab?
        let fileNames = queue.filter { $0.type == "file" }.map(\.value)
        if !fileNames.isEmpty,
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            let inbox = container.appendingPathComponent(inboxFolder, isDirectory: true)
            let urls = fileNames
                .map { inbox.appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            // Inbox files are deleted by the engine after each
            // import copy finishes (see DownloadEngine).
            // Non-IPA parked files (APKs from older extension
            // builds) are dropped so the inbox never grows.
            for url in urls where url.pathExtension.lowercased() != "ipa" {
                try? FileManager.default.removeItem(at: url)
            }
            if downloads.enqueueLocalFiles(urls) > 0 {
                landing = .downloads
            }
        }
        for item in queue where item.type != "file" {
            if let tab = ZCSourceBoxState.handleSharedLink(item.value, store: store, downloads: downloads),
               landing == nil {
                landing = tab
            }
        }
        return landing
    }
}
