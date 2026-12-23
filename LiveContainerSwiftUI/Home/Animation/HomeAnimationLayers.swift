//
//  HomeAnimationLayers.swift
//  LiveContainerSwiftUI
//

import QuartzCore
import UIKit

/// Builds an effect's layers for a screen: its veils and its emitters,
/// scaled from Camlo's 390x844 canvas to the screen, so the motion stays
/// in proportion on any phone or window. The canvas is y-up and layers are
/// y-down, so positions mirror and the y terms negate.
@MainActor
enum HomeAnimationLayers {
    /// The layers of `effect` for `bounds`, veils first. In Low Power Mode
    /// the emitters make half as many particles.
    static func build(_ effect: HomeAnimationEffect, in bounds: CGRect) -> [CALayer] {
        let width = bounds.width, height = bounds.height
        guard width > 10, height > 10 else {
            return []
        }
        let sx = width / 390, sy = height / 844
        var layers: [CALayer] = []

        for veil in effect.veils {
            layers.append(makeVeil(veil, sx: sx, sy: sy, height: height))
        }

        let birthScale: Float = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.5 : 1
        for (index, spec) in effect.layers.enumerated() {
            let emitter = CAEmitterLayer()
            emitter.frame = bounds
            emitter.emitterShape = .rectangle
            emitter.emitterMode = .volume
            emitter.renderMode = spec.additive ? .additive : .unordered
            emitter.emitterPosition = CGPoint(x: CGFloat(spec.positionX) * sx, y: height - CGFloat(spec.positionY) * sy)
            emitter.emitterSize = CGSize(width: CGFloat(spec.width) * sx, height: CGFloat(spec.height) * sy)
            emitter.birthRate = 1
            emitter.zPosition = 5 + CGFloat(index)
            emitter.emitterCells = spec.cells.map { makeCell($0, sx: sx, sy: sy, birthScale: birthScale) }
            layers.append(emitter)
        }
        return layers
    }

    /// Starts or pauses layers where they are: pausing stops new particles
    /// and freezes the veils' loops, and starting picks the loops up where
    /// they left off.
    static func setActive(_ layers: [CALayer], _ active: Bool) {
        for layer in layers {
            if let emitter = layer as? CAEmitterLayer {
                emitter.birthRate = active ? 1 : 0
            }
            if active {
                if layer.speed == 0 {
                    let paused = layer.timeOffset
                    layer.speed = 1
                    layer.timeOffset = 0
                    layer.beginTime = 0
                    layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - paused
                }
            } else if layer.speed != 0 {
                let now = layer.convertTime(CACurrentMediaTime(), from: nil)
                layer.speed = 0
                layer.timeOffset = now
            }
        }
    }

    private static func makeCell(_ spec: HomeAnimationCellSpec, sx: CGFloat, sy: CGFloat, birthScale: Float) -> CAEmitterCell {
        let cell = CAEmitterCell()
        cell.contents = HomeAnimationSprites.image(named: spec.sprite)
        cell.contentsScale = 2
        cell.color = CGColor(red: CGFloat(spec.red), green: CGFloat(spec.green), blue: CGFloat(spec.blue), alpha: CGFloat(spec.alpha))
        cell.birthRate = spec.birthRate * birthScale
        cell.lifetime = spec.lifetime
        cell.velocity = CGFloat(spec.velocity) * sy
        cell.velocityRange = CGFloat(spec.velocityRange) * sy
        cell.emissionLongitude = -CGFloat(spec.emissionLongitude)
        cell.emissionRange = CGFloat(spec.emissionRange)
        cell.scale = CGFloat(spec.scale) * sx
        cell.scaleRange = CGFloat(spec.scaleRange) * sx
        cell.scaleSpeed = CGFloat(spec.scaleSpeed) * sx
        cell.alphaRange = spec.alphaRange
        cell.alphaSpeed = spec.alphaSpeed
        cell.spin = -CGFloat(spec.spin)
        cell.spinRange = CGFloat(spec.spinRange)
        cell.xAcceleration = CGFloat(spec.xAcceleration) * sx
        cell.yAcceleration = -CGFloat(spec.yAcceleration) * sy
        cell.redRange = spec.redRange
        cell.greenRange = spec.greenRange
        cell.blueRange = spec.blueRange
        cell.redSpeed = 0
        cell.greenSpeed = spec.greenSpeed
        cell.blueSpeed = spec.blueSpeed
        return cell
    }

    private static func makeVeil(_ spec: HomeAnimationVeilSpec, sx: CGFloat, sy: CGFloat, height: CGFloat) -> CALayer {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: CGFloat(spec.width) * sx, height: CGFloat(spec.height) * sy)
        layer.position = CGPoint(x: CGFloat(spec.positionX) * sx, y: height - CGFloat(spec.positionY) * sy)
        layer.zPosition = spec.z
        layer.opacity = spec.opacity
        layer.contents = HomeAnimationSprites.image(named: spec.sprite)
        // The veils add light to the wallpaper rather than covering it.
        layer.compositingFilter = "plusL"
        layer.allowsEdgeAntialiasing = true
        for (index, animation) in spec.animations.enumerated() {
            let loop = CAKeyframeAnimation(keyPath: animation.keyPath)
            let scale = animation.scalesWithWidth ? sx : 1
            loop.values = [NSNumber(value: Float(CGFloat(animation.from) * scale)), NSNumber(value: Float(CGFloat(animation.to) * scale))]
            loop.keyTimes = [0, 1]
            loop.duration = animation.duration
            loop.autoreverses = true
            loop.repeatCount = .greatestFiniteMagnitude
            loop.isRemovedOnCompletion = false
            loop.fillMode = .both
            loop.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            loop.beginTime = CACurrentMediaTime()
            layer.add(loop, forKey: "veil\(index)")
        }
        return layer
    }
}
