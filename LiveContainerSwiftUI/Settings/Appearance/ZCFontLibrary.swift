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
}

/// Settings > Appearance > Fonts: the font library (built-in system
/// fonts and imported files) and the font zContainer's own interface
/// uses. Each app picks its font in the app's own settings.
struct ZCFontSettingsView: View {
    @AppStorage("ZCFontHostName", store: LCUtils.appGroupUserDefault) private var hostFontName = ""
    @AppStorage("ZCFontHostFile", store: LCUtils.appGroupUserDefault) private var hostFontFile = ""

    @State private var imported: [ZCFontChoice] = []
    @State private var importing = false
    @State private var errorInfo = ""
    @State private var errorShow = false

    private var hostChoice: String {
        get { hostFontName.isEmpty ? "" : "\(hostFontName)|\(hostFontFile)" }
    }

    var body: some View {
        List {
            Section {
                Picker(selection: Binding(
                    get: { hostChoice },
                    set: { newValue in
                        let parts = newValue.split(separator: "|", maxSplits: 1).map(String.init)
                        hostFontName = parts.first ?? ""
                        hostFontFile = parts.count > 1 ? parts[1] : ""
                    }
                )) {
                    Text("zc.font.default".loc).tag("")
                    ForEach(ZCFontLibrary.builtInChoices) { choice in
                        Text(ZCFontLibrary.displayName(for: choice)).tag(choice.value)
                    }
                    ForEach(imported) { choice in
                        Text(choice.family).tag(choice.value)
                    }
                } label: {
                    Text("zc.font.host".loc)
                }
            } header: {
                Text("zc.font.hostSection".loc)
                    .settingsSectionHeader()
            } footer: {
                Text("zc.font.hostFooter".loc)
            }

            Section {
                ForEach(imported) { choice in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(choice.family)
                            if !choice.hasCJK {
                                Text("zc.font.noCJK".loc)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(choice.file)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .swipeActions {
                        Button("lc.common.delete".loc, role: .destructive) {
                            ZCFontLibrary.deleteFont(choice)
                            imported = ZCFontLibrary.importedChoices
                        }
                    }
                }
                Button {
                    importing = true
                } label: {
                    Label("zc.font.import".loc, systemImage: "plus")
                }
            } header: {
                Text("zc.font.library".loc)
                    .settingsSectionHeader()
            } footer: {
                Text("zc.font.libraryFooter".loc)
            }
        }
        .navigationTitle("zc.font.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { imported = ZCFontLibrary.importedChoices }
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
