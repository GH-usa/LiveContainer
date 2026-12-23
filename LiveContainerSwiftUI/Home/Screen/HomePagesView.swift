//
//  HomePagesView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The pages of icons, swiped through one screen at a time. Each page is a
/// screen-wide stop for the paging scroll view; the icons of every page sit in
/// one layer over the stops, so an icon dragged onto another page stays the
/// same view and its drag goes on. Pulling down anywhere on the pages, on an
/// icon too, brings search in under the finger, as on iOS.
struct HomePagesView: View {
    /// Where things go on this screen.
    let metrics: HomeMetrics
    /// The namespace Settings and app settings zoom out of icons in.
    let zoomNamespace: Namespace.ID

    @Environment(HomeScreenModel.self) private var model
    /// How far the pull down in progress has brought search in.
    @GestureState private var pull = 0.0
    /// The second-finger swipe in progress has already
    /// turned its page (one turn per swipe, 2.0.0.75).
    @State private var secondFingerTurned = false
    /// The swipe started on the dragging finger itself,
    /// so it is ignored whole (2.0.0.75).
    @State private var secondFingerIgnored = false

    var body: some View {
        @Bindable var model = model
        let pageCount = model.pageCount

        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                ForEach(0..<pageCount, id: \.self) { _ in
                    Color.clear
                        .frame(width: metrics.size.width, height: metrics.size.height)
                }
            }
            .scrollTargetLayout()
            .background {
                HomeWallpaper()
            }
            .overlay(alignment: .topLeading) {
                HomePageIcons(metrics: metrics, pageCount: pageCount, zoomNamespace: zoomNamespace)
            }
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .defaultScrollAnchor(.leading)
        .scrollPosition(id: $model.page)
        .scrollDisabled(model.drag != nil && !model.isPageTurning)
        .modifier(HomeScrollPhaseTracking(model: model))
        // A page held for an app being installed goes again when the install
        // fails, and the last page shows instead, as when other pages go.
        .onChange(of: pageCount) {
            model.clampPage()
            settleScrollPosition()
        }
        // Edit mode's paging, for the device log
        // (2.0.0.73): a swipe that turns the page
        // logs dragging=false, holding a dragged
        // icon at an edge logs dragging=true, and
        // a swipe the icons still swallow logs
        // nothing.
        .onChange(of: model.page) { _, newPage in
            if model.isEditing {
                LCUtils.zcLog("[ZC] edit paging page=\(newPage ?? -1) dragging=\(model.drag != nil)")
            }
        }
        // Cold start (2.0.0.65): the paging scroll
        // view can settle its first offset before
        // the icon layer's content size lands,
        // leaving the desktop area blank until a
        // swipe re-targets it. Re-asserting the
        // page after the first layout puts the
        // first page's icons on screen at once.
        .onAppear {
            settleScrollPosition()
        }
        // On the scroll view, which holds the icons as well as the wallpaper,
        // so a pull that starts on an icon counts too. Edit mode leaves the
        // pages to dragging icons.
        .simultaneousGesture(pullDown, including: model.isEditing ? .subviews : .all)
        // Two-handed paging (2.0.0.75): while an icon
        // is being dragged the paging scroll view is
        // disabled, so a second finger's swipe turns
        // the page through this gesture instead, as on
        // iOS. Enabled only mid-drag; otherwise it
        // stays out of the way of normal paging.
        .simultaneousGesture(secondFingerSwipe,
            including: model.drag != nil && !model.isFolderShown && !model.isDropping ? .all : .subviews)
        .onChange(of: pull, pullChanged)
        // HomeMetrics places the icons from the screen's top left corner, so
        // the pages fill the screen without the usual safe area margins.
        .ignoresSafeArea()
    }

    /// Re-targets the paging scroll view at the
    /// current page once layout has landed: the
    /// binding is cleared and restored on the next
    /// runloop turn, which makes scrollPosition
    /// scroll to the page's stop again.
    private func settleScrollPosition() {
        guard model.drag == nil else { return }
        DispatchQueue.main.async {
            let target = model.page ?? 0
            model.page = nil
            DispatchQueue.main.async {
                if model.page == nil {
                    model.page = target
                }
            }
        }
    }

    /// Search follows the finger down, as on iOS, and opens if the pull went
    /// far enough or was flicked. A pull that turns into a page swipe brings
    /// nothing in, and one the scroll view takes over goes back away.
    ///
    /// The finger is measured on the screen, not on the pages: the Home
    /// Screen shrinks as search comes in, and measuring on it would move the
    /// finger with it.
    private var pullDown: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .updating($pull) { value, pull, _ in
                pull = Self.progress(of: value.translation, isPulling: pull > 0)
            }
            .onEnded(pullEnded)
    }

    /// How far a pull has brought search in, all of it once it has gone down
    /// the whole way. A pull must start mostly straight down; once it has, it
    /// keeps going however much it wanders sideways.
    private static func progress(of translation: CGSize, isPulling: Bool) -> Double {
        guard translation.height > 0, isPulling || abs(translation.width) < translation.height * 0.6 else {
            return 0
        }
        return min(translation.height / HomeDesign.searchPullRange, 1)
    }

    /// A second finger swiping sideways mid-drag turns
    /// one page: left for the next, right for the
    /// previous. A swipe starting on the dragging
    /// finger is that finger moving its icon, never a
    /// page turn.
    private var secondFingerSwipe: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .named(HomeDesign.coordinateSpace))
            .onChanged { value in
                if secondFingerTurned || secondFingerIgnored {
                    return
                }
                if let drag = model.drag {
                    let finger = CGPoint(x: model.liftedIconCenter.x - drag.grabOffset.width,
                                         y: model.liftedIconCenter.y - drag.grabOffset.height)
                    if hypot(value.startLocation.x - finger.x, value.startLocation.y - finger.y) < 60 {
                        secondFingerIgnored = true
                        return
                    }
                }
                let width = value.translation.width
                guard abs(width) > 44, abs(width) > abs(value.translation.height) * 1.5 else {
                    return
                }
                secondFingerTurned = true
                model.secondFingerTurnPage(by: width < 0 ? 1 : -1)
            }
            .onEnded { _ in
                secondFingerTurned = false
                secondFingerIgnored = false
            }
    }

    private func pullEnded(_ value: DragGesture.Value) {
        let pulledFar = value.translation.height > HomeDesign.pullToSearchDistance
        let flicked = value.predictedEndTranslation.height > HomeDesign.searchPullRange
        model.searchPullEnded(opens: pulledFar || flicked)
    }

    private func pullChanged(from oldValue: Double, to newValue: Double) {
        if newValue == 0 {
            // The pull ended or was taken over by a page swipe.
            model.searchPullEnded(opens: false)
        } else {
            model.searchPullChanged(newValue)
        }
    }
}
