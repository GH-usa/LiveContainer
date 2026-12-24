//
//  HomeAnimationView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UIKit

/// The particle animation over the Home Screen's wallpaper, under the
/// icons. It runs while the Home Screen is the screen showing: a screen
/// over it (Settings, an app's settings), another window in front (an app
/// in multitasking), or zContainer in the background all pause it.
struct HomeAnimationOverlay: View {
    @Environment(HomeAnimationStore.self) private var animation
    @Environment(HomeScreenModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// A guest window is on stage (2.0.0.114):
    /// the desktop's parallax state, handed in
    /// because the window layer isn't observable
    /// from here. The particles pause under a
    /// guest as the comment above always said —
    /// the check only ever covered host screens,
    /// so the emitter kept compositing under
    /// every full-screen guest and through its
    /// open morph.
    var guestOnStage = false

    var body: some View {
        if animation.isEnabled {
            HomeAnimationView(effect: animation.effect, isActive: isActive)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var isActive: Bool {
        scenePhase == .active && !guestOnStage && !model.isCoveredByScreen
            && model.presentedScreen == nil
            && model.searchPresence <= 0.9
            && !model.isFolderShown
    }
}

/// One effect running in a rectangle, for the Home Screen and for the
/// preview in Settings > Animation.
struct HomeAnimationView: UIViewRepresentable {
    let effect: HomeAnimationEffect
    var isActive: Bool

    func makeUIView(context: Context) -> HomeAnimationUIView {
        let view = HomeAnimationUIView()
        view.configure(effect: effect, isActive: isActive)
        return view
    }

    func updateUIView(_ view: HomeAnimationUIView, context: Context) {
        view.configure(effect: effect, isActive: isActive)
    }
}

/// The view holding an effect's layers. It rebuilds them when the effect
/// or its size changes, and pauses them while its window isn't the one in
/// front, on top of what SwiftUI asks.
final class HomeAnimationUIView: UIView {
    private var layers: [CALayer] = []
    private var effect: HomeAnimationEffect?
    private var builtSize = CGSize.zero
    private var isActive = false
    private var windowIsKey = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey(_:)),
            name: UIWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowResignedKey(_:)),
            name: UIWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(powerStateChanged),
            name: .NSProcessInfoPowerStateDidChange, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func configure(effect: HomeAnimationEffect, isActive: Bool) {
        self.isActive = isActive
        if effect != self.effect {
            self.effect = effect
            rebuild()
        }
        updateActivity()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if effect != nil, abs(bounds.width - builtSize.width) > 1 || abs(bounds.height - builtSize.height) > 1 {
            rebuild()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        windowIsKey = window?.isKeyWindow ?? false
        if window != nil, effect != nil, builtSize == .zero {
            rebuild()
        }
        updateActivity()
    }

    private func rebuild() {
        guard let effect, bounds.width > 10, bounds.height > 10 else {
            return
        }
        for layer in layers {
            layer.removeFromSuperlayer()
        }
        layers = HomeAnimationLayers.build(effect, in: bounds)
        for layer in layers {
            self.layer.addSublayer(layer)
        }
        builtSize = bounds.size
        updateActivity()
    }

    private func updateActivity() {
        HomeAnimationLayers.setActive(layers, isActive && windowIsKey && window != nil)
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        if notification.object as? UIWindow === window {
            windowIsKey = true
            updateActivity()
        }
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        if notification.object as? UIWindow === window {
            windowIsKey = false
            updateActivity()
        }
    }

    @objc private func powerStateChanged() {
        // Low Power Mode halves the particles, so the layers are remade.
        rebuild()
    }
}

/// The animation entry both desktop menus carry under Edit Wallpaper:
/// off, it opens the eight effects and picking one turns it on; on, it
/// turns off. Synced with Settings > Animation through the store.
struct DesktopAnimationMenuItem: View {
    @Environment(HomeAnimationStore.self) private var animation

    var body: some View {
        if animation.isEnabled {
            Button("zc.animation.disable".loc, systemImage: "sparkles") {
                animation.isEnabled = false
            }
        } else {
            Menu {
                ForEach(HomeAnimationEffect.allCases) { effect in
                    Button(effect.title) {
                        animation.effect = effect
                        animation.isEnabled = true
                    }
                }
            } label: {
                Label("zc.animation.enable".loc, systemImage: "sparkles")
            }
        }
    }
}
