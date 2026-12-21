//
//  WallpaperPreview.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The wallpaper as the Home Screen shows it, small and in the screen's
/// shape, with a spinner while a new one is being made. A video wallpaper
/// starts paused on its poster; the play badge in the middle plays it
/// here, and leaving the page pauses it. Corner badges say what the
/// wallpaper is: the original resolution top-left for every kind, the
/// source frame rate top-right for a plain video, and the chosen
/// transcode resolution and frame rate along the bottom for a plain
/// video. On iPad it follows the window's shape as the window is rotated
/// or resized, and has the iPad's tighter corners.
struct WallpaperPreview: View {
    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(HomeScreenModel.self) private var model
    @Environment(\.presentedScreenSize) private var presentedScreenSize

    /// Whether the preview is playing the wallpaper
    /// video. Starts paused on the poster; the play
    /// badge toggles it, and leaving the page pauses.
    @State private var isPlayingPreview = false

    var body: some View {
        let height = Self.height
        let screen = screenSize
        let width = screen.height > 0 ? height * screen.width / screen.height : height / 2

        // The preview builds its player only while playing
        // (browsing Settings holds no decoder for a paused
        // video), and guest windows covering the desktop
        // don't pause a preview being watched in Settings.
        HomeWallpaperImage(playsVideo: isPlayingPreview, buildsPlayerWhenPaused: false, gatedByCoverage: false)
            .frame(width: width, height: height)
            .overlay(alignment: .topLeading) {
                // The stored media's pixel size, for every
                // wallpaper kind: photo, Live Photo, video.
                // For a video it's the source's size.
                if wallpaper.isCustom, let size = wallpaper.wallpaperPixelSize {
                    badge("\(Int(size.width))×\(Int(size.height))")
                }
            }
            .overlay(alignment: .topTrailing) {
                // Plain video only: a Live Photo badges its
                // resolution alone. The badge shows the
                // source frame rate (what the user picked
                // from), not the transcoded playback rate.
                if wallpaper.mediaType == .video, wallpaper.isCustom,
                   !wallpaper.sourceIsLivePhoto,
                   let fps = wallpaper.videoSourceFPS {
                    badge("\(fps)fps")
                }
            }
            .overlay(alignment: .bottomLeading) {
                // Selected transcode resolution (plain
                // video only): bottom corners show the
                // chosen settings against the originals above.
                if wallpaper.mediaType == .video, wallpaper.isCustom,
                   !wallpaper.sourceIsLivePhoto {
                    badge("\(wallpaper.videoResolution)P")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if wallpaper.mediaType == .video, wallpaper.isCustom,
                   !wallpaper.sourceIsLivePhoto {
                    badge("\(wallpaper.videoFPS)Hz")
                }
            }
            .overlay {
                if wallpaper.mediaType == .video, wallpaper.isCustom {
                    Button {
                        isPlayingPreview.toggle()
                    } label: {
                        Image(systemName: isPlayingPreview ? "pause.fill" : "play.fill")
                            .font(ZCFont.style(.caption))
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(Circle().fill(Color.black.opacity(0.45)))
                    }
                }
            }
            .overlay {
                if wallpaper.isPreparing {
                    if let progress = wallpaper.prepareProgress {
                        ProgressView(value: progress)
                            .progressViewStyle(.circular)
                            .tint(.white)
                    } else {
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .onDisappear {
                isPlayingPreview = false
            }
            .onChange(of: wallpaper.videoRevision) { _, _ in
                isPlayingPreview = false
            }
            .clipShape(.rect(cornerRadius: height * Self.cornerFraction))
            .overlay {
                RoundedRectangle(cornerRadius: height * Self.cornerFraction)
                    .strokeBorder(.separator, lineWidth: 1)
            }
            .padding(.vertical, 8)
            .accessibilityElement()
            .accessibilityLabel("zc.settings.wallpaper.preview".loc)
    }

    /// A corner badge: small white text on a translucent
    /// black capsule, inset from its corner.
    private func badge(_ text: String) -> some View {
        Text(verbatim: text)
            .font(ZCFont.style(.caption2).weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.black.opacity(0.45)))
            .padding(8)
    }

    /// The size of the screen the preview copies. On iPhone, the Home
    /// Screen's, as it was when Settings opened. On iPad, the size Settings
    /// measured for itself, which is the window's: the Home Screen under it
    /// may not lay out while it's covered, so its size could be out of date.
    private var screenSize: CGSize {
        if SharedModel.isPhone {
            (model.metrics ?? .reference).size
        } else {
            presentedScreenSize ?? (model.padMetrics ?? model.metrics ?? .reference).size
        }
    }

    /// The preview's height. It's a picture, so it keeps its size whatever
    /// the text size.
    private static let height = 300.0

    /// The preview's corner radius as a fraction of its height, about the
    /// screen's own: an iPhone's rounder corners, or an iPad's tighter ones,
    /// a little rounder than the real ones so the preview still reads as a
    /// screen at this size.
    private static let cornerFraction = SharedModel.isPhone ? 0.058 : 0.025
}
