//
//  HomeScreenModel+Editing.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Edit mode: jiggling icons that can be dragged to a new place, into or out
/// of the dock, onto another page by holding them at the side of the screen,
/// into another icon to make or fill a folder, and around in an open folder
/// or out of it, and removed with their minus badge.
extension HomeScreenModel {
    /// Starts edit mode, as Edit Home Screen or a long press on the wallpaper do.
    func beginEditing() {
        guard !isEditing else {
            return
        }
        if isSearching {
            closeSearch()
        }
        withAnimation(HomeDesign.modeChange) {
            isEditing = true
        }
    }

    /// Starts edit mode from Edit Home Screen in an icon's long-press menu,
    /// once the menu has closed, as on iOS. Started at once, the icons would
    /// start to jiggle and get their badges under the menu's shrinking
    /// preview, which would then land on an icon already tilted.
    func beginEditingAfterMenu() {
        Task { [weak self] in
            try? await Task.sleep(for: HomeDesign.menuCloseDuration)
            self?.beginEditing()
        }
    }

    /// Ends edit mode, as Done or a tap on the wallpaper do. An icon still
    /// being dragged drops where it is, and a folder's name being typed is
    /// kept.
    func endEditing() {
        guard isEditing else {
            return
        }
        if drag != nil {
            commitDrop()
        }
        if let openFolderID {
            finishRenaming(openFolderID)
        }
        withAnimation(HomeDesign.modeChange) {
            isEditing = false
        }
    }

    /// Ends edit mode when the wallpaper is tapped.
    func wallpaperTapped() {
        endEditing()
    }

    // MARK: Dragging

    /// Follows the finger moving an icon in edit mode. The first call picks the
    /// icon up; `start` is where the finger first touched it, which keeps the
    /// icon in the same spot under the finger. Over an open folder, its icons
    /// make room for it; elsewhere, see `followOnHomeScreen`.
    func dragChanged(_ item: HomeItem, finger: CGPoint, start: CGPoint) {
        guard isEditing, let metrics else {
            return
        }
        if drag == nil {
            guard let origin = layout.slot(of: item) else {
                return
            }
            let center = iconCenter(of: origin, in: layout, metrics: metrics)
            let grabOffset = CGSize(width: center.x - start.x, height: center.y - start.y)
            liftedIconCenter = center
            withAnimation(HomeDesign.reflow) {
                drag = HomeDrag(item: item, origin: origin, grabOffset: grabOffset, target: origin, preview: layout)
            }
        }
        guard let drag, drag.item == item, !isDropping else {
            return
        }
        if !drag.hasMoved, hypot(finger.x - start.x, finger.y - start.y) > HomeDesign.tapSlop {
            self.drag?.hasMoved = true
        }
        let center = CGPoint(x: finger.x + drag.grabOffset.width, y: finger.y + drag.grabOffset.height)
        liftedIconCenter = center
        // The signing widget never enters a folder (2.0.0.51).
        if let openFolderID, isFolderShown, !item.isWidget {
            followInFolder(openFolderID, center: center, metrics: metrics)
        } else {
            followOnHomeScreen(center: center, finger: finger, metrics: metrics)
        }
    }

    /// Follows a dragged icon over the Home Screen. Held over another icon, it
    /// makes ready to go into it after a moment; elsewhere the icons make room
    /// for it once it has hovered over a place for a moment, and holding it
    /// at the side of the screen turns the page. A folder that has just let
    /// it out only makes room, until the icon has moved off it.
    private func followOnHomeScreen(center: CGPoint, finger: CGPoint, metrics: HomeMetrics) {
        bounceDockIfRefusing(at: center, metrics: metrics)
        let candidate = mergeCandidate(at: center, metrics: metrics)
        if candidate != blockedMerge {
            blockedMerge = nil
        }
        if let candidate, candidate != blockedMerge {
            reflowTask?.cancel()
            reflowTask = nil
            pendingTarget = nil
            scheduleMerge(into: candidate)
        } else {
            cancelMerge()
            scheduleReflow(to: dropSlot(at: center, metrics: metrics))
        }
        updatePageTurn(at: finger, metrics: metrics)
    }

    /// Follows a dragged icon over the open folder: the folder's icons make
    /// room for it. Held outside the folder for a moment once it's out, the
    /// folder goes back into its icon and lets the icon out onto the Home
    /// Screen. Until then, the icon stays in it wherever it's let go.
    private func followInFolder(_ id: String, center: CGPoint, metrics: HomeMetrics) {
        let folderMetrics = HomeFolderMetrics(metrics)
        if folderMetrics.holds(center) {
            folderLeaveTask?.cancel()
            folderLeaveTask = nil
            scheduleReflow(to: folderSlot(id, at: center, folderMetrics: folderMetrics))
        } else if folderLeaveTask == nil, isFolderSettled {
            reflowTask?.cancel()
            reflowTask = nil
            pendingTarget = nil
            folderLeaveTask = Task { [weak self] in
                try? await Task.sleep(for: HomeDesign.folderLeaveDelay)
                guard !Task.isCancelled else {
                    return
                }
                self?.letOutOfFolder()
            }
        }
    }

    /// Sends the open folder back into its icon while the icon dragged out of
    /// it carries on over the Home Screen. The folder's view stays, hidden,
    /// until the drop, as it holds the drag.
    private func letOutOfFolder() {
        folderLeaveTask = nil
        guard let openFolderID, let metrics else {
            return
        }
        finishRenaming(openFolderID)
        isFolderSettled = false
        withAnimation(HomeDesign.folderZoom) {
            isFolderShown = false
        } completion: { [weak self] in
            guard let self, !isFolderShown, self.openFolderID == openFolderID else {
                return
            }
            isFolderLetOut = true
        }
        blockedMerge = .folder(openFolderID)
        followOnHomeScreen(center: liftedIconCenter, finger: liftedIconCenter, metrics: metrics)
    }

    /// Notes the finger letting go of an icon it held in edit mode. A folder
    /// held and let go without moving opens, as a tap on it does, however long
    /// it was held; anything else that was picked up drops.
    func iconReleased(_ item: HomeItem) {
        // Another finger letting go of another icon leaves the drag alone.
        guard drag == nil || drag?.item == item else {
            return
        }
        if case .folder(let id) = item, drag == nil || (drag?.item == item && drag?.hasMoved == false), !isDropping {
            cancelDrag()
            openFolder(id)
            return
        }
        dragEnded()
    }

    /// Drops the dragged icon where it is: it flies to its new place, settling
    /// back to size on the way, and once there the layout is saved without
    /// the folders and pages left empty. Let go over another icon it was
    /// ready to go into, it shrinks into that icon, which becomes a folder
    /// holding both, or takes it in when it is one.
    func dragEnded() {
        stopPageTurn()
        reflowTask?.cancel()
        reflowTask = nil
        pendingTarget = nil
        folderLeaveTask?.cancel()
        folderLeaveTask = nil
        mergeTask?.cancel()
        mergeTask = nil
        pendingMerge = nil
        blockedMerge = nil
        guard var drag, !isDropping, let metrics else {
            return
        }
        if let mergeTarget = drag.mergeTarget, let slot = drag.preview.slot(of: mergeTarget) {
            let destination = iconCenter(of: slot, in: drag.preview, metrics: metrics)
            // The icons that joined go into the folder with it.
            for extra in drag.extras {
                drag.landing[extra] = destination
            }
            self.drag = drag
            withAnimation(HomeDesign.drop) {
                liftedIconCenter = destination
                isDropping = true
                isDroppingIntoFolder = true
            } completion: { [weak self] in
                self?.commitMerge()
            }
            return
        }
        var target = dropTarget(at: liftedIconCenter, metrics: metrics)
        // Cross-page quick release (2.0.0.110): tossed
        // onto a new page and let go within a second of
        // arriving, the icon auto-arranges right after
        // that page's last existing icon (gaps in the
        // middle stay). Held longer, dropped back on
        // the origin page, or aimed at the dock, a
        // folder or a merge, the drop is unchanged
        // free placement. The widget keeps its beside
        // insertion.
        if !drag.item.isWidget, target.page != nil, target.page == (page ?? 0),
           let originPage = drag.origin.page, originPage != (page ?? 0),
           let arrivedAt = drag.pageArrivedAt,
           Date().timeIntervalSince(arrivedAt) < 1.0 {
            target = autoArrangeSlot(for: drag, fromPage: page ?? 0)
            LCUtils.zcLog("[ZC] edit paging auto-arrange page=\(target.page ?? -1) quick-release=true")
        }
        if target != drag.target {
            drag.target = target
            drag.preview = layout.moving(drag.item, with: drag.extras, to: target)
            withAnimation(HomeDesign.reflow) {
                self.drag = drag
            }
        }
        // Each icon that joined lands in its own place, after the first.
        for extra in drag.extras {
            if let slot = drag.preview.slot(of: extra) {
                drag.landing[extra] = iconCenter(of: slot, in: drag.preview, metrics: metrics)
            }
        }
        self.drag = drag
        let destination = iconCenter(of: drag.target, in: drag.preview, metrics: metrics)
        withAnimation(HomeDesign.drop) {
            liftedIconCenter = destination
            isDropping = true
        } completion: { [weak self] in
            self?.commitDrop()
        }
    }

    /// Adds an icon tapped while another is held to what's being moved, as
    /// iOS does with a second finger: it leaves its place, the icons after it
    /// closing up, and flies into the stack under the finger, which counts the
    /// icons it holds. A folder doesn't join while the stack is in a folder.
    func joinDrag(_ item: HomeItem) {
        // The signing widget moves alone (2.0.0.51).
        guard var drag, !isDropping, let metrics, item != drag.item, !drag.extras.contains(item),
              !item.isWidget, !drag.item.isWidget,
              let slot = drag.preview.slot(of: item) else {
            return
        }
        if item.isFolder, drag.target.folder != nil {
            return
        }
        drag.joinedFrom[item] = iconCenter(of: slot, in: drag.preview, metrics: metrics)
        drag.extras.append(item)
        if drag.mergeTarget == item || (item.isFolder && drag.mergeTarget != nil) {
            drag.mergeTarget = nil
        }
        drag.preview = layout.moving(drag.item, with: drag.extras, to: drag.target)
        withAnimation(HomeDesign.reflow) {
            self.drag = drag
        }
    }

    // MARK: Dragging out of the menu

    /// Offers an icon for dragging out of its menu. UIKit asks as the menu
    /// opens, whether or not the icon is then dragged.
    func offerMenuDrag(of item: HomeItem) {
        menuDragItem = item
    }

    /// Follows the finger dragging an icon out of its menu, as on iOS: the
    /// first move starts edit mode and picks the icon up, and from then on it
    /// moves like any icon dragged in edit mode.
    func menuDragMoved(to finger: CGPoint) {
        guard let item = menuDragItem, !isSearching else {
            return
        }
        if !isMenuDragging {
            isMenuDragging = true
            beginEditing()
        }
        guard drag == nil, let metrics, let origin = layout.slot(of: item) else {
            dragChanged(item, finger: finger, start: finger)
            return
        }
        // The finger may be well away from the icon by the time the drag
        // reaches the Home Screen, so the icon comes to the finger.
        dragChanged(item, finger: finger, start: iconCenter(of: origin, in: layout, metrics: metrics))
    }

    /// Drops an icon dragged out of its menu where it is.
    func menuDragEnded() {
        menuDragItem = nil
        guard isMenuDragging else {
            return
        }
        isMenuDragging = false
        dragEnded()
    }

    /// Puts the dragged icon down at once, where it was picked up.
    func cancelDrag() {
        stopPageTurn()
        reflowTask?.cancel()
        reflowTask = nil
        pendingTarget = nil
        folderLeaveTask?.cancel()
        folderLeaveTask = nil
        mergeTask?.cancel()
        mergeTask = nil
        pendingMerge = nil
        blockedMerge = nil
        drag = nil
        isDropping = false
        isDroppingIntoFolder = false
        if !isFolderShown {
            openFolderID = nil
        }
    }

    /// Saves the dragged icon's new place.
    func commitDrop() {
        guard let drag else {
            return
        }
        finishDrop(with: drag.preview)
    }

    /// Puts the dropped icon into the icon it was let go over: at the end of
    /// the folder, or into a new folder made there, holding both, which then
    /// opens, as on iOS. The icons that joined it go in after it.
    private func commitMerge() {
        guard let drag, let target = drag.mergeTarget else {
            commitDrop()
            return
        }
        var merged = layout
        var newFolder: String?
        let folder: String
        if case .folder(let id) = target {
            merged.remove(drag.item)
            merged.insert(drag.item, at: .folder(id, index: .max))
            folder = id
        } else if case .folder(let id)? = merged.makeFolder(of: target, adding: drag.item, named: HomeFolder.defaultName) {
            newFolder = id
            folder = id
        } else {
            commitDrop()
            return
        }
        for extra in drag.extras {
            merged.remove(extra)
            merged.insert(extra, at: .folder(folder, index: .max))
        }
        finishDrop(with: merged)
        if let newFolder {
            openFolder(newFolder)
        }
    }

    /// Saves the layout a drop leaves, without the folders and pages it left
    /// empty, staying on the page that shows, and puts the dragged icon down.
    /// A folder the icon was dragged out of, hidden since, closes for good.
    private func finishDrop(with dropped: HomeLayout) {
        var final = dropped
        final.removeEmptyFolders()
        let currentPage = page ?? 0
        let emptyPagesBefore = final.pages.prefix(currentPage).count(where: \.isEmpty)
        final.removeEmptyPages()
        layout = final
        drag = nil
        isDropping = false
        isDroppingIntoFolder = false
        if !isFolderShown {
            openFolderID = nil
        }
        page = min(max(currentPage - emptyPagesBefore, 0), final.pages.count - 1)
        HomeLayoutStorage.save(final)
    }

    /// Where the dragged icon goes if dropped at `center` now: a place in the
    /// open folder while it's over it, back where it was going when it was
    /// let go beside the folder before the folder let it out, or a place on
    /// the Home Screen.
    private func dropTarget(at center: CGPoint, metrics: HomeMetrics) -> HomeSlot {
        guard let openFolderID, isFolderShown else {
            return dropSlot(at: center, metrics: metrics)
        }
        let folderMetrics = HomeFolderMetrics(metrics)
        guard folderMetrics.holds(center) else {
            return drag?.target ?? dropSlot(at: center, metrics: metrics)
        }
        return folderSlot(openFolderID, at: center, folderMetrics: folderMetrics)
    }

    /// The place in an open folder nearest to `center`, on the folder's page
    /// showing. A folder has no gaps, so a place past its last icon means its end.
    private func folderSlot(_ id: String, at center: CGPoint, folderMetrics: HomeFolderMetrics) -> HomeSlot {
        var others = layout
        if let drag {
            others.remove(drag.item)
        }
        let count = others.folders[id]?.items.count ?? 0
        let index = (folderPage ?? 0) * HomeFolder.iconsPerPage + folderMetrics.index(nearest: center)
        return .folder(id, index: min(index, count))
    }

    /// Where an icon held at `center` drops: in the dock when it's over it and
    /// the dock has room, or else on the page showing at a grid
    /// place (2.0.0.101 free placement): a free place under the
    /// finger takes it as it is, gaps untouched; held at an
    /// icon's edge it lands on that icon's place or the one
    /// after, the run to the nearest gap shifting along; held
    /// over an icon's middle without merging (let go
    /// before the hover) it snaps to the
    /// nearest free place. The widget keeps beside-the-icon
    /// insertion, spans being no chain to shift.
    private func dropSlot(at center: CGPoint, metrics: HomeMetrics) -> HomeSlot {
        guard let drag else {
            return .page(page ?? 0, index: 0)
        }
        var others = layout
        others.remove(drag.item)
        // An iPad's dock glass fits what it holds, so a dragged icon reaches
        // the dock where the glass would be with it inside, one place wider.
        // An icon stays on the pages when the dock is full.
        // The signing widget stays on the pages (2.0.0.51).
        if !drag.item.isWidget, metrics.dockContains(center, dockContentsHolding(oneMoreThan: others)) {
            guard others.dock.count < HomeLayout.dockCapacity else {
                return drag.target
            }
            guard let spot = dockIcon(near: center, in: drag.preview, metrics: metrics) else {
                return .dock(0)
            }
            let isBefore = metrics.isDockVertical ? center.y < spot.center.y : center.x < spot.center.x
            return slot(beside: spot, isBefore: isBefore, among: others.dock, at: center, metrics: metrics) { .dock($0) }
        }
        let page = page ?? 0
        let othersOnPage = page < others.pages.count ? others.pages[page] : []
        if drag.item.isWidget {
            guard let spot = pageIcon(near: center, in: drag.preview, metrics: metrics) else {
                return .page(page, index: othersOnPage.count)
            }
            return slot(beside: spot, isBefore: center.x < spot.center.x, among: othersOnPage, at: center, metrics: metrics) {
                .page(page, index: $0)
            }
        }
        // The layout the landing is judged against: the
        // dragged stack left out, so its own places are
        // free to land back on.
        var landing = layout
        landing.remove(drag.item)
        for extra in drag.extras {
            landing.remove(extra)
        }
        let fingerPlace = landing.canonicalPlace(metrics.gridIndex(nearest: center), on: metrics)
        guard let spot = pageIcon(near: center, in: drag.preview, metrics: metrics),
              spot.item != drag.item, !drag.extras.contains(spot.item) else {
            // A free place under the finger, or the stack's
            // own preview place: land right there.
            return .pagePlace(page, place: fingerPlace)
        }
        guard let spotPlace = drag.preview.place(of: spot.item)?.place else {
            return .pagePlace(page, place: fingerPlace)
        }
        if isOverIcon(spot, center, metrics: metrics) {
            // Over the middle: merging is scheduleMerge's
            // business; a drop
            // here snaps to the nearest free place.
            let before = HomeSlot.pagePlace(page, place: spotPlace)
            let after = HomeSlot.pagePlace(page, place: spotPlace + 1)
            if drag.target == before || drag.target == after {
                return drag.target
            }
            return .pagePlace(page, place: nearestFreePlace(onPage: page, near: fingerPlace, in: landing) ?? fingerPlace)
        }
        // At the icon's edge: before it lands on its
        // place, after it on the next, the run to the
        // nearest gap shifting along in the preview.
        let landingPlace = center.x < spot.center.x ? spotPlace : spotPlace + 1
        guard landingPlace < HomeLayout.canonicalCapacity else {
            return .pagePlace(page, place: nearestFreePlace(onPage: page, near: fingerPlace, in: landing) ?? fingerPlace)
        }
        return .pagePlace(page, place: landingPlace)
    }

    /// Where a cross-page quick release auto-arranges
    /// (2.0.0.110): the first cell after the target
    /// page's last existing icon in reading order,
    /// middle gaps untouched; an empty page takes its
    /// first cell. No cell after the last icon means
    /// the next page the same way, and past the last
    /// page a new page's first cell — never an
    /// overlap, never a lost icon. The dragged stack
    /// is left out of "existing".
    private func autoArrangeSlot(for drag: HomeDrag, fromPage startPage: Int) -> HomeSlot {
        var others = layout
        others.remove(drag.item)
        for extra in drag.extras {
            others.remove(extra)
        }
        let span = drag.item.gridSpan
        var page = max(startPage, 0)
        while true {
            guard page < others.pages.count else {
                return .pagePlace(page, place: 0)
            }
            let covered = others.coveredPlaces(onPage: page)
            let lastPlace = (others.places.indices.contains(page) ? others.places[page] : []).max()
            var candidate = (lastPlace ?? -1) + 1
            while candidate < HomeLayout.canonicalCapacity {
                let column = candidate % HomeLayout.canonicalColumns
                let row = candidate / HomeLayout.canonicalColumns
                var fits = column + span.columns <= HomeLayout.canonicalColumns
                    && row + span.rows <= HomeLayout.canonicalRows
                if fits {
                    for r in row..<(row + span.rows) where fits {
                        for c in column..<(column + span.columns)
                        where covered.contains(r * HomeLayout.canonicalColumns + c) {
                            fits = false
                        }
                    }
                }
                if fits {
                    return .pagePlace(page, place: candidate)
                }
                candidate += 1
            }
            page += 1
        }
    }

    /// The free canonical place on a page nearest to
    /// `place`, by grid distance, reading order breaking
    /// ties; nil when the page is full.
    private func nearestFreePlace(onPage page: Int, near place: Int, in layout: HomeLayout) -> Int? {
        let covered = layout.coveredPlaces(onPage: page)
        let columns = HomeLayout.canonicalColumns
        return (0..<HomeLayout.canonicalCapacity)
            .filter { !covered.contains($0) }
            .min { first, second in
                let firstDistance = abs(first % columns - place % columns) + abs(first / columns - place / columns)
                let secondDistance = abs(second % columns - place % columns) + abs(second / columns - place / columns)
                return firstDistance != secondDistance ? firstDistance < secondDistance : first < second
            }
    }

    /// Where the dragged icon goes when held near another, which `others`
    /// lists with the icons around it, the dragged one left out, and `place`
    /// turns a position among them into a slot: before it
    /// when held over its left half, after it over its right half. So the
    /// icon the finger moves toward stays put, and the dragged icon can reach
    /// it to go in. Over the middle of an icon it's already beside, the
    /// dragged icon stays where it is rather than swap sides as the finger
    /// wavers, and over its own place, it stays there.
    private func slot(
        beside spot: HomeIconSpot,
        isBefore: Bool,
        among others: [HomeItem],
        at center: CGPoint,
        metrics: HomeMetrics,
        place: (Int) -> HomeSlot
    ) -> HomeSlot {
        guard let drag, spot.item != drag.item, let index = others.firstIndex(of: spot.item) else {
            return place(min(spot.index, others.count))
        }
        let before = place(index)
        let after = place(index + 1)
        if isOverIcon(spot, center, metrics: metrics), drag.target == before || drag.target == after {
            return drag.target
        }
        return isBefore ? before : after
    }

    /// The icon on the page showing at the place nearest to `center`, as
    /// `shown` has them, or nil when that place is free.
    private func pageIcon(near center: CGPoint, in shown: HomeLayout, metrics: HomeMetrics) -> HomeIconSpot? {
        let current = page ?? 0
        guard current < shown.pages.count else {
            return nil
        }
        let place = metrics.gridIndex(nearest: center)
        guard let index = shown.grid(forPage: current, on: metrics).item(covering: place) else {
            return nil
        }
        return HomeIconSpot(item: shown.pages[current][index], index: index, center: shown.center(ofPage: current, index: index, on: metrics))
    }

    /// The dock icon nearest to `center`, as `shown` has the icons, or nil
    /// when the dock is empty.
    private func dockIcon(near center: CGPoint, in shown: HomeLayout, metrics: HomeMetrics) -> HomeIconSpot? {
        let contents = dockContents(of: shown)
        let spots = shown.dock.indices.map { index in
            HomeIconSpot(item: shown.dock[index], index: index, center: metrics.dockIconCenter(at: index, in: contents), size: metrics.dockIconSize(contents))
        }
        return spots.min { first, second in
            hypot(first.center.x - center.x, first.center.y - center.y) < hypot(second.center.x - center.x, second.center.y - center.y)
        }
    }

    /// Whether an icon held at `point` is over the icon at `spot` itself,
    /// rather than beside it, which is closer in for a smaller icon, as in
    /// an iPad dock whose icons have shrunk to fit.
    private func isOverIcon(_ spot: HomeIconSpot, _ point: CGPoint, metrics: HomeMetrics) -> Bool {
        let reach = (spot.size ?? metrics.iconSize) * HomeDesign.mergeZone
        return abs(point.x - spot.center.x) <= reach && abs(point.y - spot.center.y) <= reach
    }

    /// What the dock holds with room for one more icon than `others` has in
    /// it, as far as it can hold, for telling whether the icon being dragged
    /// is over it.
    private func dockContentsHolding(oneMoreThan others: HomeLayout) -> HomeDockContents {
        HomeDockContents(icons: min(others.dock.count + 1, HomeLayout.dockCapacity), recents: dockRecents.count)
    }

    /// Bounces the iPad's dock when what's being dragged comes over it and
    /// it can't take it, as iPadOS's does on the Home Screen, once a drag:
    /// any icon once the dock is full. Going into an icon there to make a
    /// folder still works.
    private func bounceDockIfRefusing(at center: CGPoint, metrics: HomeMetrics) {
        guard let drag, !drag.hasBouncedDock, !SharedModel.isPhone else {
            return
        }
        var others = layout
        others.remove(drag.item)
        guard others.dock.count >= HomeLayout.dockCapacity,
              metrics.dockContains(center, dockContentsHolding(oneMoreThan: others)) else {
            return
        }
        bounceDock()
    }

    /// The center of the icon at a slot, on screen. A slot on a page is taken
    /// to be on the page showing, and one in a folder in the open folder.
    private func iconCenter(of slot: HomeSlot, in layout: HomeLayout, metrics: HomeMetrics) -> CGPoint {
        switch slot {
        case .page(_, let index):
            layout.center(ofPage: page ?? 0, index: index, on: metrics)
        case .pagePlace(let targetPage, let place):
            layout.center(ofPage: targetPage, place: place, on: metrics)
        case .dock(let index):
            metrics.dockIconCenter(at: index, in: dockContents(of: layout))
        case .folder(_, let index):
            folderIconCenter(at: index, metrics: metrics)
        }
    }

    /// Makes room for the dragged icon at `target` once it has stayed there a
    /// moment.
    private func scheduleReflow(to target: HomeSlot) {
        guard target != pendingTarget else {
            return
        }
        pendingTarget = target
        reflowTask?.cancel()
        guard target != drag?.target else {
            return
        }
        reflowTask = Task { [weak self] in
            try? await Task.sleep(for: HomeDesign.reflowDelay)
            guard !Task.isCancelled else {
                return
            }
            self?.move(to: target)
        }
    }

    private func move(to target: HomeSlot) {
        guard var drag else {
            return
        }
        drag.target = target
        drag.preview = layout.moving(drag.item, with: drag.extras, to: target)
        withAnimation(HomeDesign.reflow) {
            self.drag = drag
        }
    }

    // MARK: Making and filling folders

    /// The icon a dragged one is held over closely enough to go into: an app,
    /// Settings or a folder, on the page showing or in the dock, with the
    /// dragged icon over most of it. A folder being dragged goes into
    /// nothing, as folders don't hold folders.
    private func mergeCandidate(at center: CGPoint, metrics: HomeMetrics) -> HomeItem? {
        // The signing widget neither goes into anything
        // nor takes anything in (2.0.0.51).
        guard let drag, !drag.holdsFolder, !drag.item.isWidget else {
            return nil
        }
        let shown = drag.preview
        let spot = if metrics.dockContains(center, dockContents(of: shown)) {
            dockIcon(near: center, in: shown, metrics: metrics)
        } else {
            pageIcon(near: center, in: shown, metrics: metrics)
        }
        guard let spot, spot.item != drag.item, !spot.item.isWidget, isOverIcon(spot, center, metrics: metrics) else {
            return nil
        }
        return spot.item
    }

    /// Makes ready to put the dragged icon into `candidate` once it has
    /// hovered there a moment, and opens a folder hovered over a little
    /// longer, so the icon can go in at a place of its choosing.
    private func scheduleMerge(into candidate: HomeItem) {
        guard candidate != pendingMerge else {
            return
        }
        cancelMerge()
        pendingMerge = candidate
        mergeTask = Task { [weak self] in
            try? await Task.sleep(for: HomeDesign.mergeDelay)
            guard !Task.isCancelled, let self, var drag = self.drag else {
                return
            }
            drag.mergeTarget = candidate
            withAnimation(HomeDesign.mergeHighlight) {
                self.drag = drag
            }
            guard case .folder(let id) = candidate else {
                return
            }
            try? await Task.sleep(for: HomeDesign.folderHoverOpenDelay)
            guard !Task.isCancelled else {
                return
            }
            openFolderWithDrag(id)
        }
    }

    /// Stops making ready to put the dragged icon into another.
    private func cancelMerge() {
        pendingMerge = nil
        mergeTask?.cancel()
        mergeTask = nil
        guard var drag, drag.mergeTarget != nil else {
            return
        }
        drag.mergeTarget = nil
        withAnimation(HomeDesign.mergeHighlight) {
            self.drag = drag
        }
    }

    /// Opens the folder a dragged icon has hovered over, so it can be dropped
    /// in at a place of its choosing. The icon goes in at the folder's end
    /// to begin with, so it stays in wherever it's let go while the folder is
    /// open; held outside the folder, the folder lets it out again.
    private func openFolderWithDrag(_ id: String) {
        // An icon dragged out of a folder has its drag in that folder's view,
        // which another folder opening would take away, freezing the drag.
        // It goes into the end of the folder it's held over instead, when let
        // go there.
        guard openFolderID == nil || openFolderID == id else {
            return
        }
        guard var drag, let items = layout.folders[id]?.items else {
            return
        }
        pendingMerge = nil
        mergeTask = nil
        reflowTask?.cancel()
        reflowTask = nil
        stopPageTurn()
        let target = HomeSlot.folder(id, index: items.count(where: { $0 != drag.item }))
        drag.mergeTarget = nil
        drag.target = target
        drag.preview = layout.moving(drag.item, with: drag.extras, to: target)
        pendingTarget = target
        self.drag = drag
        openFolder(id)
    }

    // MARK: Turning pages while dragging

    /// Starts turning pages while the finger holds the icon at the left or
    /// right side of the screen, and stops when it moves away.
    private func updatePageTurn(at finger: CGPoint, metrics: HomeMetrics) {
        let edge = HomeDesign.pageTurnEdge
        let direction = if metrics.dockContains(finger, dockContents) {
            0
        } else if finger.x < edge {
            -1
        } else if finger.x > metrics.size.width - edge {
            1
        } else {
            0
        }
        guard direction != pageTurnDirection else {
            return
        }
        stopPageTurn()
        pageTurnDirection = direction
        guard direction != 0 else {
            return
        }
        pageTurnTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: HomeDesign.pageTurnDelay)
                guard !Task.isCancelled else {
                    return
                }
                self?.turnPage(by: direction)
            }
        }
    }

    private func stopPageTurn() {
        pageTurnTask?.cancel()
        pageTurnTask = nil
        pageTurnDirection = 0
    }

    /// Turns to the next or previous page with the dragged icon. Past the last
    /// page a new one opens, unless the last page holds only the dragged icon.
    private func turnPage(by direction: Int) {
        guard let drag, let metrics, !isFolderShown else {
            return
        }
        let next = (page ?? 0) + direction
        let pages = drag.preview.pages
        guard next >= 0 else {
            return
        }
        if next >= pages.count {
            let lastPageHasOtherIcons = pages.last?.contains { $0 != drag.item } ?? false
            guard next == pages.count, lastPageHasOtherIcons else {
                return
            }
        }

        var others = layout
        others.remove(drag.item)
        let count = next < others.pages.count ? others.pages[next].count : 0
        let place = metrics.gridIndex(nearest: liftedIconCenter)
        // The icon lands on the place under the finger
        // on the new page (2.0.0.101); the widget keeps
        // beside-the-icon insertion.
        let target: HomeSlot = drag.item.isWidget
            ? .page(next, index: others.grid(forPage: next, on: metrics).item(covering: place) ?? count)
            : .pagePlace(next, place: others.canonicalPlace(place, on: metrics))
        reflowTask?.cancel()
        pendingTarget = target
        cancelMerge()
        var turned = drag
        turned.target = target
        turned.preview = layout.moving(drag.item, with: drag.extras, to: target)
        turned.mergeTarget = nil
        turned.pageArrivedAt = Date()
        withAnimation(HomeDesign.reflow) {
            self.drag = turned
            page = next
        }
        LCUtils.zcLog("[ZC] edit paging turn page=\(next) dragging=true")
    }

    // MARK: Removing

    /// Asks whether to delete the app behind an icon, as its minus badge
    /// does. The signing widget's badge removes the widget outright
    /// (2.0.0.51), as removing a widget on iOS does.
    func requestRemoval(of item: HomeItem) {
        if item.isWidget {
            removeWidget(item)
            return
        }
        guard case .app(let key) = item, let app = apps[key] else {
            return
        }
        pendingRemoval = app
    }

    /// Takes the signing widget off the desktop.
    func removeWidget(_ item: HomeItem) {
        guard item.isWidget else {
            return
        }
        var updated = layout
        updated.remove(item)
        updated.removeEmptyPages()
        withAnimation(HomeDesign.reflow) {
            layout = updated
        }
        clampPage()
        HomeLayoutStorage.save(updated)
        LCUtils.zcLog("[ZC] signing widget removed")
    }

    /// Whether the App IDs widget can be added: the tile
    /// is the combined build's own (2.0.0.76) and reads
    /// SideStore's store itself, so it needs SideStore
    /// built in, not the Widget app installed. The
    /// standalone build offers no widget.
    var canAddSigningWidget: Bool {
        ZCSideStoreSupport.isAvailable
    }

    /// Puts a signing widget on the desktop (2.0.0.51): 2 by 2, or
    /// 4 by 2 across, at the first place it fits, turning to its page.
    func addSigningWidget(wide: Bool) {
        guard canAddSigningWidget else {
            return
        }
        let item = HomeItem.widget((wide ? "signing4x2-" : "signing2x2-") + UUID().uuidString.lowercased())
        var updated = layout
        updated.append(item)
        updated.removeEmptyPages()
        withAnimation(HomeDesign.reflow) {
            layout = updated
        }
        if let targetPage = updated.slot(of: item)?.page {
            page = targetPage
        }
        HomeLayoutStorage.save(updated)
        LCUtils.zcLog("[ZC] signing widget added wide=\(wide)")
    }

    /// Asks whether to delete an app, as Remove App does.
    func requestRemoval(of app: LCAppModel) {
        pendingRemoval = app
    }

    /// The question asked before an app is deleted.
    var removalTitle: String {
        "zc.home.deleteTitle %@".localizeWithFormat(pendingRemoval?.displayName ?? "")
    }

    /// Deletes an app, and its data unless the person chose to keep it.
    func removeApp(_ app: LCAppModel, deletingData: Bool) {
        Task {
            await coordinator.uninstall(app, deletingData: deletingData)
        }
    }

    /// Whether an icon shows a minus badge in edit mode. Settings and folders
    /// can't be removed, and a shared app has to be made private again in its
    /// settings first, as in LiveContainer.
    func isRemovable(_ item: HomeItem) -> Bool {
        if item.isWidget {
            return true
        }
        guard case .app(let key) = item, let app = apps[key] else {
            return false
        }
        return !app.uiIsShared
    }
}
