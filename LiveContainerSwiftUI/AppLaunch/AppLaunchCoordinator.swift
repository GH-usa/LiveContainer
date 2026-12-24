//
//  AppLaunchCoordinator.swift
//  LiveContainerSwiftUI
//

import CryptoKit
import SwiftUI

/// Installs, launches, hides and removes the apps inside zContainer, whichever
/// screen asks. It is the delegate of every LCAppModel, so JIT launches and the
/// question about stopping multitasking apps work from any screen. It keeps
/// what its flows need to show (errors, questions, the JIT log, install
/// progress and the built-in browser), and the root view presents them with
/// `appLaunchPresentations(_:)`.
@MainActor
@Observable
final class AppLaunchCoordinator {
    /// The installed apps and the hidden-app state the flows work on.
    @ObservationIgnored let sharedModel: SharedModel

    /// Downloads the IPAs that install links point at. The installing
    /// icon's progress pie shows how far it has come.
    @ObservationIgnored let downloadHelper = DownloadHelper()

    /// Runs after every install, replace and removal, so what depends on the
    /// installed apps follows them. HomeRouter sets it to write the list of
    /// apps Zeus reads.
    @ObservationIgnored var onAppsChanged: @MainActor () -> Void = {}

    /// The error to show, as the person reads it, or nil when there is none.
    var errorMessage: String?

    /// A built-in JIT attach that failed (2.0.0.46): the
    /// guest it was for and the reason, shown with a
    /// retry instead of a bare error — a black window
    /// with no way forward was the old outcome.
    struct JITAttachFailure {
        let app: LCAppModel
        let reason: String
    }
    var jitAttachFailure: JITAttachFailure?

    /// Retries the failed JIT launch: the guest
    /// relaunches with JIT as it was opened.
    func retryJITAttachFailure() {
        guard let failure = jitAttachFailure else { return }
        jitAttachFailure = nil
        let app = failure.app
        Task {
            _ = await open(app, forceJIT: true, multitask: true)
        }
    }

    /// Whether an IPA is being installed: downloaded, unpacked, moved in and
    /// signed. Installs run one at a time. Install links that arrive meanwhile
    /// wait in onboarding's queue (HomeRouter), the queue's installs and IPAs
    /// picked in Files wait their turn (`waitForInstallTurn()`), and an
    /// install started some other way meanwhile, such as an itms-services
    /// link from the built-in browser or an `open-url` link, says zContainer
    /// is busy.
    var isInstalling = false
    /// Which claim of the install turn is current
    /// (2.0.0.52): a claim force-released as stuck
    /// bumps this, so its late ending can't clear the
    /// next install's claim.
    var installGeneration = 0
    /// When the running install last visibly did
    /// something, for the stuck-claim recovery.
    var installActivityAt = Date.distantPast
    /// Where the running install's download lands, so
    /// the recovery can watch it grow.
    var installDownloadURL: URL?
    /// Set when the person taps the installing icon to stop the install
    /// while it unpacks; the install stops at its next safe point.
    var installCancelRequested = false
    /// The Home Screen key of the installed app the current install
    /// replaces, once known: its icon carries the progress pie
    /// instead of a separate loading placeholder (2.0.0.9). Nil
    /// while the install is a genuinely new app, or before its
    /// target is known.
    var installingTargetKey: String?
    /// Whether any installed copy matches the installing app's
    /// bundle ID (2.0.0.12): an update or reinstall never
    /// spawns a separate placeholder icon, even while its
    /// target copy is still ambiguous or hidden — the pie
    /// rides the target icon once known, and only a genuinely
    /// new app gets the placeholder.
    var installingHasInstalledCopy = false
    /// Whether the installing app's bundle ID is known
    /// yet (2.0.0.96): a link install downloads before
    /// anything names its app, and the placeholder
    /// used to spawn for that whole phase even when
    /// the app was already installed — a second
    /// loading icon beside the real one, against the
    /// rule that an update rides its original icon.
    /// The placeholder now waits until the bundle ID
    /// is known and matched against the installed
    /// apps: a match puts the pie on the original
    /// icon, and only a genuinely new app, known to
    /// be new, gets the placeholder.
    var installingIdentityKnown = false
    /// The installing app's bundle ID, once known
    /// (2.0.0.114): the box guest's installs ride
    /// its alias icon, which no home key names, so
    /// the desktop matches the install to the alias
    /// by bundle ID and never spawns a placeholder
    /// beside it.
    var installingBundleIdentifier: String?
    /// The installing app's own icon and name, peeked
    /// from the IPA before unpacking
    /// (2.0.0.49): a new install stands on the
    /// desktop as its real icon under the progress
    /// pie, not a placeholder tile. Nil while the
    /// IPA is still downloading, when nothing local
    /// names the app yet.
    var installingIcon: UIImage?
    var installingName: String?
    /// Set by a silent SourceBox self-update: the new copy
    /// relaunches once the install lands (2.0.0.9).
    var relaunchAfterInstall = false
    /// The folder a self-update relaunches: the new copy on
    /// success, the old copy when the install fails before
    /// the swap (2.0.0.10) — SourceBox terminated itself to
    /// ask, so either way it comes back.
    var relaunchFolderAfterInstall: String?

    /// Relaunches an app once the install claim ends, so it
    /// opens as the desktop settles. The replaced copy's
    /// window state is purged first — dock entry, container
    /// registration and native window session — and the
    /// launch then asks for a window outright (2.0.0.22):
    /// 2.0.0.21 closed the stale registration and reopened
    /// through `open`, but the close was asynchronous and
    /// the wait watched only the container registration, so
    /// the relaunch still landed on the closing window's
    /// remains and the guest came back bare — no window
    /// chrome, no floating button — instead of the guest
    /// window a tap opens.
    func relaunchAfterInstallSettles(folder: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<100 where isInstalling {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let app = (sharedModel.apps + sharedModel.hiddenApps)
                .first(where: { $0.appInfo.relativeBundlePath == folder }) else {
                LCUtils.zcLog("[ZC] self-update relaunch \(folder): app not found, launching by folder")
                await launchAppWithBundleId(bundleId: folder, container: nil)
                return
            }
            let folderNames = app.uiContainers.map(\.folderName)
            // The presentation to restore, read before the
            // purge tears it down (2.0.0.27): an app that
            // was in a multitask window when its update
            // landed comes back in a multitask window,
            // whatever a post-install settings read says.
            let wasInMultitaskWindow = folderNames.contains {
                MultitaskManager.isUsing(container: $0) || MultitaskDockManager.shared.hasWindow(container: $0)
            }
            LCUtils.zcLog("[ZC] self-update relaunch \(folder) containers=\(folderNames) using=\(folderNames.filter { MultitaskManager.isUsing(container: $0) }) dock=\(folderNames.filter { MultitaskDockManager.shared.hasWindow(container: $0) }) wasWindowed=\(wasInMultitaskWindow)")
            for folderName in folderNames {
                MultitaskDockManager.shared.forceCloseWindow(container: folderName)
                if #available(iOS 16.1, *) {
                    MultitaskWindowManager.closeAppWindow(dataUUID: folderName)
                }
            }
            // Wait for every trace of the old window to clear:
            // the container registration, the dock entry and
            // the native window session. A launch that races
            // any of them can reconnect to the replaced copy's
            // session instead of opening a fresh window.
            func remains() -> Bool {
                folderNames.contains { folderName in
                    if MultitaskManager.isUsing(container: folderName) || MultitaskDockManager.shared.hasWindow(container: folderName) {
                        return true
                    }
                    if #available(iOS 16.1, *) {
                        return MultitaskWindowManager.hasWindowRemains(dataUUID: folderName)
                    }
                    return false
                }
            }
            // Session destruction is the slow trace: give
            // it ten seconds, because opening while the
            // old session still stands reconnects that
            // scene instead of making the fresh multitask
            // window the relaunch owes (2.0.0.27).
            for _ in 0..<200 where remains() {
                for folderName in folderNames {
                    MultitaskDockManager.shared.forceCloseWindow(container: folderName)
                    if #available(iOS 16.1, *) {
                        MultitaskWindowManager.closeAppWindow(dataUUID: folderName)
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            LCUtils.zcLog("[ZC] self-update relaunch \(folder) purged remains=\(remains())")
            // A windowed app relaunches into a window, asked
            // outright so no stale setting read can drop it to
            // the classic transform; a classic app keeps the
            // desktop tap path. An app that was in a
            // multitask window when the update landed
            // returns to one (2.0.0.27) even when its
            // per-app setting would now read otherwise.
            if app.appInfo.defaultClassicMode == 0 && (wasInMultitaskWindow || app.shouldLaunchInMultitaskMode) {
                do {
                    try await app.runApp(multitask: true, containerFolderName: app.uiSelectedContainer?.folderName)
                    LCUtils.zcLog("[ZC] self-update relaunch \(folder) window launch done")
                    // The mode restored, verified rather
                    // than assumed (2.0.0.27): the window
                    // counts as a multitask window only
                    // with its container registered and
                    // its dock entry standing.
                    try? await Task.sleep(for: .milliseconds(600))
                    let registered = folderNames.filter { MultitaskManager.isUsing(container: $0) }
                    let docked = folderNames.filter { MultitaskDockManager.shared.hasWindow(container: $0) }
                    LCUtils.zcLog("[ZC] self-update relaunch \(folder) mode check registered=\(registered) dock=\(docked)")
                } catch {
                    LCUtils.zcLog("[ZC] self-update relaunch \(folder) window launch failed: \(error.localizedDescription)")
                    errorMessage = error.localizedDescription
                }
            } else {
                LCUtils.zcLog("[ZC] self-update relaunch \(folder) via desktop open path")
                _ = await open(app)
            }
            // The relaunched window reuses the host's dock bar
            // (2.0.0.27): re-assert its presentation at the
            // configured width, whatever the purge's show/hide
            // churn left behind.
            MultitaskDockManager.shared.refreshPresentation()
        }
    }

    /// Stops the install under way: the download at once, or the unpack
    /// and signing at the next point where stopping loses nothing.
    /// During a batch install it stops the batch too: the
    /// files still queued don't start (2.0.0.50).
    func cancelInstall() {
        if batchInstallTotal > 0 {
            batchStopRequested = true
        }
        if downloadHelper.isDownloading {
            downloadHelper.cancel()
        } else {
            installCancelRequested = true
        }
    }

    /// How many files the batch install under way holds,
    /// and how many it has finished (2.0.0.50). Zero
    /// total means no batch.
    private(set) var batchInstallTotal = 0
    private(set) var batchInstallDone = 0
    @ObservationIgnored private var batchStopRequested = false

    /// Installs picked files one after another (2.0.0.50):
    /// each finishes — or fails — before the next
    /// starts, a failure never stops the queue, and
    /// the failures are reported together at the end
    /// instead of interrupting with an alert per file.
    /// Replace and update questions still ask per app,
    /// as they do for a single install.
    func installBatch(_ urls: [URL]) async {
        batchStopRequested = false
        batchInstallTotal = urls.count
        batchInstallDone = 0
        var failures: [String] = []
        for url in urls {
            if batchStopRequested {
                break
            }
            await startInstallApp(url)
            batchInstallDone += 1
            if let message = errorMessage {
                failures.append("\(url.lastPathComponent)：\(message)")
                errorMessage = nil
            }
            LCUtils.zcLog("[ZC] batch install \(batchInstallDone)/\(batchInstallTotal) \(url.lastPathComponent)")
        }
        let stopped = batchStopRequested
        batchInstallTotal = 0
        batchInstallDone = 0
        batchStopRequested = false
        if !failures.isEmpty {
            errorMessage = "批量安装\(stopped ? "已停止" : "完成")，\(failures.count) 个失败：\n" + failures.joined(separator: "\n")
        }
    }
    /// How far unpacking and signing the current IPA has come, from 0 to 1.
    var installProgress: Float = 0
    @ObservationIgnored private var installObserver: NSKeyValueObservation?

    /// The choices `installReplacePrompt` offers while it is open.
    private(set) var installOptions: [AppReplaceOption] = []
    /// Asks whether a new app replaces an installed app with its bundle ID.
    let installReplacePrompt = AppLaunchPrompt<AppReplaceOption>()
    /// The question `updatePrompt` asks while it is open.
    private(set) var updateConfirmation: AppUpdateConfirmation?
    /// Asks whether an installed app is replaced by another copy of it, such
    /// as "Update Delta 1.2 to 1.3?". True goes ahead.
    let updatePrompt = AppLaunchPrompt<Bool>()
    /// Asks whether to stop the multitasking apps to run an app the classic way.
    let runWhenMultitaskPrompt = AppLaunchPrompt<Bool>()
    /// Waits while a JIT enabler attaches to an app, and asks whether to launch it.
    let jitPrompt = AppLaunchPrompt<Bool>()
    /// What the JIT enabler has reported so far.
    private(set) var jitLog = ""

    /// The page the built-in browser shows.
    private(set) var webPageURL: URL?
    /// Whether the built-in browser is on screen.
    var isShowingWebPage = false

    /// Goes up by one each time an app asks to close the screen that shows its
    /// settings, which it does before it hides itself. Screens that show an
    /// app's settings close them when this changes.
    private(set) var appSettingsCloseRequests = 0

    /// Makes the coordinator the delegate of every app already loaded, and
    /// deletes what installs cut short left in tmp.
    init(sharedModel: SharedModel) {
        self.sharedModel = sharedModel
        for app in sharedModel.apps + sharedModel.hiddenApps {
            app.delegate = self
        }
        Self.removeLeftoverInstallFolders()
    }

    /// Carries out an app link, as HomeRouter hands them over.
    func handle(_ link: AppLink) {
        switch link {
        case let .install(address, silent, terminateRunning):
            // The request queues for its turn (2.0.0.52):
            // a link that arrives mid-install waits
            // instead of failing busy.
            let policy: AppInstallPolicy = silent ? .silentUpdate(terminateRunning: terminateRunning) : .ask
            Task {
                let generation = await claimInstallTurn()
                guard let url = validateInstallURL(urlStr: address) else {
                    endInstallTurn(generation)
                    return
                }
                await install(claimed: url, generation: generation, policy: policy)
            }
        case let .launch(bundleName, containerFolderName, url, forceJIT):
            Task { await launchAppWithBundleId(bundleId: bundleName, container: containerFolderName, urlStr: url, forceJIT: forceJIT) }
        case .openURL(let target):
            Task { await openWebView(urlString: target) }
        case .organizeDesktop:
            DesktopOrganizeChannel.shared.organizeFromLink()
        }
    }

    // MARK: Installing

    /// Installs from a link the person typed: an `itms-services://` link
    /// through its manifest, anything else as the IPA's own address.
    /// What was pasted is normalized first (.114): a link inside
    /// shared text, a plain local path, surrounding quotes and
    /// unencoded characters all used to read as an invalid link
    /// even when they named a real IPA, while the same package
    /// arriving by download installed by its contents.
    func install(fromAddress address: String) async {
        let normalized = Self.normalizedInstallAddress(address) ?? address
        if let url = URL(string: normalized) {
            LCUtils.zcLog("[ZC] install paste scheme=\(url.scheme?.lowercased() ?? "-") host=\(url.host ?? "-") ext=\(url.pathExtension.lowercased()) normalized=\(normalized != address)")
        }
        if let url = URL(string: normalized), url.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: normalized)
        } else {
            await installFromUrl(urlStr: normalized)
        }
    }

    /// The install address a pasted string names, or nil when it
    /// names none this can tell: the string itself when it's a
    /// web, file or itms-services address, a file URL for a plain
    /// absolute path, the first web link inside shared text, or
    /// the string with the characters a URL can't hold encoded.
    /// Percent escapes already in it are left as they are, so a
    /// signed link keeps its signature.
    private static func normalizedInstallAddress(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, let last = text.last, text.count > 1,
              (first == "\"" && last == "\"") || (first == "'" && last == "'")
                || (first == "<" && last == ">") {
            text = String(text.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else {
            return nil
        }
        if let url = URL(string: text),
           ["http", "https", "file", "itms-services"].contains(url.scheme?.lowercased() ?? "") {
            return text
        }
        if text.hasPrefix("/") {
            return URL(fileURLWithPath: text).absoluteString
        }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in detector.matches(in: text, range: range) {
                if let url = match.url,
                   ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                    return url.absoluteString
                }
            }
        }
        // A web address with characters URL(string:) refuses,
        // such as an unencoded Chinese file name or a space.
        if text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://") {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.insert(charactersIn: "%")
            return text.addingPercentEncoding(withAllowedCharacters: allowed)
        }
        return nil
    }

    /// Installs an IPA the person picked in Files once no other install runs,
    /// then deletes the copy the file importer made of it, however the install
    /// ended.
    func startInstallApp(_ fileUrl: URL) async {
        let generation = await claimInstallTurn()
        defer {
            endInstallTurn(generation)
        }
        // The picker's copy is usually readable as it is, but a
        // provider can hand over a security-scoped file instead
        // (.114): without the scope held through the unpack,
        // reading it failed and a real IPA reported as not one.
        // Starting access on an unscoped copy just returns false.
        let isAccessing = fileUrl.startAccessingSecurityScopedResource()
        LCUtils.zcLog("[ZC] install picked file=\(fileUrl.lastPathComponent) ext=\(fileUrl.pathExtension.lowercased()) readable=\(FileManager.default.isReadableFile(atPath: fileUrl.path)) scoped=\(isAccessing)")
        do {
            try await installIpaFile(fileUrl)
        } catch is CancellationError {
            // Stopped from the installing icon; nothing to report.
        } catch {
            errorMessage = error.localizedDescription
        }
        if isAccessing {
            fileUrl.stopAccessingSecurityScopedResource()
        }
        try? FileManager.default.removeItem(at: fileUrl)
    }

    /// Installs the app an `itms-services://` link or a manifest URL points at:
    /// reads the manifest, then installs its software package. Both have to be
    /// web addresses.
    func installFromPlist(urlStr: String) async {
        // Queues for its turn (2.0.0.52) instead of
        // failing busy; the manifest is read under
        // the claim, and the package installs in it.
        let generation = await claimInstallTurn()
        var claimed = true
        defer {
            if claimed {
                endInstallTurn(generation)
            }
        }
        if sharedModel.multiLCStatus == 2 {
            errorMessage = "lc.appList.manageInPrimaryTip".loc
            return
        }

        var plistUrlStr = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        if plistUrlStr.lowercased().hasPrefix("itms-services://") {
            guard let manifestURL = URLComponents(string: plistUrlStr)?.queryItems?.first(where: { $0.name == "url" })?.value else {
                errorMessage = "lc.appList.plistInvalidError".loc
                return
            }
            plistUrlStr = manifestURL
        }

        guard let plistUrl = URL(string: plistUrlStr), Self.isWebAddress(plistUrl) else {
            errorMessage = "lc.appList.urlInvalidError".loc
            return
        }

        do {
            let data = try await ZCDownloadEngine.shared.data(from: plistUrl, bypassCache: true)
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let items = plist["items"] as? [[String: Any]],
                  let assets = items.first?["assets"] as? [[String: Any]] else {
                errorMessage = "lc.appList.plistParseError".loc
                return
            }
            let ipaUrlStr = assets.lazy.compactMap { asset -> String? in
                guard asset["kind"] as? String == "software-package" else {
                    return nil
                }
                return asset["url"] as? String
            }.first
            guard let ipaUrlStr, let ipaURL = URL(string: ipaUrlStr), Self.isWebAddress(ipaURL) else {
                errorMessage = "lc.appList.plistNoIpaError".loc
                return
            }
            // The manifest names its app (2.0.0.47): an
            // update's progress can sit on the installed
            // icon from the download on, not only after
            // the unpack.
            let manifestBundleIdentifier = (items.first?["metadata"] as? [String: Any])?["bundle-identifier"] as? String
            claimed = false
            await install(claimed: ipaURL, generation: generation, expectedBundleIdentifier: manifestBundleIdentifier)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Installs the IPA at a web address, downloading it first, or at a file
    /// URL, such as an IPA opened with zContainer or shared to it. Any other
    /// scheme is turned away.
    func installFromUrl(urlStr: String, expectedBundleIdentifier: String? = nil) async {
        let generation = await claimInstallTurn()
        guard let installUrl = validateInstallURL(urlStr: urlStr) else {
            endInstallTurn(generation)
            return
        }
        await install(claimed: installUrl, generation: generation, expectedBundleIdentifier: expectedBundleIdentifier)
    }

    /// Says why an install from `urlStr` can't start (a secondary
    /// zContainer, or an address that is neither a file URL nor a
    /// web address) and returns nil, or returns its URL. The turn
    /// is claimed by `claimInstallTurn()` before this runs, so
    /// nothing starts between the check and the install.
    private func validateInstallURL(urlStr: String) -> URL? {
        if sharedModel.multiLCStatus == 2 {
            errorMessage = "lc.appList.manageInPrimaryTip".loc
            return nil
        }
        guard let installUrl = URL(string: urlStr), installUrl.isFileURL || Self.isWebAddress(installUrl) else {
            errorMessage = "lc.appList.urlInvalidError".loc
            return nil
        }
        return installUrl
    }

    /// Installs from a URL under the claim `generation` made, and
    /// ends the claim however the install ends.
    private func install(claimed installUrl: URL, generation: Int, policy: AppInstallPolicy = .ask, expectedBundleIdentifier: String? = nil) async {
        defer {
            endInstallTurn(generation)
        }
        noteInstallActivity()
        // A Zeus install names its app before the download, so
        // the progress pie can sit on the installed icon from
        // the start (2.0.0.9). A manifest names its app the
        // same way (2.0.0.47).
        if case let .fromZeus(bundleIdentifier, replacesFolder, _, _) = policy {
            installingIdentityKnown = true
            installingBundleIdentifier = bundleIdentifier
            installingTargetKey = installTargetKey(bundleIdentifier: bundleIdentifier, replacesFolder: replacesFolder)
        } else if let expectedBundleIdentifier {
            installingIdentityKnown = true
            installingBundleIdentifier = expectedBundleIdentifier
            installingTargetKey = installTargetKey(bundleIdentifier: expectedBundleIdentifier, replacesFolder: nil)
        }

        if installUrl.isFileURL {
            await installLocalIpa(installUrl, policy: policy)
            return
        }

        // A stable folder per address (2.0.0.74): the
        // download engine keys resume on (url,
        // destination), so the old per-attempt UUID
        // folder made every retry start over and threw
        // a finished package away when the install
        // after it failed. The folder now survives a
        // failure — chunks resume, a finished package
        // is reused after revalidation — and goes away
        // on success or when the person stops the
        // install; the launch sweep ages out the rest.
        let fileManager = FileManager.default
        let downloadFolder = Self.installDownloadFolder(for: installUrl)
        let destinationURL = downloadFolder.appending(path: "App.ipa", directoryHint: .notDirectory)
        var keepDownload = false
        defer {
            if !keepDownload {
                ZCDownloadEngine.shared.discard(destination: destinationURL)
                try? fileManager.removeItem(at: downloadFolder)
            }
        }
        do {
            try fileManager.createDirectory(at: downloadFolder, withIntermediateDirectories: true)
            installDownloadURL = destinationURL
            noteInstallActivity()
            if await Self.reusableDownload(at: destinationURL, in: downloadFolder, for: installUrl) {
                let bytes = (try? fileManager.attributesOfItem(atPath: destinationURL.path))?[.size] as? NSNumber
                LCUtils.zcLog("[ZC] install download reused url=\(installUrl.absoluteString) bytes=\(bytes?.int64Value ?? 0)")
                downloadHelper.downloadProgress = 1
                downloadHelper.downloadedSize = bytes?.int64Value ?? 0
                downloadHelper.totalSize = bytes?.int64Value ?? 0
            } else {
                try await downloadHelper.download(url: installUrl, to: destinationURL)
                noteInstallActivity()
                if downloadHelper.cancelled {
                    return
                }
                await Self.recordDownloadMetadata(in: downloadFolder, for: installUrl, destination: destinationURL)
            }
            let outcome = try await installIpaFile(destinationURL, policy: policy)
            // Keeping the installed copy keeps the
            // package too: changing one's mind within
            // the retention window shouldn't re-download.
            keepDownload = outcome.app == nil
            if keepDownload {
                Self.touchInstallFolder(downloadFolder)
            }
        } catch is CancellationError {
            // Stopped from the installing icon; the
            // download goes with it. Nothing to report.
        } catch let error as AppInstallError where error == .notIpaPackage || error == .noAppBundle {
            // The bytes themselves are the problem
            // (.114): a page served instead of the
            // package, or a ZIP with no app in it.
            // Retaining it poisoned every retry —
            // the reuse check happily reinstalled
            // the same page for 24 hours. Drop the
            // folder and the engine job (the defer
            // above) so the next attempt downloads
            // fresh.
            LCUtils.zcLog("[ZC] install link package rejected, retained download dropped url=\(installUrl.absoluteString) error=\(error.localizedDescription)")
            errorMessage = error.localizedDescription
        } catch {
            keepDownload = true
            Self.touchInstallFolder(downloadFolder)
            errorMessage = error.localizedDescription
        }
    }

    /// The stable download folder for an address: the
    /// first 16 hex digits of its SHA-256 under the
    /// install prefix, so retries of one address land
    /// on the engine's resume key (2.0.0.74).
    private static func installDownloadFolder(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        return FileManager.default.temporaryDirectory
            .appending(path: downloadFolderPrefix + name, directoryHint: .isDirectory)
    }

    /// What a finished install download remembers, so a
    /// retry can tell the package on disk is still the
    /// one its address serves (2.0.0.74).
    private struct InstallDownloadMetadata: Codable {
        var url: String
        var total: Int64
        var etag: String?
        var lastModified: String?
        var finishedAt: TimeInterval
    }

    private static let installDownloadRetention: TimeInterval = 24 * 3600

    private static func installMetadataURL(in folder: URL) -> URL {
        folder.appending(path: "InstallMeta.json", directoryHint: .notDirectory)
    }

    private static func loadDownloadMetadata(in folder: URL) -> InstallDownloadMetadata? {
        guard let data = try? Data(contentsOf: installMetadataURL(in: folder)) else {
            return nil
        }
        return try? JSONDecoder().decode(InstallDownloadMetadata.self, from: data)
    }

    /// Records a finished download's size and the
    /// server's validators, for the reuse check.
    private static func recordDownloadMetadata(in folder: URL, for url: URL, destination: URL) async {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber
        guard let total = bytes?.int64Value, total > 0 else {
            return
        }
        let head = await headInfo(for: url)
        let metadata = InstallDownloadMetadata(
            url: url.absoluteString, total: total,
            etag: head?.etag, lastModified: head?.lastModified,
            finishedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: installMetadataURL(in: folder), options: .atomic)
        }
        touchInstallFolder(folder)
    }

    /// Whether the package already in the folder can
    /// install without downloading again: it matches
    /// its recorded size, is inside the retention
    /// window, and still matches what its address
    /// serves when the server answers a HEAD. A
    /// mismatch discards the package and its engine
    /// job, so the download that follows is fresh; a
    /// server that doesn't answer leaves the package
    /// reusable inside its window, logged as such.
    private static func reusableDownload(at destination: URL, in folder: URL, for url: URL) async -> Bool {
        guard let metadata = loadDownloadMetadata(in: folder),
              metadata.url == url.absoluteString,
              metadata.total > 0,
              Date().timeIntervalSince1970 - metadata.finishedAt < installDownloadRetention,
              let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber,
              bytes.int64Value == metadata.total else {
            return false
        }
        // A retained file that isn't a ZIP is a page
        // an earlier attempt was served instead of
        // the package (.114): size and validators
        // still match it, so without this check the
        // reuse below reinstalled the page until
        // the retention window ran out. Discard it
        // and let this attempt download fresh.
        guard Self.hasZipMagic(at: destination) else {
            LCUtils.zcLog("[ZC] install download retained file is not a ZIP, discarding url=\(url.absoluteString) bytes=\(metadata.total) magic=\(Self.fileMagicHex(at: destination))")
            ZCDownloadEngine.shared.discard(destination: destination)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: installMetadataURL(in: folder))
            return false
        }
        guard let head = await headInfo(for: url) else {
            LCUtils.zcLog("[ZC] install download reuse unvalidated (HEAD failed) url=\(url.absoluteString)")
            return true
        }
        let mismatched = (head.total > 0 && head.total != metadata.total) ||
            (head.etag != nil && metadata.etag != nil && head.etag != metadata.etag) ||
            (head.lastModified != nil && metadata.lastModified != nil && head.lastModified != metadata.lastModified)
        if mismatched {
            LCUtils.zcLog("[ZC] install download stale, re-downloading url=\(url.absoluteString) recorded=\(metadata.total) served=\(head.total)")
            ZCDownloadEngine.shared.discard(destination: destination)
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: installMetadataURL(in: folder))
            return false
        }
        return true
    }

    /// A HEAD request's validators for an address, or
    /// nil when the server doesn't answer one.
    private static func headInfo(for url: URL) async -> (total: Int64, etag: String?, lastModified: String?)? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 15
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return (http.expectedContentLength,
                http.value(forHTTPHeaderField: "ETag"),
                http.value(forHTTPHeaderField: "Last-Modified"))
    }

    /// The first bytes of a file as hex, for the
    /// install log: a served web page reads
    /// 3c21… ("<!") or 3c68… ("<h") where an IPA
    /// reads 504b0304 ("PK\003\004") (.114).
    private nonisolated static func fileMagicHex(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "unreadable" }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 8)) ?? nil
        guard let head, !head.isEmpty else { return "empty" }
        return head.map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a file starts with a ZIP signature —
    /// a local file header, or the empty-archive /
    /// spanned markers. An IPA is a ZIP; anything
    /// else a link served is not installable (.114).
    private nonisolated static func hasZipMagic(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? nil
        guard let head, head.count == 4, head[0] == 0x50, head[1] == 0x4B else { return false }
        return (head[2] == 0x03 && head[3] == 0x04)
            || (head[2] == 0x05 && head[3] == 0x06)
            || (head[2] == 0x07 && head[3] == 0x08)
    }

    /// Marks a retained download folder as just used,
    /// so the launch sweep's age check keeps it.
    private static func touchInstallFolder(_ folder: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: folder.path)
    }

    /// What the folder each download goes in is named, before its
    /// address digest (a UUID before 2.0.0.74).
    private static let downloadFolderPrefix = "Install-"
    /// What the folder each install unpacks its IPA in is named, before its
    /// UUID.
    private nonisolated static let unpackFolderPrefix = "Unpack-"

    /// Deletes the download and unpack folders of installs that zContainer
    /// stopping cut short, such as iOS ending it halfway through unpacking a
    /// large IPA, since their own cleanup never ran. It also deletes what
    /// `moveToTmp(_:)` moved there and zContainer stopped before deleting:
    /// old apps a swap left behind, apps `AppBundleSwap.recover(in:)` cleared
    /// away at this launch, removed apps and their data, and containers
    /// removed and data deleted in an app's settings. Retained install
    /// downloads (2.0.0.74) are the exception: a stable per-address folder
    /// inside its retention window stays, so a retry after zContainer was
    /// stopped still resumes; past the window it goes, engine job and all.
    /// It runs before any install can start, so none of the folders it finds
    /// is in use; only the deleting happens in the background. Guest apps
    /// share tmp, so only folders named the way installs name them go.
    private static func removeLeftoverInstallFolders() {
        let tmp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
        var leftovers: [URL] = []
        var agedDownloads: [URL] = []
        for name in names {
            let folder = tmp.appending(path: name, directoryHint: .isDirectory)
            if isRetainedDownloadFolderName(name) {
                let modified = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.modificationDate] as? Date
                if let modified, Date().timeIntervalSince(modified) >= installDownloadRetention {
                    agedDownloads.append(folder)
                }
            } else if isInstallFolderName(name) {
                leftovers.append(folder)
            }
        }
        guard !leftovers.isEmpty || !agedDownloads.isEmpty else {
            return
        }
        Task.detached(priority: .utility) {
            let fileManager = FileManager()
            for url in leftovers {
                try? fileManager.removeItem(at: url)
            }
            for folder in agedDownloads {
                ZCDownloadEngine.shared.discard(
                    destination: folder.appending(path: "App.ipa", directoryHint: .notDirectory))
                try? fileManager.removeItem(at: folder)
            }
        }
    }

    /// Moves a folder zContainer is done with, such as the old app a replace
    /// leaves behind, into tmp under a name `removeLeftoverInstallFolders()`
    /// deletes, so the deleting can wait. It's one rename, never a copy.
    /// - Returns: Where the folder went, or nil when it couldn't be moved and
    ///   is still at `url`.
    nonisolated static func moveToTmp(_ url: URL) -> URL? {
        let target = FileManager.default.temporaryDirectory
            .appending(path: unpackFolderPrefix + UUID().uuidString, directoryHint: .isDirectory)
        let moved = url.withUnsafeFileSystemRepresentation { sourcePath in
            target.withUnsafeFileSystemRepresentation { targetPath in
                guard let sourcePath, let targetPath else {
                    return false
                }
                return rename(sourcePath, targetPath) == 0
            }
        }
        return moved ? target : nil
    }

    /// Whether a name in tmp is one an install gives its download or unpack
    /// folder: a prefix and a UUID.
    private static func isInstallFolderName(_ name: String) -> Bool {
        [downloadFolderPrefix, unpackFolderPrefix].contains { prefix in
            name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    /// Whether a name in tmp is a retained install
    /// download's stable folder (2.0.0.74): the
    /// download prefix and 16 lowercase hex digits.
    private static func isRetainedDownloadFolderName(_ name: String) -> Bool {
        guard name.hasPrefix(downloadFolderPrefix) else {
            return false
        }
        let suffix = name.dropFirst(downloadFolderPrefix.count)
        return suffix.count == 16 && suffix.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// Whether a URL is a web address, the only kind zContainer downloads.
    private static func isWebAddress(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    /// Installs an IPA from a file URL. When zContainer can't read the file
    /// itself, it tries the bookmark the share extension leaves, when it
    /// names this file, and then security-scoped access. An IPA in the Inbox
    /// is deleted afterwards. The caller marks the install as running.
    /// - Returns: How the install ended, `.cancelled` when it failed and
    ///   `errorMessage` says why.
    @discardableResult
    func installLocalIpa(_ fileURL: URL, policy: AppInstallPolicy = .ask) async -> AppInstallOutcome {
        var installUrl = fileURL
        let fm = FileManager.default
        // No extension gate (.114): a link install judges the
        // package by its contents in installIpaFile, and a local
        // file renamed .zip, left extensionless by the app that
        // shared it, or named by a provider's temporary name is
        // the same IPA. The old gate turned those away with
        // "please provide an IPA file" before anything read
        // them, and it ran before the bookmark below could
        // resolve the file's real name. Which files a link may
        // name at all stays InstallLinkPolicy's call.
        //
        // Access first, readability after: a file outside the
        // sandbox reads as unreadable until its security scope
        // starts, so checking first and starting only then
        // could also turn a shared IPA away. Starting access
        // on a file that needs none just returns false.
        var didStartAccessing = installUrl.startAccessingSecurityScopedResource()
        var usedSharedBookmark = false
        if !fm.isReadableFile(atPath: installUrl.path),
           let shared = InstallLinkPolicy.sharedFileBookmark(for: installUrl) {
            if didStartAccessing {
                installUrl.stopAccessingSecurityScopedResource()
                didStartAccessing = false
            }
            installUrl = shared.url
            didStartAccessing = shared.url.startAccessingSecurityScopedResource()
            usedSharedBookmark = true
        }
        LCUtils.zcLog("[ZC] install local file=\(installUrl.lastPathComponent) ext=\(installUrl.pathExtension.lowercased()) readable=\(fm.isReadableFile(atPath: installUrl.path)) scoped=\(didStartAccessing) sharedBookmark=\(usedSharedBookmark)")
        guard fm.isReadableFile(atPath: installUrl.path) || didStartAccessing else {
            errorMessage = "lc.appList.ipaAccessError".loc
            return .cancelled
        }
        defer {
            if didStartAccessing {
                installUrl.stopAccessingSecurityScopedResource()
            }
        }

        var outcome = AppInstallOutcome.cancelled
        do {
            outcome = try await installIpaFile(installUrl, policy: policy)
        } catch {
            errorMessage = error.localizedDescription
        }

        // zContainer's own copies go once installed: an Inbox
        // file iOS handed over, and the copy the share
        // extension leaves in the app group when the shared
        // item came as data with no file of its own (.114).
        // A cleanup failure only logs; it must not replace
        // the install's own result with a delete error.
        let inboxURL = URL.documentsDirectory.appendingPathComponent("Inbox")
        let shareInboxURL = LCSharedUtils.appGroupPath()?
            .appending(path: "LiveContainer/ShareInbox", directoryHint: .isDirectory)
        let folder = installUrl.deletingLastPathComponent().standardizedFileURL
        let isOwnCopy = folder == inboxURL.standardizedFileURL
            || (shareInboxURL.map {
                folder.deletingLastPathComponent() == $0.standardizedFileURL
            } ?? false)
        if isOwnCopy {
            do {
                try fm.removeItem(at: installUrl)
                if folder != inboxURL.standardizedFileURL {
                    try? fm.removeItem(at: folder)
                }
            } catch {
                LCUtils.zcLog("[ZC] install local cleanup failed file=\(installUrl.lastPathComponent) error=\(error.localizedDescription)")
            }
        }
        return outcome
    }

    /// Unpacks an IPA, moves its app into the Applications folder, patches and
    /// signs it, and adds it to the Home Screen. When an app with the same
    /// bundle ID is installed, `policy` decides what happens: the three-way
    /// question, or for an update from Zeus a one-tap one. A replaced app keeps
    /// its data and settings, and its folder is swapped in one step, so
    /// zContainer stopping halfway never loses the link to its data. A signing
    /// problem doesn't stop the install: the app stays unsigned and the problem
    /// is shown.
    /// - Returns: The app added or replaced, or `.cancelled` when the person
    ///   kept what was installed.
    /// - Throws: Why nothing was installed, such as an IPA without an app, or
    ///   an `AppInstallError`.
    @discardableResult
    func installIpaFile(_ url: URL, policy: AppInstallPolicy = .ask) async throws -> AppInstallOutcome {
        noteInstallActivity()
        // However the install ends, what depends on the installed apps
        // follows them.
        defer {
            refreshGuestURLSchemes()
            onAppsChanged()
        }
        let fm = FileManager()

        let overallProgress = Progress.discreteProgress(totalUnitCount: 100)
        installProgress = 0
        installObserver = overallProgress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = Float(progress.fractionCompleted)
            Task { @MainActor in
                self?.installProgress = fraction
            }
        }
        let decompressProgress = Progress.discreteProgress(totalUnitCount: 100)
        // Unpack 70, signing 20, the signature check after
        // it 10 (2.0.0.47): the check used to run with no
        // progress of its own, so the pie sat still for
        // the whole tail.
        overallProgress.addChild(decompressProgress, withPendingUnitCount: 70)

        // A folder of its own for each install, deleted however it ends, in
        // the background, since an app left in it can hold thousands of
        // files.
        let unpackFolder = fm.temporaryDirectory.appending(path: Self.unpackFolderPrefix + UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: unpackFolder, withIntermediateDirectories: true)
        defer { Task.detached(priority: .utility) { try? FileManager().removeItem(at: unpackFolder) } }

        let ipaBytes = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        // The magic names what actually landed
        // (.114): 504b0304 is a ZIP, 3c21/3c68 a
        // served web page. Logged before the peek
        // so a "no app bundle" failure can be told
        // apart from a page in ZCSS.log alone.
        let isZipPackage = Self.hasZipMagic(at: url)
        LCUtils.zcLog("[ZC] install start file=\(url.lastPathComponent) sizeMB=\(String(format: "%.1f", Double(ipaBytes?.uint64Value ?? 0) / 1048576)) magic=\(Self.fileMagicHex(at: url)) zip=\(isZipPackage)")
        // Name the app before unpacking (2.0.0.47): the
        // bundle ID is readable straight from the IPA, so
        // an update's progress sits on the installed
        // app's own icon from the first moment. The peek
        // also draws the app's real icon and name
        // (2.0.0.49), so a genuinely new app stands on
        // the desktop as itself under the pie instead
        // of a placeholder tile. A target a Zeus link
        // already named stands.
        let identity = await Self.peekInstallIdentity(url.path)
        if let peeked = identity.bundleIdentifier {
            installingBundleIdentifier = peeked
            // Match the bundle ID against the installed
            // apps first (2.0.0.96): a hit rides the
            // original icon, and only a miss is a new
            // app that may stand as a placeholder.
            installingIdentityKnown = true
            if installingTargetKey == nil {
                installingTargetKey = installTargetKey(bundleIdentifier: peeked, replacesFolder: nil)
            } else {
                installingHasInstalledCopy = (sharedModel.apps + sharedModel.hiddenApps)
                    .contains { $0.appInfo.bundleIdentifier() == peeked }
            }
            LCUtils.zcLog("[ZC] install identity bundleId=\(peeked) installedCopy=\(installingHasInstalledCopy) target=\(installingTargetKey ?? "-")")
        } else {
            // No identity peeked (.114): the unpack
            // below either finds the bundle (and
            // the progress moves to the installed
            // icon then) or the failure log names
            // what the package held instead.
            LCUtils.zcLog("[ZC] install identity peek missed file=\(url.lastPathComponent) zip=\(isZipPackage)")
        }
        installingIcon = identity.icon
        installingName = batchInstallTotal > 1 ? "\(identity.name)（\(batchInstallDone + 1)/\(batchInstallTotal)）" : identity.name
        let unpackStartedAt = Date()
        guard await Self.unpack(url.path, into: unpackFolder.path, progress: decompressProgress) == 0 else {
            LCUtils.zcLog("[ZC] install failed: unpack \(url.lastPathComponent) zip=\(isZipPackage) magic=\(Self.fileMagicHex(at: url))")
            // A non-ZIP that won't even unpack is
            // the served-page case (.114), typed
            // so a link install drops the retained
            // download instead of reusing it.
            if !isZipPackage {
                throw AppInstallError.notIpaPackage
            }
            // A real ZIP that won't unpack (.114): damaged,
            // refused entries, or no room. Saying "please
            // provide an IPA file" here blamed the person
            // holding a local IPA for the package's state.
            throw AppInstallError.unpackFailed
        }
        LCUtils.zcLog("[ZC] install unpack done file=\(url.lastPathComponent) seconds=\(String(format: "%.1f", Date().timeIntervalSince(unpackStartedAt)))")
        if installCancelRequested {
            throw CancellationError()
        }

        // An entry can itself be a symbolic link, and one here would point the
        // move, patch and signing below at another app's files.
        let isSymbolicLink = { (url: URL) in
            (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink
        }
        // The app bundle's layouts (.114): the
        // standard Payload/<App>.app, the same
        // under one wrapping folder (some packers
        // zip the folder holding Payload), and a
        // bare <App>.app at the root. The .app
        // suffix matches case-insensitively.
        // Every folder walked is checked for a
        // symbolic link first, as Payload was.
        func appBundle(in folder: URL) -> URL? {
            guard !isSymbolicLink(folder),
                  let contents = try? fm.contentsOfDirectory(atPath: folder.path) else {
                return nil
            }
            for name in contents.sorted() where name.lowercased().hasSuffix(".app") {
                let candidate = folder.appending(path: name, directoryHint: .isDirectory)
                if !isSymbolicLink(candidate) {
                    return candidate
                }
            }
            return nil
        }
        func payloadAppBundle(in folder: URL) -> URL? {
            guard !isSymbolicLink(folder),
                  let contents = try? fm.contentsOfDirectory(atPath: folder.path) else {
                return nil
            }
            // Payload itself, however the packer
            // cased it.
            for name in contents.sorted() where name.lowercased() == "payload" {
                if let found = appBundle(in: folder.appending(path: name, directoryHint: .isDirectory)) {
                    return found
                }
            }
            return nil
        }
        var appFolderPath = payloadAppBundle(in: unpackFolder) ?? appBundle(in: unpackFolder)
        if appFolderPath == nil,
           !isSymbolicLink(unpackFolder),
           let topLevel = try? fm.contentsOfDirectory(atPath: unpackFolder.path) {
            // One wrapping folder: <Wrap>/Payload/
            // <App>.app or <Wrap>/<App>.app.
            for name in topLevel.sorted() where !name.hasPrefix(".") {
                let wrap = unpackFolder.appending(path: name, directoryHint: .isDirectory)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: wrap.path, isDirectory: &isDirectory),
                      isDirectory.boolValue, !isSymbolicLink(wrap) else {
                    continue
                }
                if let found = payloadAppBundle(in: wrap) ?? appBundle(in: wrap) {
                    appFolderPath = found
                    break
                }
            }
        }
        guard let appFolderPath else {
            // Name what the package held (.114):
            // a served page unpacks to one stray
            // file, a wrong ZIP to its own tree —
            // either way the log now says which,
            // and the error tells the person the
            // page case apart from a real package
            // with no app in it.
            let topLevel = (try? fm.contentsOfDirectory(atPath: unpackFolder.path)) ?? []
            let payloadContents = (try? fm.contentsOfDirectory(
                atPath: unpackFolder.appending(path: "Payload", directoryHint: .isDirectory).path)) ?? []
            LCUtils.zcLog("[ZC] install no app bundle file=\(url.lastPathComponent) zip=\(isZipPackage) magic=\(Self.fileMagicHex(at: url)) top=\(topLevel.prefix(12).joined(separator: ",")) payload=\(payloadContents.prefix(12).joined(separator: ","))")
            throw isZipPackage ? AppInstallError.noAppBundle : AppInstallError.notIpaPackage
        }
        LCUtils.zcLog("[ZC] install app bundle found path=\(appFolderPath.path.replacingOccurrences(of: unpackFolder.path, with: "<unpack>"))")
        // zContainer writes an app's settings itself: the old app's for a
        // replace, its own defaults for a new app. Settings the IPA carries
        // would pick the app's data folders and bundle ID, so they go: an
        // LCAppInfo.plist, and the keys an old LiveContainer kept in
        // Info.plist, which reading the app moves into that file.
        let carriedSettings = appFolderPath.appending(path: "LCAppInfo.plist", directoryHint: .notDirectory)
        try? fm.removeItem(at: carriedSettings)
        var readAppInfo = LCAppInfo(bundlePath: appFolderPath.path)
        if fm.fileExists(atPath: carriedSettings.path) {
            try? fm.removeItem(at: carriedSettings)
            readAppInfo = LCAppInfo(bundlePath: appFolderPath.path)
        }
        guard let newAppInfo = readAppInfo,
              let bundleIdentifier = newAppInfo.bundleIdentifier() else {
            throw "lc.appList.infoPlistCannotReadError".loc
        }
        // The bundle ID is known: from here an update rides
        // its installed icon, never a placeholder (2.0.0.12).
        // The unpacked bundle also refreshes the peeked
        // name and icon (2.0.0.49), in case the peek
        // came up short.
        installingName = batchInstallTotal > 1 ? "\(newAppInfo.displayName() ?? "")（\(batchInstallDone + 1)/\(batchInstallTotal)）" : newAppInfo.displayName()
        if installingIcon == nil {
            installingIcon = newAppInfo.iconIsDarkIcon(false) ?? newAppInfo.iconIsDarkIcon(true)
        }
        installingIdentityKnown = true
        installingBundleIdentifier = bundleIdentifier
        if installingTargetKey == nil {
            installingTargetKey = installTargetKey(bundleIdentifier: bundleIdentifier, replacesFolder: nil)
        } else {
            installingHasInstalledCopy = (sharedModel.apps + sharedModel.hiddenApps)
                .contains { $0.appInfo.bundleIdentifier() == bundleIdentifier }
        }
        // An executable zContainer can't run, like an encrypted one, is turned
        // away before anything is asked about it, and before it could take
        // the place of a copy that works.
        if let problem = newAppInfo.executableProblem() {
            throw problem
        }
        // The bundle ID names the app's folder.
        let folderStem = bundleIdentifier.sanitizeNonACSII()
        guard Self.canNameFolder(folderStem) else {
            throw AppInstallError.invalidBundleIdentifier
        }
        // Patching opens whatever path the executable's name leads to, so the
        // name has to be one file right inside the app. Reading the app above
        // may have taken it from LCBundleExecutable, and reading it again
        // takes it from there once more if that change wasn't saved, so both
        // are checked.
        let unpackedInfo = NSDictionary(contentsOf: appFolderPath.appending(path: "Info.plist", directoryHint: .notDirectory))
        for key in ["CFBundleExecutable", "LCBundleExecutable"] {
            guard let value = unpackedInfo?[key] else {
                continue
            }
            guard let executable = value as? String,
                  !executable.isEmpty, executable != ".", executable != "..",
                  !executable.contains("/"), !executable.contains("\0") else {
                throw "lc.appList.infoPlistCannotReadError".loc
            }
        }

        let choice: AppReplaceOption?
        switch policy {
        case .ask:
            // The silent install mode (2.0.0.51):
            // an install the person starts replaces
            // the installed copy directly, batch
            // installs included. Several copies still
            // ask which, and Face ID still guards a
            // locked or hidden copy.
            if AppInstallMode.current == .silent {
                choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: nil, silent: true, terminateRunning: true)
            } else {
                choice = try await askWhereToInstall(newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem)
            }
        case let .fromZeus(expected, replacesFolder, silent, terminateRunning):
            guard bundleIdentifier == expected else {
                throw AppInstallError.bundleMismatch(expected: expected, found: bundleIdentifier)
            }
            choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: replacesFolder, silent: silent, terminateRunning: terminateRunning)
        case let .silentUpdate(terminateRunning):
            choice = try await updateTarget(for: newAppInfo, bundleIdentifier: bundleIdentifier, folderStem: folderStem, replacesFolder: nil, silent: true, terminateRunning: terminateRunning)
        }
        guard let choice else {
            return .cancelled
        }
        if installCancelRequested {
            throw CancellationError()
        }
        let appToReplace = choice.appToReplace
        // The progress pie moves onto the replaced app's icon
        // for the unpack and signing (2.0.0.9).
        installingTargetKey = appToReplace?.homeKey
        installingHasInstalledCopy = appToReplace != nil
        if let appToReplace {
            // The app may have opened while a question showed.
            try checkNotRunning(appToReplace)
            // The old icon stays on the Home Screen until the new copy, at its
            // path, is signed and takes its place below, so it mustn't launch
            // or sign it.
            appToReplace.isAppRunning = true
        }
        // Once replaced, the old model stands for an app that's gone, so it
        // stays marked: a tap still waiting on Face ID can't run it on the new
        // copy.
        var isOldAppReplaced = false
        defer {
            if !isOldAppReplaced {
                appToReplace?.isAppRunning = false
            }
        }

        let finalNewApp: LCAppInfo
        // The replaced app's settings as the new app takes them. Its icon still
        // works while the new app signs, so what changes on it then follows the
        // new app below.
        var settingsAtSwap: NSDictionary?
        let signSuccess: Bool
        let signError: String?
        // The app signs where it waits — the unpack folder for a new
        // app, the staged folder beside the old copy for a
        // replacement — and only takes its place on the Home Screen
        // once signing has finished, one way or the other. A death
        // mid-sign therefore leaves nothing half-signed behind: the
        // unpack folder goes with tmp, the staged folder is swept
        // at launch, and a replaced app keeps its working copy
        // (2.0.0.42).
        let signStartedAt = Date()
        if let appToReplace {
            settingsAtSwap = NSDictionary(dictionary: appToReplace.appInfo.info())
            let stagedApp = try await stageReplacement(of: appToReplace, withAppAt: appFolderPath)
            (signSuccess, signError) = await Self.patchAndSign(stagedApp, progress: overallProgress)
            LCUtils.zcLog("[ZC] install patch+sign+verify done bundle=\(bundleIdentifier) seconds=\(String(format: "%.1f", Date().timeIntervalSince(signStartedAt)))")
            finalNewApp = try await swapStagedReplacement(stagedApp, replacing: appToReplace)
        } else {
            newAppInfo.relativeBundlePath = choice.nameOfFolderToInstall
            if LCUtils.appGroupUserDefault.bool(forKey: "LCDontSignApp") {
                newAppInfo.dontSign = true
            }
            (signSuccess, signError) = await Self.patchAndSign(newAppInfo, progress: overallProgress)
            LCUtils.zcLog("[ZC] install patch+sign+verify done bundle=\(bundleIdentifier) seconds=\(String(format: "%.1f", Date().timeIntervalSince(signStartedAt)))")
            let outputFolder = LCPath.bundlePath.appending(path: choice.nameOfFolderToInstall, directoryHint: .isDirectory)
            try fm.moveItem(at: appFolderPath, to: outputFolder)
            guard let installedApp = LCAppInfo(bundlePath: outputFolder.path) else {
                throw "lc.appList.appInfoInitError".loc
            }
            installedApp.relativeBundlePath = choice.nameOfFolderToInstall
            finalNewApp = installedApp
        }
        LCUtils.zcLog("[ZC] install \(signSuccess ? "signed" : "sign failed") bundle=\(bundleIdentifier)\(signError.map { " error=\($0)" } ?? "")")
        if let appToReplace, let settingsAtSwap {
            Self.carryChanges(from: appToReplace.appInfo, since: settingsAtSwap, to: finalNewApp)
        }
        // The app stays installed, unsigned, when signing failed.
        if let signError {
            errorMessage = signSuccess ? "\("lc.appList.signSuccessWithError".loc)\n\n\(signError)" : signError.loc
        }

        let newAppModel: LCAppModel
        if let appToReplace {
            // It took the replaced app's settings before the swap, and what
            // changed on them while it signed.
            newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
            // One change to the list, so the Home Screen sees the app swapped
            // in place and its icon keeps its slot, rather than seeing it
            // leave and come back at the end.
            if appToReplace.uiIsHidden {
                Self.replace(appToReplace, with: newAppModel, in: &sharedModel.hiddenApps)
            } else {
                Self.replace(appToReplace, with: newAppModel, in: &sharedModel.apps)
            }
            // The emulator pickers list the new copy where the old one was.
            if finalNewApp.is32bitEmulator {
                Self.replace(appToReplace, with: newAppModel, in: &sharedModel.arm32EmuApps)
            } else {
                sharedModel.arm32EmuApps.removeAll { $0 == appToReplace }
            }
            isOldAppReplaced = true
            if relaunchAfterInstall, let folder = finalNewApp.relativeBundlePath {
                relaunchAfterInstall = false
                relaunchFolderAfterInstall = nil
                // Relaunch even when signing reported an error
                // (2.0.0.10): the launch path signs again, and
                // a self-update must not strand its app closed.
                relaunchAfterInstallSettles(folder: folder)
            }
            // An updated app wears the dot until it
            // opens again (2.0.0.52).
            UnopenedApps.shared.mark(newAppModel)
            return .replaced(newAppModel)
        }

        // New apps spoof their SDK version by default, and start with
        // the file-import and local-notification fixes on.
        finalNewApp.spoofSDKVersion = true
        finalNewApp.fixFilePickerNew = true
        finalNewApp.fixLocalNotification = true
        finalNewApp.installationDate = Date.now
        newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
        sharedModel.apps.append(newAppModel)
        if finalNewApp.is32bitEmulator {
            sharedModel.arm32EmuApps.append(newAppModel)
        }
        // A new app announces itself (2.0.0.47): the
        // desktop turns to the page it landed on, so
        // an install that filled onto a later page
        // doesn't read as a failure. Updates return
        // above and never turn the page.
        if let key = newAppModel.homeKey {
            NotificationCenter.default.post(
                name: Notification.Name("ZCNewAppInstalled"), object: nil,
                userInfo: ["homeKey": key]
            )
        }
        UnopenedApps.shared.mark(newAppModel)
        return .added(newAppModel)
    }

    /// Asks where an app goes when it's installed already, as every install
    /// but an update from Zeus does: in place of one of the copies, or as a
    /// new app in a folder of its own. Replacing a hidden app needs Face ID
    /// first. Choosing a copy checks it isn't open, and asks once more when
    /// the new app is older, since an app may not read data a newer version
    /// left.
    /// - Returns: The choice, or nil when the person kept what was installed.
    func askWhereToInstall(_ incoming: LCAppInfo, bundleIdentifier: String, folderStem: String) async throws -> AppReplaceOption? {
        var copies = sharedModel.apps.filter { $0.appInfo.bundleIdentifier() == bundleIdentifier }
        if copies.isEmpty {
            copies = sharedModel.hiddenApps.filter { $0.appInfo.bundleIdentifier() == bundleIdentifier }
            // Replacing a hidden app needs Face ID first.
            if !copies.isEmpty && !sharedModel.isHiddenAppUnlocked {
                guard try await LCUtils.authenticateUser() else {
                    return nil
                }
            }
        }

        let folderName = "\(folderStem).app"
        let isFolderTaken = FileManager.default.fileExists(atPath: LCPath.bundlePath.appending(path: folderName).path)
        guard isFolderTaken || !copies.isEmpty else {
            return AppReplaceOption(isReplace: false, nameOfFolderToInstall: folderName)
        }

        // The folder exists or the app is installed already: ask which copy
        // the new app replaces, if any.
        var options = [AppReplaceOption(isReplace: false, nameOfFolderToInstall: Self.uniqueFolderName(for: folderStem))]
        for app in copies {
            options.append(AppReplaceOption(isReplace: true, nameOfFolderToInstall: app.appInfo.relativeBundlePath, appToReplace: app))
        }
        guard let choice = await askWhichToReplace(options) else {
            return nil
        }
        guard let target = choice.appToReplace else {
            return choice
        }
        try checkNotRunning(target)
        let question = confirmation(forReplacing: target, with: incoming)
        if question.kind == .downgrade, !(await confirm(question)) {
            return nil
        }
        return choice
    }

    /// Shows the replace question with these choices and waits for the answer,
    /// which is nil when the person kept what was installed.
    func askWhichToReplace(_ options: [AppReplaceOption]) async -> AppReplaceOption? {
        noteInstallActivity()
        installOptions = options
        let answer = await installReplacePrompt.ask()
        noteInstallActivity()
        return answer
    }

    /// Asks whether to replace an installed app, and returns true only when
    /// the person went ahead.
    func confirm(_ confirmation: AppUpdateConfirmation) async -> Bool {
        noteInstallActivity()
        updateConfirmation = confirmation
        let answer = await updatePrompt.ask() ?? false
        noteInstallActivity()
        return answer
    }

    /// The folder a new app goes into: one named after its bundle ID, or a
    /// unique one when that's taken.
    func newAppFolderName(for folderStem: String) -> String {
        let folderName = "\(folderStem).app"
        if FileManager.default.fileExists(atPath: LCPath.bundlePath.appending(path: folderName).path) {
            return Self.uniqueFolderName(for: folderStem)
        }
        return folderName
    }

    /// A folder named after the bundle ID and the time, for a copy installed
    /// beside the others.
    private static func uniqueFolderName(for folderStem: String) -> String {
        "\(folderStem)_\(Int(CFAbsoluteTimeGetCurrent())).app"
    }

    /// Whether a bundle ID, already stripped to ASCII, can name the app's
    /// folder: 1 to 255 characters, with no slash, colon or NUL, not starting
    /// with a dot.
    private static func canNameFolder(_ folderStem: String) -> Bool {
        (1...255).contains(folderStem.count)
            && !folderStem.hasPrefix(".")
            && !folderStem.contains { $0 == "/" || $0 == ":" || $0 == "\0" }
    }

    /// Puts `newApp` where `oldApp` is in `apps` in one change, or at the end
    /// when `oldApp` isn't there.
    private static func replace(_ oldApp: LCAppModel, with newApp: LCAppModel, in apps: inout [LCAppModel]) {
        if let index = apps.firstIndex(of: oldApp) {
            apps[index] = newApp
        } else {
            apps.append(newApp)
        }
    }

    /// Patches a new app and signs it when it needs it, off the main actor:
    /// patching and listing the bundle for the signer read every file in it. the signer
    /// then signs on its own queue; its progress fills 20 units of
    /// `progress`, and the signature check after it fills the last 10
    /// (2.0.0.47), so the tail reports instead of sitting still.
    /// Returns whether it worked and what went wrong, if anything.
    @concurrent
    private nonisolated static func patchAndSign(_ app: LCAppInfo, progress: Progress) async -> (Bool, String?) {
        // The progress handler fires once for signing and
        // once for the check after it, from whichever
        // queue each runs on.
        final class ChildCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }
        let children = ChildCounter()
        return await withCheckedContinuation { continuation in
            app.patchExecAndSignIfNeed(completionHandler: { success, error in
                continuation.resume(returning: (success, error))
            }, progressHandler: { childProgress in
                if let childProgress {
                    progress.addChild(childProgress, withPendingUnitCount: children.next() == 1 ? 20 : 10)
                }
            }, forceSign: false)
        }
    }

    /// Unpacks an IPA off the main actor. Returns 0 when it worked.
    @concurrent
    private nonisolated static func unpack(_ path: String, into destination: String, progress: Progress) async -> Int32 {
        extract(path, destination, progress)
    }

    /// The bundle identifier inside an IPA, read without
    /// unpacking (2.0.0.47), off the main actor.
    @concurrent
    private nonisolated static func peekBundleIdentifier(_ path: String) async -> String? {
        ipaBundleIdentifier(path)
    }

    /// The installing app's identity, peeked from the
    /// IPA before unpacking (2.0.0.49): just enough of
    /// the bundle comes out to draw its icon the way
    /// an installed app's is drawn, so the desktop
    /// shows the real icon under the progress pie
    /// from the first moment. Falls back to the
    /// bundle-ID-only peek when the icon parts don't
    /// come out.
    @concurrent
    private nonisolated static func peekInstallIdentity(_ path: String) async -> (bundleIdentifier: String?, name: String?, icon: UIImage?) {
        let fm = FileManager.default
        let peekRoot = fm.temporaryDirectory.appending(path: "Peek-" + UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: peekRoot) }
        guard let bundlePath = ipaPeekBundle(path, peekRoot.path),
              let info = LCAppInfo(bundlePath: bundlePath) else {
            return (ipaBundleIdentifier(path), nil, nil)
        }
        let icon = info.iconIsDarkIcon(false) ?? info.iconIsDarkIcon(true)
        return (info.bundleIdentifier(), info.displayName(), icon)
    }

    // MARK: Removing

    /// Deletes an app's files and takes it off the Home Screen. With
    /// `deletingData`, its containers go too, with their keychain items;
    /// otherwise they stay, unused, for when the app comes back. A container
    /// in a folder the person picked elsewhere stays where it is, and a
    /// container that can't be deleted doesn't keep the others or the
    /// keychain items from going. An app being signed is left as it is.
    func uninstall(_ app: LCAppModel, deletingData: Bool) async {
        // An app being signed, to launch it or because an update is taking
        // its place, keeps its files, just as a tap on it does nothing then.
        // A replaced app's model stays marked, so a removal question left open
        // through its update can't delete the new copy now at its path.
        guard !app.isAppRunning else {
            return
        }
        // Nor one open in a multitasking window, which runs from these files.
        do {
            try checkNotRunning(app)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let appInfo = app.appInfo
        let containers = appInfo.containers
        defer {
            refreshGuestURLSchemes()
            onAppsChanged()
        }
        do {
            guard let bundlePath = appInfo.bundlePath() else {
                throw CocoaError(.fileNoSuchFile)
            }
            // The bundle leaves in one rename and is deleted in the
            // background, so the Home Screen doesn't wait for thousands of
            // files.
            if let removing = Self.moveToTmp(URL(filePath: bundlePath, directoryHint: .isDirectory)) {
                Task.detached(priority: .utility) {
                    try? FileManager().removeItem(at: removing)
                }
            } else {
                try FileManager.default.removeItem(atPath: bundlePath)
            }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        removeApp(app: app)

        guard deletingData else {
            return
        }
        for container in containers {
            let folderName = container.folderName
            // A shared app's containers are in the app group, which
            // `containerURL` knows. A folder name that isn't one folder in
            // the data folder, such as "../../Applications", would lead
            // outside it.
            let isOneFolder = !folderName.isEmpty && folderName != "." && folderName != ".."
                && !folderName.contains("/") && !folderName.contains("\0")
            if container.storageBookMark == nil, isOneFolder {
                if let removing = Self.moveToTmp(container.containerURL) {
                    Task.detached(priority: .utility) {
                        try? FileManager().removeItem(at: removing)
                    }
                } else {
                    try? FileManager.default.removeItem(at: container.containerURL)
                }
            }
            LCUtils.removeAppKeychain(dataUUID: folderName)
            sharedModel.appDataFolderNames.removeAll { $0 == folderName }
        }
    }

    /// Takes an uninstalled app off the Home Screen, after its files are gone.
    func removeApp(app: LCAppModel) {
        sharedModel.apps.removeAll { $0 == app }
        sharedModel.hiddenApps.removeAll { $0 == app }
        sharedModel.arm32EmuApps.removeAll { $0 == app }
    }

    // MARK: Launching

    /// Opens an app tapped on the Home Screen. When the app already runs in a
    /// multitasking window, that window comes forward. Otherwise a locked app
    /// asks for Face ID first, and the app runs: signed if it needs to be, then
    /// in a multitasking window or with zContainer turning into it, as its
    /// settings say, and with JIT when `forceJIT` asks, as Open with JIT does.
    /// `multitask` overrides the settings, as Open in Split Screen does.
    /// `willLaunch` runs just before zContainer turns into the app, after
    /// signing, so the Home Screen can zoom into it. Returns whether the app
    /// opened or came forward, which it doesn't when Face ID is cancelled or
    /// running it fails.
    @discardableResult
    func open(_ app: LCAppModel, forceJIT: Bool? = nil, multitask: Bool? = nil, alreadyAuthenticated: Bool = false, willLaunch: (@MainActor () async -> Void)? = nil) async -> Bool {
        // A locked or hidden app asks for Face ID before
        // anything else (2.0.0.98, Jonny): bringing its
        // running window forward used to skip the ask, so
        // a hidden app already in the dock opened from
        // anywhere — SourceBox included — with no check.
        // `alreadyAuthenticated` is the one showing that
        // just passed Face ID (search's Hidden section):
        // opening from it doesn't ask twice, and the
        // showing still ends as the app opens.
        let needsAuthentication = (app.appInfo.isLocked || app.appInfo.isHidden)
            && !sharedModel.isHiddenAppUnlocked && !alreadyAuthenticated
        if needsAuthentication {
            do {
                guard try await LCUtils.authenticateUser() else {
                    errorMessage = "zc.hidden.openAuthFailed".loc
                    return false
                }
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        // The showing ends as the app opens (2.0.0.98):
        // the guest in front is untouched, but search
        // and the other entries ask again next time.
        defer {
            if app.appInfo.isLocked || app.appInfo.isHidden {
                sharedModel.relockHiddenApps(reason: "opened locked/hidden app")
            }
        }

        if #available(iOS 16.0, *),
           let folderName = app.uiSelectedContainer?.folderName,
           MultitaskManager.isUsing(container: folderName) {
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: folderName)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: folderName)
            }
            if found {
                return true
            }
        }

        // Opening an app can quit zContainer to turn into it, which would cut
        // the install short.
        guard !isInstalling else {
            errorMessage = "zc.install.busy".loc
            return false
        }

        if app.uiIsShortcutApp {
            return await openShortcutApp(app)
        }

        do {
            try await app.runApp(multitask: multitask, forceJIT: forceJIT, willLaunch: willLaunch)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// 打开内置 SideStore：桌面图标、sidestore:// 链接与快捷指令
    /// 共用。进程切换前先跑 `willLaunch`（桌面缩放动画）。
    func openSideStore(urlStr: String? = nil, willLaunch: (@MainActor () async -> Void)? = nil) async {
        guard !isInstalling else {
            errorMessage = "zc.install.busy".loc
            return
        }
        await LCUtils.openSideStore(delegate: self, urlStr: urlStr, willLaunch: willLaunch)
    }

    /// Launches the app installed in the folder `bundleId`, as launch links and
    /// web clips ask — SourceBox's Open button among them, whether the box
    /// runs as a guest or beside zContainer. A locked or hidden app needs
    /// Face ID first. Hidden apps are always looked up (2.0.0.98, Jonny):
    /// Strict Hiding used to keep them out of the lookup altogether, so the
    /// box's Open failed with "app not found" even right after search had
    /// unlocked them. Now the shared unlock state decides: already unlocked
    /// opens at once, locked asks for Face ID here, and cancelling says so
    /// instead of failing as if the app weren't installed.
    func launchAppWithBundleId(bundleId: String, container: String?, urlStr: String? = nil, forceJIT: Bool? = nil) async {
        if bundleId.isEmpty {
            return
        }
        if bundleId == "builtinSideStore" {
            await openSideStore(urlStr: urlStr)
            return
        }
        // The key is normally the folder (relativeBundlePath);
        // SourceBox's hidden/locked open sends the bundle ID
        // instead, since the manifest withholds the folder.
        func matches(_ app: LCAppModel) -> Bool {
            app.appInfo.relativeBundlePath == bundleId
                || app.appInfo.bundleIdentifier() == bundleId
        }
        var appFound = sharedModel.apps.first(where: matches)
        var isFoundAppLocked = appFound?.appInfo.isLocked ?? false
        if appFound == nil {
            appFound = sharedModel.hiddenApps.first(where: matches)
            isFoundAppLocked = appFound != nil
        }

        guard let appFound else {
            errorMessage = "lc.appList.appNotFoundError".loc
            return
        }

        if isFoundAppLocked && !sharedModel.isHiddenAppUnlocked {
            do {
                guard try await LCUtils.authenticateUser() else {
                    errorMessage = "zc.hidden.openAuthFailed".loc
                    return
                }
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        // The showing ends as the app opens (2.0.0.98),
        // as in `open`: the guest is untouched, the
        // entries ask again next time.
        defer {
            if isFoundAppLocked {
                sharedModel.relockHiddenApps(reason: "external open of locked/hidden app")
            }
        }

        if appFound.uiIsShortcutApp {
            _ = await open(appFound, alreadyAuthenticated: true)
            return
        }

        do {
            try await appFound.runApp(multitask: nil, containerFolderName: container, urlStr: urlStr, forceJIT: forceJIT)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens a URL the way iOS would: an `itms-services` link installs its app,
    /// another app's URL scheme launches the installed app that declares it
    /// (after Face ID, when it is locked), and a web page opens in the built-in
    /// browser. A URL without a scheme is taken as https.
    func openWebView(urlString: String) async {
        guard var components = URLComponents(string: urlString), components.url != nil else {
            errorMessage = "lc.appList.urlInvalidError".loc
            return
        }
        if components.scheme?.isEmpty ?? true {
            components.scheme = "https"
        }
        guard let url = components.url, let scheme = components.scheme else {
            errorMessage = "lc.appList.urlInvalidError".loc
            return
        }

        if scheme.lowercased() == "itms-services" {
            await installFromPlist(urlStr: urlString)
            return
        }

        if scheme != "https" && scheme != "http" {
            // Hidden apps count here too (2.0.0.98): the
            // Face ID ask below is the gate, not being
            // left out of the lookup under Strict Hiding.
            let appListsToConsider = [sharedModel.apps, sharedModel.hiddenApps]
            let appToLaunch = appListsToConsider.joined().first { app in
                let schemes = app.appInfo.urlSchemes().map { Array($0) } ?? []
                return schemes.contains { ($0 as? String)?.lowercased() == scheme.lowercased() }
            }
            guard let appToLaunch else {
                errorMessage = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(scheme)
                return
            }

            if (appToLaunch.appInfo.isLocked || appToLaunch.appInfo.isHidden) && !sharedModel.isHiddenAppUnlocked {
                do {
                    guard try await LCUtils.authenticateUser() else {
                        errorMessage = "zc.hidden.openAuthFailed".loc
                        return
                    }
                } catch {
                    errorMessage = error.localizedDescription
                    return
                }
            }
            defer {
                if appToLaunch.appInfo.isLocked || appToLaunch.appInfo.isHidden {
                    sharedModel.relockHiddenApps(reason: "scheme open of locked/hidden app")
                }
            }

            do {
                try await appToLaunch.runApp(urlStr: url.absoluteString)
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }

        webPageURL = url
        if isShowingWebPage {
            // Close the browser and open it again on the new page.
            isShowingWebPage = false
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                isShowingWebPage = true
            }
        } else {
            isShowingWebPage = true
        }
    }
}

extension AppLaunchCoordinator: LCAppModelDelegate {
    func closeNavigationView() {
        appSettingsCloseRequests += 1
    }

    /// Moves an app between the Home Screen and the hidden apps after it was
    /// hidden or shown. A hidden app's URL schemes stop counting as zContainer's,
    /// unless an app on the Home Screen declares them too.
    func changeAppVisibility(app: LCAppModel) {
        if app.appInfo.isHidden {
            sharedModel.apps.removeAll { $0 == app }
            if !sharedModel.hiddenApps.contains(app) {
                sharedModel.hiddenApps.append(app)
            }
        } else {
            sharedModel.hiddenApps.removeAll { $0 == app }
            if !sharedModel.apps.contains(app) {
                sharedModel.apps.append(app)
            }
        }
        refreshGuestURLSchemes()
    }

    func jitLaunch(appName: String, classicMode: UInt) async {
        await jitLaunch(withScript: "", appName: appName, classicMode: classicMode)
    }

    /// Asks the JIT enabler set in Settings to attach to the app, shows its log
    /// while it works, and launches the app the classic way when the person
    /// taps Launch Now. Cancel stops waiting and forgets the app to launch.
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {
        // Built-in JIT attaches from inside the guest launch
        // (LCBootstrap), so there is no external tool to ask and
        // no wait page: launch straight away and let bootstrap
        // fail closed with the reason if the attach fails.
        if JITEnablerType.current == .BuiltIn {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return
        }
        jitLog = ""
        let enableJITTask = Task {
            _ = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { message in
                Task { @MainActor in
                    self.jitLog += "\(message)\n"
                }
            }
        }
        sharedModel.isJITModalOpen = true
        let shouldLaunch = await jitPrompt.ask() ?? false
        sharedModel.isJITModalOpen = false
        guard shouldLaunch else {
            UserDefaults.standard.removeObject(forKey: "selected")
            enableJITTask.cancel()
            return
        }
        LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
    }

    /// Asks the JIT enabler to attach to an app already running in a
    /// multitasking window, by its process ID: Zeus, or StikDebug or StosDebug,
    /// either installed on the iPhone or inside zContainer as a shared app.
    func jitLaunch(withPID pid: Int, withScript script: String?, app: LCAppModel) async {
        let appName = app.appInfo.displayName()
        let jitEnabler = JITEnablerType.current
        if jitEnabler == .Zeus {
            if !(await LCUtils.askZeusForJIT(withScript: script, pid: pid)) {
                errorMessage = LCUtils.zeusMissingForJIT
            }
            return
        }
        if jitEnabler == .BuiltIn {
            jitLog = ""
            let failure = await ZCJITModule.attach(pid: pid, scriptBase64: script) { line in
                Task { @MainActor in
                    self.jitLog += "\(line)\n"
                }
            }
            if let failure {
                // The failure is its own prompt with a
                // retry (2.0.0.46), not a bare error:
                // the guest has already been told to
                // stop waiting, so its window closes
                // and the retry reopens cleanly.
                LCUtils.zcLog("[ZC] JITBuiltin launch attach failed app=\(appName) pid=\(pid): \(failure)")
                jitAttachFailure = JITAttachFailure(app: app, reason: failure)
                // The guest window is closing behind the
                // prompt; make sure the floating button
                // survives the churn (2.0.0.52).
                HostHomeButtonController.shared.validateAndRestore()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    HostHomeButtonController.shared.validateAndRestore()
                }
            }
            return
        }
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        let encodedData = script?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)

        if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            let encoded = encodedData.map { "&script=\($0)" } ?? ""
            if jitEnabler == .StosDebugLC {
                guard hasSharedApp(withScheme: "stosdebug") else {
                    errorMessage = "StosDebug is not found. Please install it first and switch it to shared app."
                    return
                }
                if let url = URL(string: "stosdebug://enableJIT?bundleId=\(bundleIdentifier)&appName=\(appName)&pid=\(pid)&relaunchApp=false& forcePID=true\(encoded)") {
                    Task { await openWebView(urlString: url.absoluteString) }
                }
            } else if let url = URL(string: "stosdebug://enableJIT?bundleId=\(bundleIdentifier)&appName=\(appName)&pid=\(pid)&forcePID=true\(encoded)") {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            return
        }

        let encoded = encodedData.map { "&script-data=\($0)" } ?? ""
        guard let url = URL(string: "stikjit://enable-jit?bundle-id=\(bundleIdentifier)&pid=\(pid)\(encoded)") else {
            return
        }
        if jitEnabler == .StikJITLC {
            guard hasSharedApp(withScheme: "stikjit") else {
                errorMessage = "StikDebug is not found. Please install it first and switch it to shared app."
                return
            }
            Task { await openWebView(urlString: url.absoluteString) }
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool? {
        await runWhenMultitaskPrompt.ask()
    }

    /// Whether an app inside zContainer declares the URL scheme and can run
    /// here: in a secondary zContainer, only shared apps can.
    private func hasSharedApp(withScheme scheme: String) -> Bool {
        sharedModel.apps.contains { app in
            app.appInfo.urlSchemes().contains(scheme) && (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
        }
    }
}
