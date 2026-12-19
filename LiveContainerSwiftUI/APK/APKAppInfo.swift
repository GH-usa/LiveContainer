//
//  APKAppInfo.swift
//  LiveContainerSwiftUI
//
//  An APK on the Home Screen is an LCAppInfo like any other app:
//  its folder holds a synthesized Info.plist (package as bundle
//  ID, label as display name, version code as build), the APK
//  itself, and the icon the Home Screen cache reads. These are
//  the marks that say so, kept in LCAppInfo.plist with the rest
//  of the app's settings.
//

import Foundation

/// Which Android runtime opens an APK app. ZCDroid is the
/// default since 2.0.0.24; Husk and Andarium remain for apps
/// set to them, with ZCDroid as the fallback when they
/// aren't installed.
enum APKRuntime: String {
    case zcdroid
    case husk
    case andarium
}

extension LCAppInfo {
    /// Whether this app is an APK, opened through an Android
    /// runtime rather than run as a guest.
    var isAPKApp: Bool {
        get { (info()["isAPKApp"] as? NSNumber)?.boolValue ?? false }
        set {
            info()["isAPKApp"] = newValue
            save()
        }
    }

    /// The Android package name of an APK app.
    var apkPackage: String? {
        get { info()["apkPackage"] as? String }
        set {
            info()["apkPackage"] = newValue
            save()
        }
    }

    /// The runtime an APK app opens with.
    var apkRuntime: APKRuntime {
        get { APKRuntime(rawValue: info()["apkRuntime"] as? String ?? "") ?? .zcdroid }
        set {
            info()["apkRuntime"] = newValue.rawValue
            save()
        }
    }

    /// The Husk library folder zContainer staged this app
    /// into, once it has. The registry sync reads it to tell
    /// "never staged" from "deleted inside Husk".
    var huskLibraryID: String? {
        get { info()["huskLibraryID"] as? String }
        set {
            info()["huskLibraryID"] = newValue
            save()
        }
    }

    /// Whether zContainer has ever staged this app into
    /// Husk's library (2.0.0.21). huskLibraryID alone could
    /// not say so for apps staged before it existed, and
    /// the sync skipped those entirely — a Husk-side
    /// deletion then left the desktop icon behind.
    var apkStagedInHusk: Bool {
        get { (info()["apkStagedInHusk"] as? NSNumber)?.boolValue ?? false }
        set {
            info()["apkStagedInHusk"] = newValue
            save()
        }
    }

    /// The APK file inside an APK app's folder.
    var apkFileURL: URL? {
        guard isAPKApp, let bundlePath = bundlePath() else {
            return nil
        }
        return URL(filePath: bundlePath).appending(path: "base.apk", directoryHint: .notDirectory)
    }
}

extension LCAppModel {
    /// Whether this app is an APK app.
    var uiIsAPKApp: Bool {
        appInfo.isAPKApp
    }
}
