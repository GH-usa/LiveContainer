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
    @Environment(\.dismiss) private var dismiss

    /// Whether the hidden apps show (2.0.0.96, Jonny):
    /// five taps on the sheet's blank area reveal
    /// them, five more hide them again. The count
    /// resets when taps stop, so stray taps never
    /// add up across a visit.
    @State private var showsHiddenApps = false
    @State private var blankTapCount = 0
    @State private var lastBlankTap: Date?

    var body: some View {
        let apps = model.multitaskAddCandidates
            + (showsHiddenApps ? model.hiddenMultitaskAddCandidates : [])

        NavigationStack {
            Group {
                if apps.isEmpty {
                    ContentUnavailableView {
                        Label("zc.multitask.addApp".loc, systemImage: "square.stack")
                    } description: {
                        Text("zc.multitask.addApp.noApps".loc)
                    }
                } else {
                    ScrollView {
                        HomeAppPickerGrid(apps: apps, metrics: model.padMetrics ?? model.metrics ?? .reference, onPick: model.addToMultitasking)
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
                withAnimation {
                    showsHiddenApps.toggle()
                }
                LCUtils.zcLog("[ZC] add-app sheet hidden apps \(showsHiddenApps ? "shown" : "hidden")")
            }
        })
    }
}
