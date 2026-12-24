//
//  HomeSourceBoxIcon.swift
//  LiveContainerSwiftUI
//
//  内置盒子（SourceBox）的桌面图标：盒子自己的图标真图，
//  浅色与深色两版（2.0.0.100）。两版构建都在桌面上，
//  可移动、不可移除，与设置同级。
//

import SwiftUI
import UIKit

/// 盒子图标的图面（无名称版，文件夹缩略图共用）。
/// 真图是盒子 AppIcon 的 180 像素版，浅/深各一张，
/// 以散文件随包走（Resources/SourceBox/，与快捷方式
/// 图标同一条路：assemble.py 拷到包根，Xcode 同样），
/// 不进 Assets.car——那是预编译的，Linux 构建编不了
/// 新图集，散文件两条构建路都带得上。
struct HomeSourceBoxArtwork: View {
    let size: Double
    let cornerRadius: Double

    @Environment(\.prefersDarkAppIcons) private var isDark

    /// 两版真图各读一次，桌面上每个盒子图标共用。
    private static let light = bundledIcon("sourcebox-icon")
    private static let dark = bundledIcon("sourcebox-icon-dark")

    /// The real artwork for the shortcut bar's entry
    /// (2.0.0.102), light or dark as the desktop
    /// shows it.
    static func dockIcon(isDark: Bool) -> UIImage? {
        isDark ? dark : light
    }

    private static func bundledIcon(_ name: String) -> UIImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else {
            return nil
        }
        return UIImage(contentsOfFile: url.path)
    }

    var body: some View {
        Group {
            if let icon = isDark ? Self.dark : Self.light {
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
    }
}

/// 盒子图标带名称，与 Settings、SideStore 图标同构。
struct HomeSourceBoxIcon: View {
    let metrics: HomeMetrics
    let showsLabel: Bool
    let zoomSource: HomeZoomSource

    var body: some View {
        VStack(spacing: HomeDesign.labelSpacing) {
            HomeSourceBoxArtwork(size: metrics.iconSize, cornerRadius: metrics.iconCornerRadius)
                .modifier(HomeIconPointerLift(cornerRadius: metrics.iconCornerRadius))
                .modifier(zoomSource)
            if showsLabel {
                HomeIconLabel(title: "SourceBox")
            }
        }
    }
}
