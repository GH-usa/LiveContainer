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
    @ObservationIgnored private var hasStartedLoading = false

    func image(isDark: Bool) -> UIImage? {
        isDark ? dark : light
    }

    func load() {
        guard !hasStartedLoading, ZCSideStoreSupport.isAvailable else {
            return
        }
        hasStartedLoading = true
        Task.detached(priority: .userInitiated) {
            let light = Self.icon(isDark: false)
            let dark = Self.icon(isDark: true)
            await self.show(light: light, dark: dark)
        }
    }

    private func show(light: UIImage?, dark: UIImage?) {
        self.light = light
        self.dark = dark
    }

    nonisolated private static func icon(isDark: Bool) -> UIImage? {
        let saved = cacheURL(isDark: isDark)
        if let image = UIImage(contentsOfFile: saved.path(percentEncoded: false)) {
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
        return image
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
                Image(uiImage: icon)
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
