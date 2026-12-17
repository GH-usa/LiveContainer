//
//  WallpaperError.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Why media couldn't become the wallpaper.
enum WallpaperError: LocalizedError {
    /// The photo isn't a picture iOS can read.
    case unreadable
    /// The video or Live Photo isn't media iOS can read.
    case unreadableMedia
    /// The video stays too big to keep as wallpaper even
    /// after transcoding (or can't be transcoded and the
    /// original is too big to keep as-is).
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .unreadable:
            "zc.wallpaper.unreadable".loc
        case .unreadableMedia:
            "zc.wallpaper.unreadableMedia".loc
        case .tooLarge:
            "zc.wallpaper.tooLarge".loc
        }
    }
}
