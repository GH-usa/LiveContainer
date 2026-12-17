//
//  BuiltInSideStoreAppInfo.swift
//  LiveContainerSwiftUI
//
//  内置 SideStore 的客体声明：SideStore 以 Frameworks/SideStoreApp.framework
//  形态随二合一包内嵌，启动走普通客体路（selected=builtinSideStore），
//  数据容器固定为 Documents/SideStore。独立版不带框架，本类不被使用。
//

import Foundation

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

    /// 诊断日志 Documents/ZCSS.log，与 LCBootstrap 的 ZCSSLog 同路径同格式。
    static func log(_ message: String) {
        let path = LCPath.docPath.appendingPathComponent("ZCSS.log")
        if let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 256 * 1024 {
            try? FileManager.default.removeItem(at: path)
        }
        let line = "\(ISO8601DateFormatter().string(from: Date())) [ZC] \(message)\n"
        if let handle = try? FileHandle(forWritingTo: path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: path)
        }
        NSLog("[ZCSS] %@", message)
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
        let cachedIconURL = iconCacheURL.appendingPathComponent(isDarkIcon ? "LCAppIconDark.png" : "LCAppIconLight.png")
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
