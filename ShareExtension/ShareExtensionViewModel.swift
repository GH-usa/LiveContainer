import Combine
import Foundation
import LocalAuthentication

@MainActor
final class ShareExtensionViewModel: ObservableObject {
    @Published var payload = SharePayload()
    @Published var visibleApps: [ShareApp] = []
    @Published var hiddenApps: [ShareApp] = []
    @Published var recommendedBundleIDs: [String] = []
    @Published var hiddenUnlocked = false
    @Published var isLaunching = false
    @Published var errorMessage: String?
    /// 无扩展名 https 链接经 HEAD 探活确认指向 .ipa/.tipa 后，
    /// 记下被确认的原始链接，安装入口才出现；探活失败保持 nil。
    @Published private(set) var confirmedInstallLink: URL?
    private var installLinkProbeTask: Task<Void, Never>?
    private var installLinkProbeURL: URL?
    /// 分享文件头是 ZIP 签名（.114）：扩展名被分享方改掉或
    /// 丢掉的 IPA 也显示安装入口，宿主按内容判定，和链接
    /// 安装同一根。loadPayload 时读一次，不在渲染里反复开文件。
    @Published private(set) var sharedFileIsZipPackage = false
    /// loadPayload 会被 viewDidLoad 与 beginRequest 各调一次；
    /// 已在读、或已读到文件/链接时不重跑，免得数据型 IPA
    /// 复制两份；读到空或失败则允许后一次再试。
    private var payloadLoadInFlight = false

    var allApps: [ShareApp] = []
    var preferDarkIcons = false
    var sharedDefaults: UserDefaults?
    var privateDocURL: URL?
    var privateDocAccessing = false
    var appGroupRootURL: URL?
    weak var currentContext: NSExtensionContext?

    init() {
        sharedDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID())
        preferDarkIcons = ShareIconResolver.prefersDarkIcons(sharedDefaults: sharedDefaults)
        appGroupRootURL = LCSharedUtils.appGroupPath()?.appendingPathComponent("LiveContainer")
        privateDocURL = Self.resolvePrivateDocURL(sharedDefaults: sharedDefaults)
        privateDocAccessing = privateDocURL != nil
        reloadApps()
    }

    deinit {
        installLinkProbeTask?.cancel()
        if privateDocAccessing {
            privateDocURL?.stopAccessingSecurityScopedResource()
        }
    }

    func loadPayload(from context: NSExtensionContext?) {
        guard let context else {
            return
        }
        currentContext = context
        if payloadLoadInFlight {
            return
        }
        switch payload.kind {
        case .file, .url:
            return
        case .loading, .empty, .failed:
            break
        }
        payloadLoadInFlight = true
        Task {
            do {
                let loaded = try await SharePayload.load(from: context)
                await MainActor.run {
                    self.payload.kind = loaded
                    if case .file(let fileURL) = loaded {
                        self.sharedFileIsZipPackage = Self.hasZipMagic(at: fileURL)
                    } else {
                        self.sharedFileIsZipPackage = false
                    }
                }
                if let url = await MainActor.run(body: { self.payload.sharedURL }) {
                    // HEAD 探活独立异步跑，不等推荐应用的关联域名查询。
                    await MainActor.run {
                        self.refreshInstallLinkConfirmation(for: url)
                    }
                    await refreshRecommendation(for: url)
                } else {
                    await MainActor.run {
                        self.recommendedBundleIDs = []
                        self.resetInstallLinkConfirmation()
                    }
                }
            } catch {
                await MainActor.run {
                    self.payload.kind = .failed(error.localizedDescription)
                    self.resetInstallLinkConfirmation()
                }
            }
            payloadLoadInFlight = false
        }
    }

    func cancelRequest() {
        installLinkProbeTask?.cancel()
        currentContext?.cancelRequest(withError: ShareExtensionError("Cancelled"))
    }

    func unlockHiddenApps() async {
        do {
            guard try await Self.authenticateUser() else {
                return
            }
            hiddenUnlocked = true
            rebuildVisibleApps()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func recommendedApps() -> [ShareApp] {
        let candidates = hiddenUnlocked ? visibleApps + hiddenApps : visibleApps
        guard !recommendedBundleIDs.isEmpty else {
            return []
        }

        var rank: [String: Int] = [:]
        for bundleID in recommendedBundleIDs {
            let normalizedID = bundleID.lowercased()
            if rank[normalizedID] == nil {
                rank[normalizedID] = rank.count
            }
        }
        return candidates
            .filter { rank[$0.bundleIdentifier.lowercased()] != nil }
            .sorted { (rank[$0.bundleIdentifier.lowercased()] ?? Int.max) < (rank[$1.bundleIdentifier.lowercased()] ?? Int.max) }
    }

    func suggestedApps() -> [ShareApp] {
        var apps = recommendedApps()
        // 分享 IPA 文件时，推荐区在「安装」旁带上 SideStore：
        // 点它把 IPA 交给内置 SideStore 签名安装到主屏幕。
        // 链接型分享只给宿主安装入口，SS 对 https 链接的处理未验证，不扩大范围。
        if case .file = payload.kind, shouldShowInstallAction(),
           let sideStoreApp = visibleApps.first(where: { $0.isBuiltInSideStore }),
           !apps.contains(where: { $0.id == sideStoreApp.id }) {
            apps.append(sideStoreApp)
        }
        return apps
    }

    func regularApps() -> [ShareApp] {
        visibleApps
    }

    func hiddenRegularApps() -> [ShareApp] {
        hiddenApps
    }

    func shouldShowHiddenUnlockButton() -> Bool {
        !hiddenUnlocked && !hiddenApps.isEmpty && !(sharedDefaults?.bool(forKey: "LCStrictHiding") ?? false)
    }

    private func refreshRecommendation(for url: URL) async {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            recommendedBundleIDs = []
            return
        }
        let bundleIDs = await AssociatedDomainResolver.bundleIDs(for: host)
        await MainActor.run {
            self.recommendedBundleIDs = bundleIDs
        }
    }

    static func authenticateUser() async throws -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if let error = error as? LAError, error.code == .passcodeNotSet {
                return true
            }
            if let error {
                throw error
            }
            return false
        }

        return try await withCheckedThrowingContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "lc.utils.requireAuthentication".loc) { success, evaluationError in
                if let evaluationError = evaluationError as? LAError, evaluationError.code == .userCancel || evaluationError.code == .appCancel {
                    continuation.resume(returning: false)
                } else if let evaluationError {
                    continuation.resume(throwing: evaluationError)
                } else {
                    continuation.resume(returning: success)
                }
            }
        }
    }
    
    func reloadApps() {
        var apps: [ShareApp] = []
        if let privateDocURL {
            apps.append(contentsOf: loadApps(root: privateDocURL, isShared: false))
        }
        if let appGroupRootURL {
            apps.append(contentsOf: loadApps(root: appGroupRootURL, isShared: true))
        }
        if let builtInSideStore = loadBuiltInSideStoreApp() {
            apps.append(builtInSideStore)
        }

        allApps = apps
        rebuildVisibleApps()
    }

    func rebuildVisibleApps() {
        let sorted = sortApps(allApps)
        visibleApps = sorted.filter { !$0.isHidden }
        hiddenApps = sorted.filter { $0.isHidden }
    }

    private func sortApps(_ apps: [ShareApp]) -> [ShareApp] {
        // SideStore 不参与排序，固定排在普通应用之后（照 LC）。
        let regularApps = apps.filter { !$0.isBuiltInSideStore }
        let sideStoreApps = apps.filter { $0.isBuiltInSideStore }
        let sortType = sharedDefaults?.string(forKey: "LCAppSortType") ?? "default"
        let sorted: [ShareApp]

        switch sortType {
        case "alphabetical":
            sorted = regularApps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case "reverse_alphabetical":
            sorted = regularApps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedDescending }
        case "last_launched":
            let dated = regularApps.compactMap { app -> (ShareApp, Date)? in
                guard let lastLaunched = app.lastLaunched else {
                    return nil
                }
                return (app, lastLaunched)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
            let undated = regularApps.filter { $0.lastLaunched == nil }
            sorted = dated + undated
        case "installationDate":
            let dated = regularApps.compactMap { app -> (ShareApp, Date)? in
                guard let installationDate = app.installationDate else {
                    return nil
                }
                return (app, installationDate)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
            let undated = regularApps.filter { $0.installationDate == nil }
            sorted = dated + undated
        case "custom":
            sorted = sortByCustomOrder(regularApps)
        default:
            sorted = regularApps
        }

        return sorted + sideStoreApps
    }

    private func sortByCustomOrder(_ apps: [ShareApp]) -> [ShareApp] {
        guard let customSortOrder = sharedDefaults?.array(forKey: "LCCustomSortOrder") as? [String],
              !customSortOrder.isEmpty else {
            return apps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        }

        var sortedApps: [ShareApp] = []
        var remainingApps = apps
        for uniqueID in customSortOrder {
            if let index = remainingApps.firstIndex(where: { uniqueID == uniqueIdentifier(for: $0) }) {
                sortedApps.append(remainingApps.remove(at: index))
            }
        }

        remainingApps.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        sortedApps.append(contentsOf: remainingApps)
        return sortedApps
    }

    private func uniqueIdentifier(for app: ShareApp) -> String {
        "\(app.bundleIdentifier):\(app.relativeBundlePath)"
    }

    private func loadApps(root: URL, isShared: Bool) -> [ShareApp] {
        let applicationsURL = root.appendingPathComponent("Applications")
        guard let appDirs = try? FileManager.default.contentsOfDirectory(at: applicationsURL, includingPropertiesForKeys: nil) else {
            return []
        }

        return appDirs.compactMap { appURL in
            guard appURL.pathExtension == "app" else {
                return nil
            }
            return loadApp(appURL: appURL, root: root, isShared: isShared)
        }
    }

    private func loadApp(appURL: URL, root: URL, isShared: Bool) -> ShareApp? {
        guard
            let infoPlist = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")) as? [String: Any]
        else {
            return nil
        }
        let appInfo = (NSDictionary(contentsOf: appURL.appendingPathComponent("LCAppInfo.plist")) as? [String: Any]) ?? [:]
        let relativeBundlePath = appURL.lastPathComponent
        let displayName = (infoPlist["CFBundleDisplayName"] as? String)
            ?? (infoPlist["CFBundleName"] as? String)
            ?? (infoPlist["CFBundleExecutable"] as? String)
            ?? relativeBundlePath
        let bundleIdentifier: String
        if appInfo["doUseLCBundleId"] as? Bool == true, let original = appInfo["LCOrignalBundleIdentifier"] as? String {
            bundleIdentifier = original
        } else {
            bundleIdentifier = (infoPlist["CFBundleIdentifier"] as? String) ?? "Unknown"
        }

        let containers = loadContainers(appInfo: appInfo, root: root, isShared: isShared)
        let usableContainers = containers.isEmpty ? fallbackContainers(appInfo: appInfo, root: root, isShared: isShared) : containers
        guard !usableContainers.isEmpty else {
            return nil
        }

        return ShareApp(
            id: "\(isShared ? "shared" : "private")|\(relativeBundlePath)",
            relativeBundlePath: relativeBundlePath,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            isShared: isShared,
            isHidden: appInfo["isHidden"] as? Bool ?? false,
            isLocked: appInfo["isLocked"] as? Bool ?? false,
            isJITNeeded: appInfo["isJITNeeded"] as? Bool ?? false,
            containers: usableContainers,
            iconImage: ShareIconResolver.guestIcon(bundleURL: appURL, infoPlist: infoPlist, preferDark: preferDarkIcons),
            lastLaunched: appInfo["lastLaunched"] as? Date,
            installationDate: appInfo["installationDate"] as? Date,
            isBuiltInSideStore: false
        )
    }

    /// 二合一包才有 SideStore 框架；独立版直接返回 nil，面板不出现 SS 入口。
    private func loadBuiltInSideStoreApp() -> ShareApp? {
        let sideStoreFrameworkURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Frameworks/SideStoreApp.framework")
        guard FileManager.default.fileExists(atPath: sideStoreFrameworkURL.path) else {
            return nil
        }

        let container = ShareContainer(
            id: "builtinSideStore",
            folderName: "builtinSideStore",
            name: "SideStore",
            isShared: false
        )

        return ShareApp(
            id: "builtinSideStore",
            relativeBundlePath: "builtinSideStore",
            displayName: "SideStore",
            bundleIdentifier: "builtinSideStore",
            isShared: false,
            isHidden: false,
            isLocked: false,
            isJITNeeded: false,
            containers: [container],
            iconImage: ShareIconResolver.sideStoreIcon(frameworkURL: sideStoreFrameworkURL, privateDocURL: privateDocURL, preferDark: preferDarkIcons),
            lastLaunched: nil,
            installationDate: nil,
            isBuiltInSideStore: true
        )
    }

    private func loadContainers(appInfo: [String: Any], root: URL, isShared: Bool) -> [ShareContainer] {
        guard let containerInfo = appInfo["LCContainers"] as? [[String: Any]] else {
            return []
        }
        return containerInfo.compactMap { dict in
            guard let folderName = dict["folderName"] as? String else {
                return nil
            }
            let name = (dict["name"] as? String) ?? folderName
            return ShareContainer(
                id: "\(isShared ? "shared" : "private")|\(folderName)",
                folderName: folderName,
                name: name,
                isShared: isShared,
            )
        }
    }

    private func fallbackContainers(appInfo: [String: Any], root: URL, isShared: Bool) -> [ShareContainer] {
        guard let folderName = appInfo["LCDataUUID"] as? String else {
            return []
        }
        return [
            ShareContainer(
                id: "\(isShared ? "shared" : "private")|\(folderName)",
                folderName: folderName,
                name: folderName,
                isShared: isShared,
            )
        ]
    }
    
    func launch(app: ShareApp, context: NSExtensionContext?) async {
        guard let container = app.primaryContainer else {
            errorMessage = "lc.shareExtension.error.noContainer".loc
            return
        }
        await launch(app: app, container: container, context: context)
    }

    func launch(app: ShareApp, container: ShareContainer, context: NSExtensionContext?) async {
        if isLaunching {
            return
        }
        isLaunching = true
        defer { isLaunching = false }

        do {
            if (app.isLocked || app.isHidden) && !hiddenUnlocked {
                guard try await Self.authenticateUser() else {
                    return
                }
            }

            if app.isBuiltInSideStore {
                try launchBuiltInSideStore(context: context)
                return
            }

            let item = ShareLaunchItem(app: app, container: container)
            let launchURLString = try preparePayloadForLaunch()
            guard let launchURL = buildLaunchURL(for: item, launchURLString: launchURLString) else {
                throw ShareExtensionError("Unable to build launch URL.")
            }

            LCShareExtensionLauncher.openURL(fromShareExtension: launchURL)
            (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func shouldShowInstallAction() -> Bool {
        switch payload.kind {
        case .file(let fileURL):
            return Self.isInstallableExtension(fileURL.pathExtension) || sharedFileIsZipPackage
        case .url(let url):
            guard url.scheme?.lowercased() == "https" else {
                return false
            }
            if Self.urlNamesInstallableFile(url) {
                return true
            }
            // 无扩展名链接要等 HEAD 探活确认后才显示（见探活逻辑）。
            return url.pathExtension.isEmpty && confirmedInstallLink == url
        case .loading, .empty, .failed:
            return false
        }
    }

    func installSharedItemInLiveContainer(context: NSExtensionContext?) async {
        if isLaunching {
            return
        }
        // 点击时再验一遍判定，入口显示后 payload 变了也不误装。
        guard shouldShowInstallAction() else {
            return
        }
        let installAddress: String
        switch payload.kind {
        case .file(let fileURL):
            installAddress = fileURL.absoluteString
        case .url(let url):
            installAddress = url.absoluteString
        case .loading, .empty, .failed:
            return
        }
        isLaunching = true
        defer { isLaunching = false }

        do {
            // 只有文件型分享存安全书签（宿主凭书签放行本地文件）；
            // https 链接宿主 InstallLinkPolicy 直接放行下载，不碰书签。
            if case .file(let fileURL) = payload.kind {
                try storeBookmark(for: fileURL)
            }
            let ownScheme: String = LCSharedUtils.hostAppUrlScheme()
            guard var components = URLComponents(string: "\(ownScheme)://install") else {
                throw ShareExtensionError("Unable to build install URL.")
            }
            components.queryItems = [
                URLQueryItem(name: "url", value: installAddress)
            ]
            guard let installURL = components.url else {
                throw ShareExtensionError("Unable to build install URL.")
            }

            LCShareExtensionLauncher.openURL(fromShareExtension: installURL)
            (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 分享链接安装判定

    /// 文件头是否为 ZIP 签名（.114），与宿主 installIpaFile
    /// 的判定一致；安全范围只在这次读头期间持有。
    private nonisolated static func hasZipMagic(at url: URL) -> Bool {
        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4)) ?? nil
        guard let head, head.count == 4, head[0] == 0x50, head[1] == 0x4B else {
            return false
        }
        return (head[2] == 0x03 && head[3] == 0x04)
            || (head[2] == 0x05 && head[3] == 0x06)
            || (head[2] == 0x07 && head[3] == 0x08)
    }

    private nonisolated static func isInstallableExtension(_ ext: String) -> Bool {
        let ext = ext.lowercased()
        return ext == "ipa" || ext == "tipa"
    }

    private nonisolated static func isInstallableFilename(_ filename: String) -> Bool {
        let name = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (name.hasSuffix(".ipa") && name.count > ".ipa".count)
            || (name.hasSuffix(".tipa") && name.count > ".tipa".count)
    }

    /// URL 路径最后一段（百分号解码后）是否为 .ipa/.tipa 文件名，
    /// 查询串和片段不参与判定，`app%2Eipa` 这类编码写法也能认。
    private nonisolated static func urlNamesInstallableFile(_ url: URL) -> Bool {
        let lastComponent = (url.path(percentEncoded: false) as NSString).lastPathComponent
        return isInstallableFilename(lastComponent)
    }

    /// 只有 https 且无扩展名的链接才需要探活：直接以 .ipa/.tipa 结尾的
    /// 同步显示，带其它扩展名的不探活、不显示（失败关闭）。
    private func refreshInstallLinkConfirmation(for url: URL) {
        guard url.scheme?.lowercased() == "https", url.pathExtension.isEmpty else {
            resetInstallLinkConfirmation()
            return
        }
        // loadPayload 可能被调两次（viewDidLoad + beginRequest），同一链接不重复探活。
        guard installLinkProbeURL != url else {
            return
        }
        installLinkProbeTask?.cancel()
        installLinkProbeURL = url
        confirmedInstallLink = nil
        installLinkProbeTask = Task { [weak self] in
            let confirmed = await Self.probeInstallLink(url)
            guard !Task.isCancelled, let self, self.installLinkProbeURL == url else {
                return
            }
            // 记原始链接而非重定向后的地址：点击时宿主拿原链接重新下载，
            // 短链/签名链的重定向由宿主下载链自己走。
            self.confirmedInstallLink = confirmed ? url : nil
        }
    }

    private func resetInstallLinkConfirmation() {
        installLinkProbeTask?.cancel()
        installLinkProbeTask = nil
        installLinkProbeURL = nil
        confirmedInstallLink = nil
    }

    /// 对无扩展名链接发一次 HEAD（5 秒超时，含重定向全程），
    /// 最终 URL 路径或 Content-Disposition 文件名是 .ipa/.tipa 才算确认。
    /// 超时、网络错误、非 2xx、重定向降级到非 https 一律不确认。
    private nonisolated static func probeInstallLink(_ url: URL) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.httpMethod = "HEAD"

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        // 探活不带也不存 Cookie/凭据，不把登录态漏给被分享的链接。
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode),
                  let finalURL = httpResponse.url,
                  finalURL.scheme?.lowercased() == "https" else {
                return false
            }
            if urlNamesInstallableFile(finalURL) {
                return true
            }
            guard let disposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition"),
                  let filename = contentDispositionFilename(disposition) else {
                return false
            }
            return isInstallableFilename(filename)
        } catch {
            return false
        }
    }

    /// 取 Content-Disposition 里的文件名，优先 RFC 5987 的 filename*
    /// （`filename*=UTF-8''App%20Name.ipa`），其次 filename（带引号或不带）。
    private nonisolated static func contentDispositionFilename(_ header: String) -> String? {
        for key in ["filename*", "filename"] {
            var searchStart = header.startIndex
            while let keyRange = header.range(of: key, options: .caseInsensitive, range: searchStart..<header.endIndex) {
                searchStart = keyRange.upperBound
                // 键名前必须是开头或分隔符，避免命中 xfilename 这类参数名；
                // filename 也不能命中 filename* 的前半截（下面等号校验会挡住）。
                if keyRange.lowerBound > header.startIndex {
                    let before = header[header.index(before: keyRange.lowerBound)]
                    guard before == ";" || before == " " || before == "\t" else {
                        continue
                    }
                }
                var cursor = keyRange.upperBound
                while cursor < header.endIndex, header[cursor] == " " || header[cursor] == "\t" {
                    cursor = header.index(after: cursor)
                }
                guard cursor < header.endIndex, header[cursor] == "=" else {
                    continue
                }
                cursor = header.index(after: cursor)
                while cursor < header.endIndex, header[cursor] == " " || header[cursor] == "\t" {
                    cursor = header.index(after: cursor)
                }
                guard cursor < header.endIndex else {
                    continue
                }

                let rawValue: String
                if header[cursor] == "\"" {
                    var value = ""
                    var index = header.index(after: cursor)
                    while index < header.endIndex {
                        let character = header[index]
                        if character == "\\" {
                            let next = header.index(after: index)
                            guard next < header.endIndex else {
                                break
                            }
                            value.append(header[next])
                            index = header.index(after: next)
                            continue
                        }
                        if character == "\"" {
                            break
                        }
                        value.append(character)
                        index = header.index(after: index)
                    }
                    rawValue = value
                } else {
                    let valueEnd = header[cursor...].firstIndex(of: ";") ?? header.endIndex
                    rawValue = String(header[cursor..<valueEnd])
                }

                var filename = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if key == "filename*" {
                    // 去掉 charset'lang' 前缀。
                    let parts = filename.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 {
                        filename = String(parts[2])
                    }
                }
                filename = filename.removingPercentEncoding ?? filename
                filename = filename.trimmingCharacters(in: .whitespacesAndNewlines)
                if !filename.isEmpty {
                    return filename
                }
            }
        }
        return nil
    }

    private func preparePayloadForLaunch() throws -> String? {
        switch payload.kind {
        case .url(let url):
            return url.absoluteString
        case .file(let fileURL):
            try storeBookmark(for: fileURL)
            return fileURL.absoluteString
        case .empty:
            return nil
        case .loading:
            throw ShareExtensionError("The shared item is still loading.")
        case .failed(let message):
            throw ShareExtensionError(message)
        }
    }

    /// 把分享内容交给内置 SideStore：文件先存安全书签（客体侧解析授权），
    /// 再用 livecontainer-launch 打开 SS 客体并带上 open-url，
    /// SS 收到文件后走自己的签名安装流程，签名链不经宿主。
    private func launchBuiltInSideStore(context: NSExtensionContext?) throws {
        let launchURLString = try preparePayloadForLaunch()
        let ownScheme: String = LCSharedUtils.hostAppUrlScheme()

        sharedDefaults?.set(ownScheme, forKey: "LCLaunchExtensionScheme")
        sharedDefaults?.set("builtinSideStore", forKey: "LCLaunchExtensionBundleID")
        if let launchURLString {
            sharedDefaults?.set(launchURLString, forKey: "LCLaunchExtensionLaunchURL")
        } else {
            sharedDefaults?.removeObject(forKey: "LCLaunchExtensionLaunchURL")
        }
        sharedDefaults?.set(Date(), forKey: "LCLaunchExtensionLaunchDate")

        var components = URLComponents()
        components.scheme = ownScheme
        components.host = "livecontainer-launch"
        var queryItems = [
            URLQueryItem(name: "bundle-name", value: "builtinSideStore")
        ]
        if let launchURLString {
            queryItems.append(URLQueryItem(name: "open-url", value: Data(launchURLString.utf8).base64EncodedString()))
        }
        components.queryItems = queryItems
        guard let launchURL = components.url else {
            throw ShareExtensionError("Unable to build SideStore URL.")
        }

        LCShareExtensionLauncher.openURL(fromShareExtension: launchURL)
        (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func storeBookmark(for fileURL: URL) throws {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        let bookmark = try fileURL.bookmarkData(
            options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        sharedDefaults?.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
    }

    private func buildLaunchURL(for item: ShareLaunchItem, launchURLString: String?) -> URL? {
        let ownScheme: String = LCSharedUtils.hostAppUrlScheme()
        var schemeToLaunch = ownScheme
        var newLaunch = false

        if var runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: item.container.folderName) {
            if runningLC.hasSuffix("liveprocess") {
                runningLC = (runningLC as NSString).deletingPathExtension
            }
            schemeToLaunch = runningLC
        } else {
            newLaunch = true
            schemeToLaunch = item.app.isShared ? (firstFreeInstalledLC() ?? ownScheme) : ownScheme
        }

        if newLaunch && !item.app.isHidden && !item.app.isLocked && !item.app.isJITNeeded {
            sharedDefaults?.set(schemeToLaunch, forKey: "LCLaunchExtensionScheme")
            sharedDefaults?.set(item.app.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
            sharedDefaults?.set(item.container.folderName, forKey: "LCLaunchExtensionContainerName")
            if let launchURLString {
                sharedDefaults?.set(launchURLString, forKey: "LCLaunchExtensionLaunchURL")
            } else {
                sharedDefaults?.removeObject(forKey: "LCLaunchExtensionLaunchURL")
            }
            sharedDefaults?.set(Date(), forKey: "LCLaunchExtensionLaunchDate")
        }

        var components = URLComponents()
        components.scheme = schemeToLaunch
        components.host = "livecontainer-launch"
        var queryItems = [
            URLQueryItem(name: "bundle-name", value: item.app.relativeBundlePath),
            URLQueryItem(name: "container-folder-name", value: item.container.folderName)
        ]
        if let launchURLString {
            queryItems.append(URLQueryItem(name: "open-url", value: Data(launchURLString.utf8).base64EncodedString()))
        }
        components.queryItems = queryItems
        return components.url
    }

    private func firstFreeInstalledLC() -> String? {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            guard
                let url = URL(string: "\(scheme)://"),
                LCShareExtensionLauncher.canOpenURL(fromShareExtension: url)
            else {
                continue
            }
            if LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            return scheme
        }
        return nil
    }
    
    static func resolvePrivateDocURL(sharedDefaults: UserDefaults?) -> URL? {
        guard let bookmarkData = sharedDefaults?.data(forKey: "LCLaunchExtensionPrivateDocBookmark") else {
            return nil
        }
        guard let url = resolveBookmarkURL(bookmarkData) else {
            sharedDefaults?.set(nil, forKey: "LCLaunchExtensionPrivateDocBookmark")
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }

    private static func resolveBookmarkURL(_ bookmarkData: Data) -> URL? {
        do {
            var isStale = false
            return try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
        } catch {
            return nil
        }
    }
}
