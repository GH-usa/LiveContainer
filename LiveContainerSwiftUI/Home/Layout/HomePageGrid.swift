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

    /// The grid for a page whose icons hold explicit
    /// places (2.0.0.101 free placement): `places` are
    /// canonical portrait places, parallel to `items`.
    /// A grid turned sideways (landscape) transposes
    /// each place, so gaps survive the turn; a widget
    /// keeps its span as drawn, and one whose span
    /// would run off the turned grid gets no origin
    /// (the caller falls back to packing then).
    init(items: [HomeItem], places: [Int], canonicalColumns: Int, columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
        let count = columns * rows
        var occupants: [Int?] = Array(repeating: nil, count: count)
        var origins: [Int?] = []
        for (index, item) in items.enumerated() {
            let span = item.gridSpan
            var placed: Int?
            if index < places.count {
                let canonical = places[index]
                let column = canonicalColumns > 0 ? canonical % canonicalColumns : 0
                let row = canonicalColumns > 0 ? canonical / canonicalColumns : 0
                let displayColumn = columns == canonicalColumns ? column : row
                let displayRow = columns == canonicalColumns ? row : column
                if displayColumn + span.columns <= columns, displayRow + span.rows <= rows {
                    placed = displayRow * columns + displayColumn
                }
            }
            if let placed {
                let row = placed / columns
                let column = placed % columns
                for r in row..<(row + span.rows) {
                    for c in column..<(column + span.columns) {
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
