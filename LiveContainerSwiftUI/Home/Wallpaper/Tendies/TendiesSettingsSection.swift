//
//  TendiesSettingsSection.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support (prototype): the Settings > Wallpaper
//  section for tendies packages — an import row below the wallpaper
//  choices, and the imported packages under it. Tapping one makes
//  it the wallpaper; swiping deletes it (and falls back to the halo
//  when it was the current one).
//
//  Removal: delete the Tendies folder and revert the touch points
//  listed in the prototype report.
//

import SwiftUI
import UniformTypeIdentifiers

struct TendiesSettingsSection: View {
    @Environment(WallpaperStore.self) private var wallpaper
    @State private var isImporting = false
    @State private var packages: [TendiesPackage] = []
    @State private var failure: String?
    @State private var isShowingFailure = false

    var body: some View {
        Section {
            Button("导入 tendies") {
                isImporting = true
            }
            .disabled(wallpaper.isPreparing)

            ForEach(packages, id: \.id) { package in
                Button {
                    apply(package)
                } label: {
                    HStack {
                        Text(verbatim: package.name)
                            .foregroundStyle(.primary)
                        Spacer()
                        if wallpaper.tendiesPackageID == package.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                }
                .disabled(wallpaper.isPreparing)
            }
            .onDelete(perform: delete)
        } header: {
            Text("Tendies 互动壁纸")
        } footer: {
            Text("导入 .tendies 壁纸包，在桌面上播放它的分层动画。")
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [UTType(filenameExtension: "tendies") ?? .zip, .zip]
        ) { result in
            switch result {
            case .success(let url):
                importPackage(at: url)
            case .failure(let error):
                failure = error.localizedDescription
                isShowingFailure = true
            }
        }
        .alert("zc.wallpaper.failedTitle".loc, isPresented: $isShowingFailure, presenting: failure) { _ in
            Button("lc.common.ok".loc) { }
        } message: { failure in
            Text(failure)
        }
        .onAppear {
            packages = TendiesStore.imported()
        }
    }

    private func importPackage(at url: URL) {
        Task {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let package = try await Task.detached(priority: .userInitiated) {
                    try TendiesStore.import(from: url)
                }.value
                packages = TendiesStore.imported()
                apply(package)
            } catch {
                failure = error.localizedDescription
                isShowingFailure = true
            }
        }
    }

    private func apply(_ package: TendiesPackage) {
        Task {
            do {
                try await wallpaper.setTendies(package)
            } catch {
                failure = error.localizedDescription
                isShowingFailure = true
            }
        }
    }

    private func delete(at offsets: IndexSet) {
        for index in offsets {
            let package = packages[index]
            if wallpaper.tendiesPackageID == package.id {
                wallpaper.useDefault()
            }
            TendiesStore.delete(id: package.id)
        }
        packages.remove(atOffsets: offsets)
    }
}
