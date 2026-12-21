//
//  HomeLayout+Grid.swift
//  LiveContainerSwiftUI
//

import CoreGraphics

extension HomeLayout {
    /// Where a page's icons sit on a screen.
    func grid(forPage page: Int, on metrics: HomeMetrics) -> HomePageGrid {
        let items = page >= 0 && page < pages.count ? pages[page] : []
        return HomePageGrid(items: items, columns: metrics.columns, rows: metrics.rows)
    }

    /// The place on its page of the icon at `index`. One past the page's
    /// icons, or one that doesn't fit, takes the place an app added there
    /// would.
    func place(ofPage page: Int, index: Int, on metrics: HomeMetrics) -> Int {
        let grid = grid(forPage: page, on: metrics)
        if index >= 0, index < grid.origins.count, let origin = grid.origins[index] {
            return origin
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
