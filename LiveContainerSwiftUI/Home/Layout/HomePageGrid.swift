//
//  HomePageGrid.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Where a page's icons sit in its grid, as iOS fills a page: in order from
/// the top left, its nth icon in the nth place, each taking one place.
struct HomePageGrid: Equatable, Sendable {
    /// The grid's columns and rows.
    let columns: Int
    let rows: Int
    /// The place each icon is in, by its position on the page: row by row,
    /// left to right, from 0. Nil for one past the page's places.
    let origins: [Int?]
    /// The icon covering each place, by its position on the page.
    private let occupants: [Int?]

    init(items: [HomeItem], columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
        let places = columns * rows
        origins = items.indices.map { $0 < places ? $0 : nil }
        occupants = (0..<places).map { $0 < items.count ? $0 : nil }
    }

    /// Whether every icon fits.
    var fitsAll: Bool {
        origins.allSatisfy { $0 != nil }
    }

    /// The position on the page of the icon covering a place, or nil when it's
    /// free.
    func item(covering place: Int) -> Int? {
        guard place >= 0, place < occupants.count else {
            return nil
        }
        return occupants[place]
    }
}
