import UIKit
import SwiftUI
import Intents

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit"){
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }

        // zh 式两件套保活：宿主侧装观察者；游客侧 dylib 按开关部署
        // （重装后不打开设置页也要部署到位）。宿主自加载时由
        // LCBootstrap 排除这个 dylib——宿主有本体保活，不需要它。
        CZFHostKeepAlive.shared.install()
        CZFHostKeepAlive.syncGuestModule(enabled: UserDefaults.standard.object(forKey: "LCKeepAliveEnabled") as? Bool ?? true)

        // 内置 SideStore 翻译插件的部署（仅二合一包带 base64 资源，
        // 独立版自动跳过）。
        LCBundledSideStoreTranslator.sync()

        // 二合一：SS 自更新留下的关回环标记，LC 启动时也查
        // （Ann 2026-12-13）。独立版自动跳过。
        LCSelfReinstallLoopback.checkOnLaunch()

        return true
    }
    
    /// Background download events (resumable downloads, Ann
    /// 2026-11-24): when iOS relaunches the app to deliver a
    /// finished background download, hand the completion handler
    /// to DownloadHelper — it calls it once its session has
    /// delivered every pending event.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == DownloadHelper.backgroundSessionIdentifier {
            DownloadHelper.backgroundEventsCompletionHandler = completionHandler
        } else {
            completionHandler()
        }
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
    }
    
}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        newOptions!._setRequestFullscreen(UIScreen.main.bounds == self.keyWindow!.bounds)
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}

/// Combined build only (Ann 2026-12-13): when the
/// bundled SideStore updates the combined app itself,
/// the reinstall kills the process before its pipeline
/// can run the 关回环 shortcut, so it stages a marker
/// (StagedSelfReinstall.json in the shared app-group
/// container — in the combined build SideStore's
/// altstoreAppGroup is hooked to LC's own appGroupID,
/// so both sides see the same file). SideStore checks
/// the marker on its next launch, but the combined
/// build always opens into LC first and the user may
/// never open the SideStore page, leaving the loopback
/// (and the Surge restart in her 关回环 branch) hanging.
/// So LC checks the same marker once per launch, after
/// the app becomes active, under exactly SideStore's
/// conditions, and shouts 关回环 for it. On success it
/// clears only the loopback flag in the marker and
/// leaves the file for SideStore's own reconciliation
/// (the file also carries database-restore data).
/// Whichever side shouts first clears the flag; the
/// other then sees it cleared and stays quiet.
/// Standalone LC has no bundled SideStore and never
/// looks at the marker.
enum LCSelfReinstallLoopback {
    private static var didCheck = false

    static func checkOnLaunch() {
        guard UserDefaults.sideStoreExist(), !UserDefaults.isSideStore() else { return }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            guard !didCheck else { return }
            didCheck = true
            // Let the interface settle first; shouting
            // jumps into Shortcuts, which must never
            // happen from a background launch or before
            // the user sees the app.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                Task { await runIfNeeded() }
            }
        }
    }

    private static var markerURL: URL? {
        LCSharedUtils.appGroupPath()?.appendingPathComponent("StagedSelfReinstall.json")
    }

    private static func readMarker() -> [String: Any]? {
        guard let markerURL,
              let data = try? Data(contentsOf: markerURL),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return dict
    }

    /// SideStore's loopback settings live in its guest
    /// container's preferences plist (standard defaults,
    /// keys isLocalDevVPNLoopbackEnabled /
    /// cellularLoopbackShortcutName); the app-group suite
    /// and LC's own defaults are checked as fallbacks.
    /// Returns nil when no source carries the switch at
    /// all — then we stay quiet and leave the marker
    /// for SideStore, exactly like its setting-off path.
    private static func sideStoreLoopbackSettings() -> (enabled: Bool, shortcutName: String)? {
        var sources: [[String: Any]] = []
        let preferencesFolder = LCPath.docPath
            .appendingPathComponent("SideStore/Library/Preferences", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(
            at: preferencesFolder, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "plist" {
                if let dict = NSDictionary(contentsOf: file) as? [String: Any] {
                    sources.append(dict)
                }
            }
        }
        sources.append(LCUtils.appGroupUserDefault.dictionaryRepresentation())
        sources.append(UserDefaults.standard.dictionaryRepresentation())

        for source in sources {
            guard let enabled = source["isLocalDevVPNLoopbackEnabled"] as? Bool else { continue }
            // Same default SideStore's own getter uses
            // when the name was never customized.
            let rawName = source["cellularLoopbackShortcutName"] as? String ?? "蜂窝回环控制"
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            return (enabled, name.isEmpty ? "蜂窝回环控制" : name)
        }
        return nil
    }

    @MainActor
    private static func runIfNeeded() async {
        guard UIApplication.shared.applicationState == .active,
              let markerURL,
              let marker = readMarker(),
              marker["loopbackStartedByPipeline"] as? Bool == true,
              let lastBundlePath = marker["lastBundlePath"] as? String,
              lastBundlePath != Bundle.main.bundlePath,
              let stagedAt = marker["loopbackStagedAt"] as? TimeInterval
        else { return }
        let age = Date().timeIntervalSince1970 - stagedAt
        guard age >= 0, age < 3600 else { return }
        guard let settings = sideStoreLoopbackSettings(), settings.enabled else { return }

        // Re-read right before shouting: SideStore may
        // have opened in the meantime and already
        // shouted and cleared the flag.
        guard readMarker()?["loopbackStartedByPipeline"] as? Bool == true else { return }

        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: settings.shortcutName),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: "关回环"),
        ]
        guard let url = components.url else { return }
        let opened = await UIApplication.shared.open(url)
        guard opened else { return }

        // Clear only the loopback flag; the file stays
        // for SideStore's reconciliation to delete.
        guard var updated = readMarker() else { return }
        updated["loopbackStartedByPipeline"] = false
        if let data = try? JSONSerialization.data(
            withJSONObject: updated, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: markerURL, options: .atomic)
        }
    }
}
