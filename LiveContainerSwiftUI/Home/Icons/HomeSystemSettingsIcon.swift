//
//  HomeSystemSettingsIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// The iOS Settings app's own Home Screen icon, light and dark, which the Home
/// Screen shows for zContainer's Settings. IconServices draws it from the
/// Settings app on the device, as it draws the apps' icons, so it is always
/// the system's current icon and zContainer carries none of Apple's artwork.
/// The icons are kept in Caches, for each iOS version, so later launches show
/// them at once. Until they're ready, or where the Settings app can't be
/// read, HomeSettingsArtwork draws a stand-in.
@MainActor
@Observable
final class HomeSystemSettingsIcon {
    static let shared = HomeSystemSettingsIcon()

    private var light: UIImage?
    private var dark: UIImage?
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    /// The icon in its light or dark version, or nil while it isn't ready.
    /// A version drawn before is read back from Caches at once, so a caller
    /// that needs the image now (the multitask dock entry, 2.0.0.107)
    /// gets Settings' own icon instead of a stand-in.
    func image(isDark: Bool) -> UIImage? {
        if let ready = isDark ? dark : light {
            return ready
        }
        guard let cached = UIImage(contentsOfFile: Self.cacheURL(isDark: isDark).path(percentEncoded: false)) else {
            return nil
        }
        if isDark { dark = cached } else { light = cached }
        return cached
    }

    /// Loads both versions, once: from Caches when they were drawn before,
    /// otherwise drawn by IconServices off the main thread.
    func load() {
        guard loadTask == nil else {
            return
        }
        loadTask = Task {
            let drawn = await Task.detached(priority: .userInitiated) {
                (light: Self.icon(isDark: false), dark: Self.icon(isDark: true))
            }.value
            show(light: drawn.light, dark: drawn.dark)
        }
    }

    /// Loads, and waits until both versions are ready (or known unreadable).
    func loadAndWait() async {
        load()
        await loadTask?.value
    }

    private func show(light: UIImage?, dark: UIImage?) {
        self.light = light
        self.dark = dark
        LCUtils.zcLog("[ZC] settings icon drawn light=\(light != nil) dark=\(dark != nil)")
        if light == nil, dark == nil {
            // Nothing drawn: let the next load retry
            // instead of caching the failure forever
            // (2.0.0.108).
            loadTask = nil
        }
    }

    /// One version of the icon, from Caches or newly drawn and saved there.
    nonisolated private static func icon(isDark: Bool) -> UIImage? {
        let saved = cacheURL(isDark: isDark)
        if let image = UIImage(contentsOfFile: saved.path(percentEncoded: false)) {
            return image
        }
        guard let app = settingsAppURL,
              FileManager.default.isReadableFile(atPath: app.appending(path: "Info.plist").path(percentEncoded: false)) else {
            return nil
        }
        guard let image = UIImage.generateIcon(forBundleURL: app, style: isDark ? .Dark : .Light, hasBorder: false),
              image.cgImage != nil, let png = image.pngData() else {
            return nil
        }
        try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? png.write(to: saved, options: .atomic)
        return image
    }

    /// Where a version of the icon is kept. iOS updates can redesign the
    /// icon, so each version of iOS gets its own.
    nonisolated private static func cacheURL(isDark: Bool) -> URL {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        return URL.cachesDirectory
            .appending(path: "HomeScreen", directoryHint: .isDirectory)
            .appending(path: "SettingsIcon-\(version)-\(isDark ? "dark" : "light").png")
    }

    /// The system's Settings app: in /Applications on a device, and in the
    /// runtime's own /Applications in the Simulator.
    nonisolated private static var settingsAppURL: URL? {
        #if targetEnvironment(simulator)
        guard let root = ProcessInfo.processInfo.environment["SIMULATOR_ROOT"] else {
            return nil
        }
        return URL(fileURLWithPath: root).appending(path: "Applications/Preferences.app", directoryHint: .isDirectory)
        #else
        return URL(fileURLWithPath: "/Applications/Preferences.app", isDirectory: true)
        #endif
    }
}
