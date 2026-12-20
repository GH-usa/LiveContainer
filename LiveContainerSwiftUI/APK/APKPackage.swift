//
//  APKPackage.swift
//  LiveContainerSwiftUI
//
//  Reading an APK far enough to put it on the Home Screen: its package
//  name, label, version and icon, out of the binary AndroidManifest.xml
//  and resources.arsc every APK carries. Only the entries needed are
//  read from the zip; the APK itself is never unpacked whole.
//

import Foundation
#if canImport(zlib)
import zlib
#endif

/// What zContainer needs to know about an APK to install it.
struct APKMetadata {
    /// The Android package name, the APK's identity.
    var package: String
    /// The app's label as Android shows it.
    var label: String
    /// versionName, or the version code when the APK names none.
    var versionName: String
    /// versionCode, for telling an update from a downgrade.
    var versionCode: Int
    /// The icon, rendered square, or nil when the APK's icon couldn't
    /// be read (the install then draws a letter placeholder).
    var iconPNG: Data?
}

enum APKPackageError: LocalizedError {
    case notAPackage
    case noManifest
    case noPackageName

    var errorDescription: String? {
        switch self {
        case .notAPackage:
            return "zc.apk.notAPackage".loc
        case .noManifest:
            return "zc.apk.noManifest".loc
        case .noPackageName:
            return "zc.apk.noPackageName".loc
        }
    }
}

/// Whether the file at `url` is an APK: a zip whose root holds
/// AndroidManifest.xml and no Payload folder. The extension alone
/// doesn't decide, since a link download lands under a name
/// zContainer chose.
func isAPKFile(at url: URL) -> Bool {
    guard let zip = APKZip(url: url) else {
        return false
    }
    return zip.hasEntry("AndroidManifest.xml") && !zip.hasEntryPrefix("Payload/")
}

/// Reads only the label of the APK at `url`
/// (2.0.0.50), Chinese config preferred: the
/// installed-APK rescan renames desktop icons
/// without paying for icon rendering.
func readAPKLabel(at url: URL) -> String? {
    guard let zip = APKZip(url: url),
          let manifestData = zip.data(forEntry: "AndroidManifest.xml"),
          let manifest = try? APKManifest(data: manifestData) else {
        return nil
    }
    let arsc = zip.data(forEntry: "resources.arsc").flatMap { APKResources(data: $0) }
    var label = manifest.label
    if case .reference(let id)? = manifest.labelValue, let arsc {
        label = arsc.string(forResource: id) ?? label
    }
    return label.isEmpty ? nil : label
}

/// Reads the metadata of the APK at `url`, icon included.
func readAPKMetadata(at url: URL) throws -> APKMetadata {
    guard let zip = APKZip(url: url) else {
        throw APKPackageError.notAPackage
    }
    guard let manifestData = zip.data(forEntry: "AndroidManifest.xml") else {
        throw APKPackageError.noManifest
    }
    let manifest = try APKManifest(data: manifestData)
    guard let package = manifest.package, !package.isEmpty else {
        throw APKPackageError.noPackageName
    }
    let arsc = zip.data(forEntry: "resources.arsc").flatMap { APKResources(data: $0) }

    var label = manifest.label
    if case .reference(let id)? = manifest.labelValue, let arsc {
        label = arsc.string(forResource: id) ?? label
    }
    if label.isEmpty {
        label = package
    }

    var iconPNG: Data?
    if let arsc, let iconID = manifest.iconResourceID {
        iconPNG = APKIconRenderer.renderIcon(resourceID: iconID, resources: arsc, zip: zip)
    }

    return APKMetadata(
        package: package,
        label: label,
        versionName: manifest.versionName ?? "\(manifest.versionCode)",
        versionCode: manifest.versionCode,
        iconPNG: iconPNG
    )
}

// MARK: - Zip

/// The entries of a zip file, read by name without unpacking it.
/// Only stored and deflated entries, which is all an APK uses.
final class APKZip {
    private struct Entry {
        var method: UInt16
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
    }

    private let handle: FileHandle
    private var entries: [String: Entry] = [:]

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        self.handle = handle
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else {
            return nil
        }
        // The end-of-central-directory record sits in the last
        // 64 KB at most (its comment is that long at the extreme).
        let tailLength = min(fileSize, 65557)
        guard (try? handle.seek(toOffset: fileSize - tailLength)) != nil,
              let tail = try? handle.read(upToCount: Int(tailLength)) else {
            return nil
        }
        var eocd: Int?
        var i = tail.count - 22
        while i >= 0 {
            if tail.u32(at: i) == 0x06054b50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard let eocd else {
            return nil
        }
        let count = Int(tail.u16(at: eocd + 10))
        var offset = Int(tail.u32(at: eocd + 16))
        for _ in 0..<count {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                  let header = try? handle.read(upToCount: 46),
                  header.count == 46, header.u32(at: 0) == 0x02014b50 else {
                return nil
            }
            let method = header.u16(at: 10)
            let compressedSize = Int(header.u32(at: 20))
            let uncompressedSize = Int(header.u32(at: 24))
            let nameLength = Int(header.u16(at: 28))
            let extraLength = Int(header.u16(at: 30))
            let commentLength = Int(header.u16(at: 32))
            let localHeaderOffset = Int(header.u32(at: 42))
            guard let nameData = try? handle.read(upToCount: nameLength),
                  let name = String(data: nameData, encoding: .utf8) else {
                return nil
            }
            entries[name] = Entry(
                method: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset
            )
            offset += 46 + nameLength + extraLength + commentLength
        }
    }

    func hasEntry(_ name: String) -> Bool {
        entries[name] != nil
    }

    func hasEntryPrefix(_ prefix: String) -> Bool {
        entries.keys.contains { $0.hasPrefix(prefix) }
    }

    /// The contents of the entry `name`, or nil when it's missing
    /// or can't be read.
    func data(forEntry name: String) -> Data? {
        guard let entry = entries[name] else {
            return nil
        }
        // The local header repeats the name and may carry its own
        // extra field, so the data starts after both.
        guard (try? handle.seek(toOffset: UInt64(entry.localHeaderOffset))) != nil,
              let header = try? handle.read(upToCount: 30),
              header.count == 30, header.u32(at: 0) == 0x04034b50 else {
            return nil
        }
        let nameLength = Int(header.u16(at: 26))
        let extraLength = Int(header.u16(at: 28))
        let dataOffset = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard (try? handle.seek(toOffset: UInt64(dataOffset))) != nil,
              let compressed = try? handle.read(upToCount: entry.compressedSize),
              compressed.count == entry.compressedSize else {
            return nil
        }
        switch entry.method {
        case 0:
            return compressed
        case 8:
            return Self.inflate(compressed, expectedSize: entry.uncompressedSize)
        default:
            return nil
        }
    }

    /// Raw-deflate decompression, as zip entries use.
    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else {
            return Data()
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return nil
        }
        defer { inflateEnd(&stream) }
        var output = Data(count: expectedSize)
        let result: Int32 = data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(data.count)
            return output.withUnsafeMutableBytes { buffer in
                stream.next_out = buffer.baseAddress?.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(expectedSize)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END || result == Z_OK else {
            return nil
        }
        output.count = Int(stream.total_out)
        return output
    }
}

// MARK: - Binary XML

/// A value in a binary XML attribute or a resource entry.
enum APKValue: Equatable {
    case string(String)
    case reference(UInt32)
    case color(UInt32)
    case integer(Int)
    case dimension(Float)
    case boolean(Bool)
    case other

    /// The string the value names, resolving a reference through
    /// `resources` when it is one.
    func resolvedString(in resources: APKResources?) -> String? {
        switch self {
        case .string(let value):
            return value
        case .reference(let id):
            return resources?.string(forResource: id)
        default:
            return nil
        }
    }
}

/// The string pool binary XML and resources.arsc share.
struct APKStringPool {
    private let data: Data
    private let base: Int
    private let offsets: [Int]
    private let isUTF8: Bool

    init?(data: Data, at offset: Int) {
        guard data.u16(at: offset) == 0x0001 else {
            return nil
        }
        let headerSize = Int(data.u16(at: offset + 2))
        let count = Int(data.u32(at: offset + 8))
        let flags = data.u32(at: offset + 16)
        let stringsStart = Int(data.u32(at: offset + 20))
        self.data = data
        self.base = offset + stringsStart
        self.isUTF8 = flags & (1 << 8) != 0
        self.offsets = (0..<count).map { Int(data.u32(at: offset + headerSize + 4 * $0)) }
    }

    var count: Int { offsets.count }

    func string(at index: Int) -> String? {
        guard index >= 0, index < offsets.count else {
            return nil
        }
        var p = base + offsets[index]
        if isUTF8 {
            func readLength() -> Int {
                let first = Int(data[p])
                p += 1
                if first & 0x80 != 0 {
                    let second = Int(data[p])
                    p += 1
                    return ((first & 0x7f) << 8) | second
                }
                return first
            }
            _ = readLength()
            let byteCount = readLength()
            guard p + byteCount <= data.count else {
                return nil
            }
            return String(bytes: data[p..<p + byteCount], encoding: .utf8)
        }
        var length = Int(data.u16(at: p))
        p += 2
        if length & 0x8000 != 0 {
            length = ((length & 0x7fff) << 16) | Int(data.u16(at: p))
            p += 2
        }
        guard p + length * 2 <= data.count else {
            return nil
        }
        return String(bytes: data[p..<p + length * 2], encoding: .utf16LittleEndian)
    }
}

/// One element of a binary XML document, with its attributes by name.
struct APKXMLElement {
    var name: String
    var attributes: [String: APKValue]
    /// Attributes whose value is a reference, by attribute name,
    /// for the ones callers resolve themselves.
    var children: [APKXMLElement] = []
}

/// Parses a binary XML document (AndroidManifest.xml, an adaptive
/// icon, a vector drawable) into its element tree.
func parseAPKBinaryXML(_ data: Data) -> APKXMLElement? {
    guard data.u16(at: 0) == 0x0003 else {
        return nil
    }
    let total = Int(data.u32(at: 4))
    var pool: APKStringPool?
    var stack: [APKXMLElement] = []
    var root: APKXMLElement?
    var offset = 8
    while offset + 8 <= total, offset + 8 <= data.count {
        let type = data.u16(at: offset)
        let size = Int(data.u32(at: offset + 4))
        guard size > 0 else {
            break
        }
        switch type {
        case 0x0001:
            pool = APKStringPool(data: data, at: offset)
        case 0x0102: // start element
            guard let pool,
                  let name = pool.string(at: Int(data.i32(at: offset + 20))) else {
                break
            }
            let attributeStart = Int(data.u16(at: offset + 24))
            let attributeSize = Int(data.u16(at: offset + 26))
            let attributeCount = Int(data.u16(at: offset + 28))
            var attributes: [String: APKValue] = [:]
            for i in 0..<attributeCount {
                let a = offset + 16 + attributeStart + i * attributeSize
                guard a + 20 <= data.count,
                      let key = pool.string(at: Int(data.i32(at: a + 4))) else {
                    continue
                }
                attributes[key] = apkValue(in: data, at: a + 12, pool: pool)
            }
            stack.append(APKXMLElement(name: name, attributes: attributes))
        case 0x0103: // end element
            guard let finished = stack.popLast() else {
                break
            }
            if var parent = stack.last {
                parent.children.append(finished)
                stack[stack.count - 1] = parent
            } else {
                root = finished
            }
        default:
            break
        }
        offset += size
    }
    return root ?? stack.first
}

/// The Res_value at `offset` (size, zero, type, data).
func apkValue(in data: Data, at offset: Int, pool: APKStringPool?) -> APKValue {
    let type = data[offset + 3]
    let value = data.u32(at: offset + 4)
    switch type {
    case 0x03:
        return .string(pool?.string(at: Int(value)) ?? "")
    case 0x01, 0x02:
        return .reference(value)
    case 0x10:
        return .integer(Int(Int32(bitPattern: value)))
    case 0x04:
        return .dimension(Float(bitPattern: value))
    case 0x05, 0x06:
        // A complex dimension: mantissa in the high 24 bits, a
        // radix selector in the next two.
        let mantissa = Float(Int32(bitPattern: value & 0xffffff00) >> 8)
        let radix: Float = [1.0 / 256, 1.0 / 32768, 1.0 / 8388608, 1.0 / 2147483648][Int((value >> 4) & 0x3)]
        return .dimension(mantissa * radix)
    case 0x12:
        return .boolean(value != 0)
    case 0x1c, 0x1d, 0x1e, 0x1f:
        return .color(value)
    default:
        return .other
    }
}

/// The manifest facts zContainer installs by.
struct APKManifest {
    var package: String?
    var label: String = ""
    var labelValue: APKValue?
    var versionName: String?
    var versionCode: Int = 0
    var iconResourceID: UInt32?

    init(data: Data) throws {
        guard let root = parseAPKBinaryXML(data), root.name == "manifest" else {
            throw APKPackageError.noManifest
        }
        if case .string(let value)? = root.attributes["package"] {
            package = value
        }
        if case .string(let value)? = root.attributes["versionName"] {
            versionName = value
        }
        if case .integer(let value)? = root.attributes["versionCode"] {
            versionCode = value
        }
        // versionCodeMajor lifts the code past 2^31 on newer APKs.
        if case .integer(let major)? = root.attributes["versionCodeMajor"] {
            versionCode = (major << 32) | (versionCode & 0xffffffff)
        }
        guard let application = root.children.first(where: { $0.name == "application" }) else {
            return
        }
        labelValue = application.attributes["label"]
        if case .string(let value)? = labelValue {
            label = value
        }
        if case .reference(let id)? = application.attributes["icon"] {
            iconResourceID = id
        }
    }
}

// MARK: - resources.arsc

/// resources.arsc: resource ids to strings, file paths and colors,
/// choosing the densest raster a config offers.
final class APKResources {
    private struct Package {
        var id: UInt32
        var typePool: APKStringPool?
        var keyPool: APKStringPool?
        /// type id -> configs
        var types: [UInt8: [Config]] = [:]
    }

    private struct Config {
        var density: Int
        /// The config's locale (2.0.0.50): language
        /// and country are the ResTable_config's
        /// two-byte codes, script its four-byte
        /// localeScript — empty when the config
        /// names none (the default config).
        var language: String
        var country: String
        var script: String
        var packageOffset: Int
        var entriesStart: Int
        var entryOffsets: [UInt32]

        /// How well this config's locale serves a
        /// Chinese desktop name (2.0.0.50):
        /// Simplified Chinese first, then any
        /// Chinese, then the default config, then
        /// the rest. An APK's label used to come
        /// from whichever config was densest, so
        /// Chinese apps showed their English names.
        var chineseRank: Int {
            if language == "zh" {
                if script == "Hans" || country == "CN" {
                    return 4
                }
                return 3
            }
            if language.isEmpty {
                return 2
            }
            return 1
        }
    }

    private let data: Data
    private var pool: APKStringPool?
    private var packages: [Package] = []

    init?(data: Data) {
        guard data.u16(at: 0) == 0x0002 else {
            return nil
        }
        self.data = data
        let total = Int(data.u32(at: 4))
        var offset = Int(data.u16(at: 2))
        while offset + 8 <= total, offset + 8 <= data.count {
            let type = data.u16(at: offset)
            let size = Int(data.u32(at: offset + 4))
            guard size > 0 else {
                break
            }
            if type == 0x0001 {
                pool = APKStringPool(data: data, at: offset)
            } else if type == 0x0200 {
                parsePackage(at: offset, size: size)
            }
            offset += size
        }
    }

    private func parsePackage(at offset: Int, size: Int) {
        var package = Package(id: data.u32(at: offset + 8))
        let typeStrings = Int(data.u32(at: offset + 268))
        let keyStrings = Int(data.u32(at: offset + 272))
        if typeStrings > 0 {
            package.typePool = APKStringPool(data: data, at: offset + typeStrings)
        }
        if keyStrings > 0 {
            package.keyPool = APKStringPool(data: data, at: offset + keyStrings)
        }
        var p = offset + Int(data.u16(at: offset + 2))
        let end = offset + size
        while p + 8 <= end, p + 8 <= data.count {
            let type = data.u16(at: p)
            let chunkSize = Int(data.u32(at: p + 4))
            guard chunkSize > 0 else {
                break
            }
            if type == 0x0201 {
                let headerSize = Int(data.u16(at: p + 2))
                let typeID = data[p + 8]
                let entryCount = Int(data.u32(at: p + 12))
                let entriesStart = Int(data.u32(at: p + 16))
                let configSize = Int(data.u32(at: p + 20))
                // ResTable_config: density is the u16 at +14,
                // language/country the two-byte codes at
                // +8/+10, localeScript the four bytes at
                // +36 (2.0.0.50).
                let density = configSize >= 16 ? Int(data.u16(at: p + 20 + 14)) : 0
                func code(at offset: Int, length: Int) -> String {
                    guard configSize >= offset + length else { return "" }
                    let bytes = (0..<length).map { data[p + 20 + offset + $0] }.filter { $0 != 0 }
                    return String(bytes: bytes, encoding: .ascii) ?? ""
                }
                let offsets = (0..<entryCount).map { data.u32(at: p + headerSize + 4 * $0) }
                package.types[typeID, default: []].append(
                    Config(
                        density: density,
                        language: code(at: 8, length: 2),
                        country: code(at: 10, length: 2),
                        script: code(at: 36, length: 4),
                        packageOffset: p, entriesStart: entriesStart, entryOffsets: offsets
                    )
                )
            }
            p += chunkSize
        }
        packages.append(package)
    }

    /// The entry a resource id names in the densest config that has
    /// it, or in the config `density` picks when given.
    private func entry(forResource id: UInt32) -> (package: Package, config: Config, entryOffset: Int)? {
        let packageID = (id >> 24) & 0xff
        let typeID = UInt8((id >> 16) & 0xff)
        let entryID = Int(id & 0xffff)
        guard let package = packages.first(where: { $0.id == packageID }) else {
            return nil
        }
        var best: (Config, Int)?
        for config in package.types[typeID] ?? [] {
            guard entryID < config.entryOffsets.count else {
                continue
            }
            let entryOffset = config.entryOffsets[entryID]
            guard entryOffset != 0xffffffff else {
                continue
            }
            if best == nil || config.density > best!.0.density {
                best = (config, Int(entryOffset))
            }
        }
        guard let best else {
            return nil
        }
        return (package, best.0, best.1)
    }

    /// The entry a resource id names in the config
    /// whose locale best serves a Chinese name
    /// (2.0.0.50), for string reads: the label an
    /// APK shows on the desktop is its Chinese one
    /// when it carries one.
    private func localeEntry(forResource id: UInt32) -> (package: Package, config: Config, entryOffset: Int)? {
        let packageID = (id >> 24) & 0xff
        let typeID = UInt8((id >> 16) & 0xff)
        let entryID = Int(id & 0xffff)
        guard let package = packages.first(where: { $0.id == packageID }) else {
            return nil
        }
        var best: (Config, Int)?
        for config in package.types[typeID] ?? [] {
            guard entryID < config.entryOffsets.count else {
                continue
            }
            let entryOffset = config.entryOffsets[entryID]
            guard entryOffset != 0xffffffff else {
                continue
            }
            if best == nil || config.chineseRank > best!.0.chineseRank {
                best = (config, Int(entryOffset))
            }
        }
        guard let best else {
            return nil
        }
        return (package, best.0, best.1)
    }

    /// The plain (non-bag) value a resource id holds
    /// in its best-locale config (2.0.0.50).
    private func localeValue(forResource id: UInt32) -> APKValue? {
        guard let (_, config, entryOffset) = localeEntry(forResource: id) else {
            return nil
        }
        let e = config.packageOffset + config.entriesStart + entryOffset
        let entrySize = Int(data.u16(at: e))
        let flags = data.u16(at: e + 2)
        guard flags & 0x0001 == 0 else {
            return nil
        }
        return apkValue(in: data, at: e + entrySize, pool: pool)
    }

    /// The plain (non-bag) value a resource id holds.
    func value(forResource id: UInt32) -> APKValue? {
        guard let (_, config, entryOffset) = entry(forResource: id) else {
            return nil
        }
        let e = config.packageOffset + config.entriesStart + entryOffset
        let entrySize = Int(data.u16(at: e))
        let flags = data.u16(at: e + 2)
        guard flags & 0x0001 == 0 else {
            return nil
        }
        return apkValue(in: data, at: e + entrySize, pool: pool)
    }

    /// The value a resource id holds, following references.
    func resolvedValue(forResource id: UInt32, depth: Int = 0) -> APKValue? {
        guard let value = value(forResource: id) else {
            return nil
        }
        if case .reference(let next) = value, depth < 4 {
            return resolvedValue(forResource: next, depth: depth + 1)
        }
        return value
    }

    func string(forResource id: UInt32) -> String? {
        // Strings resolve in the best-locale config
        // (2.0.0.50), references followed the same
        // way, so an APK's Chinese label wins over
        // its default one.
        var current = id
        for _ in 0..<5 {
            guard let value = localeValue(forResource: current) else {
                break
            }
            switch value {
            case .string(let string):
                return string
            case .reference(let next):
                current = next
            default:
                return nil
            }
        }
        if case .string(let value)? = resolvedValue(forResource: id) {
            return value
        }
        return nil
    }

    /// Every config's plain value for a resource id, densest last,
    /// so the icon renderer can prefer a raster over the adaptive
    /// XML the anydpi config names.
    func valuesByDensity(forResource id: UInt32) -> [(density: Int, value: APKValue)] {
        let packageID = (id >> 24) & 0xff
        let typeID = UInt8((id >> 16) & 0xff)
        let entryID = Int(id & 0xffff)
        guard let package = packages.first(where: { $0.id == packageID }) else {
            return []
        }
        var out: [(Int, APKValue)] = []
        for config in package.types[typeID] ?? [] {
            guard entryID < config.entryOffsets.count else {
                continue
            }
            let entryOffset = config.entryOffsets[entryID]
            guard entryOffset != 0xffffffff else {
                continue
            }
            let e = config.packageOffset + config.entriesStart + Int(entryOffset)
            let entrySize = Int(data.u16(at: e))
            let flags = data.u16(at: e + 2)
            guard flags & 0x0001 == 0 else {
                continue
            }
            out.append((config.density, apkValue(in: data, at: e + entrySize, pool: pool)))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// The color a resource id names, following references, with
    /// the two framework colors adaptive icons use by name.
    func color(forResource id: UInt32) -> UInt32? {
        if id == 0x0106000c {
            return 0xff000000
        }
        if id == 0x0106000b {
            return 0xffffffff
        }
        if case .color(let value)? = resolvedValue(forResource: id) {
            return value
        }
        return nil
    }
}

// MARK: - Little-endian reads

extension Data {
    func u16(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else {
            return 0
        }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func u32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else {
            return 0
        }
        return UInt32(self[offset])
            | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16
            | UInt32(self[offset + 3]) << 24
    }

    func i32(at offset: Int) -> Int32 {
        Int32(bitPattern: u32(at: offset))
    }
}
