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
        view.setActive(isActive)
    }
}

/// Hosts one package's layer trees. Layers are built once from
/// the home-filtered documents; activity only starts and stops
/// emitters and frame sequences.
final class TendiesRenderView: UIView {
    private let package: TendiesPackage
    private var bundleRenderers: [TendiesBundleRenderer] = []
    private var isActive = false

    init(package: TendiesPackage) {
        self.package = package
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .black
        for (index, bundle) in package.bundles.enumerated() {
            let renderer = TendiesBundleRenderer(bundle: bundle, isBackground: index == 0, canvasSize: package.canvasSize)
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

    /// Emitters and frame sequences run only while the desktop
    /// shows. The home presentation itself never changes: there
    /// is no Sleep or Locked rendering to switch to.
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        for renderer in bundleRenderers {
            renderer.setEmittersRunning(active)
            renderer.setFramesRunning(active)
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
            // No flipping anywhere: build() converts authored
            // y-up positions into the view's y-down space, so
            // every layer — background image, static art,
            // emitters — composites in document order exactly
            // where the package put it.
            if let built = build(document.root, parentHeight: canvasSize.height, parentFlipped: false) {
                rootLayer.addSublayer(built)
            }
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

    /// Builds one layer in y-down space. `parentHeight` is the
    /// parent layer's bounds height, for converting the
    /// authored y-up position; `parentFlipped` says the parent
    /// declared geometryFlipped, making its children's authored
    /// positions already y-down. This layer's own flip is baked
    /// into its children's conversion, never set on the layer.
    private func build(_ model: TendiesLayer, parentHeight: CGFloat, parentFlipped: Bool) -> CALayer? {
        let layer: CALayer = model.isEmitter ? CAEmitterLayer() : CALayer()
        let attrs = model.attributes
        if let bounds = TendiesCAMLValue.rect(attrs["bounds"]) {
            layer.bounds = bounds
        }
        if let position = TendiesCAMLValue.point(attrs["position"]) {
            layer.position = parentFlipped || parentHeight <= 0
                ? position
                : CGPoint(x: position.x, y: parentHeight - position.y)
        }
        if let anchor = TendiesCAMLValue.point(attrs["anchorPoint"]) {
            layer.anchorPoint = parentFlipped ? anchor : CGPoint(x: anchor.x, y: 1 - anchor.y)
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
        let flipped = TendiesCAMLValue.bool(attrs["geometryFlipped"]) ?? false
        layer.transform = TendiesCAMLValue.transform(attributes: attrs, flipY: !parentFlipped) { NSLog("%@", $0) }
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
            configure(emitter, model: model, flipped: flipped)
            emitterLayers.append(emitter)
        }
        for child in model.sublayers {
            if let built = build(child, parentHeight: layer.bounds.height, parentFlipped: flipped) {
                layer.addSublayer(built)
            }
        }
        return layer
    }

    private func configure(_ emitter: CAEmitterLayer, model: TendiesLayer, flipped: Bool) {
        let attrs = model.attributes
        if let position = TendiesCAMLValue.point(attrs["emitterPosition"]) {
            // Emitter space follows the layer's own authored
            // space: y-up unless the layer declared flipped.
            emitter.emitterPosition = flipped || emitter.bounds.height <= 0
                ? position
                : CGPoint(x: position.x, y: emitter.bounds.height - position.y)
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
            // Emission angles mirror with the y conversion: a
            // y-up-authored upward drift stays upward on screen.
            let longitude = TendiesCAMLValue.number(cellAttrs["emissionLongitude"]) ?? 0
            cell.emissionLongitude = flipped ? longitude : -longitude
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
            let yAcceleration = TendiesCAMLValue.number(cellAttrs["yAcceleration"]) ?? 0
            cell.yAcceleration = flipped ? yAcceleration : -yAcceleration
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

    /// Emitters run only while the desktop shows. Stopping sets
    /// the layer's speed to zero after birthRate reaches zero,
    /// so live particles finish instead of vanishing, and a
    /// covered desktop renders nothing.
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
    /// Renders the package's home presentation to a still, for
    /// the poster jobs (preview, blur, brightness). Nil when
    /// nothing renders.
    static func posterImage(for package: TendiesPackage) -> UIImage? {
        let view = TendiesRenderView(package: package)
        view.frame = CGRect(origin: .zero, size: package.canvasSize)
        view.setActive(true)
        view.layoutIfNeeded()
        CATransaction.flush()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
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
