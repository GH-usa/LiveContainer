//
//  ZCLaunchAnimationView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// The opening animation for zContainer itself (2.0.0.43): the
/// screen takes the app icon's colour, the icon settles in with
/// a gentle zoom, then the whole layer zooms through and fades
/// into the Home Screen, the way iOS opens an app. It plays on
/// a cold start from the first frame — over the launch screen
/// and the desktop snapshot, so neither flashes — and again
/// when zContainer comes back from the background.
struct ZCLaunchAnimationView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 0 at the start, 1 once the icon has settled.
    @State private var settle = 0.0
    /// 0 while the layer shows, 1 once it has zoomed through.
    @State private var leave = 0.0
    /// The icon's colour, sampled once from the icon in use.
    @State private var iconColor: Color?

    var body: some View {
        ZStack {
            background
            icon
        }
        .ignoresSafeArea()
        .allowsHitTesting(leave < 0.5)
        .accessibilityHidden(true)
        .task { await play() }
    }

    /// The icon colour, lightened for a light appearance and
    /// deepened for a dark one, fading in from the system
    /// background the launch screen shows so the handoff
    /// never flashes.
    private var background: some View {
        let tinted = Self.tinted(iconColor ?? Color.accentColor, dark: colorScheme == .dark)
        return Color(.systemBackground)
            .overlay(tinted.opacity(settle))
            .opacity(1 - leave)
    }

    /// The icon colour eased toward the appearance: mostly
    /// white in a light appearance, mostly black in a dark
    /// one, so the tint reads as the icon's without glaring.
    private static func tinted(_ color: Color, dark: Bool) -> Color {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let toward: CGFloat = dark ? 0 : 1
        let amount: CGFloat = dark ? 0.72 : 0.78
        return Color(
            red: red + (toward - red) * amount,
            green: green + (toward - green) * amount,
            blue: blue + (toward - blue) * amount
        )
    }

    private var icon: some View {
        Group {
            if let image = Self.currentIconImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: 120, height: 120)
        .clipShape(.rect(cornerRadius: 27, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .scaleEffect(iconScale)
        .opacity(iconOpacity)
    }

    private var iconScale: CGFloat {
        if reduceMotion {
            return 1
        }
        let settled = 0.72 + 0.28 * settle
        return settled + 0.22 * leave
    }

    private var iconOpacity: Double {
        let shown = reduceMotion ? settle : min(1, settle * 1.6)
        return shown * (1 - leave)
    }

    private func play() async {
        iconColor = Self.sampledIconColor()
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.25)) { settle = 1 }
            try? await Task.sleep(for: .milliseconds(180))
            withAnimation(.easeInOut(duration: 0.3)) { leave = 1 }
            return
        }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.82)) { settle = 1 }
        try? await Task.sleep(for: .milliseconds(430))
        withAnimation(.easeInOut(duration: 0.38)) { leave = 1 }
    }

    /// The icon zContainer is using, primary or alternate.
    private static var currentIconImage: UIImage? {
        let name = UIApplication.shared.alternateIconName ?? "ZCAppIcon"
        return UIImage(named: name) ?? UIImage(named: "ZCAppIcon")
    }

    /// The icon's average colour, sampled at a tiny size so
    /// the launch never waits on it.
    private static func sampledIconColor() -> Color? {
        guard let image = currentIconImage, let cgImage = image.cgImage else {
            return nil
        }
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) where pixels[index + 3] > 200 {
            red += Double(pixels[index])
            green += Double(pixels[index + 1])
            blue += Double(pixels[index + 2])
            count += 1
        }
        guard count > 0 else { return nil }
        return Color(
            red: red / count / 255,
            green: green / count / 255,
            blue: blue / count / 255
        )
    }
}
