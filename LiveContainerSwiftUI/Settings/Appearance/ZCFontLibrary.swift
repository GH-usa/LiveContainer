//
//  ZCFontLibrary.swift
//  LiveContainerSwiftUI
//
//  The fonts zContainer can put in place of an app's system font
//  (ZCFontEngine does the replacing inside the app): the Chinese system
//  fonts iOS already carries, and font files the user imports into the
//  app group's ZCFonts folder, where guest processes can read them.
//  A choice is stored as "family|file" — the file is empty for the
//  built-in system fonts.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ZCFontChoice: Identifiable, Hashable {
    let family: String
    let file: String
    let hasCJK: Bool

    var id: String { value }
    var value: String { "\(family)|\(file)" }
}

enum ZCFontLibrary {
    /// Built-in choices: Chinese families iOS ships. Only the ones this
    /// system actually has are offered.
    static let builtInCandidates: [(family: String, labelKey: String)] = [
        ("Songti SC", "zc.font.builtin.songti"),
        ("Heiti SC", "zc.font.builtin.heiti"),
        ("Kaiti SC", "zc.font.builtin.kaiti"),
        ("Yuanti SC", "zc.font.builtin.yuanti"),
        ("STFangsong", "zc.font.builtin.fangsong"),
    ]

    static var builtInChoices: [ZCFontChoice] {
        builtInCandidates.compactMap { candidate in
            guard UIFont(name: candidate.family, size: 12) != nil else { return nil }
            return ZCFontChoice(family: candidate.family, file: "", hasCJK: true)
        }
    }

    static func builtInLabelKey(for family: String) -> String? {
        builtInCandidates.first { $0.family == family }?.labelKey
    }

    static var libraryURL: URL? {
        guard let path = ZCFontLibraryPath() else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// Imported fonts, as recorded in the library index. The index
    /// keeps each file's family and CJK coverage from import time, so
    /// listing never has to register fonts again.
    static var importedChoices: [ZCFontChoice] {
        readIndex().map { ZCFontChoice(family: $0.family, file: $0.file, hasCJK: $0.hasCJK) }
            .sorted { $0.family < $1.family }
    }

    private struct IndexEntry: Codable {
        var family: String
        var file: String
        var hasCJK: Bool
    }

    private static var indexURL: URL? {
        libraryURL?.appendingPathComponent("index.json")
    }

    private static func readIndex() -> [IndexEntry] {
        guard let indexURL, let data = try? Data(contentsOf: indexURL),
              let entries = try? JSONDecoder().decode([IndexEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private static func writeIndex(_ entries: [IndexEntry]) {
        guard let indexURL, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// Imports a font file: copies it into the library, proves it
    /// registers as a font, and records it. A file that fails
    /// validation is removed again and reported.
    static func importFont(from source: URL) throws -> ZCFontChoice {
        guard let libraryURL else {
            throw NSError(domain: "ZCFont", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "zc.font.error.noLibrary".loc])
        }
        try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        let ext = source.pathExtension.lowercased()
        guard ["ttf", "otf", "ttc"].contains(ext) else {
            throw NSError(domain: "ZCFont", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "zc.font.error.badType".loc])
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        if let size = attributes[.size] as? NSNumber, size.int64Value > 64 * 1024 * 1024 {
            throw NSError(domain: "ZCFont", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "zc.font.error.tooBig".loc])
        }
        var fileName = source.lastPathComponent
        var destination = libraryURL.appendingPathComponent(fileName)
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            fileName = "\(source.deletingPathExtension().lastPathComponent)-\(suffix).\(ext)"
            destination = libraryURL.appendingPathComponent(fileName)
            suffix += 1
        }
        try FileManager.default.copyItem(at: source, to: destination)

        var family: NSString?
        var hasCJK = ObjCBool(false)
        var error: NSError?
        let ok = ZCFontValidateFile(destination.path, &family, &hasCJK, &error)
        guard ok, let family = family as String? else {
            try? FileManager.default.removeItem(at: destination)
            throw error ?? NSError(domain: "ZCFont", code: 13,
                                   userInfo: [NSLocalizedDescriptionKey: "zc.font.error.invalid".loc])
        }
        var entries = readIndex()
        entries.removeAll { $0.file == fileName }
        entries.append(IndexEntry(family: family, file: fileName, hasCJK: hasCJK.boolValue))
        writeIndex(entries)
        return ZCFontChoice(family: family, file: fileName, hasCJK: hasCJK.boolValue)
    }

    static func deleteFont(_ choice: ZCFontChoice) {
        guard !choice.file.isEmpty, let libraryURL else { return }
        try? FileManager.default.removeItem(at: libraryURL.appendingPathComponent(choice.file))
        writeIndex(readIndex().filter { $0.file != choice.file })
    }

    static func displayName(for choice: ZCFontChoice) -> String {
        if let key = builtInLabelKey(for: choice.family) {
            return key.loc
        }
        return choice.family
    }

    /// Registers an imported font in this process so
    /// the settings preview can render it before any
    /// restart (2.0.0.57). Built-in families need
    /// nothing. Registration is process-scoped and
    /// idempotent for our purposes; a failure leaves
    /// the preview on the system font.
    static func registerForPreview(_ choice: ZCFontChoice) {
        guard !choice.file.isEmpty, let libraryURL else { return }
        let path = libraryURL.appendingPathComponent(choice.file).path
        var family: NSString?
        var hasCJK = ObjCBool(false)
        var error: NSError?
        _ = ZCFontValidateFile(path, &family, &hasCJK, &error)
    }
}

/// The host interface font (2.0.0.62): applied with
/// no hooks in the host process. The engine only
/// registers the chosen font file at launch and
/// reports its family; SwiftUI takes it through the
/// environment font and this text-style mapping
/// (Font.custom at each style's Dynamic Type size),
/// and UIKit controls through appearance proxies.
/// Every font object the host's layout sees is a
/// genuine system-created UIFont — the factory-hook
/// route crashed SwiftUI text layout four times
/// (-[__NSCFType pointSize], .57–.61) and is now
/// guest-only.
enum ZCFont {
    /// The registered host family, or nil for the
    /// system default. Read once: the choice applies
    /// at launch and changing it restarts zContainer.
    static let family: String? = {
        guard let family = ZCFontHostFamily(), !family.isEmpty,
              UIFont(name: family, size: 12) != nil else { return nil }
        return family
    }()

    /// The environment default: body text in the host
    /// family, scaling with Dynamic Type.
    static var defaultFont: Font {
        style(.body)
    }

    /// A system text style in the host family, at the
    /// style's current Dynamic Type size and scaling
    /// with it. The system style itself when no host
    /// font is chosen.
    static func style(_ style: Font.TextStyle) -> Font {
        guard let family else { return .system(style) }
        let preferred = UIFont.preferredFont(forTextStyle: style.uiKitTextStyle)
        var font = Font.custom(family, size: preferred.pointSize, relativeTo: style)
        // The style's weight rides along (headline is
        // semibold); a single-face family simply keeps
        // its face.
        let traits = preferred.fontDescriptor.fontAttributes[.traits] as? [UIFontDescriptor.TraitKey: Any]
        if let weight = traits?[.weight] as? NSNumber, weight.doubleValue != 0 {
            font = font.weight(Self.weight(fromTrait: weight.doubleValue))
        }
        return font
    }

    /// The Font.Weight nearest a UIFontDescriptor
    /// weight trait value.
    private static func weight(fromTrait value: Double) -> Font.Weight {
        let steps: [(Double, Font.Weight)] = [
            (-0.8, .ultraLight), (-0.6, .thin), (-0.4, .light),
            (0, .regular), (0.23, .medium), (0.3, .semibold),
            (0.4, .bold), (0.56, .heavy), (0.62, .black),
        ]
        return steps.min { abs($0.0 - value) < abs($1.0 - value) }?.1 ?? .regular
    }

    /// A fixed-size font in the host family, mirroring
    /// Font.system(size:weight:). The system font when
    /// no host font is chosen.
    static func system(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard let family else { return .system(size: size, weight: weight) }
        return .custom(family, size: size).weight(weight)
    }

    /// The host family as a UIFont at a text style's
    /// size, keeping the style's weight and traits —
    /// a genuine UIFont from UIFont's own factory,
    /// for UIKit surfaces.
    private static func uiFont(forTextStyle style: UIFont.TextStyle) -> UIFont {
        let preferred = UIFont.preferredFont(forTextStyle: style)
        guard let family else { return preferred }
        var attributes = preferred.fontDescriptor.fontAttributes
        attributes[.family] = family
        attributes[.name] = nil
        let descriptor = UIFontDescriptor(fontAttributes: attributes)
        let font = UIFont(descriptor: descriptor, size: preferred.pointSize)
        return font.familyName == family ? font : preferred
    }

    /// UIKit host controls (2.0.0.62): navigation
    /// bars, bar items, labels and text fields take
    /// the host family through appearance proxies.
    /// SwiftUI surfaces use the environment font and
    /// the mapping above; this covers the UIKit
    /// chrome SwiftUI hosts.
    static func applyUIKitAppearance() {
        guard family != nil else { return }
        let navBar = UINavigationBar.appearance()
        navBar.titleTextAttributes = [.font: uiFont(forTextStyle: .headline)]
        navBar.largeTitleTextAttributes = [.font: uiFont(forTextStyle: .largeTitle)]
        UIBarButtonItem.appearance().setTitleTextAttributes(
            [.font: uiFont(forTextStyle: .body)], for: .normal)
        UITabBarItem.appearance().setTitleTextAttributes(
            [.font: uiFont(forTextStyle: .caption2)], for: .normal)
        UILabel.appearance().font = uiFont(forTextStyle: .body)
        UITextField.appearance().font = uiFont(forTextStyle: .body)
        UITextView.appearance().font = uiFont(forTextStyle: .body)
        UIButton.appearance().titleLabel?.font = uiFont(forTextStyle: .body)
    }
}

private extension Font.TextStyle {
    var uiKitTextStyle: UIFont.TextStyle {
        switch self {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .body: return .body
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        @unknown default: return .body
        }
    }
}

/// The font preview (2.0.0.57): the selected font
/// rendering sample text — Chinese, Latin and
/// digits — at a few sizes and weights, updating
/// the moment the selection changes.
struct ZCFontPreview: View {
    let choice: ZCFontChoice?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("永和九年，岁在癸丑")
                .font(previewFont(size: 24, weight: .regular))
            Text("天地玄黄，宇宙洪荒")
                .font(previewFont(size: 20, weight: .regular))
            Text("The quick brown fox")
                .font(previewFont(size: 17, weight: .regular))
            Text("0123456789")
                .font(previewFont(size: 17, weight: .regular))
            HStack {
                Spacer()
                Text(choice.map { ZCFontLibrary.displayName(for: $0) } ?? "zc.font.default".loc)
                    .font(ZCFont.style(.footnote))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .onAppear { register() }
        .onChange(of: choice?.value) { _, _ in register() }
    }

    private func register() {
        if let choice {
            ZCFontLibrary.registerForPreview(choice)
        }
    }

    private func previewFont(size: CGFloat, weight: Font.Weight) -> Font {
        guard let choice, !choice.family.isEmpty,
              UIFont(name: choice.family, size: size) != nil else {
            return .system(size: size, weight: weight)
        }
        return .custom(choice.family, size: size).weight(weight)
    }
}

/// Settings > Appearance > Fonts: the font library (built-in system
/// fonts and imported files) and the font zContainer's own interface
/// uses. Each app picks its font in the app's own settings.
struct ZCFontSettingsView: View {
    // One stored value for the picker's selection
    // (2.0.0.57): binding the picker to a value
    // recomposed from two separately stored keys let
    // an intermediate state (new name, old file) match
    // no tag, and the picker wrote the default back —
    // the choice never persisted. The engine's two
    // keys are written from this one, together.
    @AppStorage("ZCFontHostChoice", store: LCUtils.appGroupUserDefault) private var hostChoice = ""

    @State private var imported: [ZCFontChoice] = ZCFontLibrary.importedChoices
    @State private var importing = false
    @State private var errorInfo = ""
    @State private var errorShow = false
    // The tapped-but-not-yet-applied choice (2.0.0.57):
    // tapping a font previews it and offers 应用;
    // applying asks, then restarts zContainer so the
    // font takes effect at launch.
    @State private var pendingChoice: String? = nil
    @State private var applyConfirm = false

    private var selectedChoice: String { pendingChoice ?? hostChoice }
    private var hasPendingChange: Bool { pendingChoice != nil && pendingChoice != hostChoice }

    /// The choice the preview renders: the pending
    /// selection when there is one, else the stored
    /// host choice; the system font when default.
    private var previewChoice: ZCFontChoice? {
        let value = selectedChoice
        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: "|", maxSplits: 1).map(String.init)
        return ZCFontChoice(family: parts.first ?? "", file: parts.count > 1 ? parts[1] : "", hasCJK: true)
    }

    private var currentFontName: String {
        guard let previewChoice else { return "zc.font.default".loc }
        return ZCFontLibrary.displayName(for: previewChoice)
    }

    /// Writes the pending choice for the engine, then
    /// restarts zContainer so the font applies at
    /// launch. The restart goes through the classic
    /// launch's double LS open (2.0.0.58): opening our
    /// own URL scheme and exiting left no launch
    /// pending and dropped to the Home Screen.
    private func applyAndRestart() {
        guard let pendingChoice else { return }
        hostChoice = pendingChoice
        let parts = pendingChoice.split(separator: "|", maxSplits: 1).map(String.init)
        LCUtils.appGroupUserDefault.set(parts.first ?? "", forKey: "ZCFontHostName")
        LCUtils.appGroupUserDefault.set(parts.count > 1 ? parts[1] : "", forKey: "ZCFontHostFile")
        LCUtils.appGroupUserDefault.synchronize()
        // Clean restart (2.0.0.59): clear the font
        // engine's crash-guard marker before exiting,
        // so the intentional restart is never read as
        // a crash that disables the font.
        let guardPath = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Caches/ZCFontGuard.plist")
        try? FileManager.default.removeItem(atPath: guardPath)
        LCSharedUtils.relaunchHostProcess()
    }

    /// One library row: tapping selects the font for
    /// preview; the bottom 应用 button makes it the
    /// interface font. The selected row is checked.
    @ViewBuilder
    private func fontRow(_ choice: ZCFontChoice, fileName: String?) -> some View {
        Button {
            pendingChoice = choice.value
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "checkmark")
                    .foregroundStyle(.tint)
                    .opacity(selectedChoice == choice.value ? 1 : 0)
                Text(ZCFontLibrary.displayName(for: choice))
                    .foregroundStyle(.primary)
                Spacer()
                if let fileName {
                    Text(fileName)
                        .font(ZCFont.style(.footnote))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Text("zc.font.host".loc)
                    Spacer()
                    Button("zc.font.restoreDefault".loc) {
                        pendingChoice = ""
                    }
                    .buttonStyle(.bordered)
                    .disabled(selectedChoice.isEmpty)
                }
            } header: {
                Text("zc.font.hostSection".loc)
                    .settingsSectionHeader()
            } footer: {
                Text("zc.font.hostFooter".loc)
            }

            Section {
                ZCFontPreview(choice: previewChoice)
            } header: {
                Text("zc.font.preview".loc)
                    .settingsSectionHeader()
            }

            Section {
                Button {
                    importing = true
                } label: {
                    Label("zc.font.import".loc, systemImage: "plus")
                }
            } footer: {
                Text("zc.font.importFooter".loc)
            }

            Section {
                ForEach(ZCFontLibrary.builtInChoices) { choice in
                    fontRow(choice, fileName: nil)
                }
            } header: {
                Text("zc.font.builtIn".loc)
                    .settingsSectionHeader()
            }

            Section {
                ForEach(imported) { choice in
                    fontRow(choice, fileName: choice.hasCJK ? choice.file : "zc.font.noCJK".loc)
                        .swipeActions {
                            Button("lc.common.delete".loc, role: .destructive) {
                                if selectedChoice == choice.value {
                                    pendingChoice = ""
                                }
                                if hostChoice == choice.value {
                                    hostChoice = ""
                                }
                                ZCFontLibrary.deleteFont(choice)
                                imported = ZCFontLibrary.importedChoices
                            }
                        }
                }
            } header: {
                Text("zc.font.imported".loc)
                    .settingsSectionHeader()
            } footer: {
                Text("zc.font.libraryFooter".loc)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                applyConfirm = true
            } label: {
                Text("zc.font.apply".loc)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!hasPendingChange)
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .alert("zc.font.applyTitle".loc, isPresented: $applyConfirm) {
            Button("lc.common.cancel".loc, role: .cancel) {}
            Button("zc.font.applyConfirm".loc) {
                applyAndRestart()
            }
        } message: {
            Text("zc.font.applyMessage".loc)
        }
        .navigationTitle("zc.font.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            imported = ZCFontLibrary.importedChoices
            // A choice stored by the two-key layout
            // (.54–.56) carries over once.
            if hostChoice.isEmpty {
                let name = LCUtils.appGroupUserDefault.string(forKey: "ZCFontHostName") ?? ""
                if !name.isEmpty {
                    let file = LCUtils.appGroupUserDefault.string(forKey: "ZCFontHostFile") ?? ""
                    hostChoice = "\(name)|\(file)"
                }
            }
        }
        .onChange(of: hostChoice) { _, newValue in
            // The engine reads the name and file keys at
            // launch; write both from the one choice.
            let parts = newValue.split(separator: "|", maxSplits: 1).map(String.init)
            LCUtils.appGroupUserDefault.set(parts.first ?? "", forKey: "ZCFontHostName")
            LCUtils.appGroupUserDefault.set(parts.count > 1 ? parts[1] : "", forKey: "ZCFontHostFile")
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [UTType(filenameExtension: "ttf") ?? .data,
                                            UTType(filenameExtension: "otf") ?? .data,
                                            UTType(filenameExtension: "ttc") ?? .data],
                      allowsMultipleSelection: false) { result in
            do {
                let url = try result.get().first
                guard let url else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                _ = try ZCFontLibrary.importFont(from: url)
                imported = ZCFontLibrary.importedChoices
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {})
        } message: {
            Text(errorInfo)
        }
    }
}
