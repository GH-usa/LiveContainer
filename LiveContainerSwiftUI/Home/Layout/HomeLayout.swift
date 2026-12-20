//
//  HomeLayout.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Where everything sits: the pages, each holding up to 24 icons in order on
/// an iPhone and 30 on an iPad, the dock, holding up to 4 on an iPhone and
/// on an iPad as many as iPadOS's holds, and the folders, whose icons sit on
/// the pages or in the dock as an app's do. Like iOS, a page has no gaps;
/// icons fill it from the top left, as HomePageGrid places them.
/// HomeLayoutStorage saves it as JSON.
struct HomeLayout: Codable, Equatable, Sendable {
    /// How many icons fit in the dock: 4 on an iPhone, as on iOS, and on an
    /// iPad as many as iPadOS's dock holds there, 20 on most, whose icons
    /// shrink to fit across the screen. It is the device's, not the
    /// window's, so turning or resizing never pushes an icon out of the dock.
    static var dockCapacity: Int {
        SharedModel.isPhone ? 4 : HomePadDock.capacity(showsRecents: HomeDockRecents.isEnabled)
    }

    /// The pages, left to right. There is always at least one, even if empty.
    var pages: [[HomeItem]]
    /// The dock's icons, left to right.
    var dock: [HomeItem]
    /// The folders, by the id their icon carries.
    var folders: [String: HomeFolder]

    /// A layout with one empty page and Settings in the dock, which is where a
    /// first launch starts before the apps are added.
    init(pages: [[HomeItem]] = [[]], dock: [HomeItem] = [.settings], folders: [String: HomeFolder] = [:]) {
        self.pages = pages.isEmpty ? [[]] : pages
        self.dock = dock
        self.folders = folders
    }

    private enum CodingKeys: String, CodingKey {
        case pages
        case dock
        case folders
    }

    /// Reads a saved layout. One saved before folders came has none, and one
    /// saved while widgets were on the Home Screen holds their items and
    /// settings, which are dropped here rather than failing the read: the
    /// items are read as the text they were saved as and the ones naming no
    /// app, Settings or folder go, and the widget settings are not read at
    /// all.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pages = try container.decode([[String]].self, forKey: .pages).map { $0.compactMap(HomeItem.init(id:)) }
        dock = try container.decode([String].self, forKey: .dock).compactMap(HomeItem.init(id:))
        let savedFolders = try container.decodeIfPresent([String: SavedFolder].self, forKey: .folders) ?? [:]
        folders = savedFolders.mapValues { HomeFolder(name: $0.name, items: $0.items.compactMap(HomeItem.init(id:))) }
    }

    /// A folder as saved, its icons still the text they were saved as, so
    /// `init(from:)` can drop any naming no app, Settings or folder.
    private struct SavedFolder: Decodable {
        var name: String
        var items: [String]
    }

    /// The apps in Home Screen order: page by page, then the dock, each
    /// folder's apps where the folder is.
    var appKeysInOrder: [String] {
        (pages.flatMap { $0 } + dock).flatMap(contents).compactMap { item in
            if case .app(let key) = item {
                key
            } else {
                nil
            }
        }
    }

    /// An icon, or the icons in it when it is a folder.
    private func contents(of item: HomeItem) -> [HomeItem] {
        if case .folder(let id) = item {
            folders[id]?.items ?? []
        } else {
            [item]
        }
    }

    /// Whether an icon is in the dock, or in a folder there.
    func isInDock(_ item: HomeItem) -> Bool {
        dock.contains { $0 == item || contents(of: $0).contains(item) }
    }

    /// Where an item is, or nil when it isn't in the layout: on a page, in
    /// the dock, or in a folder.
    func slot(of item: HomeItem) -> HomeSlot? {
        if let index = dock.firstIndex(of: item) {
            return .dock(index)
        }
        for (page, items) in pages.enumerated() {
            if let index = items.firstIndex(of: item) {
                return .page(page, index: index)
            }
        }
        for (id, folder) in folders {
            if let index = folder.items.firstIndex(of: item) {
                return .folder(id, index: index)
            }
        }
        return nil
    }

    /// The slot a new app takes: the first free one across the pages
    /// in order, so an app installed after an uninstall fills the
    /// gap the uninstall left instead of landing at the very end
    /// (2.0.0.35). Pages fill in order, so the first page with room
    /// holds the first empty slot, right after its last icon. Only
    /// when every page is full does the app start a new page.
    /// Icons already placed never move for this.
    var nextFreeSlot: HomeSlot {
        for (page, items) in pages.enumerated() where fits(items + [.app("")]) {
            return .page(page, index: items.count)
        }
        return .page(pages.count, index: 0)
    }

    /// The grids a page has to fit, which iOS lays its icons out in: an
    /// iPhone's 4 by 6; an iPad's 5 by 6 in portrait and 6 by 5 in
    /// landscape.
    static var gridShapes: [(columns: Int, rows: Int)] {
        SharedModel.isPhone ? [(4, 6)] : [(5, 6), (6, 5)]
    }

    /// Whether a page's items all fit on it, either way up.
    func fits(_ items: [HomeItem]) -> Bool {
        Self.gridShapes.allSatisfy { shape in
            HomePageGrid(items: items, columns: shape.columns, rows: shape.rows).fitsAll
        }
    }

    /// Adds an item where iOS puts a new app: `nextFreeSlot`.
    mutating func append(_ item: HomeItem) {
        insert(item, at: nextFreeSlot)
    }

    /// Takes an item out, wherever it is, a folder included. The page or
    /// folder it leaves can end up empty; `removeEmptyPages()` and
    /// `removeEmptyFolders()` tidy that up.
    mutating func remove(_ item: HomeItem) {
        dock.removeAll { $0 == item }
        for page in pages.indices {
            pages[page].removeAll { $0 == item }
        }
        for id in Array(folders.keys) {
            folders[id]?.items.removeAll { $0 == item }
        }
    }

    /// Puts an item at a slot, moving the icons after it along. A page that
    /// overflows pushes its last icon onto the start of the next page, adding
    /// one when needed. A position past the end of a page, the dock or a
    /// folder means its end. Returns false, leaving the layout as it was, when
    /// the dock is full or a folder would go into a folder. An item for a
    /// folder that's gone takes the next free slot instead.
    @discardableResult
    mutating func insert(_ item: HomeItem, at slot: HomeSlot) -> Bool {
        switch slot {
        case .dock(let index):
            // The signing widget never goes in the dock (2.0.0.51).
            guard !item.isWidget, dock.count < Self.dockCapacity else {
                return false
            }
            dock.insert(item, at: min(max(index, 0), dock.count))
        case .page(let page, let index):
            let page = max(page, 0)
            while pages.count <= page {
                pages.append([])
            }
            pages[page].insert(item, at: min(max(index, 0), pages[page].count))
            spill(from: page)
        case .folder(let id, let index):
            // Folders hold icons only: no folders, no widget (2.0.0.51).
            guard !item.isFolder, !item.isWidget else {
                return false
            }
            guard let count = folders[id]?.items.count else {
                append(item)
                return true
            }
            folders[id]?.items.insert(item, at: min(max(index, 0), count))
        }
        return true
    }

    /// Makes a folder where `target` is, on a page or in the dock, holding
    /// `target` and then `item`, which leaves wherever it was. Returns the
    /// folder's icon, or nil, leaving the layout as it was, when `target` isn't
    /// on a page or in the dock, or either is a folder.
    mutating func makeFolder(of target: HomeItem, adding item: HomeItem, named name: String) -> HomeItem? {
        guard target != item, !target.isFolder, !item.isFolder, !target.isWidget, !item.isWidget else {
            return nil
        }
        var updated = self
        updated.remove(item)
        let id = UUID().uuidString
        let folder = HomeItem.folder(id)
        switch updated.slot(of: target) {
        case .dock(let index)?:
            updated.dock[index] = folder
        case .page(let page, let index)?:
            updated.pages[page][index] = folder
        case .folder?, nil:
            return nil
        }
        updated.folders[id] = HomeFolder(name: name, items: [target, item])
        self = updated
        return folder
    }

    /// Removes the folders with no icons left, and their icons.
    mutating func removeEmptyFolders() {
        let empty = Set(folders.filter { $0.value.items.isEmpty }.keys)
        guard !empty.isEmpty else {
            return
        }
        folders = folders.filter { !empty.contains($0.key) }
        let isEmptyFolder = { (item: HomeItem) -> Bool in
            if case .folder(let id) = item {
                empty.contains(id)
            } else {
                false
            }
        }
        dock.removeAll(where: isEmptyFolder)
        for page in pages.indices {
            pages[page].removeAll(where: isEmptyFolder)
        }
    }

    /// The layout with an item moved to a slot, as it would look if dropped
    /// there. Empty pages stay, so the pages don't shift under the finger while
    /// the item is being dragged.
    func moving(_ item: HomeItem, to slot: HomeSlot) -> HomeLayout {
        var moved = self
        moved.remove(item)
        if !moved.insert(item, at: slot), let origin = self.slot(of: item) {
            // The dock was full: leave the item where it was.
            moved.insert(item, at: origin)
        }
        return moved
    }

    /// The layout with an item moved to a slot and the items that joined it
    /// right after it, in order, as iOS puts down a stack of icons. One that
    /// doesn't fit there, past a full dock or a folder in a folder, goes to
    /// the next free place instead.
    func moving(_ item: HomeItem, with extras: [HomeItem], to slot: HomeSlot) -> HomeLayout {
        guard !extras.isEmpty else {
            return moving(item, to: slot)
        }
        var moved = self
        for extra in extras {
            moved.remove(extra)
        }
        moved = moved.moving(item, to: slot)
        guard var last = moved.slot(of: item) else {
            return moved
        }
        for extra in extras {
            if moved.insert(extra, at: last.following) {
                last = moved.slot(of: extra) ?? last.following
            } else {
                moved.append(extra)
            }
        }
        return moved
    }

    /// Removes the pages that have no icons left, keeping at least one page.
    mutating func removeEmptyPages() {
        pages.removeAll { $0.isEmpty }
        if pages.isEmpty {
            pages = [[]]
        }
    }

    /// Brings the layout in line with the apps the Home Screen shows. Apps that
    /// were removed or hidden leave their slot or their folder, apps not yet
    /// placed take the next free slot in the order given, and Settings comes
    /// back if it went missing. Icons listed twice keep their first place.
    /// Folders left with nothing in them go, as do any no icon stands for.
    /// Rewrites app keys in place (2.0.0.57): an Android
    /// app whose shell moved to Android/Apps carries a
    /// new key; remapping its old key keeps the icon
    /// exactly where it sat, folders included.
    mutating func remapAppKeys(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        func remap(_ item: HomeItem) -> HomeItem {
            if case .app(let key) = item, let newKey = map[key] {
                return .app(newKey)
            }
            return item
        }
        pages = pages.map { $0.map(remap) }
        dock = dock.map(remap)
        folders = folders.mapValues { folder in
            var folder = folder
            folder.items = folder.items.map(remap)
            return folder
        }
    }

    mutating func reconcile(withAppKeys keys: [String]) {
        let shown = Set(keys)
        var placed = Set<HomeItem>()
        let savedFolders = folders
        var keptFolders: [String: HomeFolder] = [:]
        func keepsInFolder(_ item: HomeItem) -> Bool {
            switch item {
            case .app(let key):
                shown.contains(key) && placed.insert(item).inserted
            case .settings:
                placed.insert(item).inserted
            case .sidestore:
                ZCSideStoreSupport.isAvailable && placed.insert(item).inserted
            case .folder, .widget:
                false
            }
        }
        func keeps(_ item: HomeItem) -> Bool {
            switch item {
            case .app(let key):
                return shown.contains(key) && placed.insert(item).inserted
            case .settings:
                return placed.insert(item).inserted
            case .sidestore:
                return ZCSideStoreSupport.isAvailable && placed.insert(item).inserted
            case .widget:
                // The signing widget's tile stays only
                // while the Widget app is installed
                // (2.0.0.51); its key carries its bundle ID.
                return shown.contains { $0.hasPrefix("com.jonny.widget:") } && placed.insert(item).inserted
            case .folder(let id):
                guard keptFolders[id] == nil, var folder = savedFolders[id] else {
                    return false
                }
                folder.items = folder.items.filter(keepsInFolder)
                guard !folder.items.isEmpty else {
                    return false
                }
                keptFolders[id] = folder
                return true
            }
        }
        dock = dock.filter(keeps)
        for page in pages.indices {
            pages[page] = pages[page].filter(keeps)
        }
        folders = keptFolders

        // A layout saved by a different build could hold more than fits.
        while dock.count > Self.dockCapacity {
            let extra = dock.removeLast()
            append(extra)
        }
        var page = 0
        while page < pages.count {
            spill(from: page)
            page += 1
        }

        removeEmptyPages()
        if !placed.contains(.settings) {
            if dock.count < Self.dockCapacity {
                dock.append(.settings)
            } else {
                append(.settings)
            }
        }
        // The combined build's SideStore joins the dock once, the way
        // Settings comes back when it went missing. Existing layouts
        // gain it on their next reconcile; where the user moves it
        // after that is kept, as `placed` then holds it.
        if ZCSideStoreSupport.isAvailable, !placed.contains(.sidestore) {
            if dock.count < Self.dockCapacity {
                dock.append(.sidestore)
            } else {
                append(.sidestore)
            }
        }
        for key in keys where placed.insert(.app(key)).inserted {
            append(.app(key))
        }
    }

    /// Moves a page's overflow onto the following pages: as many of its last
    /// items as it takes for it to fit, and on from there while the next page
    /// overflows in turn.
    /// Puts the built-in shortcuts in the dock after
    /// Settings, in the order given, for a layout saved
    /// before they existed. Icons the dock then overflows
    /// move to the front of the first page, in their order.
    mutating func placeShortcutsInDock(_ keys: [String]) {
        let items = keys.map(HomeItem.app)
        for item in items {
            remove(item)
        }
        // After SideStore where the combined build docks it,
        // else after Settings.
        let anchor = dock.firstIndex(of: .sidestore) ?? dock.firstIndex(of: .settings) ?? -1
        dock.insert(contentsOf: items, at: anchor + 1)
        var evicted: [HomeItem] = []
        while dock.count > Self.dockCapacity {
            guard let index = dock.lastIndex(where: { $0 != .settings && !items.contains($0) }) else {
                break
            }
            evicted.append(dock.remove(at: index))
        }
        for item in evicted {
            insert(item, at: .page(0, index: 0))
        }
        removeEmptyPages()
    }

    private mutating func spill(from page: Int) {
        var page = page
        while page < pages.count, !fits(pages[page]) {
            // A page keeps its first item, which always fits on its own.
            while !fits(pages[page]), pages[page].count > 1 {
                let overflow = pages[page].removeLast()
                if page + 1 == pages.count {
                    pages.append([])
                }
                pages[page + 1].insert(overflow, at: 0)
            }
            page += 1
        }
    }
}
