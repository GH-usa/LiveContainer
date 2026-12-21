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

}
