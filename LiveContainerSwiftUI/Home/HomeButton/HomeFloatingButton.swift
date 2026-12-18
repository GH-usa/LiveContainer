//
//  HomeFloatingButton.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// The "show the Home button in apps" switch, shared by Settings, the Home
/// Screen and TweakLoader. It lives in the app group's defaults, the one
/// store guests can read; builds before it moved there wrote the host's
/// standard defaults, which `migrateIfNeeded()` copies over once.
enum HomeButtonSetting {
    /// The defaults key, which TweakLoader reads as the same string.
    static let key = "LCShowHomeButtonInApps"

    /// Copies the switch from the standard defaults into the app group's,
    /// once, when the group's has no value yet. Settings calls this when it
    /// appears, so a switch turned on before the move stays on.
    static func migrateIfNeeded() {
        let shared = LCUtils.appGroupUserDefault
        guard shared.object(forKey: key) == nil,
              let legacy = UserDefaults.standard.object(forKey: key) else {
            return
        }
        shared.set(legacy, forKey: key)
    }
}

/// The floating Home button's shared resting place (2.0.0.9): the
/// edge and fraction live in the app group's defaults
/// (`ZCHomeButtonPlacement`), the one store the host and every
/// guest process read and write, and the resting area is computed
/// the same way on every surface — screen bounds, safe-area top,
/// and a bottom clearance the host publishes from its dock
/// geometry — so the same edge and fraction land on the same
/// point of the screen in the host and in guests.
///
/// The button itself is drawn by HostHomeButtonController in its
/// own window (2.0.0.10); this store only keeps where it rests
/// and publishes the clearance guests rest by.
@MainActor
final class HomeFloatingButtonState {
    static let shared = HomeFloatingButtonState()

    /// The resting edge (0 left, 1 right, 2 top, 3 bottom, matching
    /// LCHomeButtonEdge) and how far along it the button rests.
    private(set) var edge: Int
    private(set) var fraction: CGFloat

    private static let placementKey = "ZCHomeButtonPlacement"
    private static let bottomClearanceKey = "ZCHomeButtonBottomClearance"

    /// The button's reach from a screen edge at rest: its radius
    /// plus the 6pt margin, the guest button's inset exactly, so
    /// host and guest areas agree to the point.
    static let reach: CGFloat = 32

    private init() {
        if let saved = Self.savedPlacement() {
            self.edge = saved.edge
            self.fraction = saved.fraction
        } else {
            // First place, as the guest button's: right edge, 62% down.
            self.edge = 1
            self.fraction = 0.62
        }
    }

    /// The saved placement from the app group's defaults, falling
    /// back to the pre-2.0.0.9 standard-defaults entry (and
    /// migrating it into the group) so an existing resting place
    /// survives the move.
    private static func savedPlacement() -> (edge: Int, fraction: CGFloat)? {
        let group = LCUtils.appGroupUserDefault
        var saved = group.dictionary(forKey: placementKey)
        if saved == nil, let legacy = UserDefaults.standard.dictionary(forKey: placementKey) {
            group.set(legacy, forKey: placementKey)
            saved = legacy
        }
        guard let edge = saved?["edge"] as? NSNumber, let fraction = saved?["fraction"] as? NSNumber,
              (0...3).contains(edge.intValue) else {
            return nil
        }
        return (edge.intValue, min(max(CGFloat(fraction.doubleValue), 0), 1))
    }

    /// Re-reads the shared placement: a guest may have moved the
    /// button while the host was covered.
    func reloadPlacement() {
        guard let saved = Self.savedPlacement() else {
            return
        }
        edge = saved.edge
        fraction = saved.fraction
    }

    func savePlacement() {
        let placement: [String: Any] = ["edge": edge, "fraction": Double(fraction)]
        LCUtils.appGroupUserDefault.set(placement, forKey: Self.placementKey)
        // The standard copy stays as the downgrade fallback.
        UserDefaults.standard.set(placement, forKey: Self.placementKey)
    }

    /// Publishes how far the resting area stops short of the
    /// screen's bottom (the host's dock and pill row live there),
    /// so guests compute the identical area.
    func saveBottomClearance(_ clearance: CGFloat) {
        let group = LCUtils.appGroupUserDefault
        if abs(group.double(forKey: Self.bottomClearanceKey) - clearance) > 0.5 {
            group.set(Double(clearance), forKey: Self.bottomClearanceKey)
        }
    }

    /// The published bottom clearance, or the safe-area fallback
    /// before the host has published — the guest button's rule.
    static func publishedBottomClearance(safeBottom: CGFloat) -> CGFloat {
        let clearance = LCUtils.appGroupUserDefault.double(forKey: bottomClearanceKey)
        return clearance > 0 ? clearance : safeBottom + reach
    }

    /// The button's center for its resting place within `area` (the
    /// rect its center may move in), as the guest placement computes.
    func restingCenter(in area: CGRect) -> CGPoint {
        let x = area.minX + area.width * fraction
        let y = area.minY + area.height * fraction
        switch edge {
        case 0: return CGPoint(x: area.minX, y: y)
        case 2: return CGPoint(x: x, y: area.minY)
        case 3: return CGPoint(x: x, y: area.maxY)
        default: return CGPoint(x: area.maxX, y: y)
        }
    }

    /// The place on the edge nearest to `point`, sides winning over
    /// top/bottom unless much closer, as the guest placement decides
    /// (side preference 3).
    func settle(near point: CGPoint, in area: CGRect) {
        let x = min(max(point.x, area.minX), area.maxX)
        let y = min(max(point.y, area.minY), area.maxY)
        let alongSide = area.height > 0 ? (y - area.minY) / area.height : 0.5
        let alongTop = area.width > 0 ? (x - area.minX) / area.width : 0.5
        let toLeft = x - area.minX
        let toRight = area.maxX - x
        let toTop = (y - area.minY) * 3
        let toBottom = (area.maxY - y) * 3
        let nearest = min(min(toLeft, toRight), min(toTop, toBottom))
        if nearest == toLeft {
            edge = 0; fraction = alongSide
        } else if nearest == toRight {
            edge = 1; fraction = alongSide
        } else if nearest == toTop {
            edge = 2; fraction = alongTop
        } else {
            edge = 3; fraction = alongTop
        }
        savePlacement()
    }
}
