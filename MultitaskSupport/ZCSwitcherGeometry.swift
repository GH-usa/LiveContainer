//
//  ZCSwitcherGeometry.swift
//  MultitaskSupport
//
//  The card switcher's layout math, kept apart from its views: given the
//  screen, the cards and where the deck is scrolled to, it says where each
//  card's preview sits, how big it is, and how its title shows. The numbers
//  are the ones the LCFloatingMenu study measured from a switcher whose
//  feel Jonny approved (see zc-build/lcfloatingmenu-analysis.md): a card
//  0.72 of the screen wide, a stride of 0.77 cards, and the cards before
//  the focused one folded into a hyperbolic stack whose speed matches the
//  scroll at the focus, so a card crosses the focus without a jump in
//  speed. Everything here is a pure function of its inputs, so the feel
//  can be tuned by changing the table and checked without a device.
//

import Foundation

/// The switcher's tunable numbers, in one place.
enum ZCSwitcherMetrics {
    /// Card width as a share of the screen's, in portrait.
    static let cardWidthShare: CGFloat = 0.78
    /// Card width as a share of the card height, in landscape.
    static let landscapeCardWidthShare: CGFloat = 0.78
    /// Card height as a share of the screen's, at most.
    static let cardHeightShare: CGFloat = 0.72
    /// Room kept between the card area's bottom and the card, for the
    /// title bar and air.
    static let cardAreaBottomRoom: CGFloat = 50
    /// The step from one card's place to the next, as a share of the card
    /// width: less than a card, so cards overlap as iOS's do.
    static let strideShare: CGFloat = 0.80
    /// How far right of center the focused card sits, as a share of the
    /// card width. Zero since 2.0.0.116 (Jonny): entering the deck
    /// from the foreground, the current app shrinks into a card
    /// centered on the screen, and the deck rests there — the stack
    /// of earlier cards peeks from behind its left edge and the next
    /// card from the right, as iOS's deck stands.
    static let centerOffsetShare: CGFloat = 0
    /// Where the cards' center sits down the card area.
    static let centerYShare: CGFloat = 0.53
    /// The focused card's center is kept this many half-heights above the
    /// area's bottom at most.
    static let centerYBottomFactor: CGFloat = 1.018
    /// The title bar's height above each preview.
    static let titleBarHeight: CGFloat = 38
    /// How far above the preview the title bar sits, beyond the bar's
    /// own height: the title floats a little clear of the card's top
    /// edge, as it did before the title was centered.
    static let titleLift: CGFloat = 8
    /// The preview's corner radius, as a share of the card's width: the
    /// large continuous corners iOS's switcher gives its cards, in step
    /// with the screen's own.
    static let previewCornerShare: CGFloat = 0.135
    /// The stack's fold: cards before the focus are squeezed by
    /// stride * rel / (1 - fold * rel), which at rel = 0 has derivative 1,
    /// so their speed matches the scroll's at the focus.
    static let stackFold: CGFloat = 2.25
    /// How much cards grow or shrink away from the focus.
    static let scalePerPage: CGFloat = 0.018
    /// The title icon's size and corner radius.
    static let titleIconSize: CGFloat = 29
    static let titleIconCornerRadius: CGFloat = 7
    /// A flick faster than this (points per millisecond, as UIKit reports
    /// it) turns a page; slower, the deck settles on the nearest card.
    static let flickVelocity: CGFloat = 0.25
    /// The page a flick is judged from is nudged by this much, so a flick
    /// from just past a card still counts that card as left behind.
    static let flickPageNudge: CGFloat = 0.05
    /// Closing a card: its upward travel is projected by this share of its
    /// velocity, the velocity first clamped, and it closes when the
    /// projection passes this share of the preview's height.
    static let closeProjectionShare: CGFloat = 0.12
    static let closeVelocityMin: CGFloat = -2200
    static let closeVelocityMax: CGFloat = 1400
    static let closeThresholdShare: CGFloat = 0.23
    /// A card drag must rise at least this far, and this much more than it
    /// drifts sideways, to count toward closing.
    static let closeMinRise: CGFloat = 8
    static let closeDirectionRatio: CGFloat = 1.12
    /// A card drag begins only when it is this much more vertical than
    /// horizontal.
    static let dragDirectionRatio: CGFloat = 1.2
    /// Pulling a card down resists: the travel is scaled by this over one
    /// plus the travel's share of the preview height.
    static let pullDownResistance: CGFloat = 0.25
}

/// Where the cards live on a screen, worked out once per presentation.
struct ZCSwitcherLayout {
    /// The screen the cards are laid out on.
    let screenSize: CGSize
    /// The top of the card area: below the status bar and any island.
    let areaTop: CGFloat
    /// The bottom of the card area: above the home indicator.
    let areaBottom: CGFloat
    /// One card's preview size before a window's own shape is fitted in.
    let cardSize: CGSize
    /// The step between cards' places.
    let stride: CGFloat
    /// The focused card's center.
    let center: CGPoint
    /// The cards' corner radius on screen, from their width.
    let cornerRadius: CGFloat
    /// How many cards there are.
    let cardCount: Int

    init(screenSize: CGSize, safeTop: CGFloat, safeBottom: CGFloat, cardCount: Int) {
        self.screenSize = screenSize
        self.cardCount = cardCount
        areaTop = safeTop
        areaBottom = screenSize.height - safeBottom - 24
        let areaHeight = max(areaBottom - areaTop, 1)
        let cardHeight = min(ZCSwitcherMetrics.cardHeightShare * screenSize.height,
                             areaHeight - ZCSwitcherMetrics.cardAreaBottomRoom)
        let isLandscape = screenSize.width > screenSize.height
        let cardWidth = isLandscape
            ? ZCSwitcherMetrics.landscapeCardWidthShare * cardHeight
            : ZCSwitcherMetrics.cardWidthShare * screenSize.width
        cardSize = CGSize(width: cardWidth, height: max(cardHeight, 1))
        cornerRadius = cardWidth * ZCSwitcherMetrics.previewCornerShare
        stride = ZCSwitcherMetrics.strideShare * cardWidth
        let centerX = screenSize.width / 2
            + (cardCount > 1 ? ZCSwitcherMetrics.centerOffsetShare * cardWidth : 0)
        let centerY = min(areaTop + ZCSwitcherMetrics.centerYShare * areaHeight,
                          areaBottom - ZCSwitcherMetrics.centerYBottomFactor * (cardHeight / 2 + 17))
        center = CGPoint(x: centerX, y: centerY)
    }

    /// The deck's scrollable width: a screenful, plus a stride for every
    /// card after the first, so the last card can reach the focus.
    var contentWidth: CGFloat {
        screenSize.width + stride * CGFloat(max(cardCount - 1, 0))
    }

    /// The page the deck is on for a scroll offset, fractional mid-scroll.
    func pageFloat(forOffset offset: CGFloat) -> CGFloat {
        stride > 0 ? offset / stride : 0
    }

    /// The scroll offset that puts a page at the focus.
    func offset(forPage page: Int) -> CGFloat {
        stride * CGFloat(page)
    }

    /// One card's place for a page position: its preview rect on screen,
    /// its scale, and its stacking order. `aspect` is the window's own
    /// width over height, fitted into the card.
    func cardFrame(index: Int, pageFloat: CGFloat, aspect: CGFloat) -> (rect: CGRect, scale: CGFloat, zIndex: Int) {
        let rel = CGFloat(index) - pageFloat
        let deckX: CGFloat
        if rel < 0 {
            deckX = stride * rel / (1 - ZCSwitcherMetrics.stackFold * rel)
        } else {
            deckX = stride * rel
        }
        let scale = 1 + ZCSwitcherMetrics.scalePerPage * min(max(rel, -3), 1)
        let safeAspect = aspect > 0 ? aspect : 1
        let fitWidth = min(cardSize.width, cardSize.height * safeAspect)
        let fitHeight = min(cardSize.height, cardSize.width / safeAspect)
        let rect = CGRect(x: center.x + deckX - fitWidth / 2,
                          y: center.y - fitHeight / 2,
                          width: fitWidth,
                          height: fitHeight)
        return (rect, scale, index + 2)
    }

    /// Where a card's title sits and how strongly it shows: the icon
    /// and name together as one group centered over the card, lifted
    /// a little clear of its top edge, following the card's drag —
    /// as iOS's deck titles its cards (2.0.0.116, Jonny's recording:
    /// the .114 rule faded every title but the focused one out, so
    /// only one icon and name stood in the middle while the deck
    /// slid, and the neighbours went unnamed). Now the focused card
    /// and the card stacked behind it both carry their titles at
    /// full alpha at rest, and mid-scroll the outgoing and incoming
    /// titles are both up, so at least two show whenever the deck
    /// has two cards to name; a title fades only as its card sinks
    /// deeper than one place into the stack, or travels past the
    /// screen's right edge. A stacked card's title also drifts a
    /// little left of its card's center as it sinks, in step with
    /// `rel`, so it clears the focused title instead of crowding
    /// under it — the drift is continuous, so the title never jumps
    /// as the deck crosses the focus. `rel` is the
    /// card's index minus the deck's page position. `nameWidth` is
    /// the name's width at the title's font, measured by the caller.
    func titleFrame(cardRect: CGRect, scale: CGFloat, rel: CGFloat,
                    nameWidth: CGFloat, dragOffsetY: CGFloat = 0)
        -> (iconFrame: CGRect, nameFrame: CGRect, alpha: CGFloat) {
        let iconSize = ZCSwitcherMetrics.titleIconSize
        let gap: CGFloat = 7
        // A long name truncates (the label ellipsizes inside
        // its clip) rather than pushing its group into the
        // neighbouring title: capped, two full groups side
        // by side in the stack still clear each other.
        let shownNameWidth = min(nameWidth, cardRect.width * 0.30)
        let groupWidth = iconSize + gap + shownNameWidth
        let stackDrift = rel < 0 ? rel * 0.20 * cardRect.width : 0
        var iconX = cardRect.midX + stackDrift - groupWidth / 2
        // A title on its way into the stack stays whole on
        // screen; one travelling off the right edge is left
        // to leave with its card, never clamped back in.
        if rel < 0.5 {
            iconX = max(iconX, 6)
        }
        let nameX = iconX + iconSize + gap
        // Full within one place of the focus, gone a place
        // and a half away: at rest the focused title and
        // the stacked neighbour's both show, and the pair
        // handing over mid-scroll never dip.
        let alpha = clamp((1.55 - abs(rel)) / 0.55)
        let barTop = cardRect.minY + dragOffsetY
            - ZCSwitcherMetrics.titleBarHeight - ZCSwitcherMetrics.titleLift
        let iconFrame = CGRect(x: iconX,
                               y: barTop + (ZCSwitcherMetrics.titleBarHeight - iconSize) / 2,
                               width: iconSize,
                               height: iconSize)
        let nameFrame = CGRect(x: nameX,
                               y: barTop + (ZCSwitcherMetrics.titleBarHeight - 24) / 2,
                               width: shownNameWidth,
                               height: 24)
        return (iconFrame, nameFrame, alpha)
    }

    /// The page the deck settles on when a scroll ends: the nearest card,
    /// or one page in the flick's direction, never more than a page from
    /// where the scroll began, so a hard throw can't skip cards.
    func snapPage(pageFloat: CGFloat, velocity: CGFloat, startPage: Int) -> Int {
        var target = Int(pageFloat.rounded())
        if abs(velocity) > ZCSwitcherMetrics.flickVelocity {
            if velocity > 0 {
                target = Int(floor(pageFloat + ZCSwitcherMetrics.flickPageNudge)) + 1
            } else {
                target = Int(ceil(pageFloat - ZCSwitcherMetrics.flickPageNudge)) - 1
            }
        }
        target = min(max(target, startPage - 1), startPage + 1)
        return min(max(target, 0), max(cardCount - 1, 0))
    }
}

/// A card drag's travel after the downward resistance: up follows the
/// finger one to one, down gives less and less.
func zcSwitcherResistedTravel(_ travel: CGFloat, previewHeight: CGFloat) -> CGFloat {
    guard travel > 0 else {
        return travel
    }
    return ZCSwitcherMetrics.pullDownResistance * travel / (1 + travel / max(previewHeight, 1))
}

/// Whether a card drag that ends with this travel and velocity closes the
/// card: the travel is projected a little way along its velocity, and the
/// card closes when the projection passes the threshold.
func zcSwitcherShouldClose(travel: CGPoint, startOffset: CGFloat, velocityY: CGFloat, previewHeight: CGFloat) -> Bool {
    guard travel.y < -ZCSwitcherMetrics.closeMinRise,
          abs(travel.y) > ZCSwitcherMetrics.closeDirectionRatio * abs(travel.x) else {
        return false
    }
    let clampedVelocity = min(max(velocityY, ZCSwitcherMetrics.closeVelocityMin),
                              ZCSwitcherMetrics.closeVelocityMax)
    let projected = travel.y + startOffset + ZCSwitcherMetrics.closeProjectionShare * clampedVelocity
    return projected < -ZCSwitcherMetrics.closeThresholdShare * previewHeight
}

/// Whether a drag is vertical enough to be a card drag rather than a
/// scroll.
func zcSwitcherIsCardDrag(velocity: CGPoint) -> Bool {
    abs(velocity.y) > ZCSwitcherMetrics.dragDirectionRatio * abs(velocity.x)
}

private func clamp(_ value: CGFloat) -> CGFloat {
    min(max(value, 0), 1)
}
