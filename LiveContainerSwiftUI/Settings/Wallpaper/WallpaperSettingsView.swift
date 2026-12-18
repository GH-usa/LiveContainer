//
//  WallpaperSettingsView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Settings > Wallpaper: the Home Screen's wallpaper, with a way to choose
/// a photo, Live Photo, or video for it, dim it, pick how a video is
/// transcoded, or go back to the halo zContainer comes with.
struct WallpaperSettingsView: View {
    @Environment(WallpaperStore.self) private var wallpaper
    @State private var isChoosing = false

    var body: some View {
        @Bindable var wallpaper = wallpaper
        let hasWallpaper = wallpaper.isCustom

        List {
            Section {
                WallpaperPreview()
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }

            Section {
                Button("zc.settings.wallpaper.choose".loc, action: choose)
                    .disabled(wallpaper.isPreparing)
                if hasWallpaper {
                    Toggle("zc.settings.wallpaper.dim".loc, isOn: $wallpaper.dimsInDarkMode)
                }
            } footer: {
                if hasWallpaper {
                    Text("zc.settings.wallpaper.dimFooter".loc)
                } else {
                    Text("zc.settings.wallpaper.mediaDesc".loc)
                }
            }

            // Tendies prototype touch point: its own section below
            // the wallpaper choices (Jonny 14:16 CST).
            TendiesSettingsSection()

            if hasWallpaper, wallpaper.mediaType == .video, !wallpaper.sourceIsLivePhoto {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("zc.settings.wallpaper.videoResolution".loc)
                        WallpaperCapsuleSegmented(
                            options: [480, 720, 1080],
                            selection: wallpaper.videoResolution,
                            label: { "\($0)P" },
                            isEnabled: { _ in true },
                            onSelect: { wallpaper.setVideoResolution($0, userInitiated: true) }
                        )
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("zc.settings.wallpaper.videoFPS".loc)
                        // Caps above the source rate would
                        // change nothing (transcoding never
                        // duplicates frames), so they grey
                        // out instead of pretending to work.
                        WallpaperCapsuleSegmented(
                            options: [30, 60, 120],
                            selection: wallpaper.videoFPS,
                            label: { "\($0)Hz" },
                            isEnabled: { $0 <= wallpaper.maxSelectableVideoFPS },
                            onSelect: { wallpaper.setVideoFPS($0, userInitiated: true) }
                        )
                    }
                } footer: {
                    if wallpaper.videoRetranscodeFailed {
                        Text("zc.settings.wallpaper.videoRetranscodeFailed".loc)
                    } else if wallpaper.videoFPS == 120 {
                        // 120Hz decoding behind the glass
                        // desktop is the most expensive
                        // wallpaper setting; say so where
                        // it's chosen.
                        Text("zc.settings.wallpaper.videoFPS120PowerWarning".loc)
                    } else if let effective = wallpaper.effectiveVideoFPS,
                              let source = wallpaper.videoSourceFPS,
                              effective != wallpaper.videoFPS {
                        // The source is slower than the
                        // chosen cap: transcoding keeps its
                        // rate rather than duplicating frames.
                        Text(String(format: "zc.settings.wallpaper.videoEffectiveFPS".loc, source, effective))
                    } else if wallpaper.hasVideoOriginal {
                        Text("zc.settings.wallpaper.videoOptionsDesc".loc)
                    } else {
                        Text("zc.settings.wallpaper.videoOptionsNoOriginalDesc".loc)
                    }
                }
                .disabled(wallpaper.isPreparing)
            }

            if hasWallpaper {
                Section {
                    Button("zc.settings.wallpaper.useDefault".loc, action: wallpaper.useDefault)
                }
            }
        }
        .navigationTitle("zc.settings.wallpaper".loc)
        .navigationBarTitleDisplayMode(.inline)
        .animation(.default, value: hasWallpaper)
        .animation(.default, value: wallpaper.mediaType)
        .wallpaperPicker(isPresented: $isChoosing)
    }

    private func choose() {
        isChoosing = true
    }
}

/// The one segmented style for the wallpaper
/// video options: a capsule track with a capsule
/// selection thumb — the system segmented look —
/// shared by the resolution and frame-rate rows
/// so the two never drift apart visually.
/// Segments a caller disables stay in place,
/// greyed, inside the same capsule.
private struct WallpaperCapsuleSegmented: View {
    let options: [Int]
    let selection: Int
    let label: (Int) -> String
    let isEnabled: (Int) -> Bool
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let enabled = isEnabled(option)
                let selected = selection == option
                Button {
                    onSelect(option)
                } label: {
                    Text(verbatim: label(option))
                        .font(.subheadline)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background(
                            Capsule()
                                .fill(selected ? Color(UIColor.systemBackground) : Color.clear)
                                .shadow(color: selected ? Color.black.opacity(0.12) : .clear, radius: 2, y: 1)
                        )
                        .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.5))
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
    }
}
