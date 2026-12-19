//
//  TendiesRenderer.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support: rendering an imported package on
//  the Home Screen. Each bundle's CAML (already filtered to the
//  home presentation at load: home-state values baked in, lock
//  and sleep layers pruned) becomes a real CALayer tree scaled
//  to fill the screen. There is no state machine at render time:
//  the desktop always shows the home presentation, and covering
//  it only pauses emitters and frame sequences so a hidden
//  wallpaper costs nothing.
//
//  Coordinate handling: CAML is authored in Core Animation's
//  y-up space (root geometryFlipped=0), while a UIView's layer
//  tree renders y-down. The conversion is done arithmetically
//  at build time — every layer's position.y becomes
//  parentHeight - y (a geometryFlipped parent's children are
//  already y-down and pass through), z-rotations negate, and
//  no layer flips — so the composite is deterministic instead
//  of depending on how geometryFlipped composes through the
//  view hierarchy (2.0.0.9: the flip-based mapping left the
//  background and static layers off the desktop while the
//  emitters showed). Image layers get a contentsScale derived
//  from the image's pixel size over the layer's bounds, so a
//  full-canvas background image maps 1:1 onto its layer and
//  fills the screen under the animation layers.
//
//  Removal: delete the Tendies folder and revert the touch
//  points listed in the prototype report.
//

import SwiftUI
import UIKit

/// The tendies wallpaper on the Home Screen: the package's
/// home-presentation layer trees filling the screen, animated
/// (emitters, frames) only while `isActive` — the same
/// visibility signal the video wallpaper plays by.
struct TendiesWallpaperView: UIViewRepresentable {
    let package: TendiesPackage
    var isActive: Bool

    func makeUIView(context: Context) -> TendiesRenderView {
        let view = TendiesRenderView(package: package)
        view.setActive(isActive)
        return view
    }

    func updateUIView(_ view: TendiesRenderView, context: Context) {
        // SwiftUI reuses the representable across package
        // changes; without this the view kept rendering the
        // first package it was built with (preview and desktop
        // both stuck on the first import).
        if view.packageID != package.id {
            view.setPackage(package)
        }
        view.setActive(isActive)
    }
}

/// Hosts one package's layer trees. Layers are built once from
/// the home-filtered documents; activity only starts and stops
/// emitters and frame sequences.
final class TendiesRenderView: UIView {
    private(set) var package: TendiesPackage
    var packageID: String { package.id }
    private var bundleRenderers: [TendiesBundleRenderer] = []
    private var isActive = false
    /// The Locked→Unlock entry plays once per package build
    /// (first desktop appearance / wallpaper switch); returning
    /// from a guest resumes the Unlock presentation, as
    /// PosterBoard does after unlock.
    private var entryPlayed = false

    init(package: TendiesPackage) {
        self.package = package
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .black
        buildBundles()
    }

    private func buildBundles() {
        for (index, bundle) in package.bundles.enumerated() {
            let renderer = TendiesBundleRenderer(bundle: bundle, isBackground: index == 0, canvasSize: package.canvasSize)
            bundleRenderers.append(renderer)
            layer.addSublayer(renderer.rootLayer)
        }
    }

    /// Swaps the rendered package in place (selection changed):
    /// old trees leave, new ones build, and the entry replays
    /// for the new package.
    func setPackage(_ newPackage: TendiesPackage) {
        for renderer in bundleRenderers {
            renderer.rootLayer.removeFromSuperlayer()
        }
        bundleRenderers = []
        package = newPackage
        entryPlayed = false
        buildBundles()
        setNeedsLayout()
        if isActive {
            playEntryIfNeeded()
            for renderer in bundleRenderers {
                renderer.setEmittersRunning(true)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The poster fills the screen as PosterBoard fills it:
        // the authored canvas scaled to cover, centered.
        let canvas = package.canvasSize
        guard canvas.width > 0, canvas.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        let scale = max(bounds.width / canvas.width, bounds.height / canvas.height)
        for renderer in bundleRenderers {
            renderer.rootLayer.bounds = CGRect(origin: .zero, size: canvas)
            renderer.rootLayer.position = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            renderer.rootLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        }
    }

    /// Activity gates the animation clocks: covered, the whole
    /// tree's time freezes (speed 0 with the offset preserved),
    /// so a hidden wallpaper renders nothing and resumes
    /// without a frame jump. The first activation after a
    /// build plays the Locked→Unlock entry; later ones resume.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        if active {
            playEntryIfNeeded()
        }
        for renderer in bundleRenderers {
            renderer.setClockRunning(active)
            renderer.setEmittersRunning(active)
        }
    }

    private func playEntryIfNeeded() {
        guard !entryPlayed else { return }
        entryPlayed = true
        for renderer in bundleRenderers {
            renderer.playEntry()
        }
    }

    /// Applies the home (Unlock) presentation instantly, for
    /// poster rendering: no entry, no clocks.
    func applyHomePresentation() {
        for renderer in bundleRenderers {
            renderer.applyHomeState(animated: false)
            renderer.setClockRunning(false)
        }
    }
}

/// One bundle's layer tree.
final class TendiesBundleRenderer {
    let rootLayer: CALayer
    private let bundle: TendiesBundle
    private var emitterLayers: [CAEmitterLayer] = []
    private var frameLayer: CALayer?
    private var imageLayerCount = 0
    /// Built layers by CAML id, for state application.
    private var layersByID: [String: CALayer] = [:]
    /// Emitter birth rates the current state declares, so
    /// resuming restores the state's rate, not a hard-coded 1.
    private var stateBirthRates: [ObjectIdentifier: Float] = [:]
    private var clockRunning = true

    private static let homeStateNames = ["Unlock", "Home", "HomeScreen"]
    private static let lockedStateNames = ["Locked", "Lock", "LockScreen"]

    init(bundle: TendiesBundle, isBackground: Bool, canvasSize: CGSize) {
        self.bundle = bundle
        if bundle.isFrameSequence {
            let layer = CALayer()
            layer.contentsGravity = .resizeAspectFill
            rootLayer = layer
            frameLayer = layer
            startFrames()
        } else if let document = bundle.document {
            rootLayer = CALayer()
            rootLayer.masksToBounds = true
            // Native flip semantics, as PosterBoard composes:
            // the canvas root flips, so the document's y-up
            // space (positions, contents, emitter directions)
            // renders exactly as authored. Each layer's own
            // geometryFlipped is set from the document; no
            // arithmetic conversion anywhere (the arithmetic
            // version mirrored image contents).
            rootLayer.isGeometryFlipped = true
            if let built = build(document.root) {
                rootLayer.addSublayer(built)
            }
            attachLayerAnimations(document.root)
            if isBackground {
                verifyBackground(document: document, canvasSize: canvasSize)
            }
        } else {
            rootLayer = CALayer()
        }
        NSLog("tendies: bundle %@ built imageLayers=%ld emitters=%ld frames=%ld",
              bundle.directory.lastPathComponent, imageLayerCount, emitterLayers.count, bundle.frames.count)
    }

    /// The background bundle must contribute a full-canvas image
    /// layer under everything else; without one the desktop is
    /// black behind the animation layers. The home filter keeps
    /// the home-visible bottom image layer, so a miss here means
    /// the package's home presentation has no background image —
    /// log it loudly instead of failing silently.
    private func verifyBackground(document: TendiesDocument, canvasSize: CGSize) {
        func hasFullCanvasImage(_ layer: TendiesLayer) -> Bool {
            if layer.contentsSrc != nil,
               let bounds = TendiesCAMLValue.rect(layer.attributes["bounds"]),
               bounds.width >= canvasSize.width * 0.9, bounds.height >= canvasSize.height * 0.9 {
                return true
            }
            return layer.sublayers.contains(where: hasFullCanvasImage)
        }
        if !hasFullCanvasImage(document.root) {
            NSLog("tendies: WARNING background bundle %@ has no full-canvas home image layer; desktop background will be black",
                  bundle.directory.lastPathComponent)
        }
    }

    // MARK: Building

    /// Builds one layer as authored: position, anchor, and
    /// transform in the document's y-up space, geometryFlipped
    /// set natively. The flipped canvas root above the tree
    /// makes the composite match PosterBoard's.
    private func build(_ model: TendiesLayer) -> CALayer? {
        let layer: CALayer = model.isEmitter ? CAEmitterLayer() : CALayer()
        let attrs = model.attributes
        if let bounds = TendiesCAMLValue.rect(attrs["bounds"]) {
            layer.bounds = bounds
        }
        if let position = TendiesCAMLValue.point(attrs["position"]) {
            layer.position = position
        }
        if let anchor = TendiesCAMLValue.point(attrs["anchorPoint"]) {
            layer.anchorPoint = anchor
        }
        if let opacity = TendiesCAMLValue.number(attrs["opacity"]) {
            layer.opacity = Float(opacity)
        }
        if let z = TendiesCAMLValue.number(attrs["zPosition"]) {
            layer.zPosition = z
        }
        if let corner = TendiesCAMLValue.number(attrs["cornerRadius"]) {
            layer.cornerRadius = corner
        }
        if let masks = TendiesCAMLValue.bool(attrs["masksToBounds"]) {
            layer.masksToBounds = masks
        }
        if let hidden = TendiesCAMLValue.bool(attrs["hidden"]) {
            layer.isHidden = hidden
        }
        layer.isGeometryFlipped = TendiesCAMLValue.bool(attrs["geometryFlipped"]) ?? false
        layer.transform = TendiesCAMLValue.transform(attributes: attrs, flipY: false) { NSLog("%@", $0) }
        if let scaleX = TendiesCAMLValue.number(attrs["transform.scale.x"]) {
            layer.setValue(scaleX, forKeyPath: "transform.scale.x")
        }
        if let scaleY = TendiesCAMLValue.number(attrs["transform.scale.y"]) {
            layer.setValue(scaleY, forKeyPath: "transform.scale.y")
        }
        if let id = model.id {
            layersByID[id] = layer
        }
        if let src = model.contentsSrc {
            if let image = image(named: src), let cgImage = image.cgImage {
                layer.contents = cgImage
                // Scale from pixels, not the file's nominal
                // scale: a 1170px-wide background on a 390pt
                // layer is @3x content. With the nominal scale
                // (1 for a suffix-less JPEG) Core Animation
                // treats the image as 1170pt wide and the
                // gravity math crops it to a sliver.
                if layer.bounds.width > 0 {
                    layer.contentsScale = CGFloat(cgImage.width) / layer.bounds.width
                } else {
                    layer.contentsScale = image.scale
                }
                layer.contentsGravity = TendiesCAMLValue.contentsGravity(attrs["contentsGravity"]) ?? .resizeAspectFill
                if let rect = TendiesCAMLValue.rect(attrs["contentsRect"]) {
                    layer.contentsRect = rect
                }
                imageLayerCount += 1
                NSLog("tendies: image layer %@ src=%@ pixels=%ldx%ld bounds=%.0fx%.0f contentsScale=%.2f gravity=%@",
                      model.id ?? "(no id)", src, cgImage.width, cgImage.height,
                      layer.bounds.width, layer.bounds.height, layer.contentsScale,
                      layer.contentsGravity.rawValue)
            } else {
                NSLog("tendies: WARNING image layer %@ src=%@ failed to load", model.id ?? "(no id)", src)
            }
        }
        if let color = model.colorValue {
            layer.backgroundColor = UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha).cgColor
        }
        if let background = attrs["backgroundColor"] {
            let parts = background.split(separator: " ").compactMap { Double($0) }
            if parts.count >= 3 {
                layer.backgroundColor = UIColor(red: parts[0], green: parts[1], blue: parts[2], alpha: parts.count > 3 ? parts[3] : 1).cgColor
            }
        }
        if let emitter = layer as? CAEmitterLayer {
            configure(emitter, model: model)
            emitterLayers.append(emitter)
        }
        for child in model.sublayers {
            if let built = build(child) {
                layer.addSublayer(built)
            }
        }
        return layer
    }

    private func configure(_ emitter: CAEmitterLayer, model: TendiesLayer) {
        let attrs = model.attributes
        if let position = TendiesCAMLValue.point(attrs["emitterPosition"]) {
            emitter.emitterPosition = position
        }
        if let size = TendiesCAMLValue.size(attrs["emitterSize"]) {
            emitter.emitterSize = size
        }
        switch attrs["emitterShape"] {
        case "rectangle": emitter.emitterShape = .rectangle
        case "line": emitter.emitterShape = .line
        case "circle": emitter.emitterShape = .circle
        case "point": emitter.emitterShape = .point
        default: break
        }
        switch attrs["emitterMode"] {
        case "volume": emitter.emitterMode = .volume
        case "surface": emitter.emitterMode = .surface
        case "outline": emitter.emitterMode = .outline
        case "points": emitter.emitterMode = .points
        default: break
        }
        switch attrs["renderMode"] {
        case "additive": emitter.renderMode = .additive
        case "oldestFirst": emitter.renderMode = .oldestFirst
        case "oldestLast": emitter.renderMode = .oldestLast
        case "backToFront": emitter.renderMode = .backToFront
        default: break
        }
        if let rate = TendiesCAMLValue.number(attrs["birthRate"]) {
            emitter.birthRate = Float(rate)
        }
        emitter.emitterCells = model.emitterCells.map { cellModel in
            let cell = CAEmitterCell()
            let cellAttrs = cellModel.attributes
            if let src = cellModel.contentsSrc, let image = image(named: src) {
                cell.contents = image.cgImage
            }
            if let color = cellModel.colorValue {
                cell.color = UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha).cgColor
            }
            if let scale = TendiesCAMLValue.number(cellAttrs["contentsScale"]) {
                cell.contentsScale = scale
            }
            cell.birthRate = Float(TendiesCAMLValue.number(cellAttrs["birthRate"]) ?? 1)
            cell.lifetime = Float(TendiesCAMLValue.number(cellAttrs["lifetime"]) ?? 1)
            cell.velocity = TendiesCAMLValue.number(cellAttrs["velocity"]) ?? 0
            cell.velocityRange = TendiesCAMLValue.number(cellAttrs["velocityRange"]) ?? 0
            cell.emissionLongitude = TendiesCAMLValue.number(cellAttrs["emissionLongitude"]) ?? 0
            cell.emissionLatitude = TendiesCAMLValue.number(cellAttrs["emissionLatitude"]) ?? 0
            cell.emissionRange = TendiesCAMLValue.number(cellAttrs["emissionRange"]) ?? 0
            cell.scale = TendiesCAMLValue.number(cellAttrs["scale"]) ?? 1
            cell.scaleRange = TendiesCAMLValue.number(cellAttrs["scaleRange"]) ?? 0
            cell.scaleSpeed = TendiesCAMLValue.number(cellAttrs["scaleSpeed"]) ?? 0
            cell.spin = TendiesCAMLValue.number(cellAttrs["spin"]) ?? 0
            cell.spinRange = TendiesCAMLValue.number(cellAttrs["spinRange"]) ?? 0
            cell.alphaRange = Float(TendiesCAMLValue.number(cellAttrs["alphaRange"]) ?? 0)
            cell.alphaSpeed = Float(TendiesCAMLValue.number(cellAttrs["alphaSpeed"]) ?? 0)
            cell.redRange = Float(TendiesCAMLValue.number(cellAttrs["redRange"]) ?? 0)
            cell.greenRange = Float(TendiesCAMLValue.number(cellAttrs["greenRange"]) ?? 0)
            cell.blueRange = Float(TendiesCAMLValue.number(cellAttrs["blueRange"]) ?? 0)
            cell.redSpeed = Float(TendiesCAMLValue.number(cellAttrs["redSpeed"]) ?? 0)
            cell.greenSpeed = Float(TendiesCAMLValue.number(cellAttrs["greenSpeed"]) ?? 0)
            cell.blueSpeed = Float(TendiesCAMLValue.number(cellAttrs["blueSpeed"]) ?? 0)
            cell.xAcceleration = TendiesCAMLValue.number(cellAttrs["xAcceleration"]) ?? 0
            cell.yAcceleration = TendiesCAMLValue.number(cellAttrs["yAcceleration"]) ?? 0
            return cell
        }
    }

    private func image(named src: String) -> UIImage? {
        let url = bundle.directory.appending(path: src)
        if let image = UIImage(contentsOfFile: url.path(percentEncoded: false)) {
            return image
        }
        // Fallbacks, so one path quirk can't blank every image
        // layer: raw data, then the assets folder by file name.
        if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
            return image
        }
        let fileName = (src as NSString).lastPathComponent
        let assets = bundle.directory.appending(path: "assets")
        if let files = try? FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil),
           let match = files.first(where: { $0.lastPathComponent == fileName }),
           let image = UIImage(contentsOfFile: match.path(percentEncoded: false)) {
            NSLog("tendies: image %@ loaded via assets fallback", src)
            return image
        }
        NSLog("tendies: WARNING image %@ not loadable at %@ (exists=%d)",
              src, url.path(percentEncoded: false),
              FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? 1 : 0)
        return nil
    }

    // MARK: State machine

    private var homeState: String? {
        bundle.document.flatMap { document in Self.homeStateNames.first { document.states[$0] != nil } }
    }

    private var lockedState: String? {
        bundle.document.flatMap { document in Self.lockedStateNames.first { document.states[$0] != nil } }
    }

    /// The desktop entry: Locked values land instantly, then
    /// the Locked→Unlock springs run to the home values — the
    /// frame sequence PosterBoard shows on unlock. Bundles
    /// without a Locked state go straight home.
    func playEntry() {
        guard bundle.document != nil, let home = homeState else { return }
        if let locked = lockedState, locked != home {
            applyState(locked, animatedFrom: nil)
            applyState(home, animatedFrom: locked)
        } else {
            applyState(home, animatedFrom: nil)
        }
    }

    /// The home presentation with no entry (poster renders and
    /// bundles that declare no Locked state).
    func applyHomeState(animated: Bool) {
        guard let home = homeState else { return }
        applyState(home, animatedFrom: animated ? lockedState : nil)
    }

    /// Sets every property `state` declares. With
    /// `animatedFrom`, each property animates with the
    /// transition's declared spring (or a default spring)
    /// from its current presentation value; the model value
    /// lands on the target either way. Sleep is never applied
    /// on the desktop.
    private func applyState(_ state: String, animatedFrom: String?) {
        guard let document = bundle.document, let values = document.states[state] else { return }
        var animatedCount = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for value in values {
            guard let layer = layersByID[value.targetID] else { continue }
            guard let target = targetValue(for: value, on: layer) else { continue }
            let keyPaths = caKeyPaths(for: value.keyPath)
            let current = keyPaths.first.map { layer.presentation()?.value(forKeyPath: $0) ?? layer.value(forKeyPath: $0) }
            setModelValue(target, for: value, on: layer)
            if let animatedFrom {
                let spec = document.animation(from: animatedFrom, to: state, targetID: value.targetID, key: value.keyPath)
                for keyPath in keyPaths {
                    let animation = makeAnimation(spec: spec, keyPath: keyPath, from: current, to: layer.value(forKeyPath: keyPath))
                    layer.add(animation, forKey: "tendies-state-\(keyPath)")
                }
                animatedCount += 1
            }
        }
        CATransaction.commit()
        NSLog("tendies: bundle %@ state %@ applied (animated=%ld from=%@)",
              bundle.directory.lastPathComponent, state, animatedCount, animatedFrom ?? "none")
    }

    /// The CA keyPaths a state keyPath animates. Scale-xy
    /// drives both axes; everything else maps 1:1.
    private func caKeyPaths(for keyPath: String) -> [String] {
        switch keyPath {
        case "transform.scale.xy", "transform.scale":
            return ["transform.scale.x", "transform.scale.y"]
        case "contents", "hidden", "bounds", "contentsRect", "backgroundColor":
            return [] // Applied instantly; no meaningful spring.
        default:
            return [keyPath]
        }
    }

    /// The model value a state value declares, converted for
    /// its keyPath. Nil skips the property (fail-closed).
    private func targetValue(for value: TendiesStateValue, on layer: CALayer) -> Any? {
        switch value.keyPath {
        case "opacity":
            return value.number.map { Float($0) }
        case "position.x", "position.y", "zPosition", "cornerRadius", "birthRate",
             "transform.scale.xy", "transform.scale", "transform.scale.x", "transform.scale.y",
             "transform.rotation.x", "transform.rotation.y", "transform.rotation.z":
            return value.number
        case "position":
            return TendiesCAMLValue.point(value.rawValue).map { NSValue(cgPoint: $0) }
        case "bounds", "contentsRect":
            return TendiesCAMLValue.rect(value.rawValue).map { NSValue(cgRect: $0) }
        case "hidden":
            return value.number.map { $0 != 0 }
        case "contents":
            guard let src = value.contentsSrc, let image = image(named: src) else { return nil }
            return image.cgImage
        case "backgroundColor":
            guard let raw = value.rawValue else { return nil }
            let parts = raw.split(separator: " ").compactMap { Double($0) }
            guard parts.count >= 3 else { return nil }
            return UIColor(red: parts[0], green: parts[1], blue: parts[2], alpha: parts.count > 3 ? parts[3] : 1).cgColor
        default:
            NSLog("tendies: state keyPath %@ unsupported, skipped", value.keyPath)
            return nil
        }
    }

    private func setModelValue(_ target: Any, for value: TendiesStateValue, on layer: CALayer) {
        switch value.keyPath {
        case "transform.scale.xy", "transform.scale":
            layer.setValue(target, forKeyPath: "transform.scale.x")
            layer.setValue(target, forKeyPath: "transform.scale.y")
        case "contents":
            layer.contents = target
        case "hidden":
            layer.isHidden = (target as? Bool) ?? false
        case "birthRate":
            if let emitter = layer as? CAEmitterLayer, let rate = target as? Double {
                stateBirthRates[ObjectIdentifier(emitter)] = Float(rate)
                emitter.birthRate = clockRunning ? Float(rate) : 0
            }
        default:
            layer.setValue(target, forKeyPath: value.keyPath)
        }
    }

    private func makeAnimation(spec: TendiesAnimationSpec?, keyPath: String, from: Any?, to: Any?) -> CAAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.fromValue = from
        spring.toValue = to
        if let spec, spec.isSpring {
            spring.damping = spec.damping ?? 10
            spring.mass = spec.mass ?? 1
            spring.stiffness = spec.stiffness ?? 100
            spring.initialVelocity = spec.velocity ?? 0
            spring.duration = spec.duration ?? spring.settlingDuration
            if let fillMode = spec.fillMode {
                spring.fillMode = CAMediaTimingFillMode(rawValue: fillMode)
            }
        } else if let spec, let duration = spec.duration {
            let basic = CABasicAnimation(keyPath: keyPath)
            basic.fromValue = from
            basic.toValue = to
            basic.duration = duration
            basic.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            return basic
        } else {
            // PosterBoard's default state spring feel.
            spring.damping = 12
            spring.mass = 1
            spring.stiffness = 90
            spring.duration = spring.settlingDuration
        }
        return spring
    }

    // MARK: Layer animations

    /// Attaches the document's layer-level animations (looping
    /// keyframes PosterBoard runs continuously). Begin times
    /// align to the tree clock, which the activity gate
    /// freezes as one.
    private func attachLayerAnimations(_ model: TendiesLayer) {
        if let layer = model.id.flatMap({ layersByID[$0] }) {
            for animation in model.animations {
                if let built = buildAnimation(animation) {
                    layer.add(built, forKey: "tendies-layer-\(animation.keyPath)-\(animation.type)")
                }
            }
        }
        for child in model.sublayers {
            attachLayerAnimations(child)
        }
    }

    private func buildAnimation(_ model: TendiesLayerAnimation) -> CAAnimation? {
        guard !model.keyPath.isEmpty else { return nil }
        let keyPath = model.keyPath == "transform.scale.xy" ? "transform.scale" : model.keyPath
        func convert(_ raw: String?) -> Any? {
            guard let raw else { return nil }
            switch model.keyPath {
            case "contents":
                return image(named: raw)?.cgImage
            case "position":
                return TendiesCAMLValue.point(raw).map { NSValue(cgPoint: $0) }
            case "bounds", "contentsRect":
                return TendiesCAMLValue.rect(raw).map { NSValue(cgRect: $0) }
            default:
                return Double(raw)
            }
        }
        let animation: CAPropertyAnimation
        if model.type == "CAKeyframeAnimation" || !model.values.isEmpty {
            let keyframe = CAKeyframeAnimation(keyPath: keyPath)
            keyframe.values = model.values.compactMap(convert)
            guard keyframe.values?.count ?? 0 >= 2 else { return nil }
            if model.keyTimes.count == keyframe.values?.count {
                keyframe.keyTimes = model.keyTimes.map { NSNumber(value: $0) }
            }
            switch model.calculationMode {
            case "discrete": keyframe.calculationMode = .discrete
            case "paced": keyframe.calculationMode = .paced
            case "cubic": keyframe.calculationMode = .cubic
            case "cubicPaced": keyframe.calculationMode = .cubicPaced
            default: keyframe.calculationMode = model.keyPath == "contents" ? .discrete : .linear
            }
            animation = keyframe
        } else if model.type == "CASpringAnimation" {
            let spring = CASpringAnimation(keyPath: keyPath)
            spring.fromValue = convert(model.fromValue)
            spring.toValue = convert(model.toValue)
            spring.damping = model.damping ?? 10
            spring.mass = model.mass ?? 1
            spring.stiffness = model.stiffness ?? 100
            spring.initialVelocity = model.velocity ?? 0
            spring.duration = model.duration ?? spring.settlingDuration
            animation = spring
        } else {
            let basic = CABasicAnimation(keyPath: keyPath)
            basic.fromValue = convert(model.fromValue)
            basic.toValue = convert(model.toValue)
            basic.byValue = convert(model.byValue)
            animation = basic
        }
        if model.type != "CASpringAnimation" {
            animation.duration = model.duration ?? 1
        }
        animation.beginTime = model.beginTime ?? 0
        animation.repeatCount = Float(model.repeatCount ?? (bundle.loopsTimeline ? .infinity : 1))
        animation.autoreverses = model.autoreverses
        if let fillMode = model.fillMode {
            animation.fillMode = CAMediaTimingFillMode(rawValue: fillMode)
            animation.isRemovedOnCompletion = fillMode == "removed"
        }
        return animation
    }

    // MARK: Clock + emitters

    /// Freezes or resumes the whole tree's time. Freezing
    /// preserves the offset, so entry springs and loops resume
    /// mid-flight instead of jumping.
    func setClockRunning(_ running: Bool) {
        guard running != clockRunning else { return }
        clockRunning = running
        if running {
            let pausedTime = rootLayer.timeOffset
            rootLayer.speed = 1
            rootLayer.timeOffset = 0
            rootLayer.beginTime = 0
            let timeSincePause = rootLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            rootLayer.beginTime = timeSincePause
        } else {
            let pausedTime = rootLayer.convertTime(CACurrentMediaTime(), from: nil)
            rootLayer.speed = 0
            rootLayer.timeOffset = pausedTime
        }
    }

    /// Emitters emit only while the desktop shows; resuming
    /// restores the current state's birth rate.
    func setEmittersRunning(_ running: Bool) {
        for emitter in emitterLayers {
            emitter.birthRate = running ? (stateBirthRates[ObjectIdentifier(emitter)] ?? emitter.birthRate) : 0
        }
    }

    // MARK: Frame sequences

    private func startFrames() {
        guard let frameLayer, !bundle.frames.isEmpty else { return }
        var images = bundle.frames.compactMap { UIImage(contentsOfFile: $0.path(percentEncoded: false))?.cgImage }
        guard images.count >= 8 else { return }
        // Frame sequences swap full-canvas textures; past
        // 30fps the extra swaps cost GPU time a wallpaper
        // never shows (2.0.0.21 power audit). Subsample to
        // 30fps, keeping the declared duration so the
        // motion's timing is unchanged.
        var keyTimes: [Double]? = bundle.frameKeyTimes.count == images.count ? bundle.frameKeyTimes : nil
        let declaredDuration = bundle.frameDuration ?? Double(images.count) / bundle.framesPerSecond
        let effectiveFPS = declaredDuration > 0 ? Double(images.count) / declaredDuration : bundle.framesPerSecond
        if effectiveFPS > 30 {
            let stride = Int((effectiveFPS / 30).rounded(.up))
            var sampledImages: [CGImage] = []
            var sampledKeyTimes: [Double] = []
            for index in images.indices where index % stride == 0 {
                sampledImages.append(images[index])
                if let keyTimes {
                    sampledKeyTimes.append(keyTimes[index])
                }
            }
            if sampledImages.count >= 8 {
                images = sampledImages
                keyTimes = keyTimes == nil ? nil : sampledKeyTimes
            }
        }
        frameLayer.contents = images.first
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = images
        // Declared timing wins: a CAML contents animation's
        // duration/keyTimes, else the bundle's frame rate.
        animation.duration = declaredDuration
        if let keyTimes {
            animation.keyTimes = keyTimes.map { NSNumber(value: $0) }
        }
        animation.calculationMode = .discrete
        if bundle.loopsTimeline {
            animation.repeatCount = .infinity
        } else {
            animation.repeatCount = 1
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
        }
        frameLayer.add(animation, forKey: "tendies-frames")
        NSLog("tendies: frame sequence %ld frames duration=%.2f fps=%.1f loops=%d",
              images.count, animation.duration, bundle.framesPerSecond, bundle.loopsTimeline ? 1 : 0)
    }
}

extension TendiesRenderer {
    /// Renders the package's home presentation to a still, for
    /// the poster jobs (preview, blur, brightness). Nil when
    /// nothing renders.
    static func posterImage(for package: TendiesPackage) -> UIImage? {
        let view = TendiesRenderView(package: package)
        view.frame = CGRect(origin: .zero, size: package.canvasSize)
        // The poster is the settled home frame: Unlock applied
        // instantly, clocks frozen — and rendered at 2x, not
        // 3x; it feeds a 300pt preview, blur, and thumbnails,
        // and the 3x render was the import-time stall.
        view.applyHomePresentation()
        view.layoutIfNeeded()
        CATransaction.flush()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: package.canvasSize, format: format)
        let image = renderer.image { _ in
            view.layer.render(in: UIGraphicsGetCurrentContext()!)
        }
        NSLog("tendies: poster rendered for %@ (%ld bundles)", package.displayName, package.bundles.count)
        return image
    }
}

/// Namespace for the renderer's shared entry points.
enum TendiesRenderer {}
