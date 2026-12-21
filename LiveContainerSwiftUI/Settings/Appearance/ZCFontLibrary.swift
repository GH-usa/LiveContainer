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

    /// Probed once (2.0.0.72): the candidate probe
    /// created five fonts per access.
    static let builtInChoices: [ZCFontChoice] = builtInCandidates.compactMap { candidate in
        guard UIFont(name: candidate.family, size: 12) != nil else { return nil }
        return ZCFontChoice(family: candidate.family, file: "", hasCJK: true)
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
    /// Cached by index mtime (2.0.0.72): listing read
    /// and decoded the JSON on every access.
    private static var importedCache: (mtime: Date, choices: [ZCFontChoice])?

    static var importedChoices: [ZCFontChoice] {
        let mtime = indexURL.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        if let mtime, let importedCache, importedCache.mtime == mtime {
            return importedCache.choices
        }
        let choices = readIndex().map { ZCFontChoice(family: $0.family, file: $0.file, hasCJK: $0.hasCJK) }
            .sorted { $0.family < $1.family }
        if let mtime { importedCache = (mtime, choices) }
        return choices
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
    ///
    /// Name-only creation (2.0.0.63): no weight
    /// synthesis, no descriptor traits. Trait-bearing
    /// descriptors resolve through CoreText matching
    /// and hand UIFoundation a CTFont where it sends
    /// UIFont messages — the -[__NSCFType pointSize]
    /// crash family of .57–.62. Font.custom by name
    /// is the path the settings preview proved on
    /// device; a single-face family keeps its face
    /// at every style.
    /// A text style's current Dynamic Type size,
    /// without messaging a font object (2.0.0.64).
    /// UIFont.preferredFont(forTextStyle:) handed back
    /// a CTFont (__NSCFType) on device, and sending it
    /// pointSize crashed the host on launch (.63,
    /// symbolized: ZCFont.style's preferred.pointSize).
    /// The descriptor carries the same size as a plain
    /// CGFloat; CTFontGetSize is the fallback — it is
    /// safe on UIFont and CTFont alike.
    /// Cached style sizes (2.0.0.72): the descriptor
    /// lookup ran on every style() call, and SwiftUI
    /// asks per text view. Keyed by style and the
    /// current content-size category, so a Dynamic
    /// Type change still takes effect.
    private static var styleSizeCache: [String: CGFloat] = [:]

    private static func stylePointSize(_ style: UIFont.TextStyle) -> CGFloat {
        let key = "\(style.rawValue)|\(UIApplication.shared.preferredContentSizeCategory.rawValue)"
        if let cached = styleSizeCache[key] { return cached }
        let descriptorSize = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style).pointSize
        let size: CGFloat
        if descriptorSize > 0 {
            size = descriptorSize
        } else {
            let ctSize = CTFontGetSize(UIFont.preferredFont(forTextStyle: style) as CTFont)
            size = ctSize > 0 ? ctSize : 17
        }
        styleSizeCache[key] = size
        return size
    }

    /// Whether the host family may be applied at all
    /// (2.0.0.72): family present and the full
    /// self-check — derivation matrix included —
    /// passing. Computed once; a failing family
    /// falls back to the system font everywhere
    /// instead of crashing inside system layout.
    static let hostFontUsable: Bool = {
        guard let family else { return false }
        return selfCheck(family: family)
    }()

    /// Whether an object truly answers as a UIFont:
    /// class membership plus the pointSize selector,
    /// checked through the ObjC runtime so a CTFont
    /// wearing a UIFont type cannot slip through.
    private static func isUsableUIFont(_ font: UIFont) -> Bool {
        font.isKind(of: UIFont.self)
            && (font as AnyObject).responds(to: NSSelectorFromString("pointSize"))
            && CTFontGetSize(font as CTFont) > 0
    }

    static func style(_ style: Font.TextStyle) -> Font {
        guard hostFontUsable, let family else { return .system(style) }
        return Font.custom(family, size: stylePointSize(style.uiKitTextStyle), relativeTo: style)
    }

    /// A fixed-size font in the host family, mirroring
    /// Font.system(size:weight:). The system font when
    /// no host font is chosen. Name-only (2.0.0.63):
    /// the weight is not synthesized through traits —
    /// see style(_:).
    static func system(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard hostFontUsable, let family else { return .system(size: size, weight: weight) }
        return .custom(family, size: size)
    }

    /// The host family as a UIFont at a text style's
    /// size — created by name only (2.0.0.63), never
    /// through a trait-bearing descriptor, for UIKit
    /// surfaces.
    /// Cached UIKit fonts per style (2.0.0.72): each
    /// creation re-resolves the family through
    /// CoreText; the appearance route and alert
    /// fields ask repeatedly. Keyed like the size
    /// cache, so Dynamic Type changes still apply.
    private static var uiFontCache: [String: UIFont] = [:]

    private static func uiFont(forTextStyle style: UIFont.TextStyle) -> UIFont {
        let key = "\(style.rawValue)|\(UIApplication.shared.preferredContentSizeCategory.rawValue)"
        if let cached = uiFontCache[key] { return cached }
        let size = stylePointSize(style)
        let font: UIFont
        if hostFontUsable, let family, let created = UIFont(name: family, size: size), isUsableUIFont(created) {
            // Dynamic Type through the system curve
            // (2.0.0.72, font study): build at the
            // default category, scale with UIFontMetrics
            // for the current traits, cap at twice the
            // base so accessibility sizes cannot blow
            // out UIKit chrome. Any failure keeps the
            // directly created font.
            let defaultSize = UIFontDescriptor.preferredFontDescriptor(
                withTextStyle: style,
                compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
            if defaultSize > 0, let base = UIFont(name: family, size: defaultSize), isUsableUIFont(base) {
                let scaled = UIFontMetrics(forTextStyle: style)
                    .scaledFont(for: base, maximumPointSize: defaultSize * 2)
                font = isUsableUIFont(scaled) ? scaled : created
            } else {
                font = created
            }
        } else {
            let system = UIFont.systemFont(ofSize: size)
            font = isUsableUIFont(system) ? system : UIFont.systemFont(ofSize: 17)
        }
        uiFontCache[key] = font
        return font
    }

    /// Pre-apply self-check (2.0.0.64): proves every
    /// font object the host route will touch answers
    /// safely — style sizes resolve without messaging
    /// a font, and the family creates a genuine
    /// UIFont at several sizes. The settings apply
    /// path runs this before restarting; a failure
    /// keeps the current font and reports instead of
    /// crashing the next launch.
    static func selfCheck(family: String) -> Bool {
        let styles: [UIFont.TextStyle] = [.largeTitle, .title1, .headline, .body, .footnote, .caption2]
        for style in styles where stylePointSize(style) <= 0 { return false }
        for size in [12.0, 17.0, 24.0] as [CGFloat] {
            guard let font = UIFont(name: family, size: size), isUsableUIFont(font),
                  abs(CTFontGetSize(font as CTFont) - size) < 0.5 else { return false }
        }
        // Derivation matrix (2.0.0.72): the crash family
        // returned through system derivation, not our own
        // pointSize sends — an alert text field's layout
        // sent pointSize to a CTFont the system derived
        // from the appearance font (symbolized:
        // TextFieldAlertModifier). Every derivation the
        // system performs on a font we hand it must
        // answer as a genuine UIFont: symbolic-trait
        // variants (alert titles go semibold), Dynamic
        // Type scaling, and preferred-descriptor family
        // matching. Any unusable derivation fails the
        // check, and the UIKit appearance route stays
        // off for that family.
        guard let base = UIFont(name: family, size: 17), isUsableUIFont(base) else { return false }
        let traitSets: [UIFontDescriptor.SymbolicTraits] = [[.traitBold], [.traitItalic], [.traitBold, .traitItalic]]
        for traits in traitSets {
            guard let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { continue }
            let derived = UIFont(descriptor: descriptor, size: 17)
            guard isUsableUIFont(derived) else { return false }
        }
        for style in styles {
            let scaled = UIFontMetrics(forTextStyle: style).scaledFont(for: base)
            guard isUsableUIFont(scaled) else { return false }
            let matched = UIFont(
                descriptor: UIFontDescriptor.preferredFontDescriptor(withTextStyle: style).withFamily(family),
                size: 0)
            guard isUsableUIFont(matched) else { return false }
        }
        return true
    }

    /// The font for a system-managed text field (the
    /// alert text field path): the validated host font
    /// at body size, or the system font. Set explicitly
    /// per field with content-size adjustment off, so
    /// the system never derives variants from an
    /// appearance font inside its own layout.
    static var alertFieldFont: UIFont {
        uiFont(forTextStyle: .body)
    }

    /// UIKit host controls (2.0.0.62): navigation
    /// bars, bar items, labels and text fields take
    /// the host family through appearance proxies.
    /// SwiftUI surfaces use the environment font and
    /// the mapping above; this covers the UIKit
    /// chrome SwiftUI hosts.
    static func applyUIKitAppearance() {
        guard let family else { return }
        // Launch gate (2.0.0.72): the apply path ran the
        // self-check, but launch applied blindly. A
        // family whose derivations are unusable keeps
        // the SwiftUI environment font and leaves UIKit
        // chrome on the system font instead of crashing
        // inside system layout.
        guard hostFontUsable else { return }
        let navBar = UINavigationBar.appearance()
        navBar.titleTextAttributes = [.font: uiFont(forTextStyle: .headline)]
        navBar.largeTitleTextAttributes = [.font: uiFont(forTextStyle: .largeTitle)]
        UIBarButtonItem.appearance().setTitleTextAttributes(
            [.font: uiFont(forTextStyle: .body)], for: .normal)
        UITabBarItem.appearance().setTitleTextAttributes(
            [.font: uiFont(forTextStyle: .caption2)], for: .normal)
        UILabel.appearance().font = uiFont(forTextStyle: .body)
        // No UITextField/UITextView appearance font
        // (2.0.0.72): system-managed fields (alert text
        // fields) derive font variants inside their own
        // layout, which is where the CTFont pointSize
        // crash landed. Fields we create set the
        // validated font explicitly instead.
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
        // Name-only, matching the host route (2.0.0.63).
        return .custom(choice.family, size: size)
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
        let parts = pendingChoice.split(separator: "|", maxSplits: 1).map(String.init)
        let family = parts.first ?? ""
        let file = parts.count > 1 ? parts[1] : ""
        // Self-check before restarting (2.0.0.64): the
        // host route's font objects must prove safe in
        // this process first — a font that fails keeps
        // the current interface font instead of
        // crashing the next launch.
        if !family.isEmpty {
            if !file.isEmpty {
                ZCFontLibrary.registerForPreview(ZCFontChoice(family: family, file: file, hasCJK: true))
            }
            guard ZCFont.selfCheck(family: family) else {
                errorInfo = "zc.font.error.selfCheck".loc
                errorShow = true
                return
            }
        }
        hostChoice = pendingChoice
        LCUtils.appGroupUserDefault.set(family, forKey: "ZCFontHostName")
        LCUtils.appGroupUserDefault.set(file, forKey: "ZCFontHostFile")
        LCUtils.appGroupUserDefault.synchronize()
        // Crash guard (2.0.0.64): prepare an explicit
        // apply that preserves the accumulated death
        // count for this configuration — deleting the
        // marker here reset the count, so a parked
        // font crashed again on every re-apply. One
        // probationary launch; a death re-parks it.
        ZCFontGuardPrepareApply(family, file)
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
