//
//  LCUtilsExtensions.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import LocalAuthentication

extension LCUtils {
    public static let appGroupUserDefault = UserDefaults.init(suiteName: LCSharedUtils.appGroupID()) ?? UserDefaults.standard

    /// SideStore 正在打开中（主线程独占，openSideStore 防重入）。
    @MainActor static var openingSideStore = false

    /// 上一次带 URL 打开 SideStore 的 URL 与时刻（主线程独占）：
    /// 冷启动分享时同一请求会从启动 URL 与 LCBootstrap 留下的
    /// 待办各到一次，短时间内同 URL 的第二次打开直接丢弃，
    /// 免得文件在 SideStore 里被重复投递。
    @MainActor static var lastSideStoreOpenURL: String?
    @MainActor static var lastSideStoreOpenDate: Date?

    /// Resolves a security-scoped bookmark, like the ones `bookmark(for:)` and the
    /// share extension make. 1 << 10 is NSURLBookmarkResolutionWithSecurityScope,
    /// which Swift doesn't offer on iOS.
    public static func resolveSecurityScopedBookmark(_ data: Data) throws -> URL {
        var isStale = false
        return try URL(
            resolvingBookmarkData: data,
            options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    /// 模块自动签名的开关（应用组 defaults，客体侧 Dyld/TweakLoader
    /// 读同一键）。默认开：registerDefaults 只登记默认值，不覆盖
    /// 用户已选的值；读不到时按开处理，与客体侧一致。
    public static let tweakAutoSignDefaultsKey = "ZCTweakAutoSign"

    public static var tweakAutoSignEnabled: Bool {
        (appGroupUserDefault.object(forKey: tweakAutoSignDefaultsKey) as? Bool) ?? true
    }

    public static func registerTweakAutoSignDefault() {
        appGroupUserDefault.register(defaults: [tweakAutoSignDefaultsKey: true])
    }

    /// 自动签名日志进 Documents/Logs/ZCSS.log，与客体诊断同一份。
    public static func zcLog(_ message: String) {
        ZCSideStoreSupport.log(message)
    }

    public static var hasSigningCertificate: Bool {
        LCSharedUtils.certificatePassword() != nil
    }

    /// 一次模块签名的结果：signedItems/failedItems 是模块条目
    /// （.dylib 文件或 .framework 目录），不是框架内二进制。
    public struct TweakSignResult {
        public var signedItems: [URL] = []
        public var failedItems: [URL] = []
        public var skippedNoCertificate = false
    }

    private struct TweakSignCandidate {
        let itemURL: URL
        let executableURL: URL
    }

    /// 收集可签的模块：.dylib 文件与 .framework 的主二进制。
    /// TweakLoader.dylib 是包内文件随宿主签名的符号链接，永不签。
    private static func collectTweakCandidates(items: [URL], recursive: Bool, includeDisabled: Bool) -> [TweakSignCandidate] {
        let fm = FileManager.default
        var result: [TweakSignCandidate] = []
        for item in items {
            let name = item.lastPathComponent
            if name == "TweakLoader.dylib" {
                continue
            }
            let disabled = name.hasSuffix(".disabled")
            if disabled && !includeDisabled {
                continue
            }
            let baseName = disabled ? String(name.dropLast(".disabled".count)) : name
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDirectory) else {
                continue
            }
            if isDirectory.boolValue {
                if baseName.hasSuffix(".framework") {
                    if let frameworkBundle = Bundle(url: item), let executableURL = frameworkBundle.executableURL {
                        result.append(TweakSignCandidate(itemURL: item, executableURL: executableURL))
                    }
                    // Frameworks nested inside a framework module
                    // (ZCJIT's StikJIT) need the host signature too.
                    let nestedDir = item.appendingPathComponent("Frameworks")
                    if let children = try? fm.contentsOfDirectory(at: nestedDir, includingPropertiesForKeys: nil) {
                        result += collectTweakCandidates(items: children, recursive: false, includeDisabled: includeDisabled)
                    }
                } else if recursive {
                    if let children = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil) {
                        result += collectTweakCandidates(items: children, recursive: true, includeDisabled: includeDisabled)
                    }
                }
            } else if baseName.hasSuffix(".dylib") {
                result.append(TweakSignCandidate(itemURL: item, executableURL: item))
            }
        }
        return result
    }

    /// 签名失败的模块改名 .disabled 停用（fail-closed）：不载入、
    /// 不反复弹 dlerr，日志留痕，用户可重新启用触发再签。
    private static func disableTweakItem(_ itemURL: URL) {
        let fm = FileManager.default
        guard !itemURL.lastPathComponent.hasSuffix(".disabled") else {
            return
        }
        let disabledURL = URL(fileURLWithPath: itemURL.path + ".disabled")
        do {
            if fm.fileExists(atPath: disabledURL.path) {
                try fm.removeItem(at: disabledURL)
            }
            try fm.moveItem(at: itemURL, to: disabledURL)
            zcLog("tweak-autosign: disabled after sign failure \(itemURL.lastPathComponent)")
        } catch {
            zcLog("tweak-autosign: disable failed \(itemURL.lastPathComponent): \(error.localizedDescription)")
        }
    }

    // 2.0.0.6 签名硬化：尝试次数按文件身份（路径+大小+mtime）
    // 持久化到应用组 defaults，签名开始前先落盘。同一内容最多
    // 签 2 次，之后标记 sign-failed 跳过并停用模块，绝不让签名
    // 循环卡住启动/场景恢复。
    private static let signAttemptsKey = "ZCSignAttempts"

    private static func signIdentity(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(size)|\(Int(mtime))"
    }

    private static func signAttempts() -> [String: Int] {
        (appGroupUserDefault.dictionary(forKey: signAttemptsKey) as? [String: Int]) ?? [:]
    }

    private static func recordSignAttempt(identity: String) {
        var attempts = signAttempts()
        attempts[identity] = (attempts[identity] ?? 0) + 1
        appGroupUserDefault.set(attempts, forKey: signAttemptsKey)
        appGroupUserDefault.synchronize()
    }

    /// 清理模块目录下遗留的 .zc-signing-* 临时文件（签名超时/被
    /// 杀的残留）。启动扫描与预检入口都先清扫。
    public static func sweepSigningTemps(in folder: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        var removed = 0
        for case let url as URL in enumerator {
            if url.lastPathComponent.contains(".zc-signing-") {
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                }
            }
        }
        if removed > 0 {
            zcLog("tweak-autosign: swept \(removed) signing temp file(s) in \(folder.lastPathComponent)")
        }
    }

    /// 签一批候选：签名有效的跳过（force 除外），签完逐个复验
    /// 库验证，仍无效的记失败。返回结果与 ZSign 的原始错误。
    /// 2.0.0.6：ZSign 回调永不触发时 20 秒超时按失败处理；
    /// 同一内容尝试上限 2 次，超限直接停用跳过。
    private static func signCandidates(_ candidates: [TweakSignCandidate], force: Bool, disableOnFailure: Bool, context: String, progressHandler: ((Progress) -> Void)?) async -> (result: TweakSignResult, error: Error?) {
        var result = TweakSignResult()
        var toSign: [TweakSignCandidate] = []
        for candidate in candidates {
            // Team match, not just library validation: a foreign
            // or ad-hoc signature passes F_CHECK_LV in this
            // development-signed host but is refused by a
            // LiveProcess appex, which is where the SideStore
            // window and the built-in JIT payload load modules
            // (2.0.0.20).
            if !force && checkCodeSignatureForHostTeam((candidate.executableURL.path as NSString).utf8String) {
                continue
            }
            if !force {
                let identity = signIdentity(for: candidate.executableURL)
                if (signAttempts()[identity] ?? 0) >= 2 {
                    zcLog("tweak-autosign: sign-failed (attempts exhausted) \(candidate.itemURL.lastPathComponent)")
                    result.failedItems.append(candidate.itemURL)
                    if disableOnFailure {
                        disableTweakItem(candidate.itemURL)
                    }
                    continue
                }
                recordSignAttempt(identity: identity)
            }
            toSign.append(candidate)
        }
        if toSign.isEmpty {
            return (result, nil)
        }

        for candidate in toSign {
            LCPatchAppBundleFixupARM64eSlice(candidate.executableURL)
        }

        var signError: Error? = nil
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await withUnsafeThrowingContinuation({ c in
                        let progress = signFilesWithZSign(with: toSign.map { $0.executableURL }) { success, error in
                            if(success) {
                                c.resume()
                                return
                            }

                            guard let error else {
                                c.resume()
                                return
                            }
                            c.resume(throwing: error)
                        }
                        if let progress {
                            progressHandler?(progress)
                        }
                    })
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                    throw "tweak-autosign: ZSign timed out after 20s"
                }
                // 先完成的任务决定结果；超时任务抛错后取消签名任务
                // （ZSign 后台可能仍在写，复验会按真实签名状态判定）。
                try await group.next()
                group.cancelAll()
            }
        } catch {
            signError = error
        }

        for candidate in toSign {
            if checkCodeSignatureForHostTeam((candidate.executableURL.path as NSString).utf8String) {
                result.signedItems.append(candidate.itemURL)
            } else {
                result.failedItems.append(candidate.itemURL)
                zcLog("tweak-autosign: sign failed (\(context)) \(candidate.itemURL.lastPathComponent)\(signError.map { ": \($0.localizedDescription)" } ?? "")")
                if disableOnFailure {
                    disableTweakItem(candidate.itemURL)
                }
            }
        }
        if !result.signedItems.isEmpty {
            let names = result.signedItems.map { $0.lastPathComponent }.joined(separator: ", ")
            zcLog("tweak-autosign: signed \(result.signedItems.count) (\(context)): \(names)")
        }
        return (result, signError)
    }

    /// 签指定模块条目（导入/启用时只签这一个）。无证书时跳过
    /// 不算失败，模块保持启用，等证书就绪后由启动预检补签。
    @discardableResult
    public static func signTweakItems(_ items: [URL], force: Bool = false, disableOnFailure: Bool = false, progressHandler: ((Progress) -> Void)? = nil) async -> TweakSignResult {
        guard hasSigningCertificate else {
            zcLog("tweak-autosign: skipped (no certificate) \(items.map { $0.lastPathComponent }.joined(separator: ", "))")
            var result = TweakSignResult()
            result.skippedNoCertificate = true
            return result
        }
        let candidates = collectTweakCandidates(items: items, recursive: true, includeDisabled: true)
        let (result, _) = await signCandidates(candidates, force: force, disableOnFailure: disableOnFailure, context: "items", progressHandler: progressHandler)
        return result
    }

    /// 签一个模块文件夹。recursive 深入子文件夹（客体专属文件夹
    /// 是递归载入的）；includeDisabled=false 时只签启用的模块。
    /// 返回本次实际签好的模块条目；有模块签完仍无效时抛错。
    @discardableResult
    public static func signTweaks(tweakFolderUrl: URL, force: Bool = false, recursive: Bool = false, includeDisabled: Bool = true, disableOnFailure: Bool = false, progressHandler: ((Progress) -> Void)? = nil) async throws -> [URL] {
        guard hasSigningCertificate else {
            return []
        }
        let fm = FileManager.default
        // Nothing to sign in a folder that isn't there: a disabled one, renamed
        // to .disabled and signed again once it's back, or one renamed or
        // deleted in Tweaks, which mustn't keep the apps set to it from opening.
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: tweakFolderUrl.path, isDirectory: &isFolder), isFolder.boolValue else {
            return []
        }
        sweepSigningTemps(in: tweakFolderUrl)

        let items = try fm.contentsOfDirectory(at: tweakFolderUrl, includingPropertiesForKeys: nil)
        let candidates = collectTweakCandidates(items: items, recursive: recursive, includeDisabled: includeDisabled)
        let (result, signError) = await signCandidates(candidates, force: force, disableOnFailure: disableOnFailure, context: tweakFolderUrl.lastPathComponent, progressHandler: progressHandler)
        if let signError {
            throw signError
        }
        if !result.failedItems.isEmpty {
            throw "tweak-autosign: \(result.failedItems.count) tweak(s) still invalid after signing"
        }
        return result.signedItems
    }

    /// 全量扫描：本地与应用组两个模块根，递归签所有启用的无效
    /// 模块。ZC 启动与模块页打开时调用，手动拷进来的模块靠它
    /// 免点强制签名。只记日志，不抛错。
    public static func autoSignScanTweaks(reason: String) async {
        guard tweakAutoSignEnabled else {
            return
        }
        guard hasSigningCertificate else {
            zcLog("tweak-autosign: scan (\(reason)) skipped (no certificate)")
            return
        }
        var folders = [LCPath.tweakPath]
        if LCPath.lcGroupTweakPath.standardizedFileURL != LCPath.tweakPath.standardizedFileURL {
            folders.append(LCPath.lcGroupTweakPath)
        }
        for folder in folders {
            do {
                _ = try await signTweaks(tweakFolderUrl: folder, recursive: true, includeDisabled: false, disableOnFailure: true)
            } catch {
                zcLog("tweak-autosign: scan (\(reason)) \(folder.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// 使用点签名（2.0.0.21）：内置 JIT 载荷被 LiveProcess
    /// 客体载入之前，同步把 ZCJIT 载荷副本按宿主团队签好。
    /// 启动扫描是异步的且有尝试上限，.20 真机上没赶在载入
    /// 前生效；这里在用之前签，且只签团队不对的（force 绕过
    /// 上限，不停用失败项）。无证书时跳过：包内 Frameworks
    /// 副本在安装时已按宿主团队签名，spawner 会回退到它。
    /// 汉化载荷自 2.0.0.29 起直接载入包内副本，不再需要
    /// 使用点签名。
    public static func ensureLiveProcessModulesSigned() async {
        guard hasSigningCertificate else {
            zcLog("point-of-use sign skipped (no certificate), bundled fallback armed")
            return
        }
        let fm = FileManager.default
        // The translator needs no point-of-use signing
        // (2.0.0.29): the host assist loads the bundled
        // Frameworks copy, which install signing already
        // gave the host team. The ZCJIT payload copy in
        // its ZCModules home is the fallback the spawner
        // signs here.
        var targets: [URL] = []
        if fm.fileExists(atPath: ZCJITModule.moduleURL.path) {
            targets.append(ZCJITModule.moduleURL)
        }
        guard !targets.isEmpty else {
            return
        }
        let candidates = collectTweakCandidates(items: targets, recursive: false, includeDisabled: false)
        let stale = candidates.filter {
            !checkCodeSignatureForHostTeam(($0.executableURL.path as NSString).utf8String)
        }
        guard !stale.isEmpty else {
            zcLog("point-of-use sign: modules already host-team signed")
            return
        }
        let (result, error) = await signCandidates(stale, force: true, disableOnFailure: false, context: "point-of-use", progressHandler: nil)
        for item in result.signedItems {
            zcLog("point-of-use sign ok \(item.lastPathComponent)")
        }
        for item in result.failedItems {
            zcLog("point-of-use sign failed \(item.lastPathComponent), bundled fallback armed")
        }
        if let error {
            zcLog("point-of-use sign error: \(error.localizedDescription)")
        }
    }
        
    private static func authenticateUser(completion: @escaping (Bool, Error?) -> Void) {
        // Create a context for authentication
        let context = LAContext()
        var error: NSError?

        // Check if the device supports biometric authentication
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            // Determine the reason for the authentication request
            let reason = "lc.utils.requireAuthentication".loc

            // Evaluate the authentication policy
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evaluationError in
                DispatchQueue.main.async {
                    if success {
                        // Authentication successful
                        completion(true, nil)
                    } else {
                        if let evaluationError = evaluationError as? LAError, evaluationError.code == LAError.userCancel || evaluationError.code == LAError.appCancel {
                            completion(false, nil)
                        } else {
                            // Authentication failed
                            completion(false, evaluationError)
                        }

                    }
                }
            }
        } else {
            // Biometric authentication is not available
            DispatchQueue.main.async {
                if let evaluationError = error as? LAError, evaluationError.code == LAError.passcodeNotSet {
                    // No passcode set, we also define this as successful Authentication
                    completion(true, nil)
                } else {
                    completion(false, error)
                }

            }
        }
    }
    
    public static func authenticateUser() async throws -> Bool {
        if DataManager.shared.model.isHiddenAppUnlocked {
            return true
        }
        
        var success = false
        var error : Error? = nil
        await withUnsafeContinuation { c in
            LCUtils.authenticateUser { success1, error1 in
                success = success1
                error = error1
                c.resume()
            }
        }
        if let error = error {
            throw error
        }
        if !success {
            return false
        }
        // Set before returning, not queued (2.0.0.98):
        // a relock racing in right after the ask — the
        // sheet dismissed, search closed — must not be
        // overwritten by a late unlock landing after it.
        await MainActor.run {
            DataManager.shared.model.isHiddenAppUnlocked = true
        }
        return true
    }
    
    public static func removeAppKeychain(dataUUID label: String) {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity].forEach {
          let status = SecItemDelete([
            kSecClass as String: $0,
            "alis": label,
          ] as CFDictionary)
          if status != errSecSuccess && status != errSecItemNotFound {
              //Error while removing class $0
              NSLog("[LC] Failed to find keychain items: \(status)")
          }
        }
    }
    
    public static func forEachInstalledLC(isFree: Bool, block: (String, inout Bool) -> Void) {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            if scheme == UserDefaults.lcAppUrlScheme() {
                continue
            }
            
            // Check if the app is installed
            guard let url = URL(string: "\(scheme)://"),
                  UIApplication.shared.canOpenURL(url) else {
                continue
            }
            
            // Check shared utility logic
            if isFree && LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            
            var shouldBreak = false
            block(scheme, &shouldBreak)
            
            if shouldBreak {
                break
            }
        }
    }
    
    /// Asks Zeus to start zContainer with JIT, as it starts its own apps:
    /// Zeus relaunches it with the debugger attached, through the iPhone's own
    /// services, and zContainer then opens the app waiting to launch. With
    /// `pid`, Zeus attaches to that process instead, an app running in a
    /// multitasking window. The link takes the form StikDebug's does, with the
    /// app's JIT script as base64. Returns whether Zeus could be opened.
    static func askZeusForJIT(withScript script: String?, pid: Int? = nil) async -> Bool {
        guard let url = zeusJITURL(script: script, pid: pid) else {
            return false
        }
        return await UIApplication.shared.open(url)
    }

    /// The link that asks Zeus for JIT, every value percent-encoded, as a
    /// script's base64 holds characters a query would otherwise misread.
    static func zeusJITURL(script: String?, pid: Int?) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func item(_ name: String, _ value: String) -> URLQueryItem {
            URLQueryItem(name: name, value: value.addingPercentEncoding(withAllowedCharacters: allowed))
        }
        var items = [item("bundle-id", Bundle.main.bundleIdentifier ?? "")]
        if let pid {
            items.append(item("pid", String(pid)))
        }
        if let script, !script.isEmpty {
            items.append(item("script-data", script))
        }
        var components = URLComponents()
        components.scheme = "zeus"
        components.host = "enable-jit"
        components.percentEncodedQueryItems = items
        return components.url
    }

    /// What zContainer says when Zeus, set to enable JIT, isn't there.
    static let zeusMissingForJIT = "Zeus isn't on this iPhone. Install Zeus, or choose another way to enable JIT in Settings > Advanced > JIT."

    public static func askForJIT(withScript script: String? = nil, appName: String? = nil, classicMode: UInt = 0, onServerMessage: ((String) -> Void)? = nil) async -> Bool {
        // if LiveContainer is installed by TrollStore
        let tsPath = "\(Bundle.main.bundlePath)/../_TrollStore"
        if (access((tsPath as NSString).utf8String, 0) == 0) {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return true
        }
        
        let groupUserDefaults = LCUtils.appGroupUserDefault
        let jitEnabler = JITEnablerType.current

        if jitEnabler == .Zeus {
            onServerMessage?("JIT acquisition will continue in Zeus.")
            if !(await askZeusForJIT(withScript: script)) {
                onServerMessage?(zeusMissingForJIT)
            }
            return false
        } else if(jitEnabler == .SideJITServer){
            guard
                  let sideJITServerAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress"),
                  let deviceUDID = groupUserDefaults.string(forKey: "LCDeviceUDID"),
                  !sideJITServerAddress.isEmpty && !deviceUDID.isEmpty else {
                return false
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                let launchJITUrlStr = "\(sideJITServerAddress)/\(deviceUDID)/\(Bundle.main.bundleIdentifier ?? "")"
                guard let launchJITUrl = URL(string: launchJITUrlStr) else { return false }
                onServerMessage?("Contacting SideJITServer at \(sideJITServerAddress)...")
                let data = try await ZCDownloadEngine.shared.data(from: launchJITUrl)
                onServerMessage?(String(decoding: data, as: UTF8.self))
                
            } catch {
                onServerMessage?("Failed to contact SideJITServer: \(error)")
            }
            
            return false
        } else if (jitEnabler == .JITStreamerEBLegacy) {
            var JITStresmerEBAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress") ?? ""
            if JITStresmerEBAddress.isEmpty {
                JITStresmerEBAddress = "http://[fd00::]:9172"
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                
                onServerMessage?("Contacting JitStreamer-EB server at \(JITStresmerEBAddress)...")
                
                let decoder = JSONDecoder()
                
                let mountStatusUrlStr = "\(JITStresmerEBAddress)/mount"
                guard let mountStatusUrl = URL(string: mountStatusUrlStr) else { return false }
                
                // check mount status
                onServerMessage?("Checking mount status...")
                let mountData = try await ZCDownloadEngine.shared.data(from: mountStatusUrl)
                let mountResponseObj = try decoder.decode(JITStreamerEBMountResponse.self, from: mountData)
                guard mountResponseObj.ok else {
                    onServerMessage?(mountResponseObj.error ?? "Mounting failed with unknown error.")
                    return false
                }
                if mountResponseObj.mounting {
                    onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")
                    onServerMessage?("Check \(JITStresmerEBAddress)/mount_status for mounting status.")
                    if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/mount_status") {
                        await UIApplication.shared.open(mountStatusUrl)
                    }
                    return false
                }
                
                // open safari to use /launch_app api
                if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/launch_app/\(Bundle.main.bundleIdentifier!)") {
                    onServerMessage?("JIT acquisition will continue in the default browser.")
                    await UIApplication.shared.open(mountStatusUrl)
                }
                return false
                
                
            } catch {
                onServerMessage?("Failed to contact JitStreamer-EB server: \(error)")
            }
        } else if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            guard let appName else { onServerMessage?("Unable to get App Name, Please try again."); return false }
            var launchURLStr = "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)"
            
            if let script = script, !script.isEmpty {
                launchURLStr += "&script=\(script)"
            }
            
            if jitEnabler == .StosDebugLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stosdebug" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StosDebug is not installed in zContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StosDebug is installed in zContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stosdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free zContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                let launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.removeObject(forKey: "LCLaunchExtensionContainerName")
                LCUtils.appGroupUserDefault.removeObject(forKey: "LCLaunchExtensionLaunchURL")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another zContainer.")
                
                await UIApplication.shared.open(launchURL)
            } else {
                onServerMessage?("JIT acquisition will continue in StosDebug.")
                
                await UIApplication.shared.open(URL(string: launchURLStr)!)
            }
            
        } else if jitEnabler == .StikJIT || jitEnabler == .StikJITLC {
            var launchURLStr = "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)"

            if let script = script, !script.isEmpty {
                launchURLStr += "&script-data=\(script)"
            }
            let launchURL : URL
            if jitEnabler == .StikJITLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stikjit" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StikDebug is not installed in zContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StikDebug is installed in zContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stikdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free zContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.removeObject(forKey: "LCLaunchExtensionContainerName")
                LCUtils.appGroupUserDefault.removeObject(forKey: "LCLaunchExtensionLaunchURL")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another zContainer.")
                
            } else {
                launchURL = URL(string: launchURLStr)!
                onServerMessage?("JIT acquisition will continue in StikDebug.")
            }
            await UIApplication.shared.open(launchURL)
        }
        return false
    }

    static func moveFilesAtomicallyAfterPreflight(_ moves: [(URL, URL)]) throws {
        let fileManager = FileManager.default

        var seenSources = Set<URL>()
        var seenDestinations = Set<URL>()

        let normalizedMoves = moves.map { source, destination in
            (
                source.standardizedFileURL,
                destination.standardizedFileURL
            )
        }

        // MARK: - Preflight

        for (source, destination) in normalizedMoves {
            guard !source.path.isEmpty else {
                throw BatchMoveError.emptySource(source)
            }

            guard source != destination else {
                throw BatchMoveError.sourceEqualsDestination(source)
            }

            guard seenSources.insert(source).inserted else {
                throw BatchMoveError.duplicateSource(source)
            }
            
            guard fileManager.isWritableFile(atPath: source.deletingLastPathComponent().path) else {
                throw BatchMoveError.sourceParentIsNotWritable(source.deletingLastPathComponent())
            }

            guard seenDestinations.insert(destination).inserted else {
                throw BatchMoveError.duplicateDestination(destination)
            }

            var isDirectory: ObjCBool = false

            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BatchMoveError.sourceDoesNotExist(source)
            }

            do {
                _ = try source.checkResourceIsReachable()
            } catch {
                throw BatchMoveError.sourceIsNotReachable(source, underlying: error)
            }

            guard !fileManager.fileExists(atPath: destination.path) else {
                throw BatchMoveError.destinationAlreadyExists(destination)
            }

            let parent = destination.deletingLastPathComponent()

            var parentIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory) else {
                throw BatchMoveError.destinationParentDoesNotExist(parent)
            }

            guard parentIsDirectory.boolValue else {
                throw BatchMoveError.destinationParentIsNotDirectory(parent)
            }

            guard fileManager.isWritableFile(atPath: parent.path) else {
                throw BatchMoveError.destinationParentIsNotWritable(parent)
            }

            if isDirectory.boolValue {
                let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
                let destinationPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

                if destinationPath.hasPrefix(sourcePath) {
                    throw BatchMoveError.moveWouldPlaceDirectoryInsideItself(
                        source: source,
                        destination: destination
                    )
                }
            }
        }

        // MARK: - Execute only after all preflight checks pass

        for (source, destination) in normalizedMoves {
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                throw BatchMoveError.moveFailed(
                    source: source,
                    destination: destination,
                    underlying: error
                )
            }
        }
    }

    /// 打开内置 SideStore（桌面图标与 sidestore:// 链接共用）。
    /// `willLaunch` 在进程切换前跑，给桌面缩放动画留位置。
    @MainActor
    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil, willLaunch: (@MainActor () async -> Void)? = nil) async {
        guard ZCSideStoreSupport.isAvailable else {
            ZCSideStoreSupport.log("openSideStore: framework missing (standalone build)")
            return
        }
        // 连点防重入：窗口注册在扩展启动完成之后才发生，签名等待
        // 期间的第二次点按会再开一个窗口、跑出第二个 SideStore。
        if openingSideStore {
            ZCSideStoreSupport.log("openSideStore: already opening, ignoring repeat tap")
            return
        }
        // 冷启动分享的同一请求会到两次（启动 URL + 待办），
        // 打开完成后同 URL 的第二次投递丢弃，文件只进一次。
        if let urlStr, urlStr == lastSideStoreOpenURL,
           let lastDate = lastSideStoreOpenDate, Date().timeIntervalSince(lastDate) < 10 {
            ZCSideStoreSupport.log("openSideStore: duplicate URL within 10s, ignoring")
            return
        }
        if let urlStr {
            lastSideStoreOpenURL = urlStr
            lastSideStoreOpenDate = Date()
        }
        openingSideStore = true
        defer { openingSideStore = false }
        ZCSideStoreSupport.verifyHostTeam()
        ZCSideStoreSupport.log("openSideStore url=\(urlStr ?? "(none)")")
        // 全局模块先签名再进客体：全局模块在 SS 客体里由宿主
        // 直接 dlopen，签名不对会被 dyld 拒绝。内置客体没有
        // 自己的模块文件夹，signApp 的全局签名段会被跳过，这里补上。
        // 汉化模块走使用点强签（2.0.0.21），其余全局模块照旧。
        await LCUtils.ensureLiveProcessModulesSigned()
        try? await LCUtils.signTweaks(tweakFolderUrl: LCPath.tweakPath)
        // 带上 delegate：没有它，SideStore 客体的安装中状态、JIT 与
        // 多任务询问都无人应答，分享 IPA 进 SideStore 会静默失败。
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        // 试验（2.0.0.17）：SS 前台默认走 LiveProcess 最大化窗口，
        // 宿主进程不死，打开与关闭都不再闪系统桌面。设置→高级
        // 可切回经典启动交接。单实例仲裁：窗口 SS 与后台刷新 SS
        // 不能同跑，进窗口前先收后台实例；走经典前先关窗口。
        let windowMode = LCUtils.appGroupUserDefault.object(forKey: "ZCSSWindowMode") as? Bool ?? true
        do {
            if windowMode {
                await prepareForForegroundSideStore()
                ZCSideStoreSupport.log("openSideStore: LiveProcess window mode")
                // The launch zoom runs in window mode too
                // (2.0.0.84): willLaunch only reached the
                // classic path, so the default window mode
                // never played it and SideStore opened with
                // the window's own original animation,
                // however the zoom was tuned. Settings-way
                // tile expansion first, then the window
                // lands over its cover.
                await willLaunch?()
                try await sideStoreApp.runApp(multitask: true, bundleIdOverride: "builtinSideStore", urlStr: urlStr)
            } else {
                await closeSideStoreWindowIfNeeded()
                ZCSideStoreSupport.log("openSideStore: classic mode (setting)")
                try await sideStoreApp.runApp(multitask: false, bundleIdOverride: "builtinSideStore", urlStr: urlStr, willLaunch: willLaunch)
            }
        } catch {
            ZCSideStoreSupport.log("openSideStore failed: \(error.localizedDescription)")
        }
    }

    /// 后台刷新实例与前台窗口不能同跑：开窗口前经 SideStoreSupport
    /// 的仲裁桥收掉后台实例。桥在另一个模块里，按运行时名字调用；
    /// 找不到桥（框架未载入）就直接开，仲裁退化为窗口侧的单实例。
    @MainActor
    static func prepareForForegroundSideStore() async {
        guard let arbitration = NSClassFromString("ZCSSArbitration") else {
            ZCSideStoreSupport.log("openSideStore: arbitration bridge missing, opening without it")
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let completion: @convention(block) () -> Void = {
                continuation.resume()
            }
            typealias PrepareFn = @convention(c) (AnyClass, Selector, @convention(block) () -> Void) -> Void
            let msgSend = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")
            let prepare = unsafeBitCast(msgSend, to: PrepareFn.self)
            prepare(arbitration, NSSelectorFromString("prepareForForegroundSideStoreWithCompletion:"), completion)
        }
    }

    /// 切回经典启动前先关掉 SideStore 窗口：经典交接会再起一个
    /// SideStore，窗口实例还活着就会两个实例同跑一个容器。
    @MainActor
    static func closeSideStoreWindowIfNeeded() async {
        guard MultitaskManager.isUsing(container: "builtinSideStore") else {
            return
        }
        ZCSideStoreSupport.log("openSideStore: closing SideStore window before classic launch")
        _ = MultitaskDockManager.shared.closeWindow(container: "builtinSideStore")
        if #available(iOS 16.1, *) {
            MultitaskWindowManager.closeAppWindow(dataUUID: "builtinSideStore")
        }
        // 等窗口真正退场再交接，最多 5 秒；等不到也继续，经典
        // 交接杀掉宿主进程时窗口实例随之结束，不会双跑。
        for _ in 0..<20 {
            if !MultitaskManager.isUsing(container: "builtinSideStore") {
                return
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        ZCSideStoreSupport.log("openSideStore: SideStore window still registered after close wait")
    }
}
