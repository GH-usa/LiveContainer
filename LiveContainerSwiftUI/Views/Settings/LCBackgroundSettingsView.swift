//
//  LCBackgroundSettingsView.swift
//  LiveContainerSwiftUI
//
//  自定义应用列表背景
//

import SwiftUI
import UIKit
import PhotosUI

final class LCBackgroundManager: ObservableObject {
    static let shared = LCBackgroundManager()

    @Published var enabled: Bool {
        didSet { LCUtils.appGroupUserDefault.set(enabled, forKey: "LCCustomBackgroundEnabled") }
    }
    @Published var dim: Double {
        didSet { LCUtils.appGroupUserDefault.set(dim, forKey: "LCCustomBackgroundDim") }
    }
    @Published var blur: Double {
        didSet { LCUtils.appGroupUserDefault.set(blur, forKey: "LCCustomBackgroundBlur") }
    }

    @Published var frost: Double {
        didSet { LCUtils.appGroupUserDefault.set(frost, forKey: "LCCustomBackgroundFrost") }
    }
    @Published var image: UIImage?

    private var fileURL: URL {
        let name = "LCCustomBackground.jpg"
        if let group = LCSharedUtils.appGroupPath() {
            return group.appendingPathComponent(name)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
    }

    private init() {
        let d = LCUtils.appGroupUserDefault
        enabled = (d.object(forKey: "LCCustomBackgroundEnabled") as? Bool) ?? false
        dim = (d.object(forKey: "LCCustomBackgroundDim") as? Double) ?? 0.35
        blur = (d.object(forKey: "LCCustomBackgroundBlur") as? Double) ?? 0.0
        frost = (d.object(forKey: "LCCustomBackgroundFrost") as? Double) ?? 0.28
        image = UIImage(contentsOfFile: fileURL.path)
    }

    func save(_ img: UIImage) {
        let scaled = img.lc_downscaled(maxDimension: 2200)
        if let data = scaled.jpegData(compressionQuality: 0.9) {
            try? data.write(to: fileURL, options: .atomic)
        }
        image = scaled
        enabled = true
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
        image = nil
        enabled = false
    }
}

struct LCBackgroundView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var manager = LCBackgroundManager.shared

    var body: some View {
        GeometryReader { geo in
            if manager.enabled, let img = manager.image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .blur(radius: manager.blur * 20)
                    .overlay(Color.black.opacity(manager.dim))
                    .overlay((colorScheme == .dark ? Color.black : Color.white).opacity(manager.frost))
            }
        }
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

extension UIImage {
    func lc_downscaled(maxDimension: CGFloat) -> UIImage {
        let largest = Swift.max(size.width, size.height)
        guard largest > maxDimension, largest > 0 else { return self }
        let scale = maxDimension / largest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

struct LCBackgroundSettingsView: View {
    @ObservedObject private var manager = LCBackgroundManager.shared
    @State private var showPicker = false

    var body: some View {
        Form {
            Section {
                if let img = manager.image {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity)
                        .frame(height: 190)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                } else {
                    Text("还没有选择背景图")
                        .foregroundStyle(.primary).lcTextHalo()
                }
                Button {
                    showPicker = true
                } label: {
                    Label(manager.image == nil ? "选择图片" : "更换图片", systemImage: "photo.on.rectangle")
                }

                if let current = manager.image {
                    Button {
                        UIImageWriteToSavedPhotosAlbum(current, nil, nil, nil)
                    } label: {
                        Label("保存背景图到相册", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        LCBackgroundExport.share(current)
                    } label: {
                        Label("分享背景图", systemImage: "square.and.arrow.up")
                    }
                }
                if manager.image != nil {
                    Button(role: .destructive) {
                        manager.clear()
                    } label: {
                        Label("移除背景", systemImage: "trash")
                    }
                }
            } header: {
                Text("背景图")
            }
            .listRowBackground(LCGlassRowBackground())
            .listRowSeparator(.hidden)

            Section {
                Toggle("启用自定义背景", isOn: $manager.enabled)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("变暗")
                        Spacer()
                        Text("\(Int(manager.dim * 100))%")
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                    Slider(value: $manager.dim, in: 0...0.8)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("淡化")
                        Spacer()
                        Text("\(Int(manager.frost * 100))%")
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                    Slider(value: $manager.frost, in: 0...0.8)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("模糊")
                        Spacer()
                        Text("\(Int(manager.blur * 100))%")
                            .foregroundStyle(.primary).lcTextHalo()
                    }
                    Slider(value: $manager.blur, in: 0...1)
                }
            } header: {
                Text("显示效果")
            } footer: {
                Text("背景应用于所有页面；淡化、模糊和变暗可按喜好调节。")
            }
            .listRowBackground(LCGlassRowBackground())
            .listRowSeparator(.hidden)
        }
        .lcTextHalo()
        .lcWallpaperBackground()
        .navigationTitle("自定义背景")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showPicker) {
            LCPhotoPicker(onPick: { img in
                manager.save(img)
            }, onFinish: {
                showPicker = false
            })
        }
    }
}

struct LCPhotoPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void
    var onFinish: () -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let parent: LCPhotoPicker

        init(_ parent: LCPhotoPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else {
                DispatchQueue.main.async { self.parent.onFinish() }
                return
            }
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                DispatchQueue.main.async {
                    if let image = object as? UIImage {
                        self.parent.onPick(image)
                    }
                    self.parent.onFinish()
                }
            }
        }
    }
}

extension View {
    func lcWallpaperBackground(frosted: Bool = true, fog: Bool = false) -> some View {
        self.modifier(LCWallpaperBackgroundModifier(frosted: frosted, fog: fog))
    }
}

private struct LCWallpaperBackgroundModifier: ViewModifier {
    let frosted: Bool
    var fog: Bool = false
    @ObservedObject private var manager = LCBackgroundManager.shared
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if manager.enabled && manager.image != nil {
            if #available(iOS 16.0, *) {
                content
                    .scrollContentBackground(.hidden)
                    .modifier(LCWallpaperReadability(enabled: frosted, colorScheme: colorScheme))
                    .background(LCBackgroundLayer(fog: fog))
                    .toolbarBackground(.hidden, for: .navigationBar)
            } else {
                content
                    .modifier(LCWallpaperReadability(enabled: frosted, colorScheme: colorScheme))
                    .background(LCBackgroundLayer(fog: fog))
            }
        } else {
            content
        }
    }
}

private struct LCBackgroundLayer: View {
    let fog: Bool

    var body: some View {
        ZStack {
            LCBackgroundView()
            if fog {
                LCFogLayer()
            }
        }
    }
}

private struct LCWallpaperReadability: ViewModifier {
    let enabled: Bool
    let colorScheme: ColorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .headerProminence(.increased)
                .shadow(color: (colorScheme == .light ? Color.white : Color.black).opacity(0.8),
                        radius: 1.6, x: 0, y: 0)
        } else {
            content
        }
    }
}

extension View {
    func lcTextHalo() -> some View {
        self.shadow(
            color: Color(UIColor { trait in
                trait.userInterfaceStyle == .dark
                    ? UIColor.black.withAlphaComponent(0.65)
                    : UIColor.white.withAlphaComponent(0.8)
            }),
            radius: 1.6, x: 0, y: 0
        )
    }
}

enum LCBackgroundExport {
    static func share(_ image: UIImage) {
        guard let top = LCTransparentPanel.topViewController() else { return }
        let activity = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        }
        top.present(activity, animated: true)
    }
}
