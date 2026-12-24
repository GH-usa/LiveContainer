//
//  HomeItem.swift
//  LiveContainerSwiftUI
//

import Foundation

/// One thing on the Home Screen: an app inside zContainer, zContainer's own
/// Settings, or a folder of them. The layout saves each item as its `id`.
enum HomeItem: Hashable, Identifiable, Sendable {
    /// An installed app, by its key: its bundle ID and the folder it is
    /// installed in, as `bundleId:relativeBundlePath`. The key stays the same
    /// when the app is replaced by a new version or moved between private and
    /// shared storage, so the icon keeps its place.
    case app(String)

    /// zContainer's Settings. It can be moved but not removed.
    case settings

    /// The built-in SideStore, in the combined build. Like Settings, it
    /// can be moved but not removed. The standalone build carries no
    /// SideStore framework, and the layout drops this item there.
    case sidestore

    /// SourceBox （盒子）, in both builds (2.0.0.100):
    /// since 2.0.0.114 the alias for the box guest
    /// seeded from the bundled IPA, never the guest's
    /// own app item. Like Settings, it can be moved
    /// but not removed, and the layout brings it back
    /// when it goes missing; the guest behind it can
    /// be hidden or uninstalled and reseeded without
    /// the icon losing its place.
    case sourcebox

    /// A folder, by the id of its entry in the layout's `folders`.
    case folder(String)

    /// The signing widget, by an id naming its size and
    /// instance: `signing2x2-<uuid>` or `signing4x2-<uuid>`
    /// (2.0.0.51). It sits on the pages like an icon but
    /// spans several grid places, and never goes in the
    /// dock or a folder.
    case widget(String)

    /// The text the layout is saved as: `settings`, or `app:` and the app's key.
    var id: String {
        switch self {
        case .app(let key):
            "app:\(key)"
        case .settings:
            "settings"
        case .sidestore:
            "sidestore"
        case .sourcebox:
            "sourcebox"
        case .folder(let id):
            "folder:\(id)"
        case .widget(let id):
            "widget:\(id)"
        }
    }

    /// Whether this is a folder, which can't go into another folder.
    var isFolder: Bool {
        if case .folder = self {
            true
        } else {
            false
        }
    }

    /// Whether this is the signing widget.
    var isWidget: Bool {
        if case .widget = self {
            true
        } else {
            false
        }
    }

    /// The grid places this item spans: one for icons,
    /// 2 by 2 or 4 by 2 for the signing widget.
    var gridSpan: (columns: Int, rows: Int) {
        guard case .widget(let id) = self else {
            return (1, 1)
        }
        return id.hasPrefix("signing4x2") ? (4, 2) : (2, 2)
    }

    /// Reads an item from the text `id` makes. Returns nil for text that
    /// names no app, Settings or folder, such as a widget a layout saved
    /// before widgets were removed holds, which the layout then drops.
    init?(id: String) {
        if id == "settings" {
            self = .settings
        } else if id == "sidestore" {
            self = .sidestore
        } else if id == "sourcebox" {
            self = .sourcebox
        } else if id.hasPrefix("app:"), id.count > 4 {
            self = .app(String(id.dropFirst(4)))
        } else if id.hasPrefix("folder:"), id.count > 7 {
            self = .folder(String(id.dropFirst(7)))
        } else if id.hasPrefix("widget:"), id.count > 7 {
            self = .widget(String(id.dropFirst(7)))
        } else {
            return nil
        }
    }
}

extension HomeItem: Codable {
    /// Reads an item saved as its `id`.
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let id = try container.decode(String.self)
        guard let item = HomeItem(id: id) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "\(id) is not a Home Screen item")
        }
        self = item
    }

    /// Saves the item as its `id`, which keeps the saved layout short and readable.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}
