import Combine
import Foundation
import UIKit
import UniformTypeIdentifiers

final class SharePayload: ObservableObject {
    enum Kind {
        case loading
        case url(URL)
        case file(URL)
        case empty
        case failed(String)
    }

    @Published var kind: Kind = .loading

    var sharedURL: URL? {
        if case .url(let url) = kind {
            return url
        }
        return nil
    }
    
    static func load(from context: NSExtensionContext?) async throws -> SharePayload.Kind {
        guard let items = context?.inputItems as? [NSExtensionItem] else {
            return .empty
        }

        let providers = items.flatMap { $0.attachments ?? [] }
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
                if let url = item as? URL {
                    return url.isFileURL ? .file(url) : .url(url)
                }
                if let data = item as? Data, let string = String(data: data, encoding: .utf8), let url = Self.url(from: string) {
                    return url.isFileURL ? .file(url) : .url(url)
                }
                if let string = item as? String, let url = Self.url(from: string) {
                    return url.isFileURL ? .file(url) : .url(url)
                }
            }
        }

        // An IPA shared as data, with no file URL of its own
        // (.114): WeChat and its like hand over public.data
        // under a suggested .ipa/.tipa name, and the URL scan
        // above finds nothing, so no install action ever
        // showed for a real local IPA. Copy it into the app
        // group, where the host installs it by its contents
        // like any other local file, and deletes the copy
        // after. Only a suggested IPA name or the IPA type
        // itself qualifies, so an image or a document shared
        // as data is never taken for an app.
        for provider in providers {
            if let file = await Self.copiedSharedIPA(from: provider) {
                return .file(file)
            }
        }

        // Most Chinese apps (Douyin above all) share plain text
        // with the link inside it, not a URL attachment: the
        // URL-only scan above came back empty and the guest
        // opened with nothing to act on (2.0.0.58). Pull the
        // link out of the text so the guest gets it as its
        // open URL, the same as a URL share.
        for provider in providers {
            for type in [UTType.plainText, UTType.text, UTType.utf8PlainText] {
                guard provider.hasItemConformingToTypeIdentifier(type.identifier) else {
                    continue
                }
                let item = try await provider.loadItem(forTypeIdentifier: type.identifier)
                let text: String?
                if let string = item as? String {
                    text = string
                } else if let data = item as? Data {
                    text = String(data: data, encoding: .utf8)
                } else if let attributed = item as? NSAttributedString {
                    text = attributed.string
                } else {
                    text = nil
                }
                if let text, let url = Self.url(from: text) {
                    return .url(url)
                }
            }
        }
        return .empty
    }

    /// The app-group copy of an IPA a provider shares as
    /// data, or nil when the provider shares no IPA that
    /// way. The copy lands in LiveContainer/ShareInbox
    /// under its own folder; the host deletes it once the
    /// install ends, and copies a cancelled share left
    /// behind are swept once a day old.
    private static func copiedSharedIPA(from provider: NSItemProvider) async -> URL? {
        let ipaType = "com.apple.itunes.ipa"
        let suggestedName = provider.suggestedName ?? ""
        let nameExtension = (suggestedName as NSString).pathExtension.lowercased()
        let namesIPA = nameExtension == "ipa" || nameExtension == "tipa"
        let typeIdentifier: String
        if provider.hasItemConformingToTypeIdentifier(ipaType) {
            typeIdentifier = ipaType
        } else if namesIPA, provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            typeIdentifier = UTType.data.identifier
        } else {
            return nil
        }
        guard let groupURL = LCSharedUtils.appGroupPath() else {
            return nil
        }
        let shareInbox = groupURL.appendingPathComponent("LiveContainer/ShareInbox", isDirectory: true)
        sweepStaleSharedIPAs(in: shareInbox)
        let folder = shareInbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileName = sharedIPAFileName(suggestedName)
        let destination = folder.appendingPathComponent(fileName, isDirectory: false)
        return await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                // The file the provider lends is deleted once
                // this handler returns, so the copy is made
                // here, before resuming.
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    try FileManager.default.createDirectory(
                        at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// What to call a copied shared IPA: its suggested name
    /// when that names one file, with .ipa added when it
    /// carries no IPA extension, or a stand-in.
    private static func sharedIPAFileName(_ suggestedName: String) -> String {
        let name = (suggestedName as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 255 else {
            return "App.ipa"
        }
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "ipa" || ext == "tipa" ? name : name + ".ipa"
    }

    /// Deletes shared-IPA copies a day old or more: a share
    /// the person backed out of leaves its copy behind, and
    /// nothing else comes back for it.
    private static func sweepStaleSharedIPAs(in shareInbox: URL) {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: shareInbox, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        for folder in folders {
            let modified = (try? folder.resourceValues(
                forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, Date().timeIntervalSince(modified) >= 24 * 3600 {
                try? fm.removeItem(at: folder)
            }
        }
    }

    /// The URL a shared string names: the string itself when
    /// it is one, otherwise the first web link inside it.
    private static func url(from string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.scheme != nil {
            return url
        }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for match in detector.matches(in: trimmed, range: range) {
            if let url = match.url, let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }
}

struct ShareContainer: Identifiable, Hashable {
    let id: String
    let folderName: String
    let name: String
    let isShared: Bool
}

struct ShareApp: Identifiable, Hashable {
    let id: String
    let relativeBundlePath: String
    let displayName: String
    let bundleIdentifier: String
    let isShared: Bool
    let isHidden: Bool
    let isLocked: Bool
    let isJITNeeded: Bool
    let containers: [ShareContainer]
    let iconImage: UIImage?
    let lastLaunched: Date?
    let installationDate: Date?
    let isBuiltInSideStore: Bool

    var primaryContainer: ShareContainer? {
        containers.first
    }
}

struct ShareLaunchItem: Identifiable, Hashable {
    let app: ShareApp
    let container: ShareContainer

    var id: String {
        "\(app.id)|\(container.id)"
    }
}

struct ShareExtensionError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}
