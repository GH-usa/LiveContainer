//
//  AnimationSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > Animation: a particle effect over the Home Screen's
/// wallpaper. The preview shows the effect chosen on the wallpaper itself,
/// the switch turns it on for the Home Screen, and tapping an effect
/// switches both at once. The preview keeps playing while the switch is
/// off, so an effect can be picked before it's turned on.
struct AnimationSettingsView: View {
    @Environment(HomeAnimationStore.self) private var animation

    var body: some View {
        @Bindable var animation = animation

        List {
            Section {
                AnimationPreview()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }

            Section {
                Toggle("zc.animation.enable".loc, isOn: $animation.isEnabled)
            } footer: {
                Text("zc.settings.animation.footer".loc)
            }

            // Categorized (2.0.0.115, Jonny): the
            // eight Camlo effects, then Muse's own.
            // 2.0.0.116: the header is a visible row
            // of its own and the grid is plain rows —
            // a LazyVGrid in a List row mis-measured
            // its height on device and the Muse
            // section never showed.
            AnimationCategorySection(category: "Camlo")
            AnimationCategorySection(category: "Muse")
        }
        .navigationTitle("zc.settings.animation".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The chosen effect over the wallpaper, small and in the screen's shape,
/// as the wallpaper preview in Settings > Wallpaper is.
private struct AnimationPreview: View {
    @Environment(HomeAnimationStore.self) private var animation
    @Environment(HomeScreenModel.self) private var model
    @Environment(\.presentedScreenSize) private var presentedScreenSize
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let height = Self.height
        let screen = screenSize
        let width = screen.height > 0 ? height * screen.width / screen.height : height / 2

        ZStack {
            HomeWallpaperImage()
            HomeAnimationView(effect: animation.effect, isActive: scenePhase == .active)
                .frame(width: width, height: height)
        }
        .frame(width: width, height: height)
        .clipShape(.rect(cornerRadius: height * Self.cornerFraction))
        .overlay {
            RoundedRectangle(cornerRadius: height * Self.cornerFraction)
                .strokeBorder(.separator, lineWidth: 1)
        }
        .padding(.vertical, 8)
        .accessibilityElement()
        .accessibilityLabel("zc.settings.animation.preview".loc)
    }

    /// The size of the screen the preview copies, as the wallpaper
    /// preview works it out.
    private var screenSize: CGSize {
        if SharedModel.isPhone {
            (model.metrics ?? .reference).size
        } else {
            presentedScreenSize ?? (model.padMetrics ?? model.metrics ?? .reference).size
        }
    }

    private static let height = 300.0
    private static let cornerFraction = SharedModel.isPhone ? 0.058 : 0.025
}

private struct AnimationCategorySection: View {
    @Environment(HomeAnimationStore.self) private var animation
    let category: String
    var body: some View {
        @Bindable var animation = animation
        // The category name is the section header,
        // not a clear-background row (2.0.0.117,
        // Jonny): as a row it split the grouped
        // background, so the panel's top corners
        // came out square. As a header the panel
        // is one rounded rect again, and the
        // plain rows below keep the height the
        // LazyVGrid mis-measured in .115.
        Section {
            ForEach(rows, id: \.self) { row in
                HStack(spacing: 10) {
                    ForEach(rowEffects(row)) { effect in
                        EffectButton(effect: effect, selected: effect == animation.effect) {
                            animation.effect = effect
                        }
                    }
                    if effects.count - row == 1 {
                        Color.clear.frame(maxWidth: .infinity).frame(height: 48)
                    }
                }
                // Breathing room inside the panel
                // (2.0.0.118, Jonny: 背景框太紧凑，
                // 上下没留白贴边): first and last
                // rows carry the panel's padding.
                .listRowInsets(EdgeInsets(
                    top: row == rows.first ? 12 : 5,
                    leading: 12,
                    bottom: row == rows.last ? 12 : 5,
                    trailing: 12))
                .listRowSeparator(.hidden)
            }
        } header: {
            Text(category).font(.headline)
                .foregroundStyle(.primary)
                .textCase(nil)
        }
    }
    private var effects: [HomeAnimationEffect] {
        HomeAnimationEffect.allCases.filter { $0.category == category }
    }
    private var rows: [Int] { Array(stride(from: 0, to: effects.count, by: 2)) }
    private func rowEffects(_ row: Int) -> [HomeAnimationEffect] {
        Array(effects[row..<min(row + 2, effects.count)])
    }
}

private struct EffectButton: View {
    let effect: HomeAnimationEffect
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: effect.symbol).foregroundStyle(effect.accent)
                Text(effect.title).foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12).frame(height: 48)
            .background {
                RoundedRectangle(cornerRadius: 12)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
