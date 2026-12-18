//
//  SideStoreClient.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import OSLog
import Darwin

enum SideStoreIntentError: LocalizedError {
    case typeNotFound(String)
    case typeIsNotAppIntent(String)

    var errorDescription: String? {
        switch self {
        case .typeNotFound(let name):
            return "SideStore refresh intent type was not found: \(name)"
        case .typeIsNotAppIntent(let name):
            return "SideStore type is not an AppIntent: \(name)"
        }
    }
}

@available(iOS 17.0, *)
private func resolveType(_ mangledTypeName: String) throws -> any Any.Type {
    let bytes = Array(mangledTypeName.utf8)
    let resolvedType: Any.Type? = bytes.withUnsafeBufferPointer { buffer in
        guard let baseAddress = buffer.baseAddress else {
            return nil
        }

        // Swift exposes the runtime symbol swift_getTypeByMangledNameInContext
        // as _getTypeByMangledNameInContext. The name intentionally omits
        // the "$s" prefix, which is the form accepted for this module.
        return _getTypeByMangledNameInContext(
            baseAddress,
            UInt(buffer.count),
            genericContext: nil,
            genericArguments: nil
        )
    }

    guard let resolvedType else {
        throw SideStoreIntentError.typeNotFound(mangledTypeName)
    }

    return resolvedType
}

@available(iOS 17.0, *)
struct SideStoreIntentCaller {
    static let shared = SideStoreIntentCaller()
    
    // call this when a IntentContext already exists (when sidestore is loaded in LiveContainer itself)
    func callRefreshIntent(mangledTypeName: String) async throws {
        let resolvedType = try resolveType(mangledTypeName)
        guard let intentType = resolvedType as? any ProgressReportingIntent.Type else {
            throw SideStoreIntentError.typeIsNotAppIntent(mangledTypeName)
        }
        
        let intent = intentType.init()
        let _ = try await intent.perform()
    }
    
    // call this when no IntentContext exists (when sidestore is loaded in LiveProcess)
    func callRefreshIntent2(identifier: String, mangledTypeName: String, progressCallback: (Progress)->Void ) async throws {
        try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<(), any Error>) in
            let parent = PrivateIntentRunner.run(
                        identifier: identifier,
                        mangledTypeName: mangledTypeName
                    ) { result, error in
                        print("performAction result=\(String(describing: result)), " +
                              "error=\(String(describing: error))")
                        if let error {
                            c.resume(throwing: error)
                        } else {
                            c.resume()
                        }
                    }
            if let parent {
                progressCallback(parent)
            }
        }
    }
}

@available(iOS 17.0, *)
@objc extension SideStoreClient {
    @objc(performRefreshForRealWithIdentifier:mangledTypeName:server:)
    func performRefreshForReal(identifier: String, mangledTypeName: String, server: any RefreshServer) {
        Task {
            do {
                var obs: NSKeyValueObservation? = nil
                try await SideStoreIntentCaller.shared.callRefreshIntent2(identifier: identifier, mangledTypeName: mangledTypeName) { progress in
                    obs = progress.observe(\.fractionCompleted, options: [.new]) { progress, change in
                        if let newValue = change.newValue {
                            server.updateProgress(newValue)
                        }
                    }
                }
                obs?.invalidate()
                server.finish(nil)
            } catch {
                server.finish(error.localizedDescription)
            }
        }
    }

}

// MARK: - AppBootManager boot shim
//
// SideStore's AppBootManager.performBootSequence is a pure Swift
// method: the embedded SS binary exposes no Objective-C selector
// for it (verified against the framework's ObjC method lists).
// After a mid-session wireless pairing lands a new pairing file,
// the host re-seeds the pairing defaults and asks this shim to run
// the boot sequence again so minimuxer starts without an SS
// restart. Every step is verified before the call: the type must
// resolve by mangled name, the IMP at the known RVA must match the
// expected instruction words, and the shared instance's class must
// be the resolved type. Any mismatch returns a diagnostic string
// and nothing is called.

@_silgen_name("SSCallSwiftSelfMethod")
private func SSCallSwiftSelfMethod(_ imp: UnsafeMutableRawPointer, _ selfPtr: UnsafeMutableRawPointer)

@objc(SSBootShim)
final class SSBootShim: NSObject {
    // RVAs inside the embedded SideStoreApp.framework binary
    // (SideStore 0.7.0 as shipped in zContainer+SideStore).
    // performBootSequence entry and the AppBootManager.shared
    // storage slot, both located by disassembly. The instruction
    // check below makes a stale RVA fail closed after an SS update.
    private static let bootIMPOffset: UInt = 0x1DA060
    private static let sharedStorageOffset: UInt = 0x12534B0

    @objc static func triggerBoot() -> String {
        guard #available(iOS 17.0, *) else { return "unavailable: iOS < 17" }
        let bootType: Any.Type
        do {
            bootType = try resolveType("9SideStore14AppBootManagerC")
        } catch {
            return "unavailable: AppBootManager type not resolved (\(error.localizedDescription))"
        }
        let metadata = unsafeBitCast(bootType, to: UnsafeMutableRawPointer.self)
        var info = Dl_info()
        guard dladdr(metadata, &info) != 0, let base = info.dli_fbase else {
            return "unavailable: dladdr failed for AppBootManager metadata"
        }
        let baseAddr = UInt(bitPattern: base)
        let impAddr = baseAddr + bootIMPOffset
        let imp = UnsafeMutableRawPointer(bitPattern: impAddr)!
        // performBootSequence prologue: mov x0, x30 / ... /
        // stp x29, x30, [sp, #0x50] at +0xC.
        let word0 = imp.load(as: UInt32.self)
        let word3 = imp.load(fromByteOffset: 12, as: UInt32.self)
        guard word0 == 0xAA1E03E0, word3 == 0xA9057BFD else {
            return "unavailable: IMP instruction check failed (w0=\(String(word0, radix: 16)) w3=\(String(word3, radix: 16))), SS binary changed"
        }
        // Shared instance: storage slot first, Mirror fallback.
        var instance: UnsafeMutableRawPointer? = nil
        let slot = UnsafeMutableRawPointer(bitPattern: baseAddr + sharedStorageOffset)!
        let slotValue = UnsafeMutableRawPointer(bitPattern: slot.load(as: UInt.self))
        if let candidate = slotValue,
           let candidateClass = object_getClass(unsafeBitCast(candidate, to: AnyObject.self)),
           unsafeBitCast(candidateClass, to: UnsafeMutableRawPointer.self) == metadata {
            instance = candidate
        }
        if instance == nil {
            for child in Mirror(reflecting: bootType).children {
                if type(of: child.value) == bootType, let obj = child.value as? AnyObject {
                    instance = Unmanaged.passUnretained(obj).toOpaque()
                    break
                }
            }
        }
        guard let instance else {
            return "unavailable: AppBootManager shared instance not found"
        }
        SSCallSwiftSelfMethod(imp, instance)
        return "performBootSequence called"
    }
}
