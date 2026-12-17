//
//  HomeWallpaperImage.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// What the Home Screen shows behind everything: its wallpaper filling the
/// screen, on black until it has loaded. A video wallpaper plays muted on
/// a loop over its poster frame, and only while it can actually be seen:
/// this view on screen, the scene active, and `playsVideo` saying the
/// caller isn't covered. While Dark Mode is on a chosen wallpaper is
/// dimmed, unless that's turned off. As search comes in on iPhone, the
/// blurred copy fades in over it.
struct HomeWallpaperImage: View {
    /// Whether a video wallpaper may play here. The Home Screen passes
    /// false while a screen covers it; the settings preview passes its
    /// play toggle. Visibility and the scene gate playback either way.
    var playsVideo = true

    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(SystemAppearance.self) private var system
    @Environment(HomeScreenModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    /// Whether this view is on screen.
    @State private var isVisible = false

    /// Whether the video's first frame is on screen, so
    /// the poster under it can leave the hierarchy
    /// instead of being composited under an opaque video
    /// for as long as it plays. Reset only when the
    /// video itself changes (its URL or revision), never
    /// on a plain picture commit: the player survives
    /// those, and resetting would flash the poster over
    /// a video that never stopped.
    @State private var isPosterHidden = false

    var body: some View {
        let isDimmed = wallpaper.isCustom && wallpaper.dimsInDarkMode && system.isDark
        let isPlaying = playsVideo && isVisible && scenePhase == .active

        Color.black
            .overlay {
                if let image = wallpaper.image {
                    ZStack {
                        if wallpaper.videoURL == nil || !isPosterHidden {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        }

                        if let videoURL = wallpaper.videoURL {
                            WallpaperVideoView(
                                url: videoURL,
                                isPlaying: isPlaying,
                                revision: wallpaper.videoRevision
                            ) {
                                isPosterHidden = true
                            }
                        }

                        if let blurred = wallpaper.blurredImage {
                            Image(uiImage: blurred)
                                .resizable()
                                .scaledToFill()
                                .opacity(model.searchBackdropPresence)
                        }

                        Color.black
                            .opacity(isDimmed ? HomeDesign.wallpaperDimming : 0)
                    }
                    .transition(.opacity)
                }
            }
            .clipped()
            .animation(HomeDesign.modeChange, value: wallpaper.image)
            .animation(HomeDesign.modeChange, value: wallpaper.videoURL)
            .animation(HomeDesign.modeChange, value: model.isSearching)
            .animation(HomeDesign.modeChange, value: isDimmed)
            .ignoresSafeArea()
            .accessibilityHidden(true)
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onChange(of: wallpaper.videoURL) { _, _ in
                isPosterHidden = false
            }
            .onChange(of: wallpaper.videoRevision) { _, _ in
                isPosterHidden = false
            }
    }
}
