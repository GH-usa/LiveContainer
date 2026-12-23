//
//  BuiltInSideStoreAppInfo.swift
//  LiveContainerSwiftUI
//
//  内置 SideStore 的客体声明：SideStore 以 Frameworks/SideStoreApp.framework
//  形态随二合一包内嵌，启动走普通客体路（selected=builtinSideStore），
//  数据容器固定为 Documents/SideStore。独立版不带框架，本类不被使用。
//

import Darwin
import Foundation
import UIKit

/// 内置 SideStore 是否随包内嵌（独立版没有框架，桌面不出现其图标）。
enum ZCSideStoreSupport {
    /// SideStoreApp.framework 是否在包内。
    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: frameworkURL.path)
    }

    /// 内置 SideStore 框架的位置。
    static var frameworkURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Frameworks/SideStoreApp.framework")
    }

    /// 内置 SideStore 的数据容器（客体 HOME）。
    static var containerURL: URL {
        LCPath.docPath.appendingPathComponent("SideStore")
    }

    /// 诊断日志 Documents/Logs/ZCSS.log，与 LCBootstrap 的 ZCSSLog 同路径同格式。
    /// 批量写：常驻 O_APPEND 文件描述符 + 串行队列 + 共享 formatter，
    /// 攒满 4KB 或 1 秒 flush 一次，进后台/终止时强制 flush；与
    /// LCBootstrap 的写者共用同一文件靠 O_APPEND 保证追加不交错。
    /// 连续重复行合并计数，不再逐行 NSLog 双写（SS 活跃期日志量大，
    /// 逐行 open/seek/write/close 是纯浪费）。
    static func log(_ message: String) {
        LogWriter.shared.append(message)
    }

    /// ZCSS.log 的批量写者。所有状态只在串行队列上碰。
    private final class LogWriter: @unchecked Sendable {
        static let shared = LogWriter()

        private let queue = DispatchQueue(label: "zc.zcsslog")
        private let formatter = ISO8601DateFormatter()
        private var buffer = Data()
        private var fileDescriptor: Int32 = -1
        private var flushWork: DispatchWorkItem?
        private var lastMessage: String?
        private var repeatCount = 0
        private var observersInstalled = false
        private var logFilePrepared = false

        private var path: String {
            LCPath.docPath.appendingPathComponent("Logs").appendingPathComponent("ZCSS.log").path
        }

        private func prepareLogFileIfNeeded() {
            guard !logFilePrepared else {
                return
            }
            logFilePrepared = true
            let fm = FileManager.default
            let logsURL = LCPath.docPath.appendingPathComponent("Logs", isDirectory: true)
            try? fm.createDirectory(at: logsURL, withIntermediateDirectories: true)
            let legacyURL = LCPath.docPath.appendingPathComponent("ZCSS.log")
            let logURL = URL(fileURLWithPath: path)
            guard fm.fileExists(atPath: legacyURL.path) else {
                return
            }
            if !fm.fileExists(atPath: logURL.path) {
                try? fm.moveItem(at: legacyURL, to: logURL)
            } else {
                if let legacyData = try? Data(contentsOf: legacyURL), !legacyData.isEmpty,
                   let handle = try? FileHandle(forWritingTo: logURL) {
                    try? handle.seekToEnd()
                    try? handle.write(contentsOf: legacyData)
                    try? handle.close()
                }
                try? fm.removeItem(at: legacyURL)
            }
        }

        func append(_ message: String) {
            queue.async { [self] in
                installObserversIfNeeded()
                // 连续重复行只计数，下一条不同行（或攒满 100 条）
                // 时补一行汇总，心跳类高频行不再刷满文件。
                if message == lastMessage {
                    repeatCount += 1
                    if repeatCount >= 100 {
                        appendLine("(previous line repeated \(repeatCount) times)")
                        repeatCount = 0
                        flush()
                    }
                    return
                }
                if repeatCount > 0 {
                    appendLine("(previous line repeated \(repeatCount) times)")
                    repeatCount = 0
                }
                lastMessage = message
                appendLine(message)
                if buffer.count >= 4096 {
                    flush()
                } else {
                    scheduleFlush()
                }
            }
        }

        private func appendLine(_ message: String) {
            buffer.append(Data("\(formatter.string(from: Date())) [ZC] \(message)\n".utf8))
        }

        private func scheduleFlush() {
            flushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.flush()
            }
            flushWork = work
            queue.asyncAfter(deadline: .now() + 1, execute: work)
        }

        /// 把攒下的行一次写出。256KB 轮转在这里做：文件超限就关
        /// 掉删掉重开；被别的写者轮转掉（nlink 为 0）也重开，
        /// 不往已删的 inode 里写。
        private func flush() {
            flushWork?.cancel()
            flushWork = nil
            guard !buffer.isEmpty else {
                return
            }
            prepareLogFileIfNeeded()
            if fileDescriptor >= 0 {
                var info = stat()
                if fstat(fileDescriptor, &info) != 0 || info.st_nlink == 0 || info.st_size > 256 * 1024 {
                    close(fileDescriptor)
                    fileDescriptor = -1
                    if info.st_size > 256 * 1024 {
                        unlink(path)
                    }
                }
            }
            if fileDescriptor < 0 {
                fileDescriptor = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
                guard fileDescriptor >= 0 else {
                    buffer.removeAll(keepingCapacity: true)
                    return
                }
            }
            buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else {
                    return
                }
                var written = 0
                while written < raw.count {
                    let count = write(fileDescriptor, base.advanced(by: written), raw.count - written)
                    if count <= 0 {
                        break
                    }
                    written += count
                }
            }
            buffer.removeAll(keepingCapacity: true)
        }

        /// 进后台/终止前把最后一批落盘，崩溃排查不丢尾巴。
        private func installObserversIfNeeded() {
            guard !observersInstalled else {
                return
            }
            observersInstalled = true
            for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.queue.sync {
                        self?.flush()
                    }
                }
            }
        }
    }

    /// 进 SideStore 前的宿主 team 核对：内置框架随宿主包一起被安装器
    /// 签名，team 应与宿主进程一致；不一致时 dyld 会静默杀掉客体，
    /// 这里先留痕再放行（包内文件只读，无法在运行时重签）。
    static func verifyHostTeam() {
        let execURL = frameworkURL.appendingPathComponent("SideStore")
        guard let data = try? Data(contentsOf: execURL, options: [.mappedIfSafe]) else {
            log("host-team verify: SideStore executable unreadable")
            return
        }
        // Mach-O 代码签名里的 team 在 LC_CODE_SIGNATURE 的 CodeDirectory
        // 标识符里不可直接读；用证书 team 与宿主进程 team 对比留痕，
        // 真正的拦截在 LCBootstrap 的 dlopen 失败日志。
        var certTeam: String?
        if let certData = LCUtils.certificateData(), let password = LCSharedUtils.certificatePassword() {
            certTeam = LCUtils.getCertTeamId(withKeyData: certData, password: password)
        }
        log("host-team verify: execBytes=\(data.count) certTeam=\(certTeam ?? "(none)")")
    }
}

final class BuiltInSideStoreAppInfo: LCAppInfo {
    static let shared = BuiltInSideStoreAppInfo()

    private override init() {
        super.init(bundlePath: ZCSideStoreSupport.frameworkURL.path)
    }

    /// 图标缓存落在数据容器里：框架在 app 包内只读，普通客体的
    /// 「缓存写回 bundle」在这里写不进去。
    override func iconIsDarkIcon(_ isDarkIcon: Bool) -> UIImage! {
        if isDarkIcon {
            if let cachedIconDark {
                return cachedIconDark
            }
        } else if let cachedIcon {
            return cachedIcon
        }
        guard let iconCacheURL = ensureAndGetIconCacheFolder() else {
            return nil
        }
        let cachedIconURL = iconCacheURL.appendingPathComponent(isDarkIcon ? "LCAppIconDark-v2.png" : "LCAppIconLight-v2.png")
        var ans: UIImage? = nil
        if FileManager.default.fileExists(atPath: cachedIconURL.path) {
            ans = UIImage(contentsOfFile: cachedIconURL.path)
        }
        if ans == nil {
            ans = UIImage.generateIcon(forBundleURL: URL(fileURLWithPath: bundlePath()), style: isDarkIcon ? .Dark : .Light, hasBorder: false)
            if let ans, let png = ans.pngData() {
                try? png.write(to: cachedIconURL, options: .atomic)
            }
        }
        if isDarkIcon {
            cachedIconDark = ans
        } else {
            cachedIcon = ans
        }
        return ans
    }

    override var lastLaunched: Date! {
        get { nil }
        set {}
    }

    // MARK: - Home Screen icon (dock, switcher)

    /// The dock and the task switcher read the Home
    /// Screen icon, whose base implementation caches
    /// inside the bundle — read-only here, so the
    /// quick bar's SideStore circle stayed empty
    /// (2.0.0.49). These overrides resolve the icon
    /// from the desktop's own source instead: the
    /// alternate icon SideStore published, then the
    /// desktop's cache file, then a fresh drawing
    /// from the framework, kept in the container
    /// cache beside the legacy icon's.
    private var homeScreenLight: UIImage?
    private var homeScreenDark: UIImage?
    private var homeScreenAltSignature: String?

    override func cachedHomeScreenIconIsDarkIcon(_ isDarkIcon: Bool) -> UIImage! {
        let signature = Self.altIconSignature()
        if signature != homeScreenAltSignature {
            homeScreenAltSignature = signature
            homeScreenLight = nil
            homeScreenDark = nil
        }
        if let memory = isDarkIcon ? homeScreenDark : homeScreenLight {
            return memory
        }
        if let alt = Self.altIconImage() {
            homeScreenLight = alt
            homeScreenDark = alt
            return alt
        }
        if let desktop = UIImage(contentsOfFile: Self.desktopCacheURL(isDark: isDarkIcon).path(percentEncoded: false)) {
            if isDarkIcon { homeScreenDark = desktop } else { homeScreenLight = desktop }
            return desktop
        }
        if let folder = ensureAndGetIconCacheFolder(),
           let saved = UIImage(contentsOfFile: folder.appendingPathComponent(isDarkIcon ? "LCAppHomeScreenIconDark-v2.png" : "LCAppHomeScreenIconLight-v2.png").path) {
            if isDarkIcon { homeScreenDark = saved } else { homeScreenLight = saved }
            return saved
        }
        return nil
    }

    override func homeScreenIconIsDarkIcon(_ isDarkIcon: Bool) -> UIImage! {
        if let cached = cachedHomeScreenIconIsDarkIcon(isDarkIcon) {
            return cached
        }
        return drawHomeScreenIconNow(isDarkIcon)
    }

    override func drawHomeScreenIconIsDarkIcon(_ isDarkIcon: Bool, completion: @escaping () -> Void) {
        if cachedHomeScreenIconIsDarkIcon(isDarkIcon) != nil {
            completion()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = self?.drawHomeScreenIconNow(isDarkIcon)
            DispatchQueue.main.async { completion() }
        }
    }

    private func drawHomeScreenIconNow(_ isDarkIcon: Bool) -> UIImage? {
        if let alt = Self.altIconImage() {
            homeScreenLight = alt
            homeScreenDark = alt
            return alt
        }
        let framework = ZCSideStoreSupport.frameworkURL
        var image = UIImage.generateIcon(forBundleURL: framework, style: isDarkIcon ? .Dark : .Light, hasBorder: false)
        if image?.cgImage == nil {
            image = UIImage(contentsOfFile: framework.appendingPathComponent("AppIcon60x60@2x.png").path)
        }
        guard let image, image.cgImage != nil else {
            return nil
        }
        if isDarkIcon { homeScreenDark = image } else { homeScreenLight = image }
        if let folder = ensureAndGetIconCacheFolder(), let png = image.pngData() {
            try? png.write(to: folder.appendingPathComponent(isDarkIcon ? "LCAppHomeScreenIconDark-v2.png" : "LCAppHomeScreenIconLight-v2.png"), options: .atomic)
        }
        return image
    }

    /// The desktop icon's cache file, read so the
    /// dock shows the very image the desktop drew.
    private static func desktopCacheURL(isDark: Bool) -> URL {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"
        return URL.cachesDirectory
            .appending(path: "HomeScreen", directoryHint: .isDirectory)
            .appending(path: "SideStoreIcon-\(version)-\(isDark ? "dark" : "light").png")
    }

    private static func altIconDirectory() -> URL? {
        guard let groupID = LCSharedUtils.appGroupID(),
              let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        else {
            return nil
        }
        return groupURL.appendingPathComponent("ZCAltIcon", isDirectory: true)
    }

    private static func altIconSignature() -> String {
        guard let directory = altIconDirectory() else {
            return "nogroup"
        }
        let name = (try? String(contentsOf: directory.appendingPathComponent("SideStoreAltIconName.txt"),
                                encoding: .utf8)) ?? ""
        let pngPath = directory.appendingPathComponent("SideStoreAltIcon.png").path
        let modified = (try? FileManager.default.attributesOfItem(atPath: pngPath)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        return "\(name.trimmingCharacters(in: .whitespacesAndNewlines))@\(modified)"
    }

    private static func altIconImage() -> UIImage? {
        guard let directory = altIconDirectory() else {
            return nil
        }
        let namePath = directory.appendingPathComponent("SideStoreAltIconName.txt")
        guard let name = try? String(contentsOf: namePath, encoding: .utf8),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return UIImage(contentsOfFile: directory.appendingPathComponent("SideStoreAltIcon.png").path)
    }

    private func ensureAndGetIconCacheFolder() -> URL? {
        let directory = ZCSideStoreSupport.containerURL
            .appendingPathComponent("Library/Caches", isDirectory: true)
            .appendingPathComponent("BuiltInSideStoreIconCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }
}
