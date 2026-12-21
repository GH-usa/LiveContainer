//
//  OnboardingFeatureRow.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// One thing zContainer does, on the welcome screen: a squircle icon beside
/// a title and a line about it.
struct OnboardingFeatureRow: View {
    let feature: OnboardingFeature

    var body: some View {
        HStack(spacing: OnboardingDesign.rowSpacing) {
            OnboardingIcon(systemImage: feature.systemImage)

            VStack(alignment: .leading, spacing: OnboardingDesign.rowTextSpacing) {
                Text(feature.title)
                    .font(ZCFont.style(.headline))

                Text(feature.message)
                    .font(ZCFont.style(.subheadline))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
