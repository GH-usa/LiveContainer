//
//  HomeAppBadge.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The red count badge a guest app wears on its Home Screen icon,
/// drawn to iOS's own badge measurements (26.4pt tall, 16.3pt
/// semibold numerals, #FF383D) and straddling the icon's top-right
/// corner by the same overhang iOS uses. Counts over 99 read 99+,
/// as iOS caps them.
struct HomeAppBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(ZCFont.system(size: 16.3, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 6.8)
                .frame(minWidth: 26.4, minHeight: 26.4)
                .background(Capsule().fill(Color(red: 1.0, green: 56.0 / 255.0, blue: 61.0 / 255.0)))
                .offset(x: 11.3, y: -11.6)
                .accessibilityLabel("有 \(count) 个更新")
        }
    }
}
