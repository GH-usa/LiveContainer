//
//  ZCRefreshBridge.swift
//  SideStoreSupport
//
//  The desktop signing widget's way into the refresh
//  channel (2.0.0.51). The widget lives in the
//  LiveContainerSwiftUI module, which builds before
//  this one and can't import it, so the two talk by
//  notification: the widget posts ZCRefreshAllRequested,
//  this bridge runs the same background refresh the
//  Refresh All Apps shortcut runs, and posts
//  ZCRefreshFinished with the error, if any. Signing
//  itself stays SideStore's, untouched.
//

import Foundation

@objc(ZCRefreshBridge)
final class ZCRefreshBridge: NSObject {
    @objc static let shared = ZCRefreshBridge()

    /// Refreshes every app in the background, answering
    /// with ZCRefreshFinished. A second ask while one
    /// runs answers at once with the handler's own
    /// in-progress error.
    @objc func refreshAll() {
        Task {
            let progress = Progress(totalUnitCount: 100)
            RefreshHandler.shared.progress = progress
            do {
                try await RefreshHandler.shared.startRefresh(
                    identifier: "RefreshAllAppsWidgetIntent",
                    mangledName: "9SideStore26RefreshAllAppsWidgetIntentV"
                )
                post(error: nil)
            } catch {
                post(error: error.localizedDescription)
            }
        }
    }

    private func post(error: String?) {
        var userInfo: [String: Any] = [:]
        if let error {
            userInfo["error"] = error
        }
        NotificationCenter.default.post(
            name: Notification.Name("ZCRefreshFinished"),
            object: nil,
            userInfo: userInfo
        )
    }
}
