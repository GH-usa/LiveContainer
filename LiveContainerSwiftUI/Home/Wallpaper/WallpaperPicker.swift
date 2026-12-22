//
//  WallpaperPicker.swift
//  LiveContainerSwiftUI
//

import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// What a pick from the photo library turned into: a
/// photo's data, or a video file (the picker's temporary
/// copy, for the store to consume and delete) with a
/// Live Photo's still picture when there is one.
enum WallpaperPick {
    case image(Data)
    case video(URL, stillData: Data?, isLivePhoto: Bool = false)
}

/// Lets media from the library become the Home Screen's wallpaper, and
/// says so when it can't. The wallpaper is made after the picker closes, in a
/// task of its own, so it's set even if the view that asked goes away.
struct WallpaperPicker: ViewModifier {
    /// Whether the photo picker shows.
    @Binding var isPresented: Bool

    @Environment(WallpaperStore.self) private var wallpaper
    @State private var selection: PhotosPickerItem?
    /// Why the last pick couldn't become the wallpaper.
    @State private var failure: String?
    @State private var isShowingFailure = false

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPresented,
                selection: $selection,
                matching: .any(of: [.images, .livePhotos, .videos]),
                preferredItemEncoding: .current
            )
            .onChange(of: selection, selectionChanged)
            .alert("zc.wallpaper.failedTitle".loc, isPresented: $isShowingFailure, presenting: failure) { _ in
                Button("lc.common.ok".loc) { }
            } message: { failure in
                Text(failure)
            }
    }

    private func selectionChanged() {
        guard let item = selection else {
            return
        }
        selection = nil
        Task {
            do {
                guard let pick = await Task.detached(priority: .userInitiated) { await WallpaperPickLoader.load(item) }.value else {
                    throw WallpaperError.unreadableMedia
                }
                switch pick {
                case .image(let data):
                    try await wallpaper.set(data)
                case .video(let url, let stillData, let isLivePhoto):
                    try await wallpaper.setVideo(from: url, stillData: stillData, isLivePhoto: isLivePhoto)
                }
            } catch {
                failure = error.localizedDescription
                isShowingFailure = true
            }
        }
    }
}

extension View {
    /// Shows the photo picker while `isPresented` is true, and makes the
    /// media picked the Home Screen's wallpaper.
    func wallpaperPicker(isPresented: Binding<Bool>) -> some View {
        modifier(WallpaperPicker(isPresented: isPresented))
    }
}

/// Turning a picked item into a wallpaper pick. A Live
/// Photo becomes its paired video plus its still
/// picture; a video becomes its file; anything else is
/// loaded as a photo's data. Files are copied out of the
/// picker's temporary locations as part of loading, since
/// the picker deletes its own copies when loading ends.
/// Nil means the item can't be read.
enum WallpaperPickLoader {
    static func load(_ item: PhotosPickerItem) async -> WallpaperPick? {
        if item.supportedContentTypes.contains(.livePhoto) {
            if let livePhoto = try? await item.loadTransferable(type: PHLivePhoto.self),
               let pick = await extract(livePhoto) {
                return pick
            }
            // The paired video couldn't be read; the item
            // as a plain video or picture still can be.
        }
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            if let movie = try? await item.loadTransferable(type: WallpaperMovieFile.self) {
                return .video(movie.url, stillData: nil)
            }
            return nil
        }
        if let data = try? await item.loadTransferable(type: Data.self) {
            return .image(data)
        }
        return nil
    }

    // MARK: - Live Photos

    /// A Live Photo as a wallpaper pick: its paired video
    /// written to a file, and its still picture's data
    /// beside it (nil when the still can't be read; the
    /// video's own frame becomes the poster instead). Nil
    /// when the paired video can't be read.
    private static func extract(_ livePhoto: PHLivePhoto) async -> WallpaperPick? {
        let resources = PHAssetResource.assetResources(for: livePhoto)
        guard let paired = resources.first(where: { $0.type == .pairedVideo }) else {
            return nil
        }
        let ext = (paired.originalFilename as NSString).pathExtension.lowercased()
        let destination = temporaryFile(extension: ext.isEmpty ? "mov" : ext)
        let written = await withCheckedContinuation { continuation in
            PHAssetResourceManager.default().writeData(for: paired, toFile: destination, options: nil) { error in
                continuation.resume(returning: error == nil)
            }
        }
        guard written else {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
        return .video(destination, stillData: await loadStill(resources: resources), isLivePhoto: true)
    }

    private static func loadStill(resources: [PHAssetResource]) async -> Data? {
        guard let photo = resources.first(where: { $0.type == .photo }) else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            var data = Data()
            PHAssetResourceManager.default().requestData(for: photo, options: nil, dataReceivedHandler: { chunk in
                data.append(chunk)
            }, completionHandler: { error in
                continuation.resume(returning: error == nil && !data.isEmpty ? data : nil)
            })
        }
    }

    private static func temporaryFile(extension ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ZCWallpaperPick-\(UUID().uuidString).\(ext)")
    }
}

/// A picked video's file, for PhotosPicker: copied out
/// of the picker's temporary location as it's received,
/// since that copy is deleted when loading ends.
struct WallpaperMovieFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let ext = received.file.pathExtension.lowercased()
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("ZCWallpaperPick-\(UUID().uuidString).\(ext.isEmpty ? "mov" : ext)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
