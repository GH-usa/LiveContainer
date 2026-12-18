//
//  TendiesRenderer.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support (prototype): rendering an imported
//  package on the Home Screen. Each bundle's CAML becomes a real
//  CALayer tree scaled to fill the screen; PosterBoard's states map
//  to the desktop's: Unlock when the desktop appears, Sleep when a
//  guest covers it or zContainer backgrounds, Locked as the steady
//  state in between (the desktop presentation only — lock-screen
//  configuration in the package is ignored). State changes animate
//  with the spring or timed animation the package declares for that
//  property, or a short ease when it declares none. Emitter layers
//  (the samples' shooting stars) run only while the desktop shows;
//  Sleep stops them after its transition, so a covered wallpaper
//  costs nothing.
//
//  Removal: delete the Tendies folder and revert the touch points
//  listed in the prototype report.
//

import SwiftUI
import UIKit

/// The tendies wallpaper on the Home Screen: the package's layer
/// trees filling the screen, animated between Unlock and Sleep as
/// `isActive` changes (the same visibility signal the video
/// wallpaper plays by).
struct TendiesWallpaperView: UIViewRepresentable {
    let package: TendiesPackage
    var isActive: Bool

    func makeUIView(context: Context) -> TendiesRenderView {
        let view = TendiesRenderView(package: package)
        view.setActive(isActive, animated: false)
        return view
    }

    func updateUIView(_ view: TendiesRenderView, context: Context) {
        view.setActive(isActive, animated: true)
    }
}

/// Hosts one package's layer trees. Layers are built once; state
/// changes only animate property values on them.
final class TendiesRenderView: UIView {
    private let package: TendiesPackage
    private var bundleRenderers: [TendiesBundleRenderer] = []
    private var currentState: String?
    private var isActive = false

    init(package: TendiesPackage) {
        self.package = package
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .black
        for bundle in package.bundles {
            let renderer = TendiesBundleRenderer(bundle: bundle)
            bundleRenderers.append(renderer)
            layer.addSublayer(renderer.rootLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The poster fills the screen as PosterBoard fills it: the
        // authored canvas scaled to cover, centered.
        let canvas = package.canvasSize
        guard canvas.width > 0, canvas.height > 0, bounds.width > 0 else { return }
        let scale = max(bounds.width / canvas.width, bounds.height / canvas.height)
        for renderer in bundleRenderers {
            renderer.rootLayer.bounds = CGRect(origin: .zero, size: canvas)
            renderer.rootLayer.position = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            renderer.rootLayer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        }
    }

    /// Unlock when the desktop shows, Sleep when it doesn't. The
    /// first call applies Unlock without animation so the wallpaper
    /// is simply there, as a photo is.
    func setActive(_ active: Bool, animated: Bool) {
        guard active != isActive || currentState == nil else { return }
        isActive = active
        let target = active ? "Unlock" : "Sleep"
        for renderer in bundleRenderers {
            renderer.apply(state: target, from: currentState, animated: animated)
            renderer.setEmittersRunning(active)
            renderer.setFramesRunning(active)
        }
        currentState = target
    }
}

/// One bundle's layer tree and its state machinery.
final class TendiesBundleRenderer {
    let rootLayer: CALayer
    private let bundle: TendiesBundle
    private var layersByID: [String: CALayer] = [:]
    private var emitterLayers: [CAEmitterLayer] = []
    private var frameLayer: CALayer?

    init(bundle: TendiesBundle) {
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
            if let built = build(document.root) {
                rootLayer.addSublayer(built)
            }
        } else {
            rootLayer = CALayer()
        }
    }

    // MARK: Building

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
        if let flipped = TendiesCAMLValue.bool(attrs["geometryFlipped"]) {
            layer.isGeometryFlipped = flipped
        }
        layer.transform = TendiesCAMLValue.transform(attributes: attrs) { NSLog("%@", $0) }
        if let src = model.contentsSrc, let image = image(named: src) {
            layer.contents = image.cgImage
            layer.contentsScale = image.scale
            layer.contentsGravity = .resizeAspectFill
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
        if let id = model.id {
            layersByID[id] = layer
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
        return UIImage(contentsOfFile: url.path(percentEncoded: false))
    }

    // MARK: States

    /// Applies a state's property targets, animated with each
    /// property's declared transition animation when `animated`.
    /// A state the document doesn't declare (a package with only
    /// Unlock, say) leaves the layers as they are.
    func apply(state: String, from previous: String?, animated: Bool) {
        guard let document = bundle.document, let values = document.states[state] else {
            return
        }
        for value in values {
            guard let layer = layersByID[value.targetID] else {
                NSLog("tendies: state \(state) targets unknown layer \(value.targetID)")
                continue
            }
            apply(value, to: layer, spec: animated
                ? document.animation(from: previous ?? "*", to: state, targetID: value.targetID, key: value.keyPath)
                : nil, animated: animated)
        }
    }

    private func apply(_ value: TendiesStateValue, to layer: CALayer, spec: TendiesAnimationSpec?, animated: Bool) {
        if value.keyPath == "contents", let src = value.contentsSrc {
            if let image = image(named: src) {
                layer.contents = image.cgImage
            }
            return
        }
        guard let number = value.number else { return }
        let keyPath = value.keyPath == "transform.scale.xy" ? "transform.scale" : value.keyPath
        guard isSupportedKeyPath(keyPath, on: layer) else {
            NSLog("tendies: unsupported state keyPath \(value.keyPath), skipped")
            return
        }
        let from = currentValue(of: keyPath, on: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setValue(number, forKeyPath: keyPath, on: layer)
        CATransaction.commit()
        guard animated, let from else { return }
        let animation: CABasicAnimation
        if let spec, spec.isSpring {
            let spring = CASpringAnimation(keyPath: keyPath)
            spring.damping = spec.damping ?? 10
            spring.mass = spec.mass ?? 1
            spring.stiffness = spec.stiffness ?? 100
            spring.initialVelocity = spec.velocity ?? 0
            spring.duration = spec.duration ?? spring.settlingDuration
            animation = spring
        } else {
            animation = CABasicAnimation(keyPath: keyPath)
            animation.duration = spec?.duration ?? 0.5
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        }
        animation.fromValue = from
        animation.toValue = number
        if let fillMode = spec?.fillMode {
            animation.fillMode = CAMediaTimingFillMode(rawValue: fillMode)
        }
        layer.add(animation, forKey: "tendies-\(keyPath)")
    }

    /// Reads a supported keyPath's current value without KVC's
    /// exception risk on paths CALayer doesn't decompose.
    private func currentValue(of keyPath: String, on layer: CALayer) -> Double? {
        switch keyPath {
        case "opacity": return Double(layer.opacity)
        case "position.x": return layer.position.x
        case "position.y": return layer.position.y
        case "cornerRadius": return layer.cornerRadius
        case "transform.scale": return Double(layer.transform.m11)
        case "birthRate": return (layer as? CAEmitterLayer).map { Double($0.birthRate) }
        default: return nil
        }
    }

    /// Writes a supported keyPath directly. transform.scale composes
    /// into the layer's transform as a uniform scale, matching how
    /// the samples pair it with their base transform.
    private func setValue(_ number: Double, forKeyPath keyPath: String, on layer: CALayer) {
        switch keyPath {
        case "opacity": layer.opacity = Float(number)
        case "position.x": layer.position.x = number
        case "position.y": layer.position.y = number
        case "cornerRadius": layer.cornerRadius = number
        case "transform.scale":
            let current = Double(layer.transform.m11)
            if current != 0 {
                layer.transform = CATransform3DScale(layer.transform, number / current, number / current, 1)
            }
        case "birthRate": (layer as? CAEmitterLayer)?.birthRate = Float(number)
        default: break
        }
    }

    private func isSupportedKeyPath(_ keyPath: String, on layer: CALayer) -> Bool {
        switch keyPath {
        case "opacity", "position.x", "position.y", "transform.scale", "cornerRadius":
            return true
        case "birthRate":
            return layer is CAEmitterLayer
        default:
            return false
        }
    }

    /// Emitters run only while the desktop shows. Stopping sets the
    /// layer's speed to zero after birthRate reaches zero, so live
    /// particles finish instead of vanishing, and a covered desktop
    /// renders nothing.
    func setEmittersRunning(_ running: Bool) {
        for emitter in emitterLayers {
            if running {
                emitter.speed = 1
                emitter.birthRate = 1
            } else {
                emitter.birthRate = 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak emitter] in
                    guard let emitter, emitter.birthRate == 0 else { return }
                    emitter.speed = 0
                }
            }
        }
    }

    // MARK: Frame sequences

    private func startFrames() {
        guard let frameLayer, !bundle.frames.isEmpty else { return }
        let images = bundle.frames.compactMap { UIImage(contentsOfFile: $0.path(percentEncoded: false))?.cgImage }
        guard images.count >= 8 else { return }
        frameLayer.contents = images.first
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = images
        animation.duration = Double(images.count) / bundle.framesPerSecond
        animation.repeatCount = .infinity
        animation.calculationMode = .discrete
        frameLayer.add(animation, forKey: "tendies-frames")
    }

    func setFramesRunning(_ running: Bool) {
        frameLayer?.speed = running ? 1 : 0
    }
}

extension TendiesRenderer {
    /// Renders the package's Unlock state to a still, for the poster
    /// jobs (preview, blur, brightness). Nil when nothing renders.
    static func posterImage(for package: TendiesPackage) -> UIImage? {
        let view = TendiesRenderView(package: package)
        view.frame = CGRect(origin: .zero, size: package.canvasSize)
        view.setActive(true, animated: false)
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: package.canvasSize, format: format)
        return renderer.image { _ in
            view.layer.render(in: UIGraphicsGetCurrentContext()!)
        }
    }
}

/// Namespace for the renderer's shared entry points.
enum TendiesRenderer {}
