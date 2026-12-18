//
//  HomeAndroidBadge.swift
//  LiveContainerSwiftUI
//
//  The mark an APK app wears on its Home Screen icon: a fold of
//  Android green across the bottom-right corner with the robot
//  in dark green inside it, clipped by the icon's own corner as
//  the JIT sash is. It scales with the icon, so folders and the
//  long-press preview wear it too.
//

import SwiftUI

struct HomeAndroidBadge: View {
    /// The icon's size, which the fold scales with.
    let iconSize: Double

    var body: some View {
        Canvas { context, size in
            let fold = size.width * (34.0 / 76.0)
            let w = size.width
            let h = size.height
            var triangle = Path()
            triangle.move(to: CGPoint(x: w - fold, y: h))
            triangle.addLine(to: CGPoint(x: w, y: h - fold))
            triangle.addLine(to: CGPoint(x: w, y: h))
            triangle.closeSubpath()
            context.fill(triangle, with: .color(Color(red: 0x3d / 255, green: 0xdc / 255, blue: 0x84 / 255)))

            // The robot, centered on the fold's incenter, drawn
            // from the Material "android" glyph (24-unit box).
            let glyph = fold * 0.52
            let center = CGPoint(x: w - fold / 3, y: h - fold / 3)
            let scale = glyph / 24
            guard let robot = APKVectorRenderer.parsePathData(
                "M6,18c0,0.55 0.45,1 1,1h1v3.5c0,0.83 0.67,1.5 1.5,1.5s1.5,-0.67 1.5,-1.5V19h2v3.5c0,0.83 0.67,1.5 1.5,1.5s1.5,-0.67 1.5,-1.5V19h1c0.55,0 1,-0.45 1,-1V8H6v10zM3.5,8C2.67,8 2,8.67 2,9.5v7c0,0.83 0.67,1.5 1.5,1.5S5,17.33 5,16.5v-7C5,8.67 4.33,8 3.5,8zm17,0c-0.83,0 -1.5,0.67 -1.5,1.5v7c0,0.83 0.67,1.5 1.5,1.5s1.5,-0.67 1.5,-1.5v-7c0,-0.83 -0.67,-1.5 -1.5,-1.5zm-4.97,-5.84l1.3,-1.3c0.2,-0.2 0.2,-0.51 0,-0.71 -0.2,-0.2 -0.51,-0.2 -0.71,0l-1.48,1.48C13.85,1.3 12.95,1 12,1c-0.96,0 -1.86,0.3 -2.65,0.63L7.87,0.15c-0.2,-0.2 -0.51,-0.2 -0.71,0 -0.2,0.2 -0.2,0.51 0,0.71l1.31,1.31C6.09,3.55 5,5.09 5,6.5h14c0,-1.41 -1.09,-2.95 -2.47,-4.34zM10,5H9V4h1v1zm5,0h-1V4h1v1z"
            ) else {
                return
            }
            var transform = CGAffineTransform(translationX: center.x - 12 * scale, y: center.y - 12 * scale)
                .scaledBy(x: scale, y: scale)
            guard let placed = robot.copy(using: &transform) else {
                return
            }
            context.fill(Path(placed), with: .color(Color(red: 0x0a / 255, green: 0x3d / 255, blue: 0x23 / 255)))
        }
        .frame(width: iconSize, height: iconSize)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
