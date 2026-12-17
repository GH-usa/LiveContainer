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

    /// The center on screen of the icon at `index` on a page.
    func center(ofPage page: Int, index: Int, on metrics: HomeMetrics) -> CGPoint {
        metrics.iconCenter(at: place(ofPage: page, index: index, on: metrics))
    }
}
