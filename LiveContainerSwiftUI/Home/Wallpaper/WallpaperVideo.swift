//
//  WallpaperVideo.swift
//  LiveContainerSwiftUI
//
//  Making a video into a wallpaper: a bounded H.264 MP4
//  and a poster frame. The whole video is kept; the bound
//  is its size on screen and frame rate (the saved
//  choices, 720P and 60 fps until they're changed, which
//  is all a wallpaper behind the icons needs) and its
//  bytes on disk. Transcoding never duplicates frames:
//  the effective frame rate is the slower of the source's
//  and the chosen cap. Ported from LC's LCWallpaperVideo.
//

import AVFoundation
import CoreMedia
import UIKit

enum WallpaperVideo {
    /// A prepared wallpaper video: its file (in a
    /// temporary place, for the store to put away), and
    /// its poster picture and JPEG.
    struct Prepared {
        let video: URL
        let posterImage: UIImage
        let posterJPEG: Data
    }

    /// The biggest an untranscodable original may be to
    /// be kept as-is: 50 MB.
    private static let maximumOriginalBytes = 50 * 1024 * 1024

    /// The biggest a transcoded wallpaper may be: 200 MB.
    /// Past that it's a film, not a wallpaper, however
    /// short its sides are.
    private static let maximumTranscodedBytes = 200 * 1024 * 1024

    /// Prepares a video file as a wallpaper. `stillData`,
    /// a Live Photo's still picture, becomes the poster
    /// when it can be read; otherwise the poster is a
    /// frame near the video's start. `progress` is called
    /// with the transcode's progress, 0 to 1, from
    /// whatever thread the export reports on.
    static func prepare(source: URL, stillData: Data?, progress: @escaping (Double) -> Void) async throws -> Prepared {
        ZCSideStoreSupport.log("wallpaper video prepare stage=probe")
        let asset = try await loadAsset(source)
        ZCSideStoreSupport.log("wallpaper video prepare stage=export")
        let video = try await transcode(asset: asset, source: source, progress: progress)
        do {
            ZCSideStoreSupport.log("wallpaper video prepare stage=poster")
            let poster = try await makePoster(asset: asset, stillData: stillData)
            return Prepared(video: video, posterImage: poster.image, posterJPEG: poster.jpeg)
        } catch {
            try? FileManager.default.removeItem(at: video)
            throw error
        }
    }

    /// A video file's source specs for the preview
    /// badges: frame rate and pixel size, read from
    /// the track header alone (2.0.0.83). The counted
    /// rate this used to measure — an AVAssetReader
    /// walking sample buffers, run once here and again
    /// inside the transcode composition — could block
    /// inside a single `copyNextSampleBuffer()` with
    /// no deadline able to fire, and the pick spun
    /// forever before the export watchdog even
    /// started. The header fields (nominal rate and
    /// minimum frame duration) are what the early,
    /// 2-3 second picks effectively relied on; a
    /// misreported rate only moves a badge and a cap
    /// tier, never the wallpaper itself. The asset
    /// load is asynchronous with a timeout, so a
    /// wedged read returns nils instead of holding
    /// the pick hostage.
    static func sourceSpecs(of url: URL) async -> (fps: Int?, size: CGSize?) {
        guard let asset = try? await loadAsset(url),
              let track = asset.tracks(withMediaType: .video).first else {
            ZCSideStoreSupport.log("wallpaper video probe timed out or unreadable")
            return (nil, nil)
        }
        let size = track.naturalSize.applying(track.preferredTransform)
        let pixelSize = CGSize(width: abs(size.width), height: abs(size.height))
        return (
            headerFrameRate(of: track),
            pixelSize.width > 0 && pixelSize.height > 0 ? pixelSize : nil
        )
    }

    /// Loads an asset's tracks and duration
    /// asynchronously, bounded (2.0.0.83): the
    /// synchronous `asset.tracks` read this replaces
    /// ran before every watchdog in the pick chain,
    /// so one wedged AVFoundation read spun the
    /// settings preview indefinitely. Past the
    /// deadline the load is abandoned (it finishes
    /// or not on its own thread) and the pick fails
    /// as unreadable instead of waiting forever.
    static func loadAsset(_ url: URL) async throws -> AVURLAsset {
        let asset = AVURLAsset(url: url)
        let loaded: Bool = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
                once.resume(true)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                once.resume(false)
            }
        }
        guard loaded,
              asset.tracks(withMediaType: .video).first != nil,
              asset.duration.isNumeric, asset.duration.seconds > 0 else {
            throw WallpaperError.unreadableMedia
        }
        return asset
    }

    static func frameRate(of track: AVAssetTrack, in asset: AVAsset) -> Int? {
        headerFrameRate(of: track)
    }

    /// The track's frame rate from its header fields
    /// alone — nominal rate and minimum frame
    /// duration, no sample counting (2.0.0.83: the
    /// counted rate could wedge a pick; see
    /// `sourceSpecs`).
    private static func headerFrameRate(of track: AVAssetTrack) -> Int? {
        var candidates: [Double] = []
        if track.nominalFrameRate > 0 {
            candidates.append(Double(track.nominalFrameRate))
        }
        let minDuration = track.minFrameDuration
        if minDuration.isValid, minDuration.seconds > 0 {
            candidates.append(1 / minDuration.seconds)
        }
        guard let best = candidates.max(), best > 0 else {
            return nil
        }
        return snappedFrameRate(best)
    }

    /// Snaps a measured rate to the nearest standard
    /// rate when within 15% (119.88 → 120, 29.97 → 30,
    /// and counted-rate noise like 33 → 30), else
    /// rounds it. The badge, the option gating and
    /// the transcode cap all use this snapped value,
    /// so a noisy measurement never shows a
    /// non-standard rate.
    private static func snappedFrameRate(_ rate: Double) -> Int {
        let standards = [12.0, 15, 24, 25, 30, 48, 50, 60, 90, 120, 240]
        if let nearest = standards.min(by: { abs($0 - rate) < abs($1 - rate) }),
           abs(nearest - rate) / nearest <= 0.15 {
            return Int(nearest)
        }
        return max(1, Int(rate.rounded()))
    }

    /// Transcodes a video file again at the saved
    /// resolution and frame rate choices, without making
    /// a poster: the current wallpaper's poster already
    /// shows this video. Used when the choices change
    /// and the original is kept.
    static func transcodeOnly(source: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = try await loadAsset(source)
        return try await transcode(asset: asset, source: source, progress: progress)
    }

    /// How a video wallpaper is transcoded at the saved
    /// choices: the longest side it may keep, the most
    /// frames per second, and the export preset whose
    /// bitrate suits that size.
    private struct Settings {
        let longEdgeCap: Int
        let fpsCap: Int
        let preset: String
    }

    private static func currentSettings() -> Settings {
        let fpsCap = WallpaperFile.savedVideoFPS
        switch WallpaperFile.savedVideoResolution {
        case 480:
            return Settings(longEdgeCap: 854, fpsCap: fpsCap, preset: AVAssetExportPreset960x540)
        case 1080:
            return Settings(longEdgeCap: 1920, fpsCap: fpsCap, preset: AVAssetExportPreset1920x1080)
        default:
            return Settings(longEdgeCap: 1280, fpsCap: fpsCap, preset: AVAssetExportPreset1280x720)
        }
    }

    /// Transcodes the video to a temporary H.264 MP4 at
    /// the saved resolution and frame rate choices (720P
    /// and 60 fps until they're changed, which is all a
    /// wallpaper behind the icons needs), and returns
    /// its file. The caps are honored with a video
    /// composition that scales the picture to the chosen
    /// longest side and sets its frame duration; when
    /// that export fails, a plain preset export is tried
    /// before giving up. When transcoding isn't possible
    /// at all, a small enough original is copied as-is
    /// instead; a big one is refused.
    private static func transcode(asset: AVURLAsset, source: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let settings = currentSettings()
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZCWallpaper-\(UUID().uuidString).mp4")

        if let composition = makeVideoComposition(asset: asset, settings: settings),
           let session = AVAssetExportSession(asset: asset, presetName: settings.preset) {
            session.videoComposition = composition
            if await runExport(session, to: output, progress: progress) {
                return try checkedSize(output)
            }
            try? FileManager.default.removeItem(at: output)
            if session.status == .cancelled {
                // Stalled and cancelled by the watchdog:
                // a second export would only stall the
                // same way, so keep the original now.
                progress(1)
                return try keepOriginal(source)
            }
        }

        guard let session = AVAssetExportSession(asset: asset, presetName: settings.preset) else {
            progress(1)
            return try keepOriginal(source)
        }
        guard await runExport(session, to: output, progress: progress) else {
            try? FileManager.default.removeItem(at: output)
            return try keepOriginal(source)
        }
        return try checkedSize(output)
    }

    /// Runs an export to `output`, reporting its progress
    /// while it runs, and says whether it completed.
    private static func runExport(_ session: AVAssetExportSession, to output: URL, progress: @escaping (Double) -> Void) async -> Bool {
        session.outputURL = output
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = false

        // The export reports no progress of its own, so
        // poll it while it runs. A wedged export must
        // not spin the settings preview forever
        // (2.0.0.80): 45 seconds without progress
        // cancels it, and the caller falls back to
        // keeping the original instead of waiting on
        // AVFoundation indefinitely.
        ZCSideStoreSupport.log("wallpaper video export start preset=\(session.presetName)")
        let polling = Task {
            var lastProgress = -1.0
            var lastAdvance = Date()
            while !Task.isCancelled {
                let current = Double(session.progress)
                progress(current)
                if current > lastProgress + 0.001 {
                    lastProgress = current
                    lastAdvance = Date()
                } else if Date().timeIntervalSince(lastAdvance) > 45 {
                    ZCSideStoreSupport.log("wallpaper video export stalled at progress=\(current), cancelling")
                    session.cancelExport()
                    break
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        await session.runExport()
        polling.cancel()
        progress(1)
        ZCSideStoreSupport.log("wallpaper video export end status=\(session.status.rawValue) bytes=\(fileSize(output) ?? -1) error=\(session.error?.localizedDescription ?? "none")")
        return session.status == .completed
    }

    /// A finished transcode's file, when it isn't too
    /// big to keep as wallpaper.
    private static func checkedSize(_ output: URL) throws -> URL {
        guard let size = fileSize(output), size <= maximumTranscodedBytes else {
            try? FileManager.default.removeItem(at: output)
            throw WallpaperError.tooLarge
        }
        return output
    }

    /// The most picture the player may decode for a
    /// wallpaper video, from the saved resolution
    /// choice alone (2.0.0.86): both sides bounded by
    /// the long-edge cap, so the long side never
    /// decodes past it. Reading the asset to restate
    /// this wedged playback on a 4K pick — the probe
    /// ran after a successful transcode and never
    /// returned — while the transcode had already
    /// bounded the file, and a kept original is
    /// bounded by this cap at decode.
    static var playbackCapSize: CGSize {
        let cap = CGFloat(currentSettings().longEdgeCap)
        return CGSize(width: cap, height: cap)
    }

    /// A video composition that shows the asset's video
    /// at the settings' caps: scaled so its longest side
    /// is at most the cap (never grown), at the slower of
    /// its own frame rate and the cap. Nil when the
    /// video's size can't be read, which leaves the
    /// plain preset export to bound it. With
    /// `onlyWhenExceedingCaps`, also nil when the video
    /// is already within the caps.
    private static func makeVideoComposition(asset: AVAsset, settings: Settings, onlyWhenExceedingCaps: Bool = false) -> AVMutableVideoComposition? {
        ZCSideStoreSupport.log("wallpaper video prepare stage=composition")
        guard let track = asset.tracks(withMediaType: .video).first else {
            return nil
        }
        let natural = track.naturalSize
        guard natural.width > 0, natural.height > 0 else {
            return nil
        }
        let displayed = CGRect(origin: .zero, size: natural).applying(track.preferredTransform)
        let displayedSize = CGSize(width: abs(displayed.width), height: abs(displayed.height))
        let longSide = max(displayedSize.width, displayedSize.height)
        guard longSide > 0 else {
            return nil
        }
        let scale = min(1, CGFloat(settings.longEdgeCap) / longSide)
        // Header rates only, everywhere (2.0.0.83):
        // the counted rate this composition used to
        // re-measure on the transcode path could block
        // inside one sample read with no deadline able
        // to fire, spinning the pick before the export
        // watchdog started. The minimum frame duration
        // already exposes a high-rate track whose
        // nominal rate understates it.
        let measuredFPS = headerFrameRate(of: track)
        if onlyWhenExceedingCaps {
            let sourceFPS = measuredFPS.map(Double.init) ?? Double(settings.fpsCap)
            if scale >= 1, sourceFPS <= Double(settings.fpsCap) {
                return nil
            }
        }
        // H.264 wants even sides; round down to them.
        func even(_ side: CGFloat) -> CGFloat {
            max(2, (side / 2).rounded(.down) * 2)
        }
        let renderSize = CGSize(
            width: even(displayedSize.width * scale),
            height: even(displayedSize.height * scale)
        )
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(
            track.preferredTransform.concatenating(CGAffineTransform(
                scaleX: renderSize.width / displayedSize.width,
                y: renderSize.height / displayedSize.height
            )),
            at: .zero
        )
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: asset.duration)
        instruction.layerInstructions = [layerInstruction]

        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = renderSize
        composition.renderScale = 1
        let sourceFPS = measuredFPS.map(Double.init) ?? Double(settings.fpsCap)
        let fps = max(1, Int(min(sourceFPS, Double(settings.fpsCap)).rounded()))
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        return composition
    }

    /// Keeps a video that couldn't be transcoded, by
    /// copying it to a temporary file, when it's small
    /// enough; refuses a big one.
    private static func keepOriginal(_ source: URL) throws -> URL {
        let ext = source.pathExtension.lowercased()
        guard ["mp4", "mov", "m4v"].contains(ext),
              let size = fileSize(source), size <= maximumOriginalBytes else {
            throw WallpaperError.tooLarge
        }
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZCWallpaper-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: source, to: copy)
        } catch {
            throw WallpaperError.unreadableMedia
        }
        return copy
    }

    /// The poster's picture and JPEG: the Live Photo's
    /// still when there is a readable one, else a frame
    /// near the video's start, made the same way a photo
    /// wallpaper is.
    private static func makePoster(asset: AVAsset, stillData: Data?) async throws -> (image: UIImage, jpeg: Data) {
        if let stillData, let poster = try? WallpaperFile.make(stillData) {
            return poster
        }
        // Asynchronous frame grab, bounded (2.0.0.83):
        // the synchronous copyCGImage could block with
        // no deadline able to fire, after the export
        // had already succeeded — the pick spun on a
        // finished transcode. Past the deadline the
        // pick fails as unreadable instead.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 3000, height: 3000)
        let at = CMTime(seconds: min(0.1, asset.duration.seconds / 2), preferredTimescale: 600)
        let frame: CGImage? = await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: at)]) { _, image, _, _, _ in
                once.resume(image)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10) {
                generator.cancelAllCGImageGeneration()
                once.resume(nil)
            }
        }
        guard let frame,
              let jpeg = UIImage(cgImage: frame).jpegData(compressionQuality: 0.9),
              let poster = try? WallpaperFile.make(jpeg) else {
            ZCSideStoreSupport.log("wallpaper video poster failed or timed out")
            throw WallpaperError.unreadableMedia
        }
        return poster
    }

    private static func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }
}

private extension AVAssetExportSession {
    /// Runs the export and waits for it to finish.
    /// A hard cap (2.0.0.80) resumes the wait even
    /// if AVFoundation never calls back, so the
    /// wallpaper settings can never spin forever;
    /// the status check afterwards still decides
    /// success, and a capped export reads as failed.
    func runExport() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            exportAsynchronously {
                once.resume(())
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 600) {
                self.cancelExport()
                once.resume(())
            }
        }
    }
}

/// Resumes a continuation at most once, from
/// whichever thread gets there first — the work's
/// own callback or its deadline, whichever lands
/// first (2.0.0.83: every stage of the video pick
/// is bounded this way, so no single AVFoundation
/// read can spin the settings preview forever).
private final class ResumeOnce<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
