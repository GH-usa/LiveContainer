import SwiftUI
import UIKit

// Central tuning for the frosted-glass look. Values live in the LC app group.
enum LCGlass {
    static let enabledKey = "LCGlassEnabled"
    static let blurKey = "LCGlassBlurPercent"
    static let tintKey = "LCGlassTintPercent"
    static let borderKey = "LCGlassBorderPercent"

    static var store: UserDefaults { LCUtils.appGroupUserDefault }

    static var enabled: Bool {
        if store.object(forKey: enabledKey) == nil { return true }
        return store.bool(forKey: enabledKey)
    }
    static var blurPercent: Double {
        if store.object(forKey: blurKey) == nil { return 30 }
        return min(100, max(0, store.double(forKey: blurKey)))
    }
    static var tintPercent: Double {
        if store.object(forKey: tintKey) == nil { return 10 }
        return min(100, max(0, store.double(forKey: tintKey)))
    }
    static var borderPercent: Double {
        if store.object(forKey: borderKey) == nil { return 45 }
        return min(100, max(0, store.double(forKey: borderKey)))
    }

    static func blurStyle(_ percent: Double) -> UIBlurEffect.Style {
        if percent < 40 { return .systemUltraThinMaterialLight }
        if percent < 70 { return .systemThinMaterialLight }
        if percent < 90 { return .systemMaterialLight }
        return .systemThickMaterialLight
    }

    // 0 means "no glass at all"; the material is only added above zero.
    static var hasBlur: Bool { enabled && blurPercent > 0 }
    static var hasTint: Bool { enabled && tintPercent > 0 }
    static var hasBorder: Bool { enabled && borderPercent > 0 }

    static var tintColor: UIColor { UIColor.white.withAlphaComponent(tintPercent / 100.0) }
    static var tintSwiftUIColor: Color { Color.white.opacity(tintPercent / 100.0) }
    static var borderColor: UIColor { UIColor.white.withAlphaComponent(borderPercent / 100.0) }
    static var borderSwiftUIColor: Color { Color.white.opacity(borderPercent / 100.0) }

    static func refreshBars() {
        DispatchQueue.main.async {
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows {
                    window.rootViewController?.setNeedsStatusBarAppearanceUpdate()
                    refresh(view: window)
                }
            }
        }
    }

    private static func refresh(view: UIView) {
        if let bar = view as? UINavigationBar {
            let appearance = UINavigationBarAppearance()
            appearance.configureWithTransparentBackground()
            if enabled {
                if blurPercent > 0 { appearance.backgroundEffect = UIBlurEffect(style: blurStyle(blurPercent)) }
                if tintPercent > 0 { appearance.backgroundColor = tintColor }
                if borderPercent > 0 { appearance.shadowColor = borderColor }
            }
            bar.standardAppearance = appearance
            bar.scrollEdgeAppearance = appearance
            bar.compactAppearance = appearance
        }
        for sub in view.subviews { refresh(view: sub) }
    }
}

struct LCGlassVisualEffect: UIViewRepresentable {
    var percent: Double
    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: percent > 0 ? UIBlurEffect(style: LCGlass.blurStyle(percent)) : nil)
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIVisualEffectView, context: Context) {
        view.effect = percent > 0 ? UIBlurEffect(style: LCGlass.blurStyle(percent)) : nil
    }
}

struct LCGlassBackground: View {
    var cornerRadius: CGFloat = 18
    var showBorder: Bool = true
    var shape: LCGlassShape = .rounded

    @AppStorage("LCGlassEnabled", store: LCUtils.appGroupUserDefault) private var enabled = true
    @AppStorage("LCGlassBlurPercent", store: LCUtils.appGroupUserDefault) private var blur = 30.0
    @AppStorage("LCGlassTintPercent", store: LCUtils.appGroupUserDefault) private var tint = 10.0
    @AppStorage("LCGlassBorderPercent", store: LCUtils.appGroupUserDefault) private var border = 45.0

    @ViewBuilder var body: some View {
        if shape == .capsule {
            content.clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(border / 100.0), lineWidth: (enabled && showBorder && border > 0) ? 1 : 0))
        } else {
            content.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(border / 100.0), lineWidth: (enabled && showBorder && border > 0) ? 0.8 : 0))
        }
    }

    @ViewBuilder private var content: some View {
        ZStack {
            if enabled, blur > 0 { LCGlassVisualEffect(percent: blur) }
            if enabled, tint > 0 { Color.white.opacity(tint / 100.0) }
        }
    }
}

enum LCGlassShape { case rounded, capsule }

struct LCGlassRowBackground: View {
    @AppStorage("LCGlassEnabled", store: LCUtils.appGroupUserDefault) private var enabled = true
    @AppStorage("LCGlassBlurPercent", store: LCUtils.appGroupUserDefault) private var blur = 30.0
    @AppStorage("LCGlassTintPercent", store: LCUtils.appGroupUserDefault) private var tint = 10.0
    @AppStorage("LCGlassBorderPercent", store: LCUtils.appGroupUserDefault) private var border = 45.0

    private var material: Material {
        if blur < 40 { return .ultraThinMaterial }
        if blur < 70 { return .thinMaterial }
        return .regularMaterial
    }

    var body: some View {
        ZStack {
            if enabled, blur > 0 { Rectangle().fill(material) }
            if tint > 0 { Color.white.opacity(tint / 100.0) }
        }
        .overlay(alignment: .bottom) {
            if enabled && border > 0 {
                Rectangle().fill(Color.white.opacity(border / 100.0)).frame(height: 0.5)
            }
        }
    }
}
