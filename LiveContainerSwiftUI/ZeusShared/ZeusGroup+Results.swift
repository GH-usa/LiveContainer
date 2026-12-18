//
//  ZeusGroup+Results.swift
//  LiveContainerSwiftUI
//

import Foundation

extension ZeusGroup {
    /// Whether zContainer answered this request already.
    static func hasResult(for id: UUID) -> Bool {
        guard let root else {
            return false
        }
        return itemType(at: resultFile(for: id, in: root)) == .typeRegular
    }

    /// Writes zContainer's answer to a request, in one step, for Zeus to read
    /// the next time it becomes active. zContainer/ and Results/ are made
    /// again when they are missing or something else stands in their place.
    /// A failure is only logged: Zeus treats a request without an answer as
    /// unanswered until it expires.
    static func writeResult(_ result: ZeusRequestResult) {
        guard let root else {
            return
        }
        do {
            try prepareOwnFolder(ownFolder(in: root))
            try prepareOwnFolder(resultsFolder(in: root))
            let data = try makeEncoder().encode(result)
            guard data.count <= ZeusGroupLayout.maxResultSize else {
                NSLog("[LC] Didn't write the result of Zeus's request %@: it is %ld bytes", result.id.uuidString, data.count)
                return
            }
            try writeOwnFile(data, to: resultFile(for: result.id, in: root))
        } catch {
            NSLog("[LC] Couldn't write the result of Zeus's request %@: %@", result.id.uuidString, error.localizedDescription)
        }
    }

    /// The device UDID zContainer currently holds, as SideStore
    /// published it into the app group's defaults after pairing
    /// (or the person typed it into JIT settings). Read-only for
    /// guests; never logged.
    static var currentDeviceUDID: String? {
        let defaults = LCUtils.appGroupUserDefault
        for key in ["ZCDeviceUDID", "LCDeviceUDID"] {
            if let udid = defaults.string(forKey: key), udid.count >= 20 {
                return udid
            }
        }
        return nil
    }

    /// Rewrites zContainer/DeviceInfo.json with the current UDID
    /// and the time it was confirmed, so guests polling the file
    /// see a fresh answer. Returns whether a UDID was known.
    @discardableResult
    static func refreshDeviceInfo() -> Bool {
        guard let root, let udid = currentDeviceUDID else {
            return false
        }
        do {
            try prepareOwnFolder(ownFolder(in: root))
            let file = ownFolder(in: root).appending(path: ZeusGroupLayout.deviceInfoFileName, directoryHint: .notDirectory)
            let previous = (try? Data(contentsOf: file))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }?["udid"]
            let info: [String: String] = [
                "udid": udid,
                "updatedAt": ISO8601DateFormatter().string(from: .now),
            ]
            let data = try JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
            try writeOwnFile(data, to: file)
            if previous != udid {
                NSLog("[LC] DeviceInfo.json refreshed with a new UDID")
            }
            return true
        } catch {
            NSLog("[LC] Couldn't write DeviceInfo.json: %@", error.localizedDescription)
            return false
        }
    }

    /// Deletes results older than 7 days, which Zeus has read or stopped
    /// waiting for, and anything in Results/ that isn't a result. zContainer/
    /// or Results/ found as anything but a folder is removed, and made again
    /// by the next result.
    static func sweepResults(now: Date = .now) {
        guard let root else {
            return
        }
        let fileManager = FileManager.default
        let results = resultsFolder(in: root)
        for folder in [ownFolder(in: root), results] {
            guard let type = itemType(at: folder) else {
                return
            }
            guard type == .typeDirectory else {
                try? fileManager.removeItem(at: folder)
                return
            }
        }

        let names = (try? fileManager.contentsOfDirectory(atPath: results.path)) ?? []
        for name in names {
            let item = results.appending(path: name, directoryHint: .notDirectory)
            let found = attributes(at: item)
            let isResult = isResultName(name) && found?[.type] as? FileAttributeType == .typeRegular
            let writtenAt = found?[.modificationDate] as? Date ?? .distantPast
            if !isResult || now.timeIntervalSince(writtenAt) > ZeusGroupLayout.resultLifetime {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    /// Whether a name is one a result is written under: a request id with
    /// the result extension.
    private static func isResultName(_ name: String) -> Bool {
        let suffix = "." + ZeusGroupLayout.resultFileExtension
        return name.hasSuffix(suffix) && ZeusGroupRules.isRequestID(String(name.dropLast(suffix.count)))
    }
}
