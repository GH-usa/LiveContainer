import SwiftUI
import UIKit

enum LCPopupFog {
    static let key = "LCPopupFogPercent"

    static var percent: Double {
        let stored = LCUtils.appGroupUserDefault.object(forKey: key) as? Double ?? 15
        return min(max(stored, 0), 60)
    }

    static var alpha: CGFloat {
        CGFloat(percent / 100.0)
    }

    static var color: Color {
        Color.white.opacity(percent / 100.0)
    }

    static var white: UIColor {
        UIColor.white.withAlphaComponent(alpha)
    }
}
