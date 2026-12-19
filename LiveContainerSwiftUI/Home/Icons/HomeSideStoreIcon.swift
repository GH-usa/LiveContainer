//
//  HomeSideStoreIcon.swift
//  LiveContainerSwiftUI
//
//  内置 SideStore 的桌面图标：SideStore 自己的图标（IconServices 从
//  内嵌框架绘制，与客体应用图标同一条路），带名称。独立版没有框架，
//  桌面不会出现这个图标。
//

import SwiftUI
import UIKit

/// SideStore 的图标，浅色与深色两版。IconServices 从内嵌框架绘制，
/// 与客体应用图标同源；绘制结果存 Caches，后续启动直接显示。
/// IconServices 读不到框架时退回框架自带的 AppIcon 图文件（真图）。
@MainActor
@Observable
final class HomeSideStoreIconImage {
    static let shared = HomeSideStoreIconImage()

    private var light: UIImage?
    private var dark: UIImage?
    @ObservationIgnored private var loadedSignature: String?

    func image(isDark: Bool) -> UIImage? {
        isDark ? dark : light
    }

    func load() {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        // SS 里换了备用图标后回到桌面，签名变了就重读；没变不重复绘制。
        let signature = Self.altIconSignature()
        guard signature != loadedSignature else {
            return
        }
        loadedSignature = signature
        Task.detached(priority: .userInitiated) {
            let light = Self.icon(isDark: false)
            let dark = Self.icon(isDark: true)
            await self.show(light: light, dark: dark)
        }
    }

    /// SS 客体落盘的备用图标（SideStoreHooks 写进 App Group 的
    /// ZCAltIcon/）：名称文件 + 渲染好的 PNG。选了备用图标时桌面
    /// 显示它，选回原版（文件被删）则回到框架主图标。
    nonisolated private static func altIconDirectory() -> URL? {
        guard let groupID = LCSharedUtils.appGroupID(),
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        else {
            return nil
        }
        return groupURL.appendingPathComponent("ZCAltIcon", isDirectory: true)
    }

    nonisolated private static func altIconSignature() -> String {
        guard let directory = altIconDirectory() else {
            return "nogroup"
        }
        let name = (try? String(contentsOf: directory.appendingPathComponent("SideStoreAltIconName.txt"),
                                encoding: .utf8)) ?? ""
        let pngPath = directory.appendingPathComponent("SideStoreAltIcon.png").path
        let modified = (try? FileManager.default.attributesOfItem(atPath: pngPath)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return "\(name.trimmingCharacters(in: .whitespacesAndNewlines))@\(modified)"
    }

    nonisolated private static func altIconImage() -> UIImage? {
        guard let directory = altIconDirectory() else {
            return nil
        }
        let namePath = directory.appendingPathComponent("SideStoreAltIconName.txt")
        guard let name = try? String(contentsOf: namePath, encoding: .utf8),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return UIImage(contentsOfFile: directory.appendingPathComponent("SideStoreAltIcon.png").path)
    }

    private func show(light: UIImage?, dark: UIImage?) {
        self.light = light
        self.dark = dark
    }

    nonisolated private static func icon(isDark: Bool) -> UIImage? {
        // 备用图标是固定图面，浅色与深色共用同一张。
        if let alt = altIconImage() {
            return alt
        }
        let saved = cacheURL(isDark: isDark)
        if let image = UIImage(contentsOfFile: saved.path(percentEncoded: false)) {
            mirrorToAppGroup(image, isDark: isDark)
            return image
        }
        let framework = Bundle.main.bundleURL.appendingPathComponent("Frameworks/SideStoreApp.framework")
        var image = UIImage.generateIcon(forBundleURL: framework, style: isDark ? .Dark : .Light, hasBorder: false)
        if image?.cgImage == nil {
            // IconServices 绘制失败时用框架自带的图标文件（真图）。
            image = UIImage(contentsOfFile: framework.appendingPathComponent("AppIcon60x60@2x.png").path)
        }
        guard let image, image.cgImage != nil, let png = image.pngData() else {
            return nil
        }
        try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? png.write(to: saved, options: .atomic)
        mirrorToAppGroup(image, isDark: isDark)
        return image
    }

    /// The rendered icon also lands in the app group, where the
    /// share extension can read it: the cache above sits in the
    /// host sandbox, out of the extension's reach, and the panel's
    /// SideStore entry showed the placeholder without it.
    nonisolated private static func mirrorToAppGroup(_ image: UIImage, isDark: Bool) {
        guard let groupID = LCSharedUtils.appGroupID(),
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID),
              let png = image.pngData()
        else {
            return
        }
        let directory = groupURL.appendingPathComponent("ZCShareIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: directory.appendingPathComponent("SideStoreIcon-\(isDark ? "dark" : "light").png"), options: .atomic)
    }

    nonisolated private static func cacheURL(isDark: Bool) -> URL {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        return URL.cachesDirectory
            .appending(path: "HomeScreen", directoryHint: .isDirectory)
            .appending(path: "SideStoreIcon-\(version)-\(isDark ? "dark" : "light").png")
    }
}

/// SideStore 图标的图面（无名称版，文件夹缩略图共用）。
struct HomeSideStoreArtwork: View {
    let size: Double
    let cornerRadius: Double

    @Environment(\.prefersDarkAppIcons) private var isDark

    var body: some View {
        Group {
            if let icon = HomeSideStoreIconImage.shared.image(isDark: isDark) {
                // Masked like the apps' icons (2.0.0.8): the square
                // canvas behind the artwork's rounded corners stays
                // transparent instead of dark.
                Image(uiImage: homeMaskedIcon(icon))
                    .resizable()
                    .scaledToFill()
            } else {
                HomeDesign.iconPlaceholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
        .homeIconRim(cornerRadius: cornerRadius)
        .accessibilityHidden(true)
        .task {
            HomeSideStoreIconImage.shared.load()
        }
    }
}

/// SideStore 图标带名称，与 Settings 图标同构。
struct HomeSideStoreIcon: View {
    let metrics: HomeMetrics
    let showsLabel: Bool
    let zoomSource: HomeZoomSource

    var body: some View {
        VStack(spacing: HomeDesign.labelSpacing) {
            HomeSideStoreArtwork(size: metrics.iconSize, cornerRadius: metrics.iconCornerRadius)
                .modifier(HomeIconPointerLift(cornerRadius: metrics.iconCornerRadius))
                .modifier(zoomSource)
            if showsLabel {
                HomeIconLabel(title: "SideStore")
            }
        }
    }
}
