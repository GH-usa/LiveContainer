//
//  AppInstallMode.swift
//  LiveContainerSwiftUI
//
//  How an install the person starts treats an app
//  that is installed already (2.0.0.51): the default
//  mode asks where the new copy goes, as installs
//  always have; the silent mode replaces the
//  installed copy of the same bundle ID directly,
//  with no question — batch installs included.
//  Several copies still ask which one (there is no
//  copy to guess), and a locked or hidden copy
//  still asks for Face ID.
//

import Foundation

enum AppInstallMode: String, CaseIterable {
    case `default`
    case silent

    /// The mode chosen in Settings > Apps.
    static var current: AppInstallMode {
        get {
            AppInstallMode(rawValue: LCUtils.appGroupUserDefault.string(forKey: "ZCAppInstallMode") ?? "") ?? .default
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue.rawValue, forKey: "ZCAppInstallMode")
        }
    }
}
