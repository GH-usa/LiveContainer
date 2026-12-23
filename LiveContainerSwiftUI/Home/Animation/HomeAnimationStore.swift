//
//  HomeAnimationStore.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Which particle animation the Home Screen shows over its wallpaper, and
/// whether it shows one at all, as chosen in Settings > Animation. It
/// starts off, so the Home Screen is unchanged until it's turned on.
@MainActor
@Observable
final class HomeAnimationStore {
    /// Whether the animation shows on the Home Screen.
    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
        }
    }

    /// The effect that shows, and that Settings previews.
    var effect: HomeAnimationEffect {
        didSet {
            UserDefaults.standard.set(effect.rawValue, forKey: Self.effectKey)
        }
    }

    private static let enabledKey = "ZCAnimationEnabled"
    private static let effectKey = "ZCAnimationEffect"

    init() {
        // 2.0.0.93 stored the switch and choice under other keys and
        // shorter effect names; carry that choice over once.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil,
           let wasEnabled = defaults.object(forKey: "desktopAnimation.enabled") as? Bool {
            defaults.set(wasEnabled, forKey: Self.enabledKey)
        }
        if defaults.string(forKey: Self.effectKey) == nil,
           let wasEffect = defaults.string(forKey: "desktopAnimation.effect") {
            let migrated: HomeAnimationEffect? = switch wasEffect {
            case "meteor": .meteorShower
            case "sunrays": .sunbeamRays
            case "aurora": .auroraRibbon
            case "sakura": .sakura
            case "snow": .snowfall
            case "starlight": .starlight
            case "ember": .embers
            case "firefly": .fireflies
            default: nil
            }
            if let migrated {
                defaults.set(migrated.rawValue, forKey: Self.effectKey)
            }
        }
        isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        effect = defaults.string(forKey: Self.effectKey)
            .flatMap(HomeAnimationEffect.init(rawValue:)) ?? .meteorShower
    }
}
