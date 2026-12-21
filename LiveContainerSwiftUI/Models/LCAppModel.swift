import Foundation

/// What an app needs from the screens around it: JIT launches, the question
/// about stopping multitasking apps, and moving it when it is hidden or shown.
/// AppLaunchCoordinator is the delegate of every app.
@MainActor
protocol LCAppModelDelegate: AnyObject {
    /// Whether an install is running, which an app can't start during:
    /// zContainer would quit into it, cutting the install short, or sign it
    /// alongside the install.
    var isInstalling: Bool { get }
    func closeNavigationView()
    func changeAppVisibility(app : LCAppModel)
    func jitLaunch(appName: String, classicMode: UInt) async
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async
    func jitLaunch(withPID pid: Int, withScript script: String?, app: LCAppModel) async
    func showRunWhenMultitaskAlert() async -> Bool?
}

class LCAppModel: ObservableObject, Hashable {
    
    @Published var appInfo : LCAppInfo
    
    @Published var isAppRunning = false
    /// Goes up when the app's icons are cleared from the cache, so the views
    /// showing them draw them again.
    @Published var iconGeneration = 0
    @Published var isSigningInProgress = false
    @Published var signProgress = 0.0
    private var observer : NSKeyValueObservation?
    
    @Published var uiIsJITNeeded : Bool {
        didSet {
            appInfo.isJITNeeded = uiIsJITNeeded
        }
    }
    @Published var uiKeepScreenAwake : Bool {
        didSet {
            appInfo.zcKeepScreenAwake = uiKeepScreenAwake
            KeepScreenAwake.refresh()
        }
    }
    @Published var uiClassicMode : Bool {
        didSet {
            appInfo.classicMode = uiClassicMode
        }
    }
    @Published var uiIsHidden : Bool
    @Published var uiIsLocked : Bool
    @Published var uiIsShared : Bool
    @Published var uiDefaultDataFolder : String?
    @Published var uiContainers : [LCContainer]
    @Published var uiSelectedContainer : LCContainer?
    @Published var uiIs32bit : Bool
    @Published var uiIs32bitEmulator : Bool
    @Published var uiTweakFolder : String? {
        didSet {
            appInfo.tweakFolder = uiTweakFolder
        }
    }
    @Published var uiDoSymlinkInbox : Bool {
        didSet {
            appInfo.doSymlinkInbox = uiDoSymlinkInbox
        }
    }
    @Published var uiUseLCBundleId : Bool {
        didSet {
            appInfo.doUseLCBundleId = uiUseLCBundleId
        }
    }
    
    @Published var uiFixFilePickerNew : Bool {
        didSet {
            appInfo.fixFilePickerNew = uiFixFilePickerNew
        }
    }
    @Published var uiFixLocalNotification : Bool {
        didSet {
            appInfo.fixLocalNotification = uiFixLocalNotification
        }
    }
    @Published var uiFixBackgroundTaskIdentifiers : Bool {
        didSet {
            appInfo.fixBackgroundTaskIdentifiers = uiFixBackgroundTaskIdentifiers
        }
    }
    
    @Published var uiHideLiveContainer : Bool {
        didSet {
            appInfo.hideLiveContainer = uiHideLiveContainer
        }
    }
    /// Whether the Home button floats over the app while it runs.
    @Published var uiShowsHomeButton : Bool {
        didSet {
            appInfo.hideHomeButton = !uiShowsHomeButton
        }
    }
    @Published var uiTweakLoaderInjectFailed : Bool
    @Published var uiDontInjectTweakLoader : Bool {
        didSet {
            appInfo.dontInjectTweakLoader = uiDontInjectTweakLoader
        }
    }
    @Published var uiDontLoadTweakLoader : Bool {
        didSet {
            appInfo.dontLoadTweakLoader = uiDontLoadTweakLoader
        }
    }
    @Published var uiOrientationLock : LCOrientationLock {
        didSet {
            appInfo.orientationLock = uiOrientationLock
        }
    }
    /// The font this app's text is replaced with, as "family|file"
    /// (empty = the app's own fonts). The file is empty for built-in
    /// system fonts. ZCFontEngine reads the pair from guestAppInfo.
    @Published var uiZCFont : String {
        didSet {
            let parts = uiZCFont.split(separator: "|", maxSplits: 1).map(String.init)
            appInfo.zcFontName = parts.first ?? ""
            appInfo.zcFontFile = parts.count > 1 ? parts[1] : ""
        }
    }
    @Published var uiSelectedLanguage : String {
        didSet {
            appInfo.selectedLanguage = uiSelectedLanguage
        }
    }
    
    @Published var uiDontSign : Bool {
        didSet {
            appInfo.dontSign = uiDontSign
        }
    }
    
    @Published var jitLaunchScriptJs: String? {
        didSet {
            appInfo.jitLaunchScriptJs = jitLaunchScriptJs
        }
    }
    
    @Published var uiSelected32BitEmulator : String {
        didSet {
            appInfo.selected32BitEmulator = uiSelected32BitEmulator
        }
    }
    
    @Published var uiSpoofSDKVersion : Bool {
        didSet {
            appInfo.spoofSDKVersion = uiSpoofSDKVersion
        }
    }
    
    @Published var uiRemark : String {
        didSet {
            appInfo.remark = uiRemark
        }
    }
    
    @Published var uiIsMultitaskModeSpecificed : MultitaskSpecified {
        didSet {
            appInfo.multitaskSpecified = uiIsMultitaskModeSpecificed;
        }
    }
    
    public var bundleIdentifier: String {
        get {
            return appInfo.bundleIdentifier() ?? "?"
        }
    }
    
    public var version: String {
        get {
            return appInfo.version() ?? "?"
        }
    }
    
    public var displayName: String {
        get {
            return appInfo.displayName() ?? "?"
        }
    }
    
    public var shouldLaunchInMultitaskMode : Bool {
        get {
            if #available(iOS 16.0, *) {
                return uiIsMultitaskModeSpecificed == .yes ||
                (uiIsMultitaskModeSpecificed == .default && UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode"))
            } else {
                return false
            }
        }
    }
    
    @Published var supportedLanguages : [String]?
    
    weak var delegate : LCAppModelDelegate?
    
    init(appInfo : LCAppInfo, delegate: LCAppModelDelegate? = nil) {
        self.appInfo = appInfo
        self.delegate = delegate

        if !appInfo.isLocked && appInfo.isHidden {
            appInfo.isLocked = true
        }
        
        self.uiIsJITNeeded = appInfo.isJITNeeded
        self.uiKeepScreenAwake = appInfo.zcKeepScreenAwake
        self.uiClassicMode = appInfo.classicMode
        self.uiIsHidden = appInfo.isHidden
        self.uiIsLocked = appInfo.isLocked
        self.uiIsShared = appInfo.isShared
        self.uiSelectedLanguage = appInfo.selectedLanguage ?? ""
        self.uiDefaultDataFolder = appInfo.dataUUID
        self.uiContainers = appInfo.containers
        self.uiTweakFolder = appInfo.tweakFolder
        self.uiDoSymlinkInbox = appInfo.doSymlinkInbox
        self.uiOrientationLock = appInfo.orientationLock
        self.uiZCFont = (appInfo.zcFontName ?? "").isEmpty ? "" : "\(appInfo.zcFontName ?? "")|\(appInfo.zcFontFile ?? "")"
        self.uiIsMultitaskModeSpecificed = appInfo.multitaskSpecified
        self.uiUseLCBundleId = appInfo.doUseLCBundleId
        self.uiFixFilePickerNew = appInfo.fixFilePickerNew
        self.uiFixLocalNotification = appInfo.fixLocalNotification
        self.uiFixBackgroundTaskIdentifiers = appInfo.fixBackgroundTaskIdentifiers
        self.uiHideLiveContainer = appInfo.hideLiveContainer
        self.uiShowsHomeButton = !appInfo.hideHomeButton
        self.uiDontInjectTweakLoader = appInfo.dontInjectTweakLoader
        self.uiTweakLoaderInjectFailed = appInfo.info()["LCTweakLoaderCantInject"] as? Bool ?? false
        self.uiDontLoadTweakLoader = appInfo.dontLoadTweakLoader
        self.uiDontSign = appInfo.dontSign
        self.jitLaunchScriptJs = appInfo.jitLaunchScriptJs
        self.uiSelected32BitEmulator = appInfo.selected32BitEmulator ?? ""
        self.uiSpoofSDKVersion = appInfo.spoofSDKVersion
        self.uiRemark = appInfo.remark ?? ""
        self.uiIs32bit = appInfo.is32bit
        self.uiIs32bitEmulator = appInfo.is32bitEmulator
        for container in uiContainers {
            if container.folderName == uiDefaultDataFolder {
                self.uiSelectedContainer = container;
                break
            }
        }
    }
    
    static func == (lhs: LCAppModel, rhs: LCAppModel) -> Bool {
        return lhs === rhs
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
    
    // You should let LCAppModel.runApp to decide whether to run in multitask mode, but you may override the multitask parameter if necessary.
    // `willLaunch` runs just before zContainer turns into the app the classic way, after signing, so the Home Screen can zoom into it.
    func runApp(multitask: Bool? = nil, containerFolderName : String? = nil, bundleIdOverride : String? = nil, urlStr : String? = nil, forceJIT: Bool? = nil, willLaunch: (@MainActor () async -> Void)? = nil) async throws{
        if isAppRunning {
            return
        }
        // Opening clears the new-app dot (2.0.0.52).
        await UnopenedApps.shared.clear(self)
        if uiIsAPKApp {
            // An APK app opens through its Android runtime,
            // never as a guest; the coordinator routes it.
            return
        }
        if uiIsShortcutApp {
            // A shortcut opens its app outside zContainer;
            // the coordinator routes it.
            return
        }
        
        await MainActor.run {
            if uiContainers.isEmpty {
                // The first container takes the app's
                // bundle ID name (2.0.0.52).
                let newName = ContainerNaming.uniqueFolderName(bundleIdentifier: appInfo.bundleIdentifier(), isShared: uiIsShared)
                let newContainer = LCContainer(folderName: newName, name: newName, isShared: uiIsShared)
                uiContainers.append(newContainer)
                if uiSelectedContainer == nil {
                    uiSelectedContainer = newContainer;
                }
                appInfo.containers = uiContainers;
                newContainer.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount))
                appInfo.dataUUID = newName
                uiDefaultDataFolder = newName
            }
            if let containerFolderName {
                uiSelectedContainer = uiContainers.first { $0.folderName == containerFolderName } ?? uiSelectedContainer
            }
            // A model whose selected container never resolved (its
            // data UUID names no listed container) would fall
            // through the window branch below and turn into the
            // app the classic way (2.0.0.22): pick the data
            // folder's container, else the first, so a windowed
            // app stays windowed.
            if uiSelectedContainer == nil, !uiContainers.isEmpty {
                uiSelectedContainer = uiContainers.first { $0.folderName == uiDefaultDataFolder } ?? uiContainers.first
                if let picked = uiSelectedContainer {
                    LCUtils.zcLog("[ZC] runApp \(appInfo.displayName() ?? "?") selected container resolved to \(picked.folderName)")
                }
            }
        }
        var currentDataFolder = containerFolderName ?? uiSelectedContainer?.folderName

        let classicMode = appInfo.defaultClassicMode
        let multitask = classicMode == 0 ? (multitask ?? shouldLaunchInMultitaskMode) : false
        LCUtils.zcLog("[ZC] runApp \(appInfo.displayName() ?? "?") multitask=\(multitask) classic=\(classicMode) specified=\(uiIsMultitaskModeSpecificed.rawValue) container=\(currentDataFolder ?? "nil")")

        // SideStore's container folder name is empty (its home is
        // Documents/SideStore, resolved separately), but a window
        // needs a stable non-empty identity for bring-to-front,
        // the dock and scene persistence. Window mode uses the
        // bundle override as that identity; bootstrap ignores
        // selectedContainer for SideStore's home, so this changes
        // nothing about where its data lives.
        let isSideStoreWindow = multitask && bundleIdOverride == "builtinSideStore"
        if isSideStoreWindow {
            currentDataFolder = "builtinSideStore"
        }

        // MultitaskManager is changed only on the main thread, so read it there
        let isMultitasking = await MainActor.run { MultitaskManager.isMultitasking() }
        if isMultitasking || multitask,
           let currentDataFolder {
            if await bringExistingMultitaskWindowIfNeeded(dataUUID: currentDataFolder, urlScheme: urlStr) {
                return
            }
            
        }

        if await MainActor.run(body: { delegate?.isInstalling ?? false }) {
            throw "zc.install.busy".loc
        }
        
        // this is rerouted to bringing app to front, so not needed here?
//        if(MultitaskManager.isUsing(container: uiSelectedContainer!.folderName)) {
//            throw "lc.container.inUse".loc + "\n MultiTask"
//        }
        
        // if the selected container is in use (either other lc or multitask), open the host lc associated with it
        if
            let fn = uiSelectedContainer?.folderName,
            var runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: fn)
        {
            runningLC = (runningLC as NSString).deletingPathExtension
            
            var openURLComp = URLComponents()
            openURLComp.scheme = runningLC
            if let urlStr {
                openURLComp.host = "open-url"
                openURLComp.queryItems = [
                    URLQueryItem(name: "url", value: Data(urlStr.utf8).base64EncodedString())
                ]
            }
            if await UIApplication.shared.canOpenURL(openURLComp.url!) {
                await UIApplication.shared.open(openURLComp.url!)
                return
            }
        }
        
        // find a free lc to run non-multitasking shared app. If none, ask user if they want to terminate all multitasking apps
        // read again on the main thread: a multitasking app may have closed during the awaits above
        let isStillMultitasking = await MainActor.run { MultitaskManager.isMultitasking() }
        if isStillMultitasking && !multitask {
            if self.uiIsShared {
                var freeScheme: String? = nil
                LCUtils.forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                    freeScheme = scheme
                    shouldBreak = true
                }
                if let freeScheme {
                    LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                    LCUtils.appGroupUserDefault.set(self.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                    LCUtils.appGroupUserDefault.set(uiSelectedContainer?.folderName, forKey: "LCLaunchExtensionContainerName")
                    if let urlStr {
                        LCUtils.appGroupUserDefault.set(urlStr, forKey: "LCLaunchExtensionLaunchURL")
                    } else {
                        LCUtils.appGroupUserDefault.removeObject(forKey: "LCLaunchExtensionLaunchURL")
                    }
                    LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                    var launchURLComp = URLComponents()
                    launchURLComp.scheme = freeScheme
                    launchURLComp.host = "livecontainer-launch"
                    var queryItems: [URLQueryItem] = []
                    if let bundlePath = self.appInfo.relativeBundlePath {
                        queryItems.append(URLQueryItem(name: "bundle-name", value: bundlePath))
                    }
                    if let folderName = uiSelectedContainer?.folderName {
                        queryItems.append(URLQueryItem(name: "container-folder-name", value: folderName))
                    }
                    
                    launchURLComp.queryItems = queryItems
                    
                    if let url = launchURLComp.url {
                        await UIApplication.shared.open(url)
                    } else {
                        throw "Unable to build URL from launchURLComp???"
                    }
                    return
                }
            }
            
            guard let ans = await delegate?.showRunWhenMultitaskAlert(), ans else {
                return
            }
        }
        
        await MainActor.run {
            isAppRunning = true
        }
        defer {
            Task { await MainActor.run {
                isAppRunning = false
            }}
        }
        try await signApp(force: false)

        // LC launch order (2.0.0.6): the one-shot launch keys are
        // written immediately before the launch they belong to, never
        // before an await. Writing them before the launch zoom let a
        // kill inside the zoom persist `selected` and drag every
        // relaunch back into the guest. The timestamp lets bootstrap
        // tell a fresh write from a stale one.
        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit
        if let forceJIT {
            jitNeeded = forceJIT
        }
#if targetEnvironment(simulator)
        jitNeeded = false
#endif
        func writeLaunchKeys() {
            let selectedValue = bundleIdOverride ?? self.appInfo.relativeBundlePath
            UserDefaults.standard.set(selectedValue, forKey: "selected")
            // Built-in JIT's bootstrap gate reads this: forceJIT
            // guests (APK -> Husk) carry no isJITNeeded flag.
            if jitNeeded && JITEnablerType.current == .BuiltIn {
                LCUtils.appGroupUserDefault.set(selectedValue, forKey: "ZCBuiltInJITForceGuest")
            }
            if let urlStr {
                UserDefaults.standard.setValue(urlStr, forKey: "launchAppUrlScheme")
            }
            UserDefaults.standard.set(isSideStoreWindow ? "builtinSideStore" : uiSelectedContainer?.folderName, forKey: "selectedContainer")
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "selectedWrittenAt")
        }
        if jitNeeded {
            if multitask, #available(iOS 17.4, *) {
                // The C launch zoom plays before the
                // window spawns (2.0.0.57), as it does
                // on the classic path.
                await willLaunch?()
                writeLaunchKeys()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    LCUtils.launchMultitaskGuestApp(appInfo.displayName()) { pidNumber, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let pidNumber = pidNumber else {
                            continuation.resume(throwing: "Failed to obtain PID from LiveProcess")
                            return
                        }
                        Task {
                            if let scriptData = self.jitLaunchScriptJs, !scriptData.isEmpty {
                                await self.delegate?.jitLaunch(withPID: pidNumber.intValue, withScript: scriptData, app: self)
                            } else {
                                await self.delegate?.jitLaunch(withPID: pidNumber.intValue, withScript: nil, app: self)
                            }
                            continuation.resume()
                        }
                    }
                }
            } else {
                // Non-multitask JIT flow remains unchanged
                await willLaunch?()
                writeLaunchKeys()
                if let scriptData = jitLaunchScriptJs, !scriptData.isEmpty {
                    await delegate?.jitLaunch(withScript: scriptData, appName: self.appInfo.displayName(), classicMode: classicMode)
                } else {
                    await delegate?.jitLaunch(appName: self.appInfo.displayName(), classicMode: classicMode)
                }
            }
        } else if multitask, #available(iOS 16.0, *) {
            LCUtils.zcLog("[ZC] runApp \(appInfo.displayName() ?? "?") branch=window")
            // The C launch zoom plays before the
            // window spawns (2.0.0.57): without it
            // the window's first frame flashed
            // black over the desktop.
            await willLaunch?()
            writeLaunchKeys()
            try await LCUtils.launchMultitaskGuestApp(appInfo.displayName())
        } else {
            if #available(iOS 26.0, *), FileManager.default.fileExists(atPath: "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE") {
                let fileContents = "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE".data(using: .utf8)
                let fileURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("preloadLibraries.txt")
                try fileContents?.write(to: fileURL)
            }
            await willLaunch?()
            LCUtils.zcLog("[ZC] runApp \(appInfo.displayName() ?? "?") branch=classic")
            writeLaunchKeys()
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
        }
        
        await MainActor.run {
            // Record the launch time
            appInfo.lastLaunched = Date()
            // And the launch count the desktop
            // interface reports (2.0.0.51).
            AppLaunchCounts.recordLaunch(homeKey: homeKey)
            isAppRunning = false
        }
    }
    
    func forceResign() async throws {
        if isAppRunning {
            return
        }
        await MainActor.run {
            isAppRunning = true
        }
        defer {
            Task{ await MainActor.run {
                self.isAppRunning = false
            }}

        }
        try await signApp(force: true)
    }
    
    func signApp(force: Bool = false) async throws {
        var signError : String? = nil
        var signSuccess = false
        defer {
            Task{ await MainActor.run {
                self.isSigningInProgress = false
            }}
        }
        
        await withUnsafeContinuation({ c in
            appInfo.patchExecAndSignIfNeed(completionHandler: { success, error in
                signError = error;
                signSuccess = success;
                c.resume()
            }, progressHandler: { [self] signProgress in
                guard let signProgress else {
                    return
                }
                DispatchQueue.main.async {
                    self.isSigningInProgress = true
                }
                self.observer = signProgress.observe(\.fractionCompleted) { [weak self] progress, _ in
                    let fraction = progress.fractionCompleted
                    DispatchQueue.main.async {
                        self?.signProgress = fraction
                    }
                }
            }, forceSign: force)
        })
        if let signError {
            if !signSuccess {
                throw signError.loc
            }
        }
        
        // Guest-launch preflight for tweaks: verify the enabled
        // modules this guest will load and re-sign only the invalid
        // ones, before launch proceeds. Manual force-resign always
        // signs; a plain launch signs only with module auto-sign on.
        // Global tweaks load into every guest, with or without a
        // dedicated folder, so they are signed either way.
        if force || LCUtils.tweakAutoSignEnabled {
            let tweakBase = appInfo.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
            let preflight: () async throws -> Void = {
                if let tweakFolder = self.appInfo.tweakFolder {
                    // Dedicated folders load recursively.
                    try await LCUtils.signTweaks(tweakFolderUrl: tweakBase.appendingPathComponent(tweakFolder), force: force, recursive: true, includeDisabled: force, disableOnFailure: !force) { p in
                        Task{ await MainActor.run {
                            self.isSigningInProgress = true
                        }}
                    }
                }
                try await LCUtils.signTweaks(tweakFolderUrl: tweakBase, force: force, includeDisabled: force, disableOnFailure: !force) { p in
                    Task{ await MainActor.run {
                        self.isSigningInProgress = true
                    }}
                }
            }
            if force {
                // Manual force-resign is user-initiated: wait for it.
                try await preflight()
            } else {
                // 2.0.0.6: preflight gets an 8s budget on the launch
                // path. Signing must never wedge scene restore: on
                // timeout the launch proceeds (modules stay unloaded
                // this time) and signing finishes in the background.
                let signTask = Task { try await preflight() }
                let outcome: Result<Void, Error> = await withTaskGroup(of: Result<Void, Error>.self) { group in
                    group.addTask {
                        do {
                            try await signTask.value
                            return .success(())
                        } catch {
                            return .failure(error)
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        return .failure("tweak-autosign: preflight budget exceeded")
                    }
                    let first = await group.next() ?? .success(())
                    group.cancelAll()
                    return first
                }
                if case .failure(let error) = outcome {
                    LCUtils.zcLog("tweak-autosign: preflight failed for \(appInfo.displayName()): \(error.localizedDescription)")
                }
            }
        }
    }

    @MainActor
    func setLocked(newLockState: Bool) async {
        // if locked state in appinfo already match with the new state, we just the change
        if appInfo.isLocked == newLockState {
            return
        }
        
        if newLockState {
            appInfo.isLocked = true
        } else {
            // authenticate before cancelling locked state
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    uiIsLocked = true
                    return
                }
            } catch {
                uiIsLocked = true
                return
            }
            
            // auth pass, we need to cancel app's lock and hidden state
            appInfo.isLocked = false
            if appInfo.isHidden {
                await toggleHidden()
            }
        }
    }
    
    @MainActor
    func toggleHidden() async {
        delegate?.closeNavigationView()
        if appInfo.isHidden {
            appInfo.isHidden = false
            uiIsHidden = false
        } else {
            appInfo.isHidden = true
            uiIsHidden = true
        }
        delegate?.changeAppVisibility(app: self)
    }
    
    func loadSupportedLanguages() throws {
        let fm = FileManager.default
        if supportedLanguages != nil {
            return
        }
        supportedLanguages = []
        let fileURLs = try fm.contentsOfDirectory(at: URL(fileURLWithPath: appInfo.bundlePath()!) , includingPropertiesForKeys: nil)
        for fileURL in fileURLs {
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType == .typeDirectory && fileURL.lastPathComponent.hasSuffix(".lproj")) {
                supportedLanguages?.append(fileURL.deletingPathExtension().lastPathComponent)
            }
        }
        
    }
    
    private func bringExistingMultitaskWindowIfNeeded(dataUUID: String, urlScheme: String?) async -> Bool {
        guard #available(iOS 16.0, *) else { return false }
        return await MainActor.run {
            if let urlScheme {
                UserDefaults.standard.setValue(urlScheme, forKey: "launchAppUrlScheme")
            }
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: dataUUID)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: dataUUID)
            }
            if let urlScheme, !found  {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
            }
            return found
        }
    }
}
