//
//  ResetSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UserNotifications

/// Settings > General > Restore (2.0.0.26), laid out like
/// the Restore choices of the Settings app: putting the
/// Home Screen back the way it first was (layout,
/// wallpaper and the built-in shortcuts), restoring
/// zContainer itself (every guest app and its data and
/// the third-party modules go; zContainer's own core
/// modules and the built-in SideStore stay), and clearing
/// the notifications the apps inside sent.
struct ResetSettingsView: View {
    @Environment(HomeScreenModel.self) private var home
    @Environment(WallpaperStore.self) private var wallpaper

    @State private var isConfirmingDesktopRestore = false
    @State private var isConfirmingZContainerRestore = false
    @State private var isConfirmingZContainerRestoreAgain = false
    @State private var isRestoring = false
    /// Goes up by one after each restore, for the haptic
    /// that confirms it.
    @State private var resetCount = 0

    var body: some View {
        List {
            Section {
                Button("zc.settings.restore.desktop".loc) {
                    isConfirmingDesktopRestore = true
                }
                .disabled(isRestoring)
                .confirmationDialog(
                    "zc.settings.restore.desktopTitle".loc,
                    isPresented: $isConfirmingDesktopRestore,
                    titleVisibility: .visible
                ) {
                    Button("zc.settings.restore.desktopConfirm".loc, role: .destructive, action: restoreDesktop)
                } message: {
                    Text("zc.settings.restore.desktopMessage".loc)
                }
            } footer: {
                Text("zc.settings.restore.desktopFooter".loc)
            }

            Section {
                Button("zc.settings.restore.zcontainer".loc, role: .destructive) {
                    isConfirmingZContainerRestore = true
                }
                .disabled(isRestoring)
                .confirmationDialog(
                    "zc.settings.restore.zcontainerTitle".loc,
                    isPresented: $isConfirmingZContainerRestore,
                    titleVisibility: .visible
                ) {
                    Button("zc.settings.restore.zcontainerContinue".loc, role: .destructive) {
                        isConfirmingZContainerRestoreAgain = true
                    }
                } message: {
                    Text("zc.settings.restore.zcontainerMessage".loc)
                }
                .alert("zc.settings.restore.zcontainerTitle".loc, isPresented: $isConfirmingZContainerRestoreAgain) {
                    Button("zc.settings.restore.zcontainerConfirm".loc, role: .destructive, action: restoreZContainer)
                    Button("lc.common.cancel".loc, role: .cancel) { }
                } message: {
                    Text("zc.settings.restore.zcontainerMessageAgain".loc)
                }
                if isRestoring {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("zc.settings.restore.restoring".loc)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("zc.settings.restore.zcontainerFooter".loc)
            }

            Section {
                Button("lc.settings.clearNotifications".loc, action: clearNotifications)
                    .disabled(isRestoring)
            } footer: {
                Text("zc.settings.reset.notificationsFooter".loc)
            }
        }
        .navigationTitle("zc.settings.restore".loc)
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: resetCount)
    }

    /// The desktop goes back to first-launch: layout,
    /// wallpaper and the built-in shortcuts.
    private func restoreDesktop() {
        home.restoreDesktop()
        wallpaper.useDefault()
        resetCount += 1
    }

    /// zContainer goes back to a fresh install's state:
    /// guest apps, their data and third-party modules are
    /// deleted, then the desktop is restored. The core
    /// modules and the built-in SideStore stay.
    private func restoreZContainer() {
        isRestoring = true
        Task {
            _ = await home.restoreZContainer()
            wallpaper.useDefault()
            isRestoring = false
            resetCount += 1
        }
    }

    /// Removes the notifications delivered and waiting to be delivered, and
    /// the badge on zContainer's icon, which the apps inside set.
    private func clearNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        center.setBadgeCount(0)
        resetCount += 1
    }
}
