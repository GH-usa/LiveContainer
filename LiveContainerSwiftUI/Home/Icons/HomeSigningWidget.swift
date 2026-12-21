//
//  HomeSigningWidget.swift
//  LiveContainerSwiftUI
//
//  The signing widget (2.0.0.51): the apps SideStore
//  signed, each with the days its signature has left
//  in a ring, and one capsule that refreshes them
//  all in the background. Clear liquid glass over the
//  wallpaper, in the dock's glass style, holding
//  only the core facts — icon, name, days, refresh.
//  At most three apps, one row each, no empty rows.
//  Tapping the widget opens SideStore; in edit mode
//  it jiggles, drags and removes like an icon.
//

import SwiftUI

/// The signing widget on a page, and everything it does.
struct HomeWidgetCell: View {
    /// The widget.
    let item: HomeItem
    /// Where things go on this screen.
    let metrics: HomeMetrics
    /// The frame the widget draws in, from the layout.
    let frame: CGRect
    /// Whether this widget is being dragged.
    let isLifted: Bool
    /// Whether the widget is on the page showing.
    let isOnScreen: Bool
    /// Whether app icons show in their dark version.
    let darkModeIcon: Bool

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isHeld = false

    var body: some View {
        SigningWidgetContent(
            size: frame.size,
            wide: item.gridSpan.columns > 2,
            darkModeIcon: darkModeIcon,
            interactive: !model.isEditing
        )
        .frame(width: frame.width, height: frame.height)
        .contentShape(.rect)
        .onTapGesture {
            if !model.isEditing {
                model.open(item)
            }
        }
        .accessibilityLabel(model.title(of: item))
        .homeIconMoveActions(for: item, isEnabled: true)
        .contextMenu {
            HomeIconMenu(item: item, app: nil)
        }
        .modifier(HomeIconMenuDrag(isEnabled: true, provider: menuDragItem))
        .highPriorityGesture(editGesture, including: model.isEditing ? .all : .subviews)
        .onChange(of: isHeld) { wasHeld, isHeld in
            if wasHeld && !isHeld {
                model.iconReleased(item)
            }
        }
        .overlay(alignment: .topLeading) {
            if model.isEditing && !isLifted {
                HomeMinusBadge(title: model.title(of: item)) {
                    model.requestRemoval(of: item)
                }
                .position(x: HomeDesign.minusBadgeInset, y: HomeDesign.minusBadgeInset)
            }
        }
        .homeJiggle(
            isActive: model.isEditing && isOnScreen && !reduceMotion && !isLifted
                && !model.isSearching && !model.isFolderShown
                && !WallpaperCoverageMonitor.shared.isCovered,
            seed: jiggleSeed,
            // An icon's angle on a tile many icons wide
            // swings its corners many times farther
            // and reads as shivering (2.0.0.55): scale
            // the tilt so the corner travel stays an
            // icon's.
            tiltScale: min(1, Double(metrics.iconSize) / Double(max(frame.width, frame.height, 1)))
        )
        .opacity(isLifted ? 0 : 1)
        .animation(nil, value: isLifted)
        .accessibilityHidden(isLifted)
        .task {
            SigningWidgetState.shared.reload()
        }
    }

    private var jiggleSeed: Int {
        item.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
    }

    private var editGesture: some Gesture {
        LongPressGesture(minimumDuration: HomeDesign.pickUpDelay, maximumDistance: 10)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(HomeDesign.coordinateSpace)))
            .updating($isHeld) { value, isHeld, _ in
                if case .second(true, _) = value {
                    isHeld = true
                }
            }
            .onChanged { value in
                guard case .second(true, let drag?) = value else {
                    return
                }
                model.dragChanged(item, finger: drag.location, start: drag.startLocation)
            }
    }

    private func menuDragItem() -> NSItemProvider {
        model.offerMenuDrag(of: item)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: HomeIconDropDelegate.iconType.identifier, visibility: .ownProcess) { completion in
            completion(Data(), nil)
            return nil
        }
        return provider
    }
}

/// What the signing widget shows, sized to its frame.
struct SigningWidgetContent: View {
    /// The frame it draws in.
    let size: CGSize
    /// Whether it spans four places across.
    let wide: Bool
    /// Whether app icons show in their dark version.
    let darkModeIcon: Bool
    /// Whether its button answers touches (not while
    /// the desktop is being edited or the widget is
    /// being dragged).
    var interactive = true

    @Environment(HomeScreenModel.self) private var model
    private var state: SigningWidgetState { .shared }

    var body: some View {
        VStack(spacing: 0) {
            if !state.hasLoaded {
                Spacer()
                ProgressView()
                    .tint(.white)
                Spacer()
            } else if state.apps.isEmpty {
                Spacer()
                Text("zc.home.signingNoApps".loc)
                    .font(ZCFont.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
            } else {
                // Pure display (2.0.0.51): one row per
                // app, three at most — no empty rows,
                // no button; refreshing lives in the
                // Widget app. The rows share the tile's
                // height evenly and their icons scale
                // with the count: one app large, two
                // medium, three small. The group stands
                // vertically centered; the 2 by 2 centers
                // each row across, the wide widget keeps
                // its rows' natural left alignment.
                let shown = Array(state.apps.prefix(3))
                let rowHeight = max((size.height - 20) / CGFloat(max(shown.count, 1)), 1)
                let iconSize = min(max(rowHeight * 0.64, 24), wide ? 40 : 56)
                VStack(spacing: 0) {
                    ForEach(shown) { app in
                        SigningWidgetRow(app: app, darkModeIcon: darkModeIcon, showsName: wide, iconSize: iconSize)
                            .frame(maxHeight: .infinity)
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: size.width, height: size.height)
        .modifier(SigningWidgetGlass(cornerRadius: size.height * 0.16))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }
}

/// One signed app: its icon and the ring counting
/// its days. The wide widget names the app with the
/// days under it; the 2 by 2 keeps to icon and ring
/// (2.0.0.51).
private struct SigningWidgetRow: View {
    let app: SignedApp
    let darkModeIcon: Bool
    /// Whether the name and days show (the wide widget).
    let showsName: Bool
    /// The icon's (and ring's) size, scaled by how
    /// many apps share the tile.
    let iconSize: CGFloat

    @Environment(HomeScreenModel.self) private var model

    var body: some View {
        if showsName {
            HStack(spacing: 8) {
                icon
                    .frame(width: iconSize, height: iconSize)
                    .clipShape(.rect(cornerRadius: iconSize * 0.24, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(ZCFont.system(size: nameSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(daysText)
                        .font(ZCFont.system(size: nameSize - 2))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                ring
            }
        } else {
            // The 2 by 2 centers its icon and ring.
            HStack(spacing: 14) {
                icon
                    .frame(width: iconSize, height: iconSize)
                    .clipShape(.rect(cornerRadius: iconSize * 0.24, style: .continuous))
                ring
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var nameSize: CGFloat {
        min(max(iconSize * 0.42, 11), 15)
    }

    private var daysText: String {
        app.daysRemaining <= 0
            ? "zc.home.signingExpired".loc
            : "zc.home.signingDaysLeft %@".localizeWithFormat("\(app.daysRemaining)")
    }

    /// The app's own icon where zContainer holds the
    /// app, SideStore's icon for it otherwise.
    @ViewBuilder
    private var icon: some View {
        if let local = model.apps.values.first(where: { $0.bundleIdentifier == app.id }) {
            HomeAppIconImage(app: local, isDark: darkModeIcon)
        } else if let iconURL = app.iconURL {
            AsyncImage(url: iconURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                genericIcon
            }
        } else {
            genericIcon
        }
    }

    private var genericIcon: some View {
        ZStack {
            Color.white.opacity(0.25)
            Image(systemName: "app.fill")
                .font(ZCFont.system(size: 16))
                .foregroundStyle(.white.opacity(0.8))
        }
    }

    /// The days ring: a full ring at seven days,
    /// emptying as they run out, colored by urgency.
    private var ring: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.25), lineWidth: 3)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(ringColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(max(app.daysRemaining, 0))")
                .font(ZCFont.system(size: min(max(iconSize * 0.36, 10), 16), weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: iconSize, height: iconSize)
    }

    private var fraction: Double {
        min(max(Double(app.daysRemaining) / 7, 0), 1)
    }

    private var ringColor: Color {
        switch app.urgency {
        case .calm:
            .green
        case .soon:
            .orange
        case .urgent:
            .red
        }
    }
}

/// The signing widget at an icon's size, for the
/// places that draw every item as an icon (the drag
/// stack, previews).
struct HomeSigningWidgetMark: View {
    let metrics: HomeMetrics
    let showsLabel: Bool

    var body: some View {
        VStack(spacing: HomeDesign.labelSpacing) {
            ZStack {
                RoundedRectangle(cornerRadius: metrics.iconCornerRadius, style: .continuous)
                    .fill(.white.opacity(0.18))
                Image(systemName: "calendar.badge.clock")
                    .font(ZCFont.system(size: metrics.iconSize * 0.42, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: metrics.iconSize, height: metrics.iconSize)
            if showsLabel {
                Text("zc.home.signingWidget".loc)
                    .font(ZCFont.system(size: HomeDesign.labelFontSize))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(height: HomeDesign.labelLineHeight)
            }
        }
    }
}

/// The widget's background: the system's own liquid
/// glass, clear, on iOS 26 and later, and the
/// system's thin material before it (2.0.0.51).
/// The wallpaper shows through either way; nothing
/// here draws a glass of its own.
private struct SigningWidgetGlass: ViewModifier {
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.clear, in: .rect(cornerRadius: cornerRadius))
        } else {
            content.background(.ultraThinMaterial, in: .rect(cornerRadius: cornerRadius))
        }
    }
}

