//
//  HomeLayout.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Where everything sits: the pages, each holding up to 24 icons on
/// an iPhone and 30 on an iPad, the dock, holding up to 4 on an iPhone and
/// on an iPad as many as iPadOS's holds, and the folders, whose icons sit on
/// the pages or in the dock as an app's do. Since 2.0.0.101 a page icon
/// holds an explicit grid place (`places`, canonical portrait reading
/// order, parallel to `pages`), so icons can sit on any place with gaps
/// left empty, as on a real iOS Home Screen; a layout saved before that
/// has no places and its order maps onto the packed places, losing no
/// icon. Each page's items stay sorted by place, so an item's index is
/// its reading-order position. HomeLayoutStorage saves it as JSON.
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
    /// The grid place each page icon holds, parallel to
    /// `pages` (2.0.0.101): canonical portrait places,
    /// reading order from 0, gaps simply absent.
    var places: [[Int]]
    /// The dock's icons, left to right.
    var dock: [HomeItem]
    /// The folders, by the id their icon carries.
    var folders: [String: HomeFolder]

    /// A layout with one empty page and Settings in the dock, which is where a
    /// first launch starts before the apps are added.
    init(pages: [[HomeItem]] = [[]], dock: [HomeItem] = [.settings], folders: [String: HomeFolder] = [:], places: [[Int]]? = nil) {
        self.pages = pages.isEmpty ? [[]] : pages
        self.dock = dock
        self.folders = folders
        if let places, places.count == self.pages.count,
           zip(places, self.pages).allSatisfy({ $0.count == $1.count }) {
            self.places = places
        } else {
            self.places = self.pages.map { Self.packedPlaces(for: $0) }
        }
        for page in self.pages.indices {
            sortPage(page)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case pages
        case places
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
        let savedPages = try container.decode([[String]].self, forKey: .pages)
        let savedPlaces = try container.decodeIfPresent([[Int]].self, forKey: .places)
        pages = []
        places = []
        for (page, ids) in savedPages.enumerated() {
            var items: [HomeItem] = []
            var pagePlaces: [Int] = []
            let aligned = savedPlaces.flatMap { $0.indices.contains(page) && $0[page].count == ids.count ? $0[page] : nil }
            for (index, id) in ids.enumerated() {
                guard let item = HomeItem(id: id) else {
                    continue
                }
                items.append(item)
                pagePlaces.append(aligned?[index] ?? -1)
            }
            // A page saved before free placement (or one
            // whose places don't hold up) maps its order
            // onto the packed places: no icon is lost and
            // none moves from where it showed (2.0.0.101).
            if aligned == nil || !Self.placesAreValid(pagePlaces, for: items) {
                pagePlaces = Self.packedPlaces(for: items)
            }
            pages.append(items)
            places.append(pagePlaces)
        }
        if pages.isEmpty {
            pages = [[]]
            places = [[]]
        }
        dock = try container.decode([String].self, forKey: .dock).compactMap(HomeItem.init(id:))
        let savedFolders = try container.decodeIfPresent([String: SavedFolder].self, forKey: .folders) ?? [:]
        folders = savedFolders.mapValues { HomeFolder(name: $0.name, items: $0.items.compactMap(HomeItem.init(id:))) }
        for page in pages.indices {
            sortPage(page)
        }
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

    /// The slot a new app takes: the first free grid
    /// place across the pages in order, so an app
    /// installed after an uninstall fills the gap the
    /// uninstall left instead of landing at the very
    /// end (2.0.0.35, free places since 2.0.0.101).
    /// Only when every page is full does the app start
    /// a new page. Icons already placed never move.
    var nextFreeSlot: HomeSlot {
        for page in pages.indices {
            if let place = firstFreePlace(onPage: page, span: (1, 1)) {
                return .pagePlace(page, place: place)
            }
        }
        return .pagePlace(pages.count, place: 0)
    }

    /// The canonical (portrait) grid a page's places
    /// count in: an iPhone's 4 by 6, an iPad's 5 by 6.
    static var canonicalColumns: Int { gridShapes[0].columns }
    static var canonicalRows: Int { gridShapes[0].rows }
    static var canonicalCapacity: Int { canonicalColumns * canonicalRows }

    /// The packed places for a page's items in order:
    /// each takes the first place its span fits, as a
    /// page showed before free placement.
    static func packedPlaces(for items: [HomeItem]) -> [Int] {
        let grid = HomePageGrid(items: items, columns: canonicalColumns, rows: canonicalRows)
        return grid.origins.enumerated().map { index, origin in
            origin ?? min(index, canonicalCapacity - 1)
        }
    }

    /// Whether explicit places hold up for a page's
    /// items: in range, spans inside the canonical
    /// grid, nothing overlapping.
    static func placesAreValid(_ places: [Int], for items: [HomeItem]) -> Bool {
        guard places.count == items.count else {
            return false
        }
        var taken = Set<Int>()
        for (item, place) in zip(items, places) {
            let span = item.gridSpan
            let column = place % canonicalColumns
            let row = place / canonicalColumns
            guard place >= 0, column + span.columns <= canonicalColumns,
                  row + span.rows <= canonicalRows else {
                return false
            }
            for r in row..<(row + span.rows) {
                for c in column..<(column + span.columns) {
                    guard taken.insert(r * canonicalColumns + c).inserted else {
                        return false
                    }
                }
            }
        }
        return true
    }

    /// The places a page's icons cover, spans included.
    func coveredPlaces(onPage page: Int) -> Set<Int> {
        guard pages.indices.contains(page), places.indices.contains(page) else {
            return []
        }
        var covered = Set<Int>()
        for (item, place) in zip(pages[page], places[page]) {
            let span = item.gridSpan
            let column = place % Self.canonicalColumns
            let row = place / Self.canonicalColumns
            for r in row..<(row + span.rows) {
                for c in column..<(column + span.columns) {
                    covered.insert(r * Self.canonicalColumns + c)
                }
            }
        }
        return covered
    }

    /// The first free place on a page where a span
    /// fits whole, reading order, or nil when none.
    func firstFreePlace(onPage page: Int, span: (columns: Int, rows: Int)) -> Int? {
        guard span.columns <= Self.canonicalColumns, span.rows <= Self.canonicalRows else {
            return nil
        }
        let covered = coveredPlaces(onPage: page)
        for row in 0...(Self.canonicalRows - span.rows) where span.rows <= Self.canonicalRows {
            for column in 0...(Self.canonicalColumns - span.columns) where span.columns <= Self.canonicalColumns {
                var free = true
                for r in row..<(row + span.rows) where free {
                    for c in column..<(column + span.columns) where covered.contains(r * Self.canonicalColumns + c) {
                        free = false
                    }
                }
                if free {
                    return row * Self.canonicalColumns + column
                }
            }
        }
        return nil
    }

    /// The grid place an item holds on its page, or nil
    /// when it isn't on one.
    func place(of item: HomeItem) -> (page: Int, place: Int)? {
        for (page, items) in pages.enumerated() {
            if let index = items.firstIndex(of: item), places.indices.contains(page),
               places[page].indices.contains(index) {
                return (page, places[page][index])
            }
        }
        return nil
    }

    /// Keeps a page's items sorted by place, so index
    /// stays reading order. Repairs a page whose
    /// places fell out of step by packing it.
    mutating func sortPage(_ page: Int) {
        guard pages.indices.contains(page) else {
            return
        }
        if !places.indices.contains(page) || places[page].count != pages[page].count
            || !Self.placesAreValid(places[page], for: pages[page]) {
            while places.count <= page {
                places.append([])
            }
            places[page] = Self.packedPlaces(for: pages[page])
        }
        let paired = zip(pages[page], places[page]).sorted { $0.1 < $1.1 }
        pages[page] = paired.map(\.0)
        places[page] = paired.map(\.1)
    }

    /// Packs a page's icons from the top left in their
    /// current order, gaps closed. Only for pages an
    /// overflow or an applied layout left unplaceable;
    /// ordinary moves keep their gaps (2.0.0.101).
    mutating func repackPage(_ page: Int) {
        guard pages.indices.contains(page) else {
            return
        }
        while places.count <= page {
            places.append([])
        }
        places[page] = Self.packedPlaces(for: pages[page])
        sortPage(page)
    }

    /// Makes room for a page index, pages and places
    /// together.
    mutating func ensurePage(_ page: Int) {
        while pages.count <= page {
            pages.append([])
        }
        while places.count <= page {
            places.append([])
        }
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

    /// Adds an item at the first free place its span
    /// fits, across the pages in order; a new page
    /// when none does. Placed icons never move.
    mutating func append(_ item: HomeItem) {
        for page in pages.indices {
            if let place = firstFreePlace(onPage: page, span: item.gridSpan) {
                insertAtPlace(item, page: page, place: place)
                return
            }
        }
        ensurePage(pages.count)
        insertAtPlace(item, page: pages.count - 1, place: 0)
    }

    /// Puts an item on a page at an explicit place,
    /// which must be free for its span; the page
    /// stays sorted by place.
    mutating func insertAtPlace(_ item: HomeItem, page: Int, place: Int) {
        let page = max(page, 0)
        ensurePage(page)
        let index = places[page].firstIndex { $0 > place } ?? pages[page].count
        pages[page].insert(item, at: index)
        places[page].insert(place, at: index)
    }

    /// Takes an item out, wherever it is, a folder included. The page or
    /// folder it leaves can end up empty; `removeEmptyPages()` and
    /// `removeEmptyFolders()` tidy that up.
    mutating func remove(_ item: HomeItem) {
        dock.removeAll { $0 == item }
        for page in pages.indices {
            while let index = pages[page].firstIndex(of: item) {
                pages[page].remove(at: index)
                if places.indices.contains(page), places[page].indices.contains(index) {
                    places[page].remove(at: index)
                }
            }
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
            ensurePage(page)
            let index = min(max(index, 0), pages[page].count)
            if index >= pages[page].count, let place = firstFreePlace(onPage: page, span: item.gridSpan) {
                // Past the end means the first free place
                // (2.0.0.101): gaps elsewhere stay.
                insertAtPlace(item, page: page, place: place)
            } else {
                // An insertion among icons (a full page,
                // a stack landing, an accessibility move):
                // order decides and the page packs, as it
                // did before free placement. Ordinary
                // drops land on places and never come here.
                pages[page].insert(item, at: index)
                places[page].insert(0, at: index)
                repackPage(page)
                spill(from: page)
            }
        case .pagePlace(let page, let place):
            return insertAtLandingPlace(item, page: page, place: place)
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

    /// Lands an item on a page at a grid place
    /// (2.0.0.101): a free place takes it as it is,
    /// gaps elsewhere untouched. An occupied place
    /// shifts the run of icons from there to the
    /// nearest gap one place along, as iOS makes room,
    /// so a packed page still reorders and a gapped
    /// page keeps its other gaps. A widget, or a page
    /// holding one, keeps the old insertion-and-pack,
    /// spans being no chain to shift. A page full to
    /// the end spills its last icon forward, as
    /// before. Always lands somewhere; returns true.
    @discardableResult
    mutating func insertAtLandingPlace(_ item: HomeItem, page: Int, place: Int) -> Bool {
        let page = max(page, 0)
        ensurePage(page)
        let span = item.gridSpan
        let column = min(max(place % Self.canonicalColumns, 0), Self.canonicalColumns - span.columns)
        let row = min(max(place / Self.canonicalColumns, 0), Self.canonicalRows - span.rows)
        let place = row * Self.canonicalColumns + column
        let covered = coveredPlaces(onPage: page)
        var spanFree = true
        for r in row..<(row + span.rows) {
            for c in column..<(column + span.columns) where covered.contains(r * Self.canonicalColumns + c) {
                spanFree = false
            }
        }
        if spanFree {
            insertAtPlace(item, page: page, place: place)
            return true
        }
        if item.isWidget || pages[page].contains(where: \.isWidget) {
            let index = places[page].firstIndex { $0 >= place } ?? pages[page].count
            pages[page].insert(item, at: index)
            places[page].insert(place, at: index)
            repackPage(page)
            spill(from: page)
            return true
        }
        // Shift the occupied run to the nearest gap,
        // forward first, then back.
        var gap = place
        while gap < Self.canonicalCapacity, covered.contains(gap) {
            gap += 1
        }
        if gap < Self.canonicalCapacity {
            for index in pages[page].indices where places[page][index] >= place && places[page][index] < gap {
                places[page][index] += 1
            }
            insertAtPlace(item, page: page, place: place)
            sortPage(page)
            return true
        }
        gap = place
        while gap >= 0, covered.contains(gap) {
            gap -= 1
        }
        if gap >= 0 {
            for index in pages[page].indices where places[page][index] > gap && places[page][index] <= place {
                places[page][index] -= 1
            }
            insertAtPlace(item, page: page, place: place)
            sortPage(page)
            return true
        }
        // The page is full: insertion order decides and
        // the last icon spills to the next page.
        let index = places[page].firstIndex { $0 >= place } ?? pages[page].count
        pages[page].insert(item, at: index)
        places[page].insert(place, at: index)
        repackPage(page)
        spill(from: page)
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
        case .folder?, .pagePlace?, nil:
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
            for index in pages[page].indices.reversed() where isEmptyFolder(pages[page][index]) {
                pages[page].remove(at: index)
                if places.indices.contains(page), places[page].indices.contains(index) {
                    places[page].remove(at: index)
                }
            }
        }
    }

    /// The layout with an item moved to a slot, as it would look if dropped
    /// there. Empty pages stay, so the pages don't shift under the finger while
    /// the item is being dragged.
    func moving(_ item: HomeItem, to slot: HomeSlot) -> HomeLayout {
        var moved = self
        let originPlace = place(of: item)
        moved.remove(item)
        if !moved.insert(item, at: slot) {
            // The dock was full: leave the item where it
            // was, on its own place when it had one.
            if let originPlace {
                moved.insertAtPlace(item, page: originPlace.page, place: originPlace.place)
            } else if let origin = self.slot(of: item) {
                moved.insert(item, at: origin)
            }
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
        var lastItem = item
        moved = moved.moving(item, to: slot)
        guard var last = moved.slot(of: item) else {
            return moved
        }
        for extra in extras {
            // On a page the stack lands place by place
            // after the first (2.0.0.101), shifting to
            // the nearest gap like any landing; in the
            // dock or a folder it follows in order.
            if let landed = moved.place(of: lastItem) {
                moved.insertAtLandingPlace(extra, page: landed.page, place: landed.place + 1)
                lastItem = extra
                last = moved.slot(of: extra) ?? last
            } else if moved.insert(extra, at: last.following) {
                lastItem = extra
                last = moved.slot(of: extra) ?? last.following
            } else {
                moved.append(extra)
                lastItem = extra
            }
        }
        return moved
    }

    /// Removes the pages that have no icons left, keeping at least one page.
    mutating func removeEmptyPages() {
        let kept = pages.indices.filter { !pages[$0].isEmpty }
        pages = kept.map { pages[$0] }
        places = kept.map { places.indices.contains($0) ? places[$0] : [] }
        if pages.isEmpty {
            pages = [[]]
            places = [[]]
        }
    }

    /// Brings the layout in line with the apps the Home Screen shows. Apps that
    /// were removed or hidden leave their slot or their folder, apps not yet
    /// placed take the next free slot in the order given, and Settings and
    /// the box come back if they went missing. Icons listed twice keep their
    /// first place. Folders left with nothing in them go, as do any no icon
    /// stands for. The box guest's own app item never stands beside its
    /// `.sourcebox` alias (2.0.0.114): a layout an older build saved with
    /// both, or a guest installed beside the alias, reconciles to the
    /// alias alone, in the alias's place.
    mutating func reconcile(withAppKeys keys: [String]) {
        let shown = Set(keys.filter { !BundledSourceBox.isGuestKey($0) })
        var placed = Set<HomeItem>()
        let savedFolders = folders
        var keptFolders: [String: HomeFolder] = [:]
        func keepsInFolder(_ item: HomeItem) -> Bool {
            switch item {
            case .app(let key):
                shown.contains(key) && placed.insert(item).inserted
            case .settings, .sourcebox:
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
            case .settings, .sourcebox:
                return placed.insert(item).inserted
            case .sidestore:
                return ZCSideStoreSupport.isAvailable && placed.insert(item).inserted
            case .widget:
                // The signing widget's tile is the combined
                // build's own (2.0.0.100): the standalone
                // build drops it here, Widget app or not.
                // In the combined build it stays only while
                // the Widget app is installed (2.0.0.51);
                // its key carries its bundle ID.
                return ZCSideStoreSupport.isAvailable
                    && shown.contains { $0.hasPrefix("com.jonny.widget:") }
                    && placed.insert(item).inserted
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
            var keptItems: [HomeItem] = []
            var keptPlaces: [Int] = []
            for (index, item) in pages[page].enumerated() where keeps(item) {
                keptItems.append(item)
                keptPlaces.append(places.indices.contains(page) && places[page].indices.contains(index)
                    ? places[page][index] : -1)
            }
            pages[page] = keptItems
            while places.count <= page {
                places.append([])
            }
            places[page] = Self.placesAreValid(keptPlaces, for: keptItems)
                ? keptPlaces : Self.packedPlaces(for: keptItems)
            sortPage(page)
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
        // The box joins the same way in both builds
        // (2.0.0.100): an existing layout gains it on its
        // next reconcile, in the dock where there's room
        // and on the pages where there isn't, and where
        // the user moves it after that is kept.
        if !placed.contains(.sourcebox) {
            if dock.count < Self.dockCapacity {
                dock.append(.sourcebox)
            } else {
                append(.sourcebox)
            }
        }
        for key in keys where !BundledSourceBox.isGuestKey(key)
            && placed.insert(.app(key)).inserted {
            append(.app(key))
        }
    }

    /// Moves a page's overflow onto the following pages: as many of its last
    /// items as it takes for it to fit, and on from there while the next page
    /// overflows in turn.
    private mutating func spill(from page: Int) {
        var page = page
        while page < pages.count, !fits(pages[page]) {
            // A page keeps its first item, which always fits on its own.
            while !fits(pages[page]), pages[page].count > 1 {
                let overflow = pages[page].removeLast()
                if places.indices.contains(page), !places[page].isEmpty {
                    places[page].removeLast()
                }
                ensurePage(page + 1)
                pages[page + 1].insert(overflow, at: 0)
                places[page + 1].insert(0, at: 0)
            }
            // An overflowed page packs again (2.0.0.101):
            // it only happens to a layout another screen
            // size or an applied layout overfilled.
            repackPage(page)
            if page + 1 < pages.count {
                repackPage(page + 1)
            }
            page += 1
        }
    }
}
