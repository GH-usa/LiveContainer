import SwiftUI
import UIKit

enum LCPopupFog {
    static let key = "LCPopupFogPercent"

    static var percent: Double {
        let stored = LCUtils.appGroupUserDefault.object(forKey: key) as? Double ?? 15
        return min(max(stored, 0), 80)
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

struct LCFogLayer: View {
    @AppStorage(LCPopupFog.key, store: LCUtils.appGroupUserDefault) private var fogPercent: Double = 15

    var body: some View {
        Color.white
            .opacity(min(max(fogPercent, 0), 80) / 100.0)
            .ignoresSafeArea()
    }
}
