//
//  TendiesPackage.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support (prototype): what a .tendies package is
//  once imported, and importing one. A package is a ZIP holding a
//  PosterBoard descriptor: descriptors/<uuid>/versions/1/contents/
//  <name>.wallpaper/Wallpaper.plist names the .ca bundles (background,
//  foreground, floating) that make up the poster. Importing unpacks
//  the ZIP into Application Support/Tendies/<id>/ and reads that
//  structure; nothing here touches the system PosterBoard.
//
//  Removal: delete the Tendies folder and revert the touch points
//  listed in the prototype report.
//

import Foundation
import UIKit

/// One .ca bundle of a poster: its parsed CAML, where its assets
/// live, or a frame sequence when the bundle is numbered frames
/// instead of layered states.
struct TendiesBundle {
    /// The bundle folder (…/<name>.ca).
    var directory: URL

    /// The parsed main.caml, nil when it couldn't be read.
    var document: TendiesDocument?

    /// Numbered frame assets in order, when this bundle is a frame
    /// sequence (TendieMaker-style posters). Empty otherwise.
    var frames: [URL] = []

    /// Frames per second for a frame sequence. PosterBoard frame
    /// posters run at least 12 fps; a bundle that declares no rate
    /// gets that.
    var framesPerSecond: Double = 12

    var isFrameSequence: Bool { frames.count >= 8 }
}

/// An imported .tendies wallpaper, ready to render: its bundles in
/// back-to-front order and the canvas they were authored on.
struct TendiesPackage {
    /// Stable id: the descriptor UUID from the package, or a fresh
    /// one when the package names none.
    var id: String

    /// The poster's name (Wallpaper.plist's name), for the settings
    /// list. Falls back to the imported file's name.
    var name: String

    /// Where the unpacked package lives.
    var directory: URL

    /// Bundles back to front: background, foreground, floating.
    var bundles: [TendiesBundle]

    /// The canvas size the poster was authored on (index.xml's
    /// document size, or the first bundle's root bounds).
    var canvasSize: CGSize

    /// A still of the poster in its Unlock (desktop) state, for the
    /// settings preview, the blurred search backdrop, and brightness
    /// measurements — the same jobs a video's poster frame does.
    var posterImage: UIImage?
}

/// Importing, listing, and deleting tendies packages. Packages live
/// under Application Support/Tendies/<id>/, unpacked; the list is
/// rebuilt from what's there, so deleting a folder deletes the
/// wallpaper.
enum TendiesStore {
    static var rootDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Tendies")
    }

    private static func log(_ message: String) {
        NSLog("%@", message)
    }

    /// Every imported package, by name. Packages whose folders no
    /// longer parse are skipped, not deleted: a later version may
    /// read them.
    static func imported() -> [TendiesPackage] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) else {
            return []
        }
        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .compactMap { load(directory: $0) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// The imported package with this id, when it still parses.
    static func package(id: String) -> TendiesPackage? {
        load(directory: rootDirectory.appending(path: id))
    }

    /// Imports a .tendies file: unpacks it, reads its descriptor,
    /// renders its poster still, and returns the package. Throws
    /// WallpaperError.unreadableMedia when the file isn't a package
    /// this prototype can read, leaving any earlier import of the
    /// same poster in place.
    static func `import`(from source: URL) throws -> TendiesPackage {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appending(path: "ZCTendiesImport-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let progress = Progress(totalUnitCount: 100)
        guard extract(source.path(percentEncoded: false), staging.path(percentEncoded: false), progress) == 0 else {
            throw WallpaperError.unreadableMedia
        }
        guard var package = load(directory: staging) else {
            throw WallpaperError.unreadableMedia
        }
        // The poster still renders on the main actor when the
        // package is applied (WallpaperStore.setTendies), not here:
        // importing stays off-main friendly.
        let destination = rootDirectory.appending(path: package.id)
        try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: staging, to: destination)
        package.directory = destination
        // Bundle URLs were built against the staging folder; rebuild
        // them against the package's real home.
        package.bundles = package.bundles.map { bundle in
            var moved = bundle
            moved.directory = destination.appending(path: relativePath(of: bundle.directory, under: staging))
            moved.frames = bundle.frames.map { destination.appending(path: relativePath(of: $0, under: staging)) }
            return moved
        }
        return package
    }

    /// Deletes an imported package's folder.
    static func delete(id: String) {
        try? FileManager.default.removeItem(at: rootDirectory.appending(path: id))
    }

    private static func relativePath(of url: URL, under base: URL) -> String {
        let path = url.path(percentEncoded: false)
        let basePath = base.path(percentEncoded: false)
        return path.hasPrefix(basePath) ? String(path.dropFirst(basePath.count)) : url.lastPathComponent
    }

    /// Reads an unpacked package folder. Nil when it holds no
    /// readable poster.
    static func load(directory: URL) -> TendiesPackage? {
        let fm = FileManager.default
        let descriptors = directory.appending(path: "descriptors")
        guard let descriptorFolders = try? fm.contentsOfDirectory(at: descriptors, includingPropertiesForKeys: nil) else {
            log("tendies: no descriptors in \(directory.lastPathComponent)")
            return nil
        }
        for descriptor in descriptorFolders {
            let contents = descriptor.appending(path: "versions/1/contents")
            guard let items = try? fm.contentsOfDirectory(at: contents, includingPropertiesForKeys: nil),
                  let wallpaper = items.first(where: { $0.pathExtension == "wallpaper" }) else {
                continue
            }
            if let package = load(wallpaperDirectory: wallpaper, descriptorID: descriptor.lastPathComponent, packageDirectory: directory) {
                return package
            }
        }
        log("tendies: no readable poster in \(directory.lastPathComponent)")
        return nil
    }

    private static func load(wallpaperDirectory: URL, descriptorID: String, packageDirectory: URL) -> TendiesPackage? {
        let fm = FileManager.default
        var name = wallpaperDirectory.deletingPathExtension().lastPathComponent
        var bundleNames: [String] = []
        if let data = try? Data(contentsOf: wallpaperDirectory.appending(path: "Wallpaper.plist")),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let plistName = plist["name"] as? String, !plistName.isEmpty {
                name = plistName
            }
            // assets.lockAndHome.default names the bundles back to
            // front. Lock-screen-only variants are ignored: ZC
            // renders the desktop presentation only.
            if let assets = plist["assets"] as? [String: Any],
               let lockAndHome = assets["lockAndHome"] as? [String: Any],
               let standard = lockAndHome["default"] as? [String: Any] {
                for key in ["backgroundAnimationFileName", "foregroundAnimationFileName", "floatingAnimationFileNameKey"] {
                    if let fileName = standard[key] as? String {
                        bundleNames.append(fileName)
                    }
                }
            }
        }
        if bundleNames.isEmpty {
            // No plist ordering: fall back to every .ca bundle,
            // background-ish names first.
            let found = (try? fm.contentsOfDirectory(at: wallpaperDirectory, includingPropertiesForKeys: nil)) ?? []
            bundleNames = found
                .filter { $0.pathExtension == "ca" }
                .map(\.lastPathComponent)
                .sorted { lhs, rhs in
                    func rank(_ name: String) -> Int {
                        if name.contains("Background") { return 0 }
                        if name.contains("Foreground") { return 1 }
                        if name.contains("Floating") { return 2 }
                        return 3
                    }
                    return rank(lhs) < rank(rhs)
                }
        }
        var bundles: [TendiesBundle] = []
        var canvasSize = CGSize(width: 390, height: 844)
        for bundleName in bundleNames {
            let bundleDirectory = wallpaperDirectory.appending(path: bundleName)
            guard fm.fileExists(atPath: bundleDirectory.path(percentEncoded: false)) else {
                log("tendies: bundle \(bundleName) named but missing")
                continue
            }
            var bundle = TendiesBundle(directory: bundleDirectory)
            if let caml = try? Data(contentsOf: bundleDirectory.appending(path: "main.caml")) {
                bundle.document = TendiesCAMLParser.parse(caml, log: log)
            }
            bundle.frames = frameAssets(in: bundleDirectory)
            if let size = documentSize(in: bundleDirectory) {
                canvasSize = size
            } else if let root = bundle.document?.root,
                      let bounds = TendiesCAMLValue.rect(root.attributes["bounds"]), bounds.width > 0 {
                canvasSize = bounds.size
            }
            if bundle.document != nil || bundle.isFrameSequence {
                bundles.append(bundle)
            } else {
                log("tendies: bundle \(bundleName) has no readable caml or frames")
            }
        }
        guard !bundles.isEmpty else { return nil }
        return TendiesPackage(
            id: descriptorID,
            name: name,
            directory: packageDirectory,
            bundles: bundles,
            canvasSize: canvasSize
        )
    }

    /// The canvas size index.xml declares, when it declares one.
    private static func documentSize(in bundleDirectory: URL) -> CGSize? {
        guard let data = try? Data(contentsOf: bundleDirectory.appending(path: "index.xml")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let width = plist["documentWidth"] as? Double,
              let height = plist["documentHeight"] as? Double,
              width > 0, height > 0 else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    /// Numbered image assets in a bundle's assets folder, in number
    /// order: the frame-sequence pattern. Fewer than eight numbered
    /// images is not a sequence, just pictures.
    private static func frameAssets(in bundleDirectory: URL) -> [URL] {
        let assets = bundleDirectory.appending(path: "assets")
        guard let files = try? FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil) else {
            return []
        }
        let numbered: [(Int, URL)] = files.compactMap { file in
            guard ["png", "jpg", "jpeg", "heic"].contains(file.pathExtension.lowercased()) else { return nil }
            let stem = file.deletingPathExtension().lastPathComponent
            let digits = stem.reversed().prefix(while: \.isNumber).reversed()
            guard digits.count >= 2, let number = Int(String(digits)) else { return nil }
            return (number, file)
        }
        guard numbered.count >= 8 else { return [] }
        return numbered.sorted { $0.0 < $1.0 }.map(\.1)
    }
}
