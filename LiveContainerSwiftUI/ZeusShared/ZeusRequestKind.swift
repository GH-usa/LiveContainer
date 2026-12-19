//
//  ZeusRequestKind.swift
//  LiveContainerSwiftUI
//

import Foundation

/// What a request from Zeus sends.
enum ZeusRequestKind: String, Decodable, Sendable {
    /// An app to install, or to replace the copy zContainer holds with.
    case app
    /// Zeus's certificate, for zContainer to sign apps with.
    case certificate
    /// Asks zContainer to refresh zContainer/DeviceInfo.json with
    /// the device UDID it holds (2.0.0.9, for SourceBox's
    /// UDID-unlocked sources). Sends nothing; the answer is the
    /// file plus the usual result.
    case deviceInfo = "device-info"
    /// Asks zContainer to uninstall the app it names
    /// (2.0.0.23, for SourceBox's uninstall): the running
    /// copy's window closes first, then the bundle, its data
    /// containers and their keychain items go, as the Home
    /// Screen's own removal does. Sends no file.
    case uninstall

    /// The file next to request.json that carries what the request sends.
    /// A device-info request sends no file.
    var payloadFileName: String {
        switch self {
        case .app:
            ZeusGroupLayout.appPayloadFileName
        case .certificate:
            ZeusGroupLayout.certificatePayloadFileName
        case .deviceInfo, .uninstall:
            ""
        }
    }

    /// How long a request stays valid after Zeus wrote it: an app request a
    /// day, whether a link from Zeus names it or a rescan finds it, as long as
    /// Zeus waits for its answer, and a certificate request 15 minutes.
    func lifetime(fromLink: Bool) -> TimeInterval {
        switch self {
        case .app:
            fromLink ? ZeusGroupLayout.appRequestLinkLifetime : ZeusGroupLayout.appRequestRescanLifetime
        case .certificate, .deviceInfo, .uninstall:
            ZeusGroupLayout.certificateLifetime
        }
    }
}
