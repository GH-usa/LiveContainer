//
//  AppLink.swift
//  LiveContainerSwiftUI
//

import Foundation

/// A link that installs, launches or opens something in one of the apps inside
/// zContainer. HomeRouter reads these from the URLs zContainer is opened with,
/// and AppLaunchCoordinator carries them out. Zeus's `zeus-request` links,
/// which name what Zeus left in the app group the two apps share, aren't app
/// links: HomeRoute reads them.
enum AppLink: Equatable {
    /// Installs the IPA at this address, a web address or a file URL. Install
    /// links look like `zcontainer://install?url=<percent-encoded URL>`, the
    /// form Zeus uses to send a new app (also for `http://127.0.0.1`
    /// addresses) and the share sheet uses for an IPA shared to zContainer.
    /// Opening an .ipa file with zContainer makes one too. A link may only
    /// name a web address, the file the share extension bookmarked, or a file
    /// in the Inbox (`InstallLinkPolicy`). Any app can open one, so it asks
    /// before it replaces an app; updates from Zeus come as
    /// `zeus-request` links.
    ///
    /// A link may carry `silent=1` and `terminateRunning=1` (2.0.0.9, for
    /// source apps like 盒子 that install on the person's tap there): silent
    /// skips the replace confirmation, and terminateRunning closes the
    /// running copy's multitasking window before the swap. Neither skips
    /// Face ID for a locked or hidden copy, and an ambiguous set of copies
    /// still asks which one.
    case install(String, silent: Bool, terminateRunning: Bool)

    /// Launches the app installed in the folder `bundleName`, from
    /// `zcontainer://livecontainer-launch?bundle-name=<folder>`. The link may
    /// also name the container to use (`container-folder-name`), a URL for the
    /// app to open (`open-url`, Base64) and whether to wait for JIT (`jit`).
    case launch(bundleName: String, containerFolderName: String?, url: String?, forceJIT: Bool?)

    /// Opens a URL in the app that handles it, or a web page in the built-in
    /// browser, from `open-url` and `open-web-page` links. Their first query
    /// item holds the URL in Base64.
    case openURL(String)

    /// Tidies the desktop — apps by name, the dock
    /// untouched
    /// — from `zcontainer://organize-desktop`, the
    /// standalone organizer app's link (2.0.0.50).
    case organizeDesktop

    /// Reads the link from a URL zContainer was opened with. Returns nil for
    /// links that aren't app links, for app links that ask for nothing, such
    /// as `livecontainer-launch?bundle-name=ui`, which only brings up
    /// zContainer, and for install links naming an address
    /// `InstallLinkPolicy` turns away.
    init?(url: URL) {
        if url.isFileURL {
            self = .install(url.absoluteString, silent: false, terminateRunning: false)
            return
        }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch url.host?.lowercased() {
        case "open-web-page", "open-url":
            guard let encoded = queryItems.first?.value, !encoded.isEmpty,
                  let target = Self.decodeBase64(encoded) else {
                return nil
            }
            self = .openURL(target)
        case "livecontainer-launch":
            var bundleName: String?
            var bundleId: String?
            var containerFolderName: String?
            var target: String?
            var forceJIT: Bool?
            for item in queryItems {
                switch item.name {
                case "bundle-name":
                    bundleName = item.value ?? bundleName
                case "bundle-id":
                    bundleId = item.value ?? bundleId
                case "container-folder-name":
                    containerFolderName = item.value ?? containerFolderName
                case "jit":
                    forceJIT = switch item.value {
                    case "true": true
                    case "false": false
                    default: forceJIT
                    }
                case "open-url":
                    target = item.value.flatMap(Self.decodeBase64) ?? target
                default:
                    break
                }
            }
            // SourceBox opens hidden/locked guests by bundle-id
            // alone: the manifest withholds their folder, so no
            // bundle-name exists to send (2026-12-24).
            let launchKey = [bundleName, bundleId]
                .compactMap { $0 }
                .first { !$0.isEmpty && $0 != "ui" }
            guard let launchKey else {
                return nil
            }
            self = .launch(bundleName: launchKey, containerFolderName: containerFolderName, url: target, forceJIT: forceJIT)
        case "install":
            guard let address = queryItems.last(where: { $0.name == "url" && $0.value != nil })?.value,
                  InstallLinkPolicy.accepts(linkAddress: address) else {
                return nil
            }
            func flag(_ name: String) -> Bool {
                queryItems.contains { $0.name == name && ($0.value == "1" || $0.value?.lowercased() == "true") }
            }
            self = .install(address, silent: flag("silent"), terminateRunning: flag("terminateRunning"))
        case "organize-desktop":
            self = .organizeDesktop
        default:
            return nil
        }
    }

    /// The UTF-8 text a Base64 query value holds, or nil when it holds none.
    private static func decodeBase64(_ value: String) -> String? {
        guard let data = Data(base64Encoded: value) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
