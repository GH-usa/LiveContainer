//
//  HomeSigningWidget.swift
//  LiveContainerSwiftUI
//
//  The signing widget (2.0.0.51): the apps SideStore
//  signed, each with the days its signature has left
//  in a ring. The widget's face is SideStore's own
//  AltWidget, ported from its source (2.0.0.72):
//  the wide tile follows ActiveAppsWidget (rows of
//  icon, name, days and countdown, three to a page
//  with page arrows, over the teal gradient), the
//  square tile follows AppDetailWidget (the most
//  urgent app over its own blurred icon), and the
//  ring is its Countdown. AltWidget is by Riley
//  Testut, AGPL-3.0, as this app is. The tiles sit
//  on clear system Liquid Glass on iOS 26 and later
//  (2.0.0.74); before that, on SideStore's own
//  backgrounds. Tapping the
//  widget opens SideStore the way its desktop icon
//  does — the LiveProcess window, no refresh asked
//  for (2.0.0.73); in edit mode it jiggles, drags
//  and removes like an icon.
//

import SwiftUI
import UIKit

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
        // No menu in edit mode, as HomeIconCell
        // (2.0.0.73).
        .modifier(HomeIconContextMenu(isEnabled: !model.isEditing || model.isMenuDragging, item: item, app: nil, isRecent: false))
        .modifier(HomeIconMenuDrag(isEnabled: true, provider: menuDragItem))
        // Simultaneous with the paging scroll view,
        // as HomeIconCell (2.0.0.73): an exclusive
        // sequenced drag cancels the pan for its
        // touch even when the hold fails, so swipes
        // starting on the widget could not turn
        // the page.
        .simultaneousGesture(editGesture, including: model.isEditing ? .all : .subviews)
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

/// Clear system Liquid Glass behind the signing
/// widget's tile (2.0.0.74), in the Home Screen's
/// appearance, as the folder glass is drawn
/// (HomeFolderGlass): UIKit's glass tilts with the
/// tile as it jiggles, SwiftUI's would not.
@available(iOS 26.0, *)
private struct SigningWidgetGlass: UIViewRepresentable, Animatable {
    var cornerRadius: Double
    /// Whether the Home Screen is in Dark Mode, which the glass follows.
    let isDark: Bool

    var animatableData: Double {
        get { cornerRadius }
        set { cornerRadius = newValue }
    }

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIGlassEffect(style: .clear))
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIVisualEffectView, context: Context) {
        view.cornerConfiguration = .corners(radius: .fixed(cornerRadius))
        view.overrideUserInterfaceStyle = isDark ? .dark : .light
    }
}

/// SideStore's widget gradient (AltWidget's
/// altGradient colors, display P3), light and dark.
private extension Color {
    static let altGradientLight = Color(.displayP3, red: 123.0 / 255.0, green: 200.0 / 255.0, blue: 176.0 / 255.0)
    static let altGradientDark = Color(.displayP3, red: 0.0 / 255.0, green: 128.0 / 255.0, blue: 132.0 / 255.0)
    static let altGradientExtraDark = Color(.displayP3, red: 2.0 / 255.0, green: 82.0 / 255.0, blue: 103.0 / 255.0)
}

/// What the signing widget shows, sized to its frame:
/// SideStore's AltWidget faces (2.0.0.72) over system
/// Liquid Glass on iOS 26 and later (2.0.0.74, Jonny
/// approved the glass preview 2026-12-22); before
/// iOS 26 the faces keep SideStore's own backgrounds
/// (the teal gradient wide, the blurred icon small).
struct SigningWidgetContent: View {
    /// The frame it draws in.
    let size: CGSize
    /// Whether it spans four places across.
    let wide: Bool
    /// Whether app icons show in their dark version.
    let darkModeIcon: Bool
    /// Whether its buttons answer touches (not while
    /// the desktop is being edited or the widget is
    /// being dragged).
    var interactive = true

    @Environment(HomeScreenModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(SystemAppearance.self) private var system: SystemAppearance?
    private var state: SigningWidgetState { .shared }

    /// The wide widget's page, three apps to a page,
    /// as SideStore's ActiveApps pages them.
    @State private var page = 0

    private var cornerRadius: CGFloat {
        size.height * 0.16
    }

    var body: some View {
        Group {
            if wide {
                wideContent
            } else {
                smallContent
            }
        }
        .frame(width: size.width, height: size.height)
        .background { tileBackground }
        .overlay(alignment: .topTrailing) {
            // AppDetailWidget's badge position, over
            // either background (2.0.0.74), showing the
            // app the tile itself shows — the most
            // urgent signed app, its real icon through
            // the same lookup the wide rows use — not
            // SideStore's mark (2.0.0.75). No signed
            // app, no badge.
            if !wide, let app = state.apps.first {
                appIcon(app, height: 26)
                    .clipShape(.rect(cornerRadius: 26 / 5, style: .continuous))
                    .accessibilityHidden(true)
                    .padding(16)
            }
        }
        .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    /// The tile's background: clear system Liquid
    /// Glass on iOS 26 and later (2.0.0.74), SideStore's
    /// own backgrounds before that. The glass is
    /// UIKit's, as the folder glass is
    /// (HomeFolderGlass): SwiftUI's glassEffect draws
    /// as the upright box around a tilted shape, so it
    /// would swell and shrink as the tile jiggles in
    /// edit mode, while UIKit's glass tilts with it.
    @ViewBuilder
    private var tileBackground: some View {
        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
            SigningWidgetGlass(cornerRadius: cornerRadius, isDark: system?.isDark ?? true)
        } else if wide {
            gradient
        } else {
            smallBackground
        }
    }

    /// ActiveAppsWidget's container background: the
    /// teal gradient, deeper in dark mode.
    private var gradient: some View {
        LinearGradient(
            colors: colorScheme == .dark
                ? [.altGradientDark, .altGradientExtraDark]
                : [.altGradientLight, .altGradientDark],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: Wide (ActiveAppsWidget)

    private var pageCount: Int {
        max((state.apps.count + 2) / 3, 1)
    }

    private var wideContent: some View {
        Group {
            if !state.hasLoaded {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.apps.isEmpty {
                placeholder
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                wideRows
            }
        }
        .foregroundStyle(.white)
    }

    private var wideRows: some View {
        // ActiveAppsWidget's geometry: the row height
        // is the content height over three (the page
        // size, not the count) minus 8, capped at half
        // the content height; rows stand 12 apart and
        // center as a group, page arrows at the side.
        let contentHeight = max(size.height - 32, 1)
        let rowHeight = min(contentHeight / 3 - 8, contentHeight / 2)
        let currentPage = min(page, pageCount - 1)
        let shown = Array(state.apps.dropFirst(currentPage * 3).prefix(3))
        return HStack(alignment: .center) {
            LazyVStack(spacing: 12) {
                ForEach(shown) { app in
                    SigningWidgetRow(app: app, darkModeIcon: darkModeIcon, rowHeight: rowHeight)
                }
            }
            Spacer(minLength: 16)
            VStack {
                pageArrow("arrow.up", enabled: currentPage > 0) {
                    page = max(currentPage - 1, 0)
                }
                Spacer()
                pageArrow("arrow.down", enabled: currentPage < pageCount - 1) {
                    page = min(currentPage + 1, pageCount - 1)
                }
            }
            .padding(.vertical)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// SideStore's page arrows: 16 across, a third
    /// opaque, answering only in range.
    private func pageArrow(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .resizable()
                .frame(width: 16, height: 16)
                .opacity(0.3)
                .frame(width: 32, height: 32)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || !interactive)
        .accessibilityHidden(true)
    }

    // MARK: Small (AppDetailWidget)

    private var smallContent: some View {
        Group {
            if !state.hasLoaded {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let app = state.apps.first {
                smallDetail(app)
            } else {
                placeholder
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// AppDetailWidget's face: the icon at 0.4 of the
    /// height with the name under it, and the expiry
    /// line with the countdown at the foot.
    private func smallDetail(_ app: SignedApp) -> some View {
        let imageHeight = size.height * 0.4
        return VStack(alignment: .leading) {
            VStack(alignment: .leading, spacing: 5) {
                appIcon(app, height: imageHeight)
                    .mask(RoundedRectangle(cornerRadius: imageHeight / 5.0, style: .continuous))
                Text(app.name.uppercased())
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack(alignment: .center) {
                smallExpiryText(app)
                Spacer()
                if app.daysRemaining >= 0 {
                    SigningCountdown(startDate: app.refreshedDate, endDate: app.expirationDate)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .opacity(0.8)
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: 5)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// AppDetailWidget's two-line expiry: "Expires
    /// in" over the count, or "Expired".
    private func smallExpiryText(_ app: SignedApp) -> some View {
        let expirationText: Text = {
            switch app.daysRemaining {
            case ..<0:
                Text("zc.home.signingExpired".loc)
            case 1:
                Text("zc.home.signingOneDay".loc)
            default:
                Text("zc.home.signingDayCount %@".localizeWithFormat("\(app.daysRemaining)"))
            }
        }()
        return (
            Text("zc.home.signingExpiresIn".loc + "\n")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(.white.opacity(0.45))
            + expirationText
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
        )
        .lineLimit(2)
        .lineSpacing(1.0)
        .minimumScaleFactor(0.5)
    }

    /// AppDetailWidget's background, before iOS 26:
    /// the app's icon blurred wide under its tint
    /// (SideStore takes the store tint; zContainer
    /// holds none, so the gray SideStore falls back
    /// to). The badge rides as an overlay in `body`
    /// so it sits over the glass the same way.
    private var smallBackground: some View {
        GeometryReader { geometry in
            ZStack {
                blurredIcon
                    .frame(width: 60, height: 60, alignment: .center)
                    .saturation(1.8)
                    .blur(radius: 5, opaque: true)
                    .scaleEffect(geometry.size.width / 60, anchor: .center)
                Color.gray.opacity(0.45)
            }
        }
    }

    @ViewBuilder
    private var blurredIcon: some View {
        if let app = state.apps.first {
            appIcon(app, height: 60)
        } else {
            HomeSideStoreArtwork(size: 60, cornerRadius: 12)
        }
    }

    /// The app's own icon where zContainer holds the
    /// app, SideStore's icon for it otherwise, as
    /// SideStore falls back to its own.
    @ViewBuilder
    private func appIcon(_ app: SignedApp, height: CGFloat) -> some View {
        if let local = model.apps.values.first(where: { $0.bundleIdentifier == app.id }) {
            HomeAppIconImage(app: local, isDark: darkModeIcon)
                .frame(width: height, height: height)
        } else if let iconURL = app.iconURL {
            AsyncImage(url: iconURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                HomeSideStoreArtwork(size: height, cornerRadius: height / 5)
            }
            .frame(width: height, height: height)
        } else {
            HomeSideStoreArtwork(size: height, cornerRadius: height / 5)
        }
    }

    /// AltWidget's placeholder: "App Not Found" in
    /// rounded semibold at 0.4 white; the words stay
    /// zContainer's.
    private var placeholder: some View {
        Text("zc.home.signingNoApps".loc)
            .font(.system(.body, design: .rounded))
            .fontWeight(.semibold)
            .foregroundColor(.white.opacity(0.4))
    }
}

/// One signed app in the wide widget, as
/// ActiveAppsWidget rows it: icon, name over days,
/// the countdown trailing (2.0.0.72).
private struct SigningWidgetRow: View {
    let app: SignedApp
    let darkModeIcon: Bool
    /// The row's height; the icon takes it, its
    /// corner a fifth of it.
    let rowHeight: CGFloat

    @Environment(HomeScreenModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: rowHeight, height: rowHeight)
                .clipShape(.rect(cornerRadius: rowHeight / 5.0, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Text(daysText)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            SigningCountdown(startDate: app.refreshedDate, endDate: app.expirationDate, strokeWidth: 3.0)
                .background {
                    Color.black.opacity(0.1)
                        .mask(Capsule())
                        .padding(.all, -5)
                }
                .font(.system(size: 16, weight: .semibold, design: .rounded))
        }
        .frame(height: rowHeight)
    }

    /// ActiveAppsWidget's days line: expired once the
    /// moment passes, else the calendar days left.
    private var daysText: String {
        app.isExpired
            ? "zc.home.signingExpired".loc
            : "zc.home.signingDaysLeft %@".localizeWithFormat("\(app.daysRemaining)")
    }

    /// The app's own icon where zContainer holds the
    /// app, SideStore's icon for it otherwise, as
    /// SideStore falls back to its own.
    @ViewBuilder
    private var icon: some View {
        if let local = model.apps.values.first(where: { $0.bundleIdentifier == app.id }) {
            HomeAppIconImage(app: local, isDark: darkModeIcon)
        } else if let iconURL = app.iconURL {
            AsyncImage(url: iconURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                HomeSideStoreArtwork(size: rowHeight, cornerRadius: rowHeight / 5)
            }
        } else {
            HomeSideStoreArtwork(size: rowHeight, cornerRadius: rowHeight / 5)
        }
    }
}

/// SideStore's Countdown (AltWidget Components/
/// Countdown.swift, Riley Testut), ported as-is
/// (2.0.0.72): the days left in bold monospaced
/// digits, ringed by the share of the signature's
/// span still to run — a capsule once the count
/// needs two digits, a circle before that, the
/// track at 0.3 opacity.
private struct SigningCountdown: View {
    var startDate: Date?
    var endDate: Date?
    var currentDate: Date = Date()

    var strokeWidth: Double = 4.0

    @Environment(\.font) private var font

    private var numberOfDays: Int {
        guard let date = endDate else {
            return 0
        }
        return max(date.numberOfCalendarDays(since: currentDate), 0)
    }

    private var fractionComplete: CGFloat {
        guard let startDate, let endDate else {
            return 1.0
        }
        let totalNumberOfDays = endDate.numberOfCalendarDays(since: startDate)
        guard totalNumberOfDays > 0 else {
            return 1.0
        }
        return CGFloat(numberOfDays) / CGFloat(totalNumberOfDays)
    }

    @ViewBuilder
    private func overlay(progress: CGFloat) -> some View {
        let strokeStyle = StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
        if numberOfDays > 9 || numberOfDays < 0 {
            Capsule(style: .continuous)
                .trim(from: 0.0, to: progress)
                .stroke(style: strokeStyle)
        } else {
            Circle()
                .trim(from: 0.0, to: progress)
                .rotation(Angle(degrees: -90), anchor: .center)
                .stroke(style: strokeStyle)
        }
    }

    var body: some View {
        Text("\(numberOfDays)")
            .font((font ?? .title).monospacedDigit())
            .bold()
            .opacity(endDate != nil ? 1 : 0)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .overlay(
                ZStack {
                    overlay(progress: 1.0)
                        .opacity(0.3)
                    overlay(progress: fractionComplete)
                }
            )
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
                    .font(.system(size: metrics.iconSize * 0.42, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: metrics.iconSize, height: metrics.iconSize)
            if showsLabel {
                Text("zc.home.signingWidget".loc)
                    .font(.system(size: HomeDesign.labelFontSize))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(height: HomeDesign.labelLineHeight)
            }
        }
    }
}


