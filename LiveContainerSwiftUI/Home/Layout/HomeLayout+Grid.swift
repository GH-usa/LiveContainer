//
//  HomeLayout+Grid.swift
//  LiveContainerSwiftUI
//

import CoreGraphics

extension HomeLayout {
    /// Where a page's icons sit on a screen: at their
    /// explicit places (2.0.0.101), gaps empty. A page
    /// whose places don't hold up, or a widget whose
    /// span runs off a turned grid, packs as before.
    func grid(forPage page: Int, on metrics: HomeMetrics) -> HomePageGrid {
        let items = page >= 0 && page < pages.count ? pages[page] : []
        if places.indices.contains(page), Self.placesAreValid(places[page], for: items) {
            let placed = HomePageGrid(items: items, places: places[page],
                                      canonicalColumns: Self.canonicalColumns,
                                      columns: metrics.columns, rows: metrics.rows)
            if placed.fitsAll {
                return placed
            }
        }
        return HomePageGrid(items: items, columns: metrics.columns, rows: metrics.rows)
    }

    /// A canonical place as this screen's grid counts
    /// it: itself in portrait, transposed turned
    /// sideways, so a gap stays a gap either way up.
    func displayPlace(_ canonical: Int, on metrics: HomeMetrics) -> Int {
        let column = canonical % Self.canonicalColumns
        let row = canonical / Self.canonicalColumns
        if metrics.columns == Self.canonicalColumns {
            return min(max(canonical, 0), metrics.iconsPerPage - 1)
        }
        return min(max(row, 0), metrics.columns - 1)
            + min(max(column, 0), metrics.rows - 1) * metrics.columns
    }

    /// A display place as the canonical grid counts
    /// it, the inverse of `displayPlace`.
    func canonicalPlace(_ display: Int, on metrics: HomeMetrics) -> Int {
        if metrics.columns == Self.canonicalColumns {
            return min(max(display, 0), Self.canonicalCapacity - 1)
        }
        let column = display % metrics.columns
        let row = display / metrics.columns
        return min(max(row, 0), Self.canonicalColumns - 1)
            + min(max(column, 0), Self.canonicalRows - 1) * Self.canonicalColumns
    }

    /// The center on screen of a canonical place on a
    /// page, span of its occupant included.
    func center(ofPage page: Int, place: Int, on metrics: HomeMetrics) -> CGPoint {
        let origin = metrics.iconCenter(at: displayPlace(place, on: metrics))
        guard let index = grid(forPage: page, on: metrics).item(covering: displayPlace(place, on: metrics)),
              pages.indices.contains(page), pages[page].indices.contains(index) else {
            return origin
        }
        // The occupant may start before this place (a
        // widget); its center is its own origin's.
        return center(ofPage: page, index: index, on: metrics)
    }

    /// The place on its page of the icon at `index`. One past the page's
    /// icons, or one that doesn't fit, takes the place an app added there
    /// would.
    func place(ofPage page: Int, index: Int, on metrics: HomeMetrics) -> Int {
        let grid = grid(forPage: page, on: metrics)
        if index >= 0, index < grid.origins.count, let origin = grid.origins[index] {
            return origin
        }
        if let free = firstFreePlace(onPage: page, span: (1, 1)) {
            return displayPlace(free, on: metrics)
        }
        return min(max(index, 0), metrics.iconsPerPage - 1)
    }

    /// The center on screen of the icon at `index` on a page. The signing
    /// widget's is the center of the places it spans (2.0.0.51).
    func center(ofPage page: Int, index: Int, on metrics: HomeMetrics) -> CGPoint {
        let origin = metrics.iconCenter(at: place(ofPage: page, index: index, on: metrics))
        guard page >= 0, page < pages.count, pages[page].indices.contains(index) else {
            return origin
        }
        let span = pages[page][index].gridSpan
        return CGPoint(
            x: origin.x + Double(span.columns - 1) * metrics.pitch.width / 2,
            y: origin.y + Double(span.rows - 1) * metrics.pitch.height / 2
        )
    }

    /// The frame the signing widget at `index` on a page draws in. The
    /// wide widget runs from its first spanned icon's top left to its
    /// last one's bottom right; the square one fills the places it
    /// spans whole, label room and all (2.0.0.73).
    func widgetFrame(ofPage page: Int, index: Int, on metrics: HomeMetrics) -> CGRect {
        let center = center(ofPage: page, index: index, on: metrics)
        guard page >= 0, page < pages.count, pages[page].indices.contains(index) else {
            return metrics.iconFrame(around: center)
        }
        let span = pages[page][index].gridSpan
        if span.rows == 2 && span.columns >= 2 {
            // Icon to icon, a two-row widget stopped at the second
            // row's icon bottoms and left the strip where that row's
            // names run empty under it: the tile read as floating in
            // its places. Cell to cell it fills them, its top on the
            // first row's icon tops, its bottom on the second row's
            // name bottoms, its sides on the columns' name edges.
            // The wide widget's rows divide the content height, so
            // they grow with the frame instead of clipping.
            let cell = metrics.cellCenter(at: place(ofPage: page, index: index, on: metrics))
            let width = Double(span.columns - 1) * metrics.pitch.width + metrics.cellWidth
            let height = metrics.pitch.height + metrics.cellHeight
            let midX = cell.x + Double(span.columns - 1) * metrics.pitch.width / 2
            let midY = cell.y + metrics.pitch.height / 2
            return CGRect(x: midX - width / 2, y: midY - height / 2, width: width, height: height)
        }
        let width = Double(span.columns - 1) * metrics.pitch.width + metrics.iconSize
        let height = Double(span.rows - 1) * metrics.pitch.height + metrics.iconSize
        return CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }
}
