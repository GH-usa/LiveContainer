//
//  HomeAnimationEffect.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// One of the Home Screen's particle animations, drawn over the wallpaper
/// and under the icons. The eight effects and their emitter parameters are
/// the ones LCHome carries on LiveContainer, ported there from Camlo
/// (GPL-3.0); zContainer is AGPL, so they live here as native code.
enum HomeAnimationEffect: String, CaseIterable, Identifiable {
    case meteorShower
    case sunbeamRays
    case auroraRibbon
    case sakura
    case snowfall
    case starlight
    case embers
    case fireflies
    /// Muse's own snowfall (2.0.0.115): round
    /// dots drifting and swaying, as on the
    /// Altare panel — not Camlo's shaped flakes.
    /// Its own raw value, so the two 雪花 picks
    /// persist apart.
    case museSnowfall

    /// Settings grouping (2.0.0.115, Jonny):
    /// the eight Camlo effects under "Camlo",
    /// Muse's own under "Muse".
    var category: String {
        self == .museSnowfall ? "Muse" : "Camlo"
    }

    var id: String { rawValue }

    /// The effect's name, in Settings > Animation.
    var titleKey: String {
        switch self {
        case .meteorShower: "zc.animation.meteor"
        case .sunbeamRays: "zc.animation.sunrays"
        case .auroraRibbon: "zc.animation.aurora"
        case .sakura: "zc.animation.sakura"
        case .snowfall: "zc.animation.snow"
        case .starlight: "zc.animation.starlight"
        case .embers: "zc.animation.ember"
        case .fireflies: "zc.animation.firefly"
        case .museSnowfall: "zc.animation.snow"
        }
    }

    var title: String { titleKey.loc }

    /// The symbol beside the effect's name in Settings.
    var symbol: String {
        switch self {
        case .meteorShower: "moon.stars.fill"
        case .sunbeamRays: "sun.max.fill"
        case .auroraRibbon: "wind"
        case .sakura: "camera.macro"
        case .snowfall: "snowflake"
        case .starlight: "sparkles"
        case .embers: "flame.fill"
        case .fireflies: "light.beacon.max.fill"
        case .museSnowfall: "circle.fill"
        }
    }

    /// The color of the effect's symbol in Settings.
    var accent: Color {
        switch self {
        case .meteorShower: Color(red: 0.56, green: 0.86, blue: 1.0)
        case .sunbeamRays: Color(red: 1.0, green: 0.84, blue: 0.46)
        case .auroraRibbon: Color(red: 0.45, green: 0.94, blue: 0.86)
        case .sakura: Color(red: 1.0, green: 0.62, blue: 0.76)
        case .snowfall: Color(red: 0.82, green: 0.93, blue: 1.0)
        case .starlight: Color(red: 0.76, green: 0.88, blue: 1.0)
        case .embers: Color(red: 1.0, green: 0.48, blue: 0.22)
        case .fireflies: Color(red: 0.82, green: 0.96, blue: 0.44)
        case .museSnowfall: Color(red: 0.92, green: 0.96, blue: 1.0)
        }
    }
}

/// One emitter cell's numbers, as Camlo writes them: the CAML canvas is
/// 390x844 and y-up, while layers are y-down, so positions mirror and the
/// y terms negate when a cell is built (see HomeAnimationLayers).
struct HomeAnimationCellSpec {
    var sprite: String
    var red: Float, green: Float, blue: Float, alpha: Float
    var birthRate: Float, lifetime: Float, velocity: Float, velocityRange: Float
    var emissionLongitude: Float, emissionRange: Float
    var scale: Float, scaleRange: Float, scaleSpeed: Float
    var alphaRange: Float, alphaSpeed: Float
    var spin: Float, spinRange: Float
    var xAcceleration: Float, yAcceleration: Float
    var redRange: Float, greenRange: Float, blueRange: Float
    var greenSpeed: Float, blueSpeed: Float
}

/// One emitter layer: where on the CAML canvas it emits from, how big the
/// emitting rectangle is, whether its particles add light, and its cells.
struct HomeAnimationLayerSpec {
    var positionX: Float, positionY: Float, width: Float, height: Float
    var additive: Bool
    var cells: [HomeAnimationCellSpec]
}

/// A veil: a large soft picture behind the particles, drifting and fading
/// on slow loops, as the sunbeams and the aurora have.
struct HomeAnimationVeilSpec {
    var sprite: String
    var width: Float, height: Float
    var positionX: Float, positionY: Float // CAML canvas, y-up
    var opacity: Float
    var z: CGFloat
    var animations: [HomeAnimationVeilAnimation]
}

/// One slow loop of a veil, between two values and back.
struct HomeAnimationVeilAnimation {
    var keyPath: String
    var from: Float, to: Float
    var duration: TimeInterval
    /// Whether the values are x positions on the CAML canvas, scaled to the
    /// screen when the layer is built.
    var scalesWithWidth = false
}

extension HomeAnimationEffect {
    /// The effect's emitter layers.
    var layers: [HomeAnimationLayerSpec] {
        switch self {
        case .meteorShower:
            [
                .init(positionX: 260, positionY: 760, width: 420, height: 260, additive: true, cells: [
                    .init(sprite: "meteor_streak", red: 1, green: 1, blue: 1, alpha: 0.96, birthRate: 1.6, lifetime: 2.2, velocity: 320, velocityRange: 90, emissionLongitude: -2.3562, emissionRange: 0.035, scale: 0.72, scaleRange: 0.28, scaleSpeed: -0.04, alphaRange: 0.18, alphaSpeed: -0.38, spin: 0, spinRange: 0, xAcceleration: -20, yAcceleration: -20, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
                .init(positionX: 195, positionY: 560, width: 390, height: 520, additive: true, cells: [
                    .init(sprite: "meteor_star", red: 0.86, green: 0.94, blue: 1, alpha: 0.90, birthRate: 4.5, lifetime: 4.2, velocity: 2, velocityRange: 2, emissionLongitude: 0, emissionRange: 6.283, scale: 0.34, scaleRange: 0.18, scaleSpeed: -0.02, alphaRange: 0.30, alphaSpeed: -0.22, spin: 0, spinRange: 0, xAcceleration: 0, yAcceleration: 0, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .sunbeamRays:
            [
                .init(positionX: 175, positionY: 520, width: 340, height: 560, additive: true, cells: [
                    .init(sprite: "sunbeam_mote", red: 1, green: 0.94, blue: 0.76, alpha: 0.88, birthRate: 5.5, lifetime: 6.5, velocity: 12, velocityRange: 6, emissionLongitude: -0.85, emissionRange: 0.70, scale: 0.42, scaleRange: 0.22, scaleSpeed: -0.01, alphaRange: 0.30, alphaSpeed: -0.12, spin: 0.15, spinRange: 0.25, xAcceleration: 2, yAcceleration: -2, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .auroraRibbon:
            [
                .init(positionX: 195, positionY: 480, width: 390, height: 560, additive: true, cells: [
                    .init(sprite: "aurora_flare", red: 0.82, green: 0.96, blue: 1, alpha: 0.88, birthRate: 4.8, lifetime: 5.0, velocity: 10, velocityRange: 5, emissionLongitude: 0.20, emissionRange: 3.14, scale: 0.38, scaleRange: 0.20, scaleSpeed: -0.015, alphaRange: 0.32, alphaSpeed: -0.16, spin: 0, spinRange: 0.08, xAcceleration: 0, yAcceleration: 0, redRange: 0.15, greenRange: 0.12, blueRange: 0.15, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .sakura:
            [
                .init(positionX: 230, positionY: 870, width: 440, height: 80, additive: false, cells: [
                    .init(sprite: "sakura_a", red: 1, green: 0.94, blue: 0.96, alpha: 0.94, birthRate: 5.2, lifetime: 9.5, velocity: 48, velocityRange: 18, emissionLongitude: -1.82, emissionRange: 0.45, scale: 0.34, scaleRange: 0.14, scaleSpeed: -0.01, alphaRange: 0.16, alphaSpeed: -0.04, spin: 0.90, spinRange: 1.40, xAcceleration: -8, yAcceleration: -10, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "sakura_b", red: 1, green: 0.90, blue: 0.94, alpha: 0.94, birthRate: 4.5, lifetime: 9.0, velocity: 56, velocityRange: 20, emissionLongitude: -1.75, emissionRange: 0.52, scale: 0.30, scaleRange: 0.12, scaleSpeed: -0.01, alphaRange: 0.18, alphaSpeed: -0.05, spin: 1.50, spinRange: 1.80, xAcceleration: -12, yAcceleration: -13, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "sakura_bokeh", red: 1, green: 0.88, blue: 0.93, alpha: 0.78, birthRate: 1.1, lifetime: 7.5, velocity: 72, velocityRange: 16, emissionLongitude: -1.80, emissionRange: 0.35, scale: 0.68, scaleRange: 0.22, scaleSpeed: -0.01, alphaRange: 0.20, alphaSpeed: -0.05, spin: 0.40, spinRange: 0.60, xAcceleration: -14, yAcceleration: -14, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .snowfall:
            [
                .init(positionX: 195, positionY: 870, width: 430, height: 70, additive: false, cells: [
                    .init(sprite: "snow_a", red: 0.96, green: 0.99, blue: 1, alpha: 0.94, birthRate: 6.5, lifetime: 10.5, velocity: 38, velocityRange: 14, emissionLongitude: -1.42, emissionRange: 0.38, scale: 0.36, scaleRange: 0.16, scaleSpeed: -0.01, alphaRange: 0.20, alphaSpeed: -0.04, spin: 0.45, spinRange: 0.70, xAcceleration: 6, yAcceleration: -6, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "snow_b", red: 0.92, green: 0.97, blue: 1, alpha: 0.90, birthRate: 7.5, lifetime: 11.5, velocity: 26, velocityRange: 10, emissionLongitude: -1.48, emissionRange: 0.45, scale: 0.24, scaleRange: 0.10, scaleSpeed: -0.01, alphaRange: 0.22, alphaSpeed: -0.04, spin: 0.30, spinRange: 0.50, xAcceleration: 4, yAcceleration: -4, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .starlight:
            [
                .init(positionX: 195, positionY: 460, width: 380, height: 760, additive: true, cells: [
                    .init(sprite: "star_cross", red: 0.90, green: 0.95, blue: 1, alpha: 0.92, birthRate: 5.5, lifetime: 4.6, velocity: 4, velocityRange: 3, emissionLongitude: 1.5708, emissionRange: 3.1416, scale: 0.44, scaleRange: 0.24, scaleSpeed: -0.02, alphaRange: 0.35, alphaSpeed: -0.18, spin: 0, spinRange: 0, xAcceleration: 0, yAcceleration: 0, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "star_octa", red: 1, green: 0.96, blue: 0.88, alpha: 0.90, birthRate: 4.5, lifetime: 5.2, velocity: 6, velocityRange: 4, emissionLongitude: 1.5708, emissionRange: 3.1416, scale: 0.32, scaleRange: 0.16, scaleSpeed: -0.015, alphaRange: 0.30, alphaSpeed: -0.15, spin: 0, spinRange: 0, xAcceleration: 0, yAcceleration: 0, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .embers:
            [
                .init(positionX: 195, positionY: -15, width: 400, height: 70, additive: true, cells: [
                    .init(sprite: "ember_streak", red: 1, green: 0.86, blue: 0.62, alpha: 0.96, birthRate: 9.0, lifetime: 4.6, velocity: 92, velocityRange: 34, emissionLongitude: 1.45, emissionRange: 0.14, scale: 0.38, scaleRange: 0.18, scaleSpeed: -0.01, alphaRange: 0.22, alphaSpeed: -0.18, spin: 0, spinRange: 0, xAcceleration: 10, yAcceleration: 22, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: -0.12, blueSpeed: -0.16),
                    .init(sprite: "ember_shard", red: 1, green: 0.62, blue: 0.24, alpha: 0.92, birthRate: 8.0, lifetime: 5.8, velocity: 58, velocityRange: 22, emissionLongitude: 1.48, emissionRange: 0.42, scale: 0.26, scaleRange: 0.12, scaleSpeed: -0.01, alphaRange: 0.25, alphaSpeed: -0.14, spin: 1.80, spinRange: 2.40, xAcceleration: 14, yAcceleration: 14, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: -0.09, blueSpeed: 0),
                ]),
            ]
        case .fireflies:
            [
                .init(positionX: 195, positionY: 360, width: 380, height: 680, additive: true, cells: [
                    .init(sprite: "firefly_wisp", red: 0.92, green: 1, blue: 0.56, alpha: 0.94, birthRate: 5.5, lifetime: 6.8, velocity: 18, velocityRange: 8, emissionLongitude: 1.25, emissionRange: 1.20, scale: 0.38, scaleRange: 0.16, scaleSpeed: -0.01, alphaRange: 0.30, alphaSpeed: -0.12, spin: 0.25, spinRange: 0.50, xAcceleration: 0, yAcceleration: 4, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "firefly_hex", red: 1, green: 0.90, blue: 0.52, alpha: 0.65, birthRate: 2.4, lifetime: 8.0, velocity: 10, velocityRange: 5, emissionLongitude: 1.57, emissionRange: 2.40, scale: 0.58, scaleRange: 0.24, scaleSpeed: -0.01, alphaRange: 0.25, alphaSpeed: -0.08, spin: 0.10, spinRange: 0.20, xAcceleration: 0, yAcceleration: 2, redRange: 0.04, greenRange: 0.04, blueRange: 0.04, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        case .museSnowfall:
            // Round dots falling with a sway
            // (2.0.0.115): two cells leaning
            // opposite ways, birth capped for
            // power, no spin — dots, not flakes.
            [
                .init(positionX: 195, positionY: 870, width: 430, height: 70, additive: false, cells: [
                    .init(sprite: "muse_dot", red: 1, green: 1, blue: 1, alpha: 0.95, birthRate: 5.0, lifetime: 11.0, velocity: 34, velocityRange: 12, emissionLongitude: -1.50, emissionRange: 0.30, scale: 0.30, scaleRange: 0.14, scaleSpeed: 0, alphaRange: 0.25, alphaSpeed: -0.03, spin: 0, spinRange: 0, xAcceleration: 7, yAcceleration: -5, redRange: 0, greenRange: 0, blueRange: 0, greenSpeed: 0, blueSpeed: 0),
                    .init(sprite: "muse_dot", red: 0.94, green: 0.97, blue: 1, alpha: 0.85, birthRate: 5.0, lifetime: 12.0, velocity: 24, velocityRange: 9, emissionLongitude: -1.62, emissionRange: 0.30, scale: 0.20, scaleRange: 0.09, scaleSpeed: 0, alphaRange: 0.25, alphaSpeed: -0.03, spin: 0, spinRange: 0, xAcceleration: -7, yAcceleration: -4, redRange: 0, greenRange: 0, blueRange: 0, greenSpeed: 0, blueSpeed: 0),
                ]),
            ]
        }
    }

    /// The effect's veils, behind its particles.
    var veils: [HomeAnimationVeilSpec] {
        switch self {
        case .sunbeamRays:
            [
                .init(sprite: "sunbeam_veil", width: 520, height: 960, positionX: 165, positionY: 480, opacity: 0.78, z: 2, animations: [
                    .init(keyPath: "opacity", from: 0.42, to: 0.85, duration: 5.6),
                    .init(keyPath: "position.x", from: 145, to: 195, duration: 7.8, scalesWithWidth: true),
                ]),
                .init(sprite: "sunbeam_veil", width: 480, height: 920, positionX: 235, positionY: 450, opacity: 0.55, z: 3, animations: [
                    .init(keyPath: "opacity", from: 0.25, to: 0.62, duration: 7.2),
                    .init(keyPath: "transform.rotation.z", from: 0.06, to: -0.05, duration: 9.4),
                ]),
            ]
        case .auroraRibbon:
            [
                .init(sprite: "aurora_silk", width: 560, height: 620, positionX: 195, positionY: 570, opacity: 0.80, z: 2, animations: [
                    .init(keyPath: "position.x", from: 145, to: 245, duration: 6.8, scalesWithWidth: true),
                    .init(keyPath: "transform.scale.x", from: 0.96, to: 1.14, duration: 5.4),
                    .init(keyPath: "opacity", from: 0.48, to: 0.86, duration: 4.9),
                ]),
                .init(sprite: "aurora_silk", width: 540, height: 560, positionX: 195, positionY: 390, opacity: 0.58, z: 3, animations: [
                    .init(keyPath: "position.x", from: 245, to: 145, duration: 8.4, scalesWithWidth: true),
                    .init(keyPath: "transform.rotation.z", from: 0.08, to: -0.08, duration: 9.2),
                    .init(keyPath: "opacity", from: 0.32, to: 0.68, duration: 6.3),
                ]),
            ]
        default:
            []
        }
    }
}
