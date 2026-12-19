//
//  AppInstallPolicy.swift
//  LiveContainerSwiftUI
//

/// What an install does when the app is installed already.
enum AppInstallPolicy: Equatable, Sendable {
    /// Asks whether the app replaces one of the installed copies or installs
    /// as a new app, as installs from links, files and Files do.
    case ask

    /// Replaces the installed copy after a one-tap question, such as "Update
    /// Delta 1.2 to 1.3?", or installs the app as new without asking when no
    /// copy is installed. Only the requests Zeus leaves in the app group the
    /// two apps share install this way: no link makes one.
    ///
    /// `bundleIdentifier` is the app Zeus said it sent, and an IPA holding any
    /// other is turned away. `replacesFolder` is the folder of the copy to
    /// replace, when Zeus knows it. `silent` skips the one-tap question and
    /// `terminateRunning` closes the running copy's multitasking window
    /// before the swap (2.0.0.9); neither skips Face ID for a locked or
    /// hidden copy.
    case fromZeus(bundleIdentifier: String, replacesFolder: String?, silent: Bool, terminateRunning: Bool)

    /// An install link carrying `silent=1`: replaces the installed copy of
    /// the IPA's own bundle ID without the replace confirmation, or
    /// installs as new when no copy is installed. Several copies still ask
    /// which one, and a locked or hidden copy still asks for Face ID.
    /// `terminateRunning` closes the running copy's multitasking window
    /// before the swap instead of failing with "app is running".
    case silentUpdate(terminateRunning: Bool)

    /// zContainer updating its own ZCDroid core guest
    /// (2.0.0.30): replaces the installed core in place,
    /// closing its windows first, with no replace
    /// question and no Face ID. The hidden-app Face ID
    /// gate exists so an outside install cannot quietly
    /// replace a person's hidden or locked app; the
    /// core is zContainer's own infrastructure, its
    /// update is started by the person in ZCDroid
    /// settings (or by tapping an APK), and the core
    /// manager verifies the IPA's SHA-256 against the
    /// core manifest before this policy ever runs. An
    /// IPA holding any bundle ID but the core's is
    /// turned away. The swap itself is the ordinary
    /// in-place bundle swap: same folder, same
    /// container, signed in place, no re-registration.
    case hostCoreUpdate(bundleIdentifier: String)
}
