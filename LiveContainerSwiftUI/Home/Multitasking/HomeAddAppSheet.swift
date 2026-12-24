//
//  HomeAddAppSheet.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The apps the multitask dock's plus offers, in a sheet over everything:
/// those that can run with multitasking and aren't running yet, in the Home
/// Screen's order. Picking one opens it with multitasking, and it joins the
/// dock. Dark, as the Home Screen and the dock are, which its white icon
/// names are drawn for.
struct HomeAddAppSheet: View {
    @Environment(HomeScreenModel.self) private var model
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss

    /// Whether the hidden apps show (2.0.0.96, Jonny):
    /// five taps on the sheet's blank area reveal
    /// them, five more hide them again. The count
    /// resets when taps stop, so stray taps never
    /// add up across a visit. Revealing asks for Face
    /// ID while Strict Hiding is on (2.0.0.98), the
    /// same ask search's Hidden section makes, and
    /// shares its unlock state; hiding again needs
    /// no ask and locks the showing too.
    @State private var showsHiddenApps = false
    /// A reveal's Face ID ask is up, so more taps
    /// don't stack a second one.
    @State private var isAskingAuthentication = false
    /// An app was picked: its open ends the showing
    /// itself, so the sheet going away must not lock
    /// first and make the open ask for Face ID again.
    @State private var didPickApp = false
    @State private var blankTapCount = 0
    @State private var lastBlankTap: Date?

    var body: some View {
        let apps = model.multitaskAddCandidates
            + (showsHiddenApps ? model.hiddenMultitaskAddCandidates : [])

        NavigationStack {
            Group {
                if apps.isEmpty && model.multitaskAddMode != .plain {
                    ContentUnavailableView {
                        Label("zc.multitask.addApp".loc, systemImage: "square.stack")
                    } description: {
                        Text("zc.multitask.addApp.noApps".loc)
                    }
                } else {
                    ScrollView {
                        // Built-ins first (2.0.0.106, Jonny):
                        // Settings, SourceBox and SideStore
                        // were missing from the plus panel.
                        if model.multitaskAddMode == .plain {
                            builtinRow
                        }
                        HomeAppPickerGrid(apps: apps, metrics: model.padMetrics ?? model.metrics ?? .reference, onPick: { app in
                            didPickApp = app.appInfo.isLocked || app.appInfo.isHidden
                            model.addToMultitasking(app)
                        })
                            .padding(.horizontal, 8)
                            .padding(.vertical, 16)
                    }
                    .scrollIndicators(.hidden)
                }
            }
            .navigationTitle(model.multitaskAddMode == .plain ? "zc.multitask.addApp".loc : "zc.splitScreen.chooseApp".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if #available(iOS 26.0, *) {
                        Button(role: .close) {
                            dismiss()
                        }
                    } else {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("lc.common.cancel".loc)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
        // Blank-area taps (2.0.0.96): simultaneous, so
        // scrolling and picking keep working; picking
        // an app closes the sheet, so five taps that
        // land are five on the blank area. A pause
        // over a second starts the count over.
        .simultaneousGesture(TapGesture().onEnded {
            let now = Date()
            if let lastBlankTap, now.timeIntervalSince(lastBlankTap) > 1 {
                blankTapCount = 0
            }
            lastBlankTap = now
            blankTapCount += 1
            if blankTapCount >= 5 {
                blankTapCount = 0
                toggleHiddenApps()
            }
        })
        // Leaving the sheet ends the showing too
        // (2.0.0.98): the next visit's five taps ask
        // again under Strict Hiding instead of riding
        // an unlock nobody remembers granting. A pick
        // already made opens through the coordinator,
        // which ends the showing itself.
        .onDisappear {
            if showsHiddenApps && !didPickApp {
                sharedModel.relockHiddenApps(reason: "add-app sheet left")
            }
            showsHiddenApps = false
            didPickApp = false
        }
    }

    private var builtinRow: some View {
        HStack(spacing: 28) {
            builtinButton(name: "lc.tabView.settings".loc) {
                HomeSettingsArtwork(size: 60, cornerRadius: 13)
            } action: {
                dismiss()
                model.present(.settings)
            }
            builtinButton(name: "SourceBox") {
                HomeSourceBoxArtwork(size: 60, cornerRadius: 13)
            } action: {
                dismiss()
                model.present(.sourcebox)
            }
            if ZCSideStoreSupport.isAvailable {
                builtinButton(name: "SideStore") {
                    HomeSideStoreArtwork(size: 60, cornerRadius: 13)
                } action: {
                    dismiss()
                    model.launchSideStore(from: .sidestore)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
    }

    private func builtinButton<Icon: View>(
        name: String,
        @ViewBuilder icon: () -> Icon,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                icon()
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    /// Five blank taps landed: hide at once, or reveal
    /// — under Strict Hiding only after Face ID, the
    /// host's own ask (2.0.0.98, Jonny). Cancelling
    /// leaves the hidden apps hidden, with the reason
    /// on the desktop's error line.
    private func toggleHiddenApps() {
        if showsHiddenApps {
            withAnimation {
                showsHiddenApps = false
            }
            sharedModel.relockHiddenApps(reason: "add-app sheet five-tap hide")
            LCUtils.zcLog("[ZC] add-app sheet hidden apps hidden")
            return
        }
        let strictHiding = LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding")
        guard strictHiding, !sharedModel.isHiddenAppUnlocked else {
            withAnimation {
                showsHiddenApps = true
            }
            LCUtils.zcLog("[ZC] add-app sheet hidden apps shown")
            return
        }
        guard !isAskingAuthentication else { return }
        isAskingAuthentication = true
        Task {
            defer { isAskingAuthentication = false }
            do {
                guard try await LCUtils.authenticateUser() else {
                    model.coordinator.errorMessage = "zc.hidden.openAuthFailed".loc
                    return
                }
            } catch {
                model.coordinator.errorMessage = error.localizedDescription
                return
            }
            withAnimation {
                showsHiddenApps = true
            }
            LCUtils.zcLog("[ZC] add-app sheet hidden apps shown after authentication")
        }
    }
}
