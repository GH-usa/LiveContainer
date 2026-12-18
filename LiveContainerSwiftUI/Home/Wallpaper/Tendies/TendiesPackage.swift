//
//  TendiesPackage.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support: what a .tendies package is once
//  imported, and importing one. A package is a ZIP holding a
//  PosterBoard descriptor: descriptors/<uuid>/versions/1/contents/
//  <name>.wallpaper/Wallpaper.plist names the .ca bundles
//  (background, foreground, floating) that make up the poster.
//  Importing unpacks the ZIP into Application Support/Tendies/<id>/
//  and reads that structure; nothing here touches the system
//  PosterBoard.
//
//  Home-screen only (2.0.0.8): zContainer renders the desktop
//  presentation, so only the home part of a package is kept. The
//  home (Unlock) state's values are baked into each layer, layers
//  the home state leaves invisible (lock-screen artwork, sleep
//  dimmers) are pruned with the asset files only they referenced,
//  and lock/sleep states are dropped. Package identity is a
//  content hash, so importing the same package twice lands on the
//  same folder instead of a duplicate row, and two different
//  packages that share a display name stay distinguishable by
//  their short hash.
//
//  Removal: delete the Tendies folder and revert the touch points
//  listed in the prototype report.
//

import CryptoKit
import Foundation
import UIKit

/// One .ca bundle of a poster: its parsed CAML (already filtered
/// to the home presentation), where its assets live, or a frame
/// sequence when the bundle is numbered frames instead of layered
/// states.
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

    /// Keyframe timing for a frame sequence when the bundle's
    /// CAML declares a contents keyframe animation: its duration
    /// and keyTimes drive the frames instead of a flat rate.
    var frameDuration: Double?
    var frameKeyTimes: [Double] = []

    /// Whether index.xml declares the document timeline looping
    /// (loopingEnabled). Non-looping frame sequences play once
    /// and hold the last frame.
    var loopsTimeline = true

    var isFrameSequence: Bool { frames.count >= 8 }
}

/// An imported .tendies wallpaper, ready to render: its bundles in
/// back-to-front order and the canvas they were authored on.
struct TendiesPackage {
    /// Stable id: derived from the package content hash, so the
    /// same package always maps to the same folder and list row.
    var id: String

    /// The descriptor UUID the package shipped with. Kept so a
    /// selection stored by an earlier version (which used the
    /// descriptor UUID as the id) still resolves.
    var descriptorID: String

    /// SHA-256 of the package content (hex). Two packages with
    /// the same hash are the same wallpaper.
    var contentHash: String

    /// The poster's name (Wallpaper.plist's name). Falls back to
    /// the imported file's name.
    var name: String

    /// The name shown when another package shares `name`: the
    /// name plus the short content hash. Equals `name` otherwise.
    var displayName: String

    /// The file the package was imported from, when known. The
    /// settings grid shows thumbnails only; the source name
    /// appears in the long-press menu so two packages with the
    /// same internal name (both samples call themselves
    /// "WWDC 2022") can be told apart.
    var sourceName: String?

    /// Where the unpacked package lives.
    var directory: URL

    /// Bundles back to front: background, foreground, floating.
    var bundles: [TendiesBundle]

    /// The canvas size the poster was authored on (index.xml's
    /// document size, or the first bundle's root bounds).
    var canvasSize: CGSize

    /// A still of the poster in its home (Unlock) state, for the
    /// settings preview, the blurred search backdrop, and
    /// brightness measurements — the same jobs a video's poster
    /// frame does.
    var posterImage: UIImage?

    /// First six hex digits of the content hash, for telling
    /// same-named packages apart.
    var shortHash: String { String(contentHash.prefix(6)) }
}

/// Importing, listing, and deleting tendies packages. Packages
/// live under Application Support/Tendies/<id>/, unpacked; the
/// list is rebuilt from what's there, so deleting a folder
/// deletes the wallpaper.
enum TendiesStore {
    static var rootDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Tendies")
    }

    private static func log(_ message: String) {
        NSLog("%@", message)
    }

    /// Every imported package, by name. Packages whose folders no
    /// longer parse are skipped, not deleted: a later version may
    /// read them. Folders holding identical content (an import
    /// from before content-hash ids, say) collapse into one row.
    static func imported() -> [TendiesPackage] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        var byHash: [String: TendiesPackage] = [:]
        for folder in folders {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let package = load(directory: folder) else {
                continue
            }
            if let existing = byHash[package.contentHash] {
                // Same content twice on disk: keep the folder the
                // id names, else the newer one; the row count
                // stays one either way.
                let keepNew = package.directory.lastPathComponent == package.id
                    || (existing.directory.lastPathComponent != existing.id
                        && modificationDate(of: package.directory) > modificationDate(of: existing.directory))
                log("tendies: duplicate content \(package.shortHash) in \(existing.directory.lastPathComponent) and \(package.directory.lastPathComponent), keeping \(keepNew ? package.directory.lastPathComponent : existing.directory.lastPathComponent)")
                if keepNew {
                    byHash[package.contentHash] = package
                }
            } else {
                byHash[package.contentHash] = package
            }
        }
        var packages = byHash.values.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        // Same display name, different content: suffix the short
        // hash so the rows (and logs) can be told apart.
        var nameCounts: [String: Int] = [:]
        for package in packages {
            nameCounts[package.name, default: 0] += 1
        }
        for index in packages.indices where nameCounts[packages[index].name, default: 0] > 1 {
            packages[index].displayName = "\(packages[index].name) · \(packages[index].shortHash)"
        }
        return packages
    }

    /// The imported package with this id, when it still parses.
    /// Accepts the descriptor UUID older versions stored.
    static func package(id: String) -> TendiesPackage? {
        imported().first { $0.id == id || $0.descriptorID == id }
    }

    /// Imports a .tendies file: unpacks it, reads its descriptor,
    /// keeps only its home-screen part, and returns the package.
    /// Importing content that is already imported replaces that
    /// folder instead of adding a duplicate. Throws
    /// WallpaperError.unreadableMedia when the file isn't a
    /// package this build can read, leaving any earlier import of
    /// the same poster in place.
    static func `import`(from source: URL) throws -> TendiesPackage {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appending(path: "ZCTendiesImport-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let progress = Progress(totalUnitCount: 100)
        guard extract(source.path(percentEncoded: false), staging.path(percentEncoded: false), progress) == 0 else {
            throw WallpaperError.unreadableMedia
        }
        guard var staged = load(directory: staging) else {
            throw WallpaperError.unreadableMedia
        }
        staged.sourceName = source.lastPathComponent
        // The poster still renders on the main actor when the
        // package is applied (WallpaperStore.setTendies), not
        // here: importing stays off-main friendly.
        let destination = rootDirectory.appending(path: staged.id)
        try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        // Collapse any earlier folder with the same content
        // (including pre-hash descriptor-UUID folders).
        if let folders = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for folder in folders where folder != destination {
                if contentHash(ofPackageAt: folder) == staged.contentHash {
                    log("tendies: import replaces duplicate folder \(folder.lastPathComponent) for \(staged.displayName)")
                    try? fm.removeItem(at: folder)
                }
            }
        }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: staging, to: destination)
        pruneNonHomeFiles(packageDirectory: destination, package: staged)
        writeSidecar(packageDirectory: destination, package: staged)
        guard let package = load(directory: destination) else {
            throw WallpaperError.unreadableMedia
        }
        log("tendies: imported \(package.displayName) id=\(package.id) bundles=\(package.bundles.count)")
        return package
    }

    /// Deletes an imported package's folder, plus any duplicate
    /// folder holding the same content.
    static func delete(id: String) {
        let fm = FileManager.default
        guard let package = package(id: id) else {
            try? fm.removeItem(at: rootDirectory.appending(path: id))
            return
        }
        if let folders = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for folder in folders where contentHash(ofPackageAt: folder) == package.contentHash {
                try? fm.removeItem(at: folder)
            }
        }
        try? fm.removeItem(at: package.directory)
    }

    // MARK: Poster cache

    /// The cached poster still for a package, when one was
    /// rendered before. Settings thumbnails read this first so
    /// opening the page doesn't re-render every package.
    static func cachedPoster(for package: TendiesPackage) -> UIImage? {
        // Thumbnails decode downsampled: the grid shows ~90pt
        // cells, and full-poster decodes were part of the
        // settings-page stall.
        let url = posterCacheURL(for: package)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(contentsOfFile: url.path(percentEncoded: false))
        }
        return UIImage(cgImage: thumbnail)
    }

    /// Stores a rendered poster still beside the package.
    static func storePoster(_ image: UIImage, for package: TendiesPackage) {
        guard let jpeg = image.jpegData(compressionQuality: 0.85) else { return }
        try? jpeg.write(to: posterCacheURL(for: package), options: .atomic)
    }

    private static func posterCacheURL(for package: TendiesPackage) -> URL {
        // Versioned name: posters rendered by earlier renderers
        // (missing background layers, arithmetic-flip frames)
        // must not be reused by the state-machine renderer.
        package.directory.appending(path: "poster-v3.jpg")
    }

    // MARK: Identity

    private static let sidecarName = "TendiesMeta.json"

    private struct Sidecar: Codable {
        var contentHash: String
        var descriptorID: String
        var name: String
        var sourceName: String?
    }

    private static func sidecar(in directory: URL) -> Sidecar? {
        guard let data = try? Data(contentsOf: directory.appending(path: sidecarName)) else {
            return nil
        }
        return try? JSONDecoder().decode(Sidecar.self, from: data)
    }

    private static func writeSidecar(packageDirectory: URL, package: TendiesPackage) {
        let sidecar = Sidecar(contentHash: package.contentHash, descriptorID: package.descriptorID,
                              name: package.name, sourceName: package.sourceName)
        if let data = try? JSONEncoder().encode(sidecar) {
            try? data.write(to: packageDirectory.appending(path: sidecarName), options: .atomic)
        }
    }

    /// The content hash recorded for a package folder: the
    /// sidecar's when present (it survives asset pruning), else
    /// computed from the files still there.
    private static func contentHash(ofPackageAt directory: URL) -> String? {
        if let sidecar = sidecar(in: directory) {
            return sidecar.contentHash
        }
        return computeContentHash(ofPackageAt: directory)
    }

    /// SHA-256 over every descriptor file (relative path, size,
    /// bytes), so identical packages hash identically regardless
    /// of the file name they were imported from.
    private static func computeContentHash(ofPackageAt directory: URL) -> String? {
        let fm = FileManager.default
        let descriptors = directory.appending(path: "descriptors")
        guard let enumerator = fm.enumerator(at: descriptors, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return nil
        }
        var files: [(relative: String, url: URL, size: Int)] = []
        let basePath = directory.path(percentEncoded: false)
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  url.lastPathComponent != ".DS_Store" else {
                continue
            }
            let path = url.path(percentEncoded: false)
            let relative = path.hasPrefix(basePath) ? String(path.dropFirst(basePath.count)) : url.lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            files.append((relative, url, size))
        }
        guard !files.isEmpty else { return nil }
        var hasher = SHA256()
        for file in files.sorted(by: { $0.relative < $1.relative }) {
            hasher.update(data: Data(file.relative.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data("\(file.size)".utf8))
            hasher.update(data: Data([0]))
            if let handle = try? FileHandle(forReadingFrom: file.url) {
                while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
                try? handle.close()
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func modificationDate(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    // MARK: Loading

    /// Reads an unpacked package folder. Nil when it holds no
    /// readable home-screen poster.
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
            bundleNames = homeBundleNames(from: plist)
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
                        if name.contains("Floating") { return 1 }
                        if name.contains("Foreground") { return 2 }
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
            if let caml = try? Data(contentsOf: bundleDirectory.appending(path: "main.caml")),
               let document = TendiesCAMLParser.parse(caml, log: log) {
                bundle.document = homeFiltered(document, bundleName: bundleName)
            }
            bundle.frames = frameAssets(in: bundleDirectory)
            applyDeclaredTiming(to: &bundle, in: bundleDirectory)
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
        guard let hash = contentHash(ofPackageAt: packageDirectory) else {
            log("tendies: cannot hash package in \(packageDirectory.lastPathComponent)")
            return nil
        }
        return TendiesPackage(
            id: "tendies-\(hash.prefix(16))",
            descriptorID: descriptorID,
            contentHash: hash,
            name: name,
            displayName: name,
            sourceName: sidecar(in: packageDirectory)?.sourceName,
            directory: packageDirectory,
            bundles: bundles,
            canvasSize: canvasSize
        )
    }

    /// The bundles of the home presentation, back to front. A
    /// dedicated home asset set wins; otherwise the shared
    /// lockAndHome default set is the home part (its lock-screen
    /// behavior lives in CAML states, filtered later). Lock-only
    /// asset sets are ignored entirely.
    private static func homeBundleNames(from plist: [String: Any]) -> [String] {
        guard let assets = plist["assets"] as? [String: Any] else { return [] }
        let homeSet = (assets["home"] as? [String: Any])
            ?? ((assets["lockAndHome"] as? [String: Any])?["default"] as? [String: Any])
        guard let homeSet else {
            log("tendies: package declares no home asset set, lock-only parts ignored")
            return []
        }
        var names: [String] = []
        // Back to front as PosterBoard stacks them: background,
        // floating, foreground (2.0.0.9; foreground and floating
        // were swapped, putting floating art over the foreground
        // animation layer).
        for key in ["backgroundAnimationFileName", "floatingAnimationFileNameKey", "foregroundAnimationFileName"] {
            if let fileName = homeSet[key] as? String {
                names.append(fileName)
            }
        }
        return names
    }

    // MARK: Home filtering

    /// The PosterBoard state that presents the home screen.
    /// Packages name it Unlock; Home spellings are accepted.
    private static let homeStateNames = ["Unlock", "Home", "HomeScreen"]

    /// Prepares a parsed document for the desktop: the home
    /// (Unlock) state's values are baked into each layer's base
    /// attributes so the static presentation and poster are the
    /// home frame, but the full state machine is kept — the
    /// renderer plays Locked→Unlock on entry exactly as
    /// PosterBoard does. A layer is pruned only when it is
    /// invisible in the base attributes and in every state
    /// (transition-start layers like the lock artwork must
    /// survive, or the entry has no first frame).
    private static func homeFiltered(_ document: TendiesDocument, bundleName: String) -> TendiesDocument {
        let homeState = homeStateNames.first { document.states[$0] != nil }
        var valuesByTarget: [String: [TendiesStateValue]] = [:]
        if let homeState {
            for value in document.states[homeState] ?? [] {
                valuesByTarget[value.targetID, default: []].append(value)
            }
        }
        // Visibility across every state, for the prune rule.
        var visibleSomewhere: Set<String> = []
        for values in document.states.values {
            for value in values where value.keyPath == "opacity" {
                if (value.number ?? 0) > 0 {
                    visibleSomewhere.insert(value.targetID)
                }
            }
        }
        var pruned: [String] = []
        func filter(_ layer: TendiesLayer, isRoot: Bool = false) -> TendiesLayer? {
            var layer = layer
            if let id = layer.id, let values = valuesByTarget[id] {
                bake(values, into: &layer)
            }
            let opacity = TendiesCAMLValue.number(layer.attributes["opacity"]) ?? 1
            let hidden = TendiesCAMLValue.bool(layer.attributes["hidden"]) ?? false
            let idVisible = layer.id.map { visibleSomewhere.contains($0) } ?? false
            if !isRoot, opacity <= 0 || hidden, !idVisible, layer.animations.isEmpty {
                pruned.append(layer.id ?? layer.elementName)
                return nil
            }
            layer.sublayers = layer.sublayers.compactMap { filter($0) }
            return layer
        }
        var filtered = document
        if let root = filter(document.root, isRoot: true) {
            filtered.root = root
        }
        // States and transitions stay: the renderer owns the
        // state machine from here.
        if !pruned.isEmpty {
            log("tendies: bundle \(bundleName) pruned never-visible layers \(pruned.joined(separator: ", "))")
        }
        log("tendies: bundle \(bundleName) states=\(document.states.keys.sorted().joined(separator: ",")) transitions=\(document.transitions.count)")
        return filtered
    }

    /// Writes home-state targets into a layer's base attributes:
    /// opacity, position, scale, emitter birth rate, contents.
    private static func bake(_ values: [TendiesStateValue], into layer: inout TendiesLayer) {
        var positionX: Double?
        var positionY: Double?
        for value in values {
            switch value.keyPath {
            case "opacity":
                if let number = value.number {
                    layer.attributes["opacity"] = "\(number)"
                }
            case "position.x":
                positionX = value.number
            case "position.y":
                positionY = value.number
            case "position":
                // A point value ("x y"), never a scalar.
                if let point = TendiesCAMLValue.point(value.rawValue) {
                    positionX = point.x
                    positionY = point.y
                }
            case "transform.scale.xy", "transform.scale":
                if let number = value.number, number != 1 {
                    let existing = layer.attributes["transform"] ?? ""
                    layer.attributes["transform"] = (existing + " scale(\(number), \(number))")
                        .trimmingCharacters(in: .whitespaces)
                }
            case "transform.scale.x":
                if let number = value.number {
                    layer.attributes["transform.scale.x"] = "\(number)"
                }
            case "transform.scale.y":
                if let number = value.number {
                    layer.attributes["transform.scale.y"] = "\(number)"
                }
            case "transform.rotation.x", "transform.rotation.y", "transform.rotation.z":
                if let number = value.number {
                    layer.attributes[value.keyPath] = "\(number)"
                }
            case "birthRate":
                if let number = value.number {
                    layer.attributes["birthRate"] = "\(number)"
                }
            case "contents":
                if let src = value.contentsSrc {
                    layer.contentsSrc = src
                }
            case "hidden":
                if let number = value.number {
                    layer.attributes["hidden"] = number != 0 ? "1" : "0"
                }
            case "zPosition", "cornerRadius":
                if let number = value.number {
                    layer.attributes[value.keyPath] = "\(number)"
                }
            case "bounds", "contentsRect":
                if let raw = value.rawValue {
                    layer.attributes[value.keyPath] = raw
                }
            case "backgroundColor":
                if let raw = value.rawValue {
                    layer.attributes["backgroundColor"] = raw
                }
            default:
                log("tendies: state keyPath \(value.keyPath) not baked (target \(value.targetID))")
            }
        }
        if positionX != nil || positionY != nil {
            let base = TendiesCAMLValue.point(layer.attributes["position"]) ?? .zero
            layer.attributes["position"] = "\(positionX ?? base.x) \(positionY ?? base.y)"
        }
    }

    /// Deletes the files the home presentation doesn't use: asset
    /// files referenced only by pruned lock/sleep layers, and
    /// the lock-screen snapshot metadata. Runs once at import;
    /// the sidecar preserves the original content hash.
    private static func pruneNonHomeFiles(packageDirectory: URL, package: TendiesPackage) {
        let fm = FileManager.default
        // Compare standardized paths on both sides: constructed
        // paths and directory-listing paths can differ in form
        // (symlink prefixes, trailing slashes), and a mismatch
        // here would prune assets the home presentation needs —
        // the 2.0.0.8 symptom of a wallpaper with no background
        // image. A bundle whose referenced set comes up empty
        // while its document names images is never pruned.
        func standardized(_ url: URL) -> String {
            url.standardizedFileURL.path(percentEncoded: false)
        }
        var referenced = Set<String>()
        func collect(_ layer: TendiesLayer, bundleDirectory: URL) {
            if let src = layer.contentsSrc {
                referenced.insert(standardized(bundleDirectory.appending(path: src)))
            }
            for cell in layer.emitterCells {
                if let src = cell.contentsSrc {
                    referenced.insert(standardized(bundleDirectory.appending(path: src)))
                }
            }
            for animation in layer.animations {
                for value in animation.values where value.contains("/") || value.contains(".") {
                    referenced.insert(standardized(bundleDirectory.appending(path: value)))
                }
            }
            for child in layer.sublayers {
                collect(child, bundleDirectory: bundleDirectory)
            }
        }
        // State contents swaps reference assets too: the entry
        // animation's first frame may be a lock-state image.
        func collectStates(_ document: TendiesDocument, bundleDirectory: URL) {
            for values in document.states.values {
                for value in values {
                    if let src = value.contentsSrc {
                        referenced.insert(standardized(bundleDirectory.appending(path: src)))
                    }
                }
            }
        }
        // `package` was loaded from staging; rebuild bundle paths
        // against the destination by relative path.
        let stagingBase = package.directory.path(percentEncoded: false)
        for bundle in package.bundles {
            let relative = String(bundle.directory.path(percentEncoded: false).dropFirst(stagingBase.count))
            let destinationBundle = packageDirectory.appending(path: relative)
            let referencedBefore = referenced.count
            if let document = bundle.document {
                collect(document.root, bundleDirectory: destinationBundle)
                collectStates(document, bundleDirectory: destinationBundle)
            }
            for frame in bundle.frames {
                let frameRelative = String(frame.path(percentEncoded: false).dropFirst(stagingBase.count))
                referenced.insert(standardized(packageDirectory.appending(path: frameRelative)))
            }
            let assets = destinationBundle.appending(path: "assets")
            guard let files = try? fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil) else {
                continue
            }
            if referenced.count == referencedBefore, bundle.document != nil {
                log("tendies: bundle \(destinationBundle.lastPathComponent) references no assets after filtering; keeping its files")
                continue
            }
            for file in files where !referenced.contains(standardized(file)) {
                log("tendies: pruning non-home asset \(file.lastPathComponent) in \(destinationBundle.lastPathComponent)")
                try? fm.removeItem(at: file)
            }
            // Whatever was referenced must still be there.
            for path in referenced where path.hasPrefix(standardized(destinationBundle)) {
                if !fm.fileExists(atPath: path) {
                    log("tendies: WARNING referenced asset missing after prune: \(path)")
                }
            }
        }
        if let enumerator = fm.enumerator(at: packageDirectory.appending(path: "descriptors"), includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "RuntimeSnapshotMetadata-lock.plist" {
                log("tendies: pruning lock snapshot metadata")
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Frame timing the bundle declares: index.xml's looping
    /// window and any frame-rate keys, and a contents keyframe
    /// animation in the CAML (its duration/keyTimes win over a
    /// flat rate). Undeclared stays 12 fps looping.
    private static func applyDeclaredTiming(to bundle: inout TendiesBundle, in bundleDirectory: URL) {
        if let data = try? Data(contentsOf: bundleDirectory.appending(path: "index.xml")),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            if let looping = plist["loopingEnabled"] as? Bool {
                bundle.loopsTimeline = looping
            }
            for key in ["framesPerSecond", "fps", "frameRate", "framesPerSecondKey"] {
                if let rate = plist[key] as? Double, rate > 0 {
                    bundle.framesPerSecond = rate
                    break
                }
                if let rate = plist[key] as? Int, rate > 0 {
                    bundle.framesPerSecond = Double(rate)
                    break
                }
            }
        }
        // A contents keyframe animation anywhere in the tree
        // declares the frame timing precisely.
        func findContentsAnimation(_ layer: TendiesLayer) -> TendiesLayerAnimation? {
            if let animation = layer.animations.first(where: { $0.keyPath == "contents" && $0.values.count >= 2 }) {
                return animation
            }
            for child in layer.sublayers {
                if let found = findContentsAnimation(child) {
                    return found
                }
            }
            return nil
        }
        if let root = bundle.document?.root, let animation = findContentsAnimation(root) {
            bundle.frameDuration = animation.duration
            bundle.frameKeyTimes = animation.keyTimes
            if let duration = animation.duration, duration > 0 {
                bundle.framesPerSecond = Double(animation.values.count) / duration
            }
            log("tendies: bundle \(bundleDirectory.lastPathComponent) frame timing from CAML duration=\(animation.duration ?? -1) keyTimes=\(animation.keyTimes.count)")
        }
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

    /// Numbered image assets in a bundle's assets folder, in
    /// number order: the frame-sequence pattern. Fewer than
    /// eight numbered images is not a sequence, just pictures.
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
