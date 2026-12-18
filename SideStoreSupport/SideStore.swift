//
//  SideStore.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import UserNotifications

@available(iOS 17.0, *)
func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws {
    intentProgress.totalUnitCount = 100
    if UserDefaults.isSideStore() {
        try await SideStoreIntentCaller.shared.callRefreshIntent(mangledTypeName: mangledTypeName)
    } else {
        RefreshHandler.shared.progress = intentProgress
        try await RefreshHandler.shared.startRefresh(identifier: identifier, mangledName: mangledTypeName)
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsWidgetIntent: AppIntent, ProgressReportingIntent
{
    public static var title: LocalizedStringResource { "Refresh Apps via Widget" }
    public static var isDiscoverable: Bool { false } // Don't show in Shortcuts or Spotlight.
    
    public init() {}
    
    public func perform() async throws -> some IntentResult
    {
        try await performIntentRefresh(identifier: "RefreshAllAppsWidgetIntent", mangledTypeName: "9SideStore26RefreshAllAppsWidgetIntentV", intentProgress: progress)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    public static let intentClassName = "RefreshAllIntent"
    
    public static var title: LocalizedStringResource = "Refresh All Apps"
    public static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    public init() {}
    
    public static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    public static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog
    {
        try await performIntentRefresh(identifier: "RefreshAllIntent", mangledTypeName: "9SideStore20RefreshAllAppsIntentV", intentProgress: progress)
        return .result(dialog: "All apps have been refreshed.")
    }
    
}


class RefreshHandler: NSObject, RefreshServer {
    var c: UnsafeContinuation<(), any Error>? = nil
    var launchContinuation: UnsafeContinuation<(), any Error>? = nil
    var progress: Progress? = nil
    var listener: NSXPCListener? = nil
    var sideStorePid: Int32 = 0
    var client: RefreshClient? = nil
    var ext: NSExtension? = nil
    /// 前台窗口里跑着的 SideStore（2.0.0.17 窗口模式试验）。
    /// 它经同一 listener 连进来，刷新直接复用，不再起第二个实例：
    /// 同一容器、同一 minimuxer，两个实例同跑会互相踩。
    var foregroundPid: Int32 = 0

    static var shared = RefreshHandler()

    var foregroundAlive: Bool {
        foregroundPid > 0 && getpgid(foregroundPid) > 0
    }

    var backgroundAlive: Bool {
        sideStorePid > 0 && getpgid(sideStorePid) > 0
    }

    @discardableResult
    func ensureListener() -> NSXPCListener? {
        if listener == nil {
            listener = startAnonymousListener(self)
            if listener == nil {
                NSLog("[ZCSS] SideStore refresh: failed to start XPC listener")
            }
        }
        return listener
    }

    /// 前台窗口启动时把 listener 端点交给 LiveProcess，窗口里的
    /// SideStore 连回来成为刷新客户端。
    func foregroundEndpoint() -> NSXPCListenerEndpoint? {
        ensureListener()?.endpoint
    }

    func adoptForegroundSideStore(pid: Int32) {
        foregroundPid = pid
        NSLog("[ZCSS] SideStore foreground window adopted pid=\(pid)")
    }

    func foregroundSideStoreExited(pid: Int32) {
        guard foregroundPid == pid else { return }
        foregroundPid = 0
        client = nil
        NSLog("[ZCSS] SideStore foreground window exited pid=\(pid)")
    }

    /// 打开前台窗口前收掉后台刷新实例。刷新进行中先等它收尾
    /// （上限 15 秒），等不到就结束它：用户点开 SideStore 的
    /// 意图优先，被结束的刷新会向调用方报错而不是挂死。
    func prepareForForegroundSideStore() async {
        if foregroundAlive {
            return
        }
        guard backgroundAlive else {
            sideStorePid = 0
            return
        }
        let deadline = Date().addingTimeInterval(15)
        while c != nil && Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if c != nil {
            NSLog("[ZCSS] SideStore background refresh still running; ending it for foreground open")
        }
        ext?._kill(9)
        ext = nil
        sideStorePid = 0
        client = nil
        launchContinuation?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
        launchContinuation = nil
        NSLog("[ZCSS] SideStore background instance ended for foreground open")
    }
    
    func startRefresh(identifier: String, mangledName: String) async throws {
        if !backgroundAlive && !foregroundAlive, let c {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
            self.c = nil
        }

        if c != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Another refresh task is in progress."])
        }

        // Returning silently here would report a successful
        // refresh that never happened; surface the failure.
        guard let listener = ensureListener() else {
            NSLog("[ZCSS] SideStore refresh: XPC listener missing")
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore is not ready. Please try again in a moment."])
        }

        // 前台窗口里的 SideStore 还活着就直接用它刷新：它启动时
        // 已带 endpoint 连进来，客户端可能还在连接途中，等它连上。
        if foregroundAlive {
            let deadline = Date().addingTimeInterval(30)
            while client == nil && foregroundAlive && Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            NSLog("[ZCSS] SideStore refresh via foreground window pid=\(foregroundPid) client=\(client != nil)")
        }

        // launch SideStore if it's not running
        if !foregroundAlive && (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            guard let lcHomePtr = getenv("LC_HOME_PATH") else {
                NSLog("[ZCSS] SideStore refresh: LC_HOME_PATH is not set")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore is not ready. Please try again in a moment."])
            }
            let lcHome = String(cString: lcHomePtr)
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                NSLog("[ZCSS] SideStore refresh: failed to create bookmark for \(sideStoreHomeURL.path)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore is not ready. Please try again in a moment."])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to locate LiveProcess bundle. To use the Refresh All Apps shortcut, reinstall zContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use PlumeImpactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension."])
            }
            
            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to start extension \(error). To use the Refresh All Apps shortcut, reinstall zContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension."])
            }
            guard let ext else {
                NSLog("[ZCSS] SideStore refresh: extension unavailable")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore is not ready. Please try again in a moment."])
            }
            self.ext = ext

            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
                self.c = nil
                self.sideStorePid = 0
                // Also wake a caller still waiting for launch, so
                // it receives this error instead of waiting for
                // the launch timeout.
                self.launchContinuation?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
                self.launchContinuation = nil
                self.client = nil
            }
            
            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)
            
            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore failed to start in reasonable time"]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }
        // Without a connected client the request would never be
        // delivered and the wait below would hang with no error;
        // fail explicitly instead.
        guard let client = self.client else {
            NSLog("[ZCSS] SideStore refresh: no connected SideStore client")
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore is not ready. Please try again in a moment."])
        }
        client.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
        
        try await withUnsafeThrowingContinuation { c in
            self.c = c
        }
        
    }
    
    func updateProgress(_ value: Double) {
        progress?.completedUnitCount = Int64(value*100)
    }
    
    func finish(_ error: String?) {
        if let error {
            c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            c = nil
        } else {
            c?.resume()
            c = nil
        }
    }
    
    func onConnection(_ connection: NSXPCConnection!) {
        connection.remoteObjectInterface = NSXPCInterface(with: RefreshClient.self)
        client = connection.remoteObjectProxy as? RefreshClient
    }
    
    func finishedLaunching() {
        launchContinuation?.resume()
        launchContinuation = nil
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Failed to add SideStore notification: \(error)")
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

}

/// 前台窗口 SideStore 与后台刷新 SideStore 的单实例仲裁桥
/// （2.0.0.17）。宿主 UI 与多任务窗口代码不在本模块，经
/// NSClassFromString 按这个名字调用；独立版没有 SideStore
/// 框架时查找落空，调用方按无仲裁处理。
@objc(ZCSSArbitration)
public class ZCSSArbitration: NSObject {
    @objc public class func foregroundEndpoint() -> NSXPCListenerEndpoint? {
        RefreshHandler.shared.foregroundEndpoint()
    }

    @objc public class func adoptForegroundSideStore(pid: Int32) {
        RefreshHandler.shared.adoptForegroundSideStore(pid: pid)
    }

    @objc public class func foregroundSideStoreExited(pid: Int32) {
        RefreshHandler.shared.foregroundSideStoreExited(pid: pid)
    }

    @objc public class func prepareForForegroundSideStore(completion: @escaping () -> Void) {
        Task {
            await RefreshHandler.shared.prepareForForegroundSideStore()
            completion()
        }
    }
}
