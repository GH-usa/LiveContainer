//
//  HomePresentedScreenView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The screen open over the Home Screen: zContainer's Settings or
/// an app's settings. Settings normally runs as a multitask
/// window — this same view mounted as an overlay in the
/// root view tree (2.0.0.105) — and this view is also what the
/// single-task cover fallback and an app's settings show. Settings
/// opens/closes with the iOS native-feel zoom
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
/// the first frame. An app's settings stay direct.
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
    /// Which morph a settle timer belongs to
    /// (2.0.0.114): a spring only approaches 1, so
    /// without a settle step the screen rests at a
    /// hair under full scale — text a touch soft,
    /// the bottom edge a few points short — for as
    /// long as it stays up. Each morph takes the
    /// next generation; its timer lands progress
    /// exactly on 1 (or 0) once the spring has
    /// visually arrived, and a newer morph's timer
    /// supersedes it.
    @State private var morphGeneration = 0
    /// The entry icon's frame in window coordinates, captured
    /// when the screen comes to the front; empty falls back to
    /// a center scale-and-fade.
    @State private var anchor: CGRect = .zero
    /// Landing in the quick bar: a circle, not
    /// the desktop icon's square (2.0.0.118).
    @State private var anchorIsDock = false

    private var openAnimation: Animation {
        .spring(response: 0.42, dampingFraction: 0.86)
    }
    private var closeAnimation: Animation {
        .spring(response: 0.48, dampingFraction: 0.88)
    }

    private func captureAnchor() {
        guard let uuid = screen.hostWindowUUID else { return }
        // Switched to from the quick bar, or
        // minimized into it (2.0.0.116): the
        // quick-bar icon is the morph's source and
        // landing place. It used to always take
        // the desktop icon, so Settings grew out
        // of — and shrank back to — an icon
        // underneath the bar it was tapped in.
        anchorIsDock = MultitaskDockManager.anchorIsDock(forContainer: uuid)
        if anchorIsDock {
            let dock = MultitaskDockManager.shared
                .dockIconFrame(forContainer: uuid)
            if !dock.isEmpty {
                anchor = dock
                return
            }
            anchorIsDock = false
        }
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
        // The morph, worked out once per body pass
        // (2.0.0.114) — it was computed four times,
        // global frame and all, on every frame of
        // the spring.
        let morph = morph(in: geo.frame(in: .global))
        Group {
            switch screen {
            case .settings:
                SettingsView()
            case .appSettings(let app):
                HomeAppSettingsScreen(app: app)
            }
        }
        // Exactly the reader's size, which the
        // ignoresSafeArea below makes the whole
        // screen (2.0.0.114, Jonny's screenshots:
        // the box's Dock and Settings' search bar
        // both lost their bottom edge, wallpaper
        // showing under them). The overlay used to
        // sit in the safe area while its content
        // ignored the bottom inset, so the content
        // ran 34pt past the layout bounds and the
        // morph's clipShape — always applied, even
        // at rest — cut that strip off. Full-screen
        // frame, true safe insets inside, as a
        // guest window and the cover both give the
        // screen: nothing double-counted, nothing
        // clipped.
        .frame(width: geo.size.width, height: geo.size.height)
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
        // The visible rect morphs its aspect too
        // (2.0.0.116): clipped to a height that
        // interpolates square-at-the-icon to
        // full-screen, centered, so all four
        // edges converge on the icon together.
        // Uniform scale alone landed a tall
        // rectangle on the square icon and only
        // the left/right edges read as shrinking.
        .mask(alignment: .center) {
            RoundedRectangle(cornerRadius: morph.radius,
                             style: .continuous)
                .frame(width: geo.size.width,
                       height: morph.clipHeight)
        }
        .scaleEffect(x: morph.scale.width, y: morph.scale.height)
        .offset(morph.offset)
        .opacity(morph.opacity)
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
                    settleMorph(to: 1, after: .milliseconds(700))
                }
            }
        }
        .onChange(of: isFront) { _, front in
            guard animated else { progress = front ? 1 : 0; return }
            // Re-capture on the way out too
            // (2.0.0.116): minimizing re-anchors
            // to the quick bar before this runs,
            // so the shrink lands where the
            // window actually went, not where it
            // was opened from.
            captureAnchor()
            withAnimation(front ? openAnimation : closeAnimation) {
                progress = front ? 1 : 0
            }
            settleMorph(to: front ? 1 : 0,
                        after: .milliseconds(front ? 700 : 800))
        }
        }
        // The whole screen, not the safe area
        // (2.0.0.114): see the frame note above.
        // Container only — the keyboard's safe area
        // still pushes Settings' search field up
        // as it always has. In
        // the cover this changes nothing — a
        // full-screen cover already is the screen.
        .ignoresSafeArea(.container)
    }

    /// Lands progress exactly on its target once
    /// the spring has visually arrived
    /// (2.0.0.114), so no residual scale, offset
    /// or corner radius rests on the screen: at
    /// 450ms the 0.27/1.0 spring is within a
    /// ten-thousandth of 1, and the snap is
    /// invisible. A morph that superseded this
    /// one stands the timer down.
    private func settleMorph(to target: Double, after delay: Duration) {
        morphGeneration += 1
        let generation = morphGeneration
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard morphGeneration == generation,
                  isFront == (target == 1) else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { progress = target }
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
        -> (scale: CGSize, offset: CGSize, radius: CGFloat,
            opacity: Double, clipHeight: CGFloat) {
        let size = frame.size
        // Instant (switcher-driven) changes land
        // where they were sent (2.0.0.116): this
        // used to force p = 1 whenever the morph
        // was off, so an instant minimize left
        // Settings full-screen over the desktop
        // until the instant flag cleared ~200ms
        // later — the settings flash on the
        // card deck's way home.
        let p = animated ? progress : (isFront ? 1 : 0)
        // Icon crossfade (2.0.0.115): first 12%
        // in, last stretch out, opaque between —
        // native timing, no black flash, no hard
        // landing hide.
        let opacity = p <= 0 ? 0.0 : min(1.0, p / 0.12)
        guard !anchor.isEmpty, size.width > 1, size.height > 1 else {
            let s = 0.92 + 0.08 * p
            return (CGSize(width: s, height: s), .zero,
                    CGFloat(28 * (1 - p)),
                    animated ? opacity : (isFront ? 1 : 0),
                    size.height)
        }
        // Landing is the icon graphic exactly
        // (2.0.0.117): 1.6x pre-expand left the
        // square bigger than and offset from
        // the icon it faded onto.
        let startScale = anchor.width / size.width
        let sx = startScale + (1 - startScale) * p
        let sy = sx
        // Pixel-rounded landing (2.0.0.117).
        let px = 1.0 / 3.0
        let dx = ((anchor.midX - frame.midX) * (1 - p) / px).rounded() * px
        let dy = ((anchor.midY - frame.midY) * (1 - p) / px).rounded() * px
        // Radius morphs with width: clamp(0.26 x
        // current window width, 13, 55) screen
        // points in unscaled space (2.0.0.115).
        let screenRadius = min(55, max(13, 0.26 * size.width * sx))
        // Quick-bar landing is a true circle:
        // half the unscaled width at p = 0.
        let radius = anchorIsDock
            ? size.width / 2 * CGFloat(1 - p)
            : screenRadius / max(sx, 0.01) * CGFloat(1 - p)
        // Visible height in unscaled space
        // (2.0.0.116): square at the icon
        // (width, since the scale is uniform),
        // full height at rest, interpolated on
        // the same spring progress as the scale
        // so the frame's four edges move as one
        // rect into the icon — linear衔接， no
        // tall rectangle landing on a square.
        let clipHeight = size.width
            + (size.height - size.width) * CGFloat(p)
        return (CGSize(width: sx, height: sy),
                CGSize(width: dx, height: dy), radius, opacity,
                clipHeight)
    }

    private func sizeChanged(_ newSize: CGSize) {
        size = newSize
    }
}
