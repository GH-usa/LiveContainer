//
//  HomeAddAppSheet.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The apps the multitask dock's plus offers, in a sheet over everything:
/// those that can run with multitasking and aren't running yet, all sorted
/// by name. In the plain mode the built-ins — Settings, SourceBox and
/// SideStore — are entries in that same order among the guests, not a row
/// of their own on top (2.0.0.113, Jonny). Picking a guest opens it with
/// multitasking, and it joins the dock. Dark, as the Home Screen and the
/// dock are, which its white icon names are drawn for.
struct HomeAddAppSheet: View {
    @Environment(HomeScreenModel.self) private var model
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon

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
        let entries = sortedEntries
        let metrics = model.padMetrics ?? model.metrics ?? .reference

        NavigationStack {
            Group {
                if entries.isEmpty && model.multitaskAddMode != .plain {
                    ContentUnavailableView {
                        Label("zc.multitask.addApp".loc, systemImage: "square.stack")
                    } description: {
                        Text("zc.multitask.addApp.noApps".loc)
                    }
                } else {
                    ScrollView {
                        // One grid for built-ins and guests
                        // alike, in name order (2.0.0.113,
                        // Jonny), laid out as HomeAppPickerGrid
                        // lays the guests out.
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.cellWidth), spacing: 0)], spacing: 18) {
                            ForEach(entries) { entry in
                                Button {
                                    pick(entry)
                                } label: {
                                    HomeIconContent(item: entry.item, app: entry.app, metrics: metrics, showsLabel: true, darkModeIcon: darkModeIcon)
                                }
                                .buttonStyle(HomeIconButtonStyle())
                                .accessibilityLabel(entry.name)
                            }
                        }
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

    /// One entry in the sheet: a guest app, or one of
    /// the built-ins the plain mode offers (2.0.0.106,
    /// Jonny). The built-ins carry the names their
    /// labels show, so they sort by what is read.
    private enum Entry: Identifiable {
        case app(LCAppModel)
        case settings
        case sourcebox
        case sidestore

        var id: String {
            item.id
        }

        /// The desktop item whose icon and label the
        /// entry shows, as a guest's or a built-in's.
        var item: HomeItem {
            switch self {
            case .app(let app):
                .app(app.homeKey ?? "")
            case .settings:
                .settings
            case .sourcebox:
                .sourcebox
            case .sidestore:
                .sidestore
            }
        }

        var app: LCAppModel? {
            if case .app(let app) = self {
                app
            } else {
                nil
            }
        }

        var name: String {
            switch self {
            case .app(let app):
                app.displayName
            case .settings:
                "lc.tabView.settings".loc
            case .sourcebox:
                "SourceBox"
            case .sidestore:
                "SideStore"
            }
        }

        /// What breaks a tie between entries that share
        /// a name, so the order is steady: a guest's
        /// home key, a built-in's item id.
        var tiebreak: String {
            switch self {
            case .app(let app):
                app.homeKey ?? app.displayName
            case .settings, .sourcebox, .sidestore:
                item.id
            }
        }
    }

    /// Everything the sheet offers, sorted by name the
    /// way the desktop sorts its apps (first launch,
    /// organize): localized, so Chinese names order by
    /// their pinyin reading among the English ones, and
    /// the tiebreak keeps same-name entries steady. The
    /// candidates still come from the model in the Home
    /// Screen's order, hidden ones appended once
    /// revealed; only the showing order is by name. The
    /// built-ins join the plain mode's entries and sort
    /// among the guests (2.0.0.113, Jonny); the split
    /// modes offer guests only, as before.
    private var sortedEntries: [Entry] {
        var entries = model.multitaskAddCandidates.map(Entry.app)
        if model.multitaskAddMode == .plain {
            // Built-ins already running stay out, same
            // as guests (2.0.0.117, Jonny): Settings
            // mounted or presented, SourceBox's guest
            // container in use, SideStore's container
            // in use.
            let dock = MultitaskDockManager.hasWindows ? MultitaskDockManager.shared : nil
            let settingsRunning = model.hostWindowScreens.contains { $0.id == HomeItem.settings.id }
                || model.presentedScreen?.id == HomeItem.settings.id
                || (dock?.hasWindow(container: MultitaskDockManager.builtinSettingsUUID) ?? false)
            if !settingsRunning {
                entries.append(.settings)
            }
            let sourceBoxRunning = model.apps.values.contains { app in
                guard app.bundleIdentifier == "com.jonny.sourcebox",
                      let folderName = app.uiSelectedContainer?.folderName else { return false }
                return MultitaskManager.isUsing(container: folderName)
                    || (dock?.hasWindow(container: folderName) ?? false)
            }
            if !sourceBoxRunning {
                entries.append(.sourcebox)
            }
            if ZCSideStoreSupport.isAvailable,
               !MultitaskManager.isUsing(container: "builtinSideStore"),
               !(dock?.hasWindow(container: "builtinSideStore") ?? false) {
                entries.append(.sidestore)
            }
        }
        let visible = entries.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return first.tiebreak.localizedStandardCompare(second.tiebreak) == .orderedAscending
        }
        // Revealed hidden apps queue after the visible
        // ones in their own order, never mixed into the
        // name sort or pinned to the top (2.0.0.117, Jonny).
        guard showsHiddenApps else { return visible }
        return visible + model.hiddenMultitaskAddCandidates.map(Entry.app)
    }

    /// What picking an entry does, as each did before
    /// the entries shared one grid.
    private func pick(_ entry: Entry) {
        switch entry {
        case .app(let app):
            didPickApp = app.appInfo.isLocked || app.appInfo.isHidden
            model.addToMultitasking(app)
        case .settings:
            dismiss()
            model.present(.settings)
        case .sourcebox:
            dismiss()
            model.openSourceBox()
        case .sidestore:
            dismiss()
            model.launchSideStore(from: .sidestore)
        }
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
