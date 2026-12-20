//
//  HomePageGrid.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Where a page's icons sit in its grid, as iOS fills a page: in order from
/// the top left. Icons take one place each; the signing widget spans
/// several (2.0.0.51), and the icons after it flow into the places it
/// leaves, as iOS packs widgets and icons together. Each item takes the
/// first place, reading row by row, where everything it spans is free.
struct HomePageGrid: Equatable, Sendable {
    /// The grid's columns and rows.
    let columns: Int
    let rows: Int
    /// The place each icon starts at, by its position on the page: row by
    /// row, left to right, from 0. Nil for one that doesn't fit.
    let origins: [Int?]
    /// The icon covering each place, by its position on the page.
    private let occupants: [Int?]

    init(items: [HomeItem], columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
        let places = columns * rows
        var taken = [Bool](repeating: false, count: places)
        var occupants: [Int?] = Array(repeating: nil, count: places)
        var origins: [Int?] = []
        for (index, item) in items.enumerated() {
            let span = item.gridSpan
            var placed: Int?
            if span.columns <= columns, span.rows <= rows {
                outer: for row in 0...(rows - span.rows) {
                    for column in 0...(columns - span.columns) {
                        var fits = true
                        for r in row..<(row + span.rows) where fits {
                            for c in column..<(column + span.columns) where taken[r * columns + c] {
                                fits = false
                            }
                        }
                        if fits {
                            placed = row * columns + column
                            break outer
                        }
                    }
                }
            }
            if let placed {
                let row = placed / columns
                let column = placed % columns
                for r in row..<(row + span.rows) {
                    for c in column..<(column + span.columns) {
                        taken[r * columns + c] = true
                        occupants[r * columns + c] = index
                    }
                }
            }
            origins.append(placed)
        }
        self.origins = origins
        self.occupants = occupants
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
