//
//  HomeScreenModel+HomeButton.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The Home button, zContainer's stand-in for the iPhone's: what pressing it
/// does, and when the Home Screen shows it. Screens opened over the Home
/// Screen and search show it too, each in its own place.
extension HomeScreenModel {
    /// Does what pressing Home does on iOS, one step at a time. A screen open
    /// over the Home Screen closes, along with search behind it, as opening an
    /// app from search would have closed it. Otherwise an open folder closes,
    /// then search, then edit mode ends, and otherwise the first page comes
    /// back.
    func goHome() {
        // Home from the card switcher (2.0.0.113,
        // Jonny's recording): the deck slides out and
        // the desktop de-blurs, windows already
        // minimized. Routing through minimizeAllWindows
        // here shrank the borrowed windows into the
        // quick bar under the deck — the black, jerky
        // animation — and left the deck up.
        if #available(iOS 16.0, *), MultitaskDockManager.shared.isTaskSwitcherOpen {
            MultitaskDockManager.shared.goHome()
            validateFloatingButton()
            return
        }
        // One Home step lands on the desktop (2.0.0.6): multitask
        // windows go back to the dock first, so closing a presented
        // screen never bounces back into a guest window.
        if #available(iOS 16.0, *), MultitaskDockManager.shared.hasVisibleWindows {
            MultitaskDockManager.shared.minimizeAllWindows()
            if presentedScreen != nil {
                dismissPresentedScreen()
            }
            // Search closes on the way home too
            // (2.0.0.98, Jonny): with windows in the
            // dock it used to stay up over the desktop,
            // so Home from search landed back in search.
            if isSearching {
                closeSearch()
            }
            validateFloatingButton()
            return
        }
        if presentedScreen != nil {
            dismissPresentedScreen()
            if isSearching {
                closeSearch()
            }
        } else if openFolderID != nil && isFolderShown {
            closeFolder()
        } else if isSearching {
            closeSearch()
        } else if isEditing {
            endEditing()
        } else if (page ?? 0) != 0 {
            showPage(0)
        }
        validateFloatingButton()
    }

    /// Landing on the desktop checks the floating button is
    /// really there and rebuilds it when a guest's freeze or
    /// exit took it (2.0.0.52): once now, and once after the
    /// windows settle.
    private func validateFloatingButton() {
        HostHomeButtonController.shared.validateAndRestore()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            HostHomeButtonController.shared.validateAndRestore()
        }
    }

    /// Whether pressing the Home button on the Home Screen itself would do
    /// something: in edit mode and away from the first page. It shows then.
    var homeButtonDoesSomething: Bool {
        isEditing || (page ?? 0) != 0
    }

    /// What the row above the dock shows. When there is more than one page,
    /// the page dots take it while the pages move and for the whole of edit
    /// mode, as on iOS, so it always shows which page is up while icons are
    /// moved. Otherwise "Search" shows on every page, as on iOS
    /// (2.0.0.31): the row used to swap in a fixed Home button away from
    /// the first page, which read as a stray floating button over the
    /// search pill's place. The Home button keeps the row only in
    /// single-page edit mode, where the dots never show and it is the
    /// way out. The Home button stays out of the row when it stands
    /// beside the screen instead (`homeButtonInRow` false), as on an iPad
    /// turned to landscape.
    func pillContent(homeButtonInRow: Bool) -> HomePillContent {
        if pageCount > 1 && (isEditing || showsPageDots || drag != nil) {
            .pageDots
        } else if homeButtonInRow && isEditing {
            .homeButton
        } else {
            .search
        }
    }
}
