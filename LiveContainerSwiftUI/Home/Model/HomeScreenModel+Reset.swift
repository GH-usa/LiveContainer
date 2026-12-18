//
//  HomeScreenModel+Reset.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > General > Reset > Reset Home Screen Layout.
extension HomeScreenModel {
    /// Lays the Home Screen out again the way a first launch
    /// does: Settings in the dock with the built-in shortcuts
    /// that remain, and everything else on the pages sorted
    /// by name. The first page shows when it's done.
    func resetLayout() {
        if isEditing {
            endEditing()
        }
        let fresh = HomeLayout.firstLaunch(apps: sharedModel.apps)
        // The folders go, so an open one's state goes too, as Settings may
        // have been opened from one.
        openFolderID = nil
        isFolderShown = false
        isFolderSettled = false
        isFolderLetOut = false
        isEditingFolderName = false
        folderPage = 0
        layout = fresh
        page = 0
        HomeLayoutStorage.save(fresh)
    }
}
