//
//  HomeInstallingIcon.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// The icon that holds a new app's place while it downloads and installs, as
/// iOS shows one: the app's real icon, dimmed under the progress pie, named
/// for the app once the IPA names it (2.0.0.49). Only while the IPA is
/// still downloading — nothing local names the app yet — does the dimmed
/// placeholder tile stand in, named "Loading…" then and "Installing…"
/// while it is unpacked and signed. Tapping it, or pressing and holding,
/// stops the install, as on iOS.
struct HomeInstallingIcon: View {
    /// Where things go on this screen, for the icon's size.
    let metrics: HomeMetrics
    /// The download, while there is one.
    @ObservedObject var download: DownloadHelper

    @Environment(AppLaunchCoordinator.self) private var coordinator

    var body: some View {
        VStack(spacing: HomeDesign.labelSpacing) {
            icon
                .frame(width: metrics.iconSize, height: metrics.iconSize)
                .overlay {
                    HomeProgressPie(progress: progress, cornerRadius: metrics.iconCornerRadius)
                }
            HomeIconLabel(title: title)
        }
        .frame(width: metrics.cellWidth, height: metrics.cellHeight, alignment: .top)
        .contentShape(.rect)
        .onTapGesture {
            cancel()
        }
        .onLongPressGesture {
            cancel()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
        .accessibilityAction(named: Text("lc.common.cancel".loc)) {
            cancel()
        }
    }

    /// The app's real icon once the install knows
    /// it, masked to the desktop's shape and dimmed
    /// under the pie as iOS dims an installing icon;
    /// the placeholder tile only until then.
    @ViewBuilder
    private var icon: some View {
        if let installingIcon = coordinator.installingIcon {
            Image(uiImage: homeMaskedIcon(installingIcon))
                .resizable()
                .interpolation(.high)
                .overlay {
                    RoundedRectangle(cornerRadius: metrics.iconCornerRadius)
                        .fill(.black.opacity(0.28))
                }
        } else {
            RoundedRectangle(cornerRadius: metrics.iconCornerRadius)
                .fill(HomeDesign.iconPlaceholder)
        }
    }

    private var progress: Double {
        download.isDownloading ? Double(download.downloadProgress) : Double(coordinator.installProgress)
    }

    private var title: String {
        if let name = coordinator.installingName, !name.isEmpty {
            return name
        }
        return download.isDownloading ? "lc.common.loading".loc : "zc.home.installing".loc
    }

    private func cancel() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        coordinator.cancelInstall()
    }
}
