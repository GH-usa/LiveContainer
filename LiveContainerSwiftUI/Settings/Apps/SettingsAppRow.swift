//
//  SettingsAppRow.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// An app's row in Settings > Apps: its icon and its name.
/// An Android app also carries a small green "Android"
/// capsule at the trailing side, before the chevron the
/// list adds (2.0.0.21) — display only; search still
/// matches the plain name.
struct SettingsAppRow: View {
    @ObservedObject var app: LCAppModel

    var body: some View {
        HStack {
            Label {
                Text(app.displayName)
            } icon: {
                SettingsAppIcon(app: app)
            }
            if app.uiIsAPKApp {
                Spacer()
                Text("Android")
                    .font(ZCFont.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.75))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(red: 0x3D / 255, green: 0xDC / 255, blue: 0x84 / 255), in: Capsule())
            }
        }
    }
}
