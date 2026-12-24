//
//  HomePresentedScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The screen open over the Home Screen: zContainer's Settings, the
/// box, or an app's settings. Settings and the box normally run as
/// multitask windows — this same view mounted as an overlay in the
/// root view tree (2.0.0.105) — and this view is also what the
/// single-task cover fallback and an app's settings show. Settings
/// and SourceBox open/close with the iOS native-feel zoom
/// morph every app uses (2.0.0.112, Jonny: .111 Material
/// was too fast, no texture; tightened 2.0.0.113,
/// Jonny: .112 dragged): spring response 0.27/
/// damping 1.0 out of the entry icon, back at
/// 0.30/1.0. Opaque for the whole morph
/// (2.0.0.113): the .112 crossfade over 15-45% ran
/// over the still-visible entry icon, so a
/// semi-transparent screen sat over its own icon —
/// the double-layer ghost. Centered on the icon at
/// icon width, the opaque screen covers it from
/// the first frame. Preloaded built-ins
/// play the whole animation — the .107 trial could not be
/// felt because they showed instantly. An app's settings
/// stay direct.
struct HomePresentedScreenView: View {
    /// Which screen to show.
    let screen: HomePresentedScreen
    /// Whether this overlay is the one on stage (multitask mount).
    var isFront = true
    /// Animate in/out with the iOS zoom morph
    /// (2.0.0.112). Off for an app's settings cover.
    var animated = false
    /// Morph progress: 0 = over the entry icon, 1 = full screen.
    @State private var progress: Double = 0
    /// The entry icon's frame in window coordinates, captured
    /// when the screen comes to the front; empty falls back to
    /// a center scale-and-fade.
    @State private var anchor: CGRect = .zero

    private var openAnimation: Animation {
        .spring(response: 0.27, dampingFraction: 1.0)
    }
    private var closeAnimation: Animation {
        .spring(response: 0.30, dampingFraction: 1.0)
    }

    private func captureAnchor() {
        guard let uuid = screen.hostWindowUUID else { return }
        let live = MultitaskDockManager.liveIconFrame(forContainer: uuid)
        if !live.isEmpty {
            anchor = live
        } else {
            let recorded = MultitaskDockManager.iconFrame(forContainer: uuid)
            if !recorded.isEmpty { anchor = recorded }
        }
    }

    /// This screen's whole size, measured on iPad only and handed down as
    /// `presentedScreenSize`. It stays nil on iPhone.
    @State private var size: CGSize?

    var body: some View {
        GeometryReader { geo in
        Group {
            switch screen {
            case .settings:
                SettingsView()
            case .sourcebox:
                ZCSourceBoxScreen()
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Overlay mount double-counted the bottom safe
        // area (2.0.0.106): the screen's own Dock sat
        // ~34pt too high. Content ignores the bottom
        // inset; Dock h68/bottom24 stay as tuned.
        .ignoresSafeArea(.container, edges: .bottom)
        .background {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
            if !SharedModel.isPhone {
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGSize.self, of: { $0.size }, action: sizeChanged)
            }
        }
        .environment(\.presentedScreenSize, size)
        // A screen presented over the Home Screen doesn't keep the tint given
        // the window's root, so it's given again: Zeus's pink, switches too.
        .tint(AppAccent.color)
        .clipShape(RoundedRectangle(cornerRadius: morph(in: geo.frame(in: .global)).radius,
                                    style: .continuous))
        .scaleEffect(x: morph(in: geo.frame(in: .global)).scale.width,
                     y: morph(in: geo.frame(in: .global)).scale.height)
        .offset(morph(in: geo.frame(in: .global)).offset)
        .opacity(morph(in: geo.frame(in: .global)).opacity)
        .onAppear {
            guard animated else { progress = 1; return }
            if isFront {
                captureAnchor()
                // Next runloop so the morph's first frame
                // (over the icon, content faded out) is on
                // screen before it runs — a preloaded
                // built-in must still play the whole spring.
                DispatchQueue.main.async {
                    withAnimation(openAnimation) { progress = 1 }
                }
            }
        }
        .onChange(of: isFront) { _, front in
            guard animated else { progress = front ? 1 : 0; return }
            if front { captureAnchor() }
            withAnimation(front ? openAnimation : closeAnimation) {
                progress = front ? 1 : 0
            }
        }
        }
    }

    /// Scale/offset/radius/opacity for the morph at `progress`
    /// in a full-screen frame of `size`: the container starts
    /// exactly over the entry icon (uniform scale, clipped
    /// to the icon's corner radius so it morphs instead of
    /// stretching as a picture) and ends identity. Opaque
    /// whenever it is off the icon at all (2.0.0.113);
    /// only fully minimized (progress ~0) is it invisible,
    /// so the entry icon shows in its place. Uniform
    /// scale + clip crop, never non-uniform stretch.
    private func morph(in frame: CGRect)
        -> (scale: CGSize, offset: CGSize, radius: CGFloat, opacity: Double) {
        let size = frame.size
        let p = animated ? progress : 1
        let opacity = p > 0.02 ? 1.0 : 0.0
        guard !anchor.isEmpty, size.width > 1, size.height > 1 else {
            let s = 0.92 + 0.08 * p
            return (CGSize(width: s, height: s), .zero,
                    CGFloat(28 * (1 - p)), animated ? opacity : 1)
        }
        let sx = anchor.width / size.width + (1 - anchor.width / size.width) * p
        let sy = sx
        let dx = (anchor.midX - frame.midX) * (1 - p)
        let dy = (anchor.midY - frame.midY) * (1 - p)
        let radius = min(96, anchor.width * 0.22 / max(anchor.width / size.width, 0.01))
            * CGFloat(1 - p)
        return (CGSize(width: sx, height: sy),
                CGSize(width: dx, height: dy), radius, opacity)
    }

    private func sizeChanged(_ newSize: CGSize) {
        size = newSize
    }
}
