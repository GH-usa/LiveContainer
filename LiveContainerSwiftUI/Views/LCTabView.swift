//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// The built-in SideStore entry for the tab pages'
/// top-left corner (Ann 2026-12-12): the same button
/// the apps page has carried — SideStore's own
/// Sources tab glyph, template-tinted like the
/// neighbouring toolbar buttons — now shared by the
/// sources, tweaks and settings pages too. Only
/// exists in the combined build; standalone has no
/// built-in SideStore to open, so it renders nothing
/// there (the apps page keeps its Help fallback).
struct LCSideStoreEntryButton: View, LCAppModelDelegate {
    // The entry carries its own run-when-multitasking
    // alert (Ann 2026-12-15): without a delegate the
    // launch silently gave up whenever a multitask
    // app was running, so these entries looked dead
    // while the apps page's kept working.
    @StateObject private var runWhenMultitaskAlert = YesNoHelper()

    var body: some View {
        if UserDefaults.sideStoreExist() {
            Button {
                LCUtils.openSideStore(delegate: self)
            } label: {
                Image("Sources")
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)
            }
            .alert("lc.webView.runApp".loc, isPresented: $runWhenMultitaskAlert.show) {
                Button(role: .destructive) {
                    runWhenMultitaskAlert.close(result: true)
                } label: {
                    Text("lc.common.continue".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    runWhenMultitaskAlert.close(result: false)
                }
            } message: {
                Text("lc.appBanner.confirmRunWhenMultitasking".loc)
            }
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool? {
        return await runWhenMultitaskAlert.open()
    }
    func closeNavigationView() {}
    func changeAppVisibility(app: LCAppModel) {}
    func jitLaunch(appName: String, classicMode: UInt) async {}
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {}
    func jitLaunch(withPID pid: Int, withScript script: String?, appName: String) async {}
}

struct LCTabView: View {
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    
    @EnvironmentObject var sharedModel : SharedModel
    @AppStorage("LCSourceUpdateBadgeCount") private var sourceUpdateBadgeCount = 0
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @Environment(\.scenePhase) var scenePhase
    @StateObject var downloadHelper = DownloadHelper()
    // One shared sources view model for the sources tab
    // and the settings page's source-management entry
    // (Ann 2026-11-27): two instances would drift apart —
    // the view model loads its list once per instance, so
    // sources added or removed in one place would never
    // show up in the other until a relaunch.
    @StateObject var sourcesViewModel = AltStoreSourcesViewModel()

    @ObservedObject private var backgroundManager = LCBackgroundManager.shared

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)


    init() {
        let titleShadow = NSShadow()
        titleShadow.shadowColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.black.withAlphaComponent(0.65)
                : UIColor.white.withAlphaComponent(0.85)
        }
        titleShadow.shadowBlurRadius = 2
        titleShadow.shadowOffset = .zero

        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        if LCGlass.enabled {
            if LCGlass.blurPercent > 0 { nav.backgroundEffect = UIBlurEffect(style: LCGlass.blurStyle(LCGlass.blurPercent)) }
            if LCGlass.tintPercent > 0 { nav.backgroundColor = LCGlass.tintColor }
            if LCGlass.borderPercent > 0 { nav.shadowColor = LCGlass.borderColor }
        } else {
            nav.backgroundColor = .clear
            nav.backgroundEffect = nil
            nav.shadowColor = .clear
        }
        nav.titleTextAttributes = [.foregroundColor: UIColor.label, .shadow: titleShadow]
        nav.largeTitleTextAttributes = [.foregroundColor: UIColor.label, .shadow: titleShadow]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
        UINavigationBar.appearance().compactScrollEdgeAppearance = nav

        let tabShadow = NSShadow()
        tabShadow.shadowColor = UIColor.black.withAlphaComponent(0.55)
        tabShadow.shadowBlurRadius = 2
        tabShadow.shadowOffset = .zero

        let item = UITabBarItemAppearance()
        item.normal.iconColor = .label
        item.normal.titleTextAttributes = [.foregroundColor: UIColor.label]
        item.selected.iconColor = .systemBlue
        item.selected.titleTextAttributes = [.foregroundColor: UIColor.systemBlue]

        let tab = UITabBarAppearance()
        tab.configureWithTransparentBackground()
        tab.backgroundColor = .clear
        tab.backgroundEffect = nil
        tab.shadowColor = .clear
        tab.stackedLayoutAppearance = item
        tab.inlineLayoutAppearance = item
        tab.compactInlineLayoutAppearance = item
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
        UITabBar.appearance().isHidden = true

        let seg = UISegmentedControl.appearance()
        seg.backgroundColor = .clear
        seg.selectedSegmentTintColor = .systemBlue
        seg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
        seg.setTitleTextAttributes([.foregroundColor: UIColor.label], for: .normal)

        UITableView.appearance().backgroundColor = .clear
        UICollectionView.appearance().backgroundColor = .clear
    }

    var body: some View {
        TabView(selection: $sharedModel.selectedTab) {
            if DataManager.shared.model.multiLCStatus != 2 {
                LCSourcesView()
                    .tabItem {
                        Label("lc.tabView.sources".loc, systemImage: "books.vertical")
                    }
                    .badge(sourceUpdateBadgeCount)
                    .tag(LCTabIdentifier.sources)
            }
            LCAppListView()
                .tabItem {
                    Label("lc.tabView.apps".loc, systemImage: "square.stack.3d.up.fill")
                }
                .tag(LCTabIdentifier.apps)
            if DataManager.shared.model.multiLCStatus != 2 {
                LCTweaksView()
                    .tabItem{
                        Label("lc.tabView.tweaks".loc, systemImage: "wrench.and.screwdriver")
                    }
                    .tag(LCTabIdentifier.tweaks)
            }
            
            LCSettingsView()
                .tabItem {
                    Label("lc.tabView.settings".loc, systemImage: "gearshape.fill")
                }
                .tag(LCTabIdentifier.settings)
        }
        .modifier(LCHideTabBar())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            LCGlassTabBar(
                selection: $sharedModel.selectedTab,
                showSources: DataManager.shared.model.multiLCStatus != 2,
                showTweaks: DataManager.shared.model.multiLCStatus != 2,
                sourceBadge: sourceUpdateBadgeCount
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            LCGlass.refreshBars()
        }
        .downloadCapsule(helper: downloadHelper, sharedModel: sharedModel)
        .environmentObject(downloadHelper)
        .environmentObject(sourcesViewModel)
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            migrateDownloadsPageSwitch()
            clearSideStoreLeftoverNotifications()
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
        .lcTransparentTabBar()
        .background {
            if backgroundManager.enabled, backgroundManager.image != nil {
                LCBackgroundView()
                    .ignoresSafeArea()
            }
        }
    }
    
    func dispatchURL(url: URL) {
        repeat {
            if url.isFileURL {
                sharedModel.selectedTab = .apps
                break
            }
            if url.scheme?.lowercased() == "sidestore" {
                sharedModel.selectedTab = .apps
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "install", "open-web-page", "open-url":
                sharedModel.selectedTab = .apps
            case "certificate":
                sharedModel.selectedTab = .settings
            case "source":
                sharedModel.selectedTab = .sources
            default:
                return
            }
            
        } while(false)

        sharedModel.deepLink = url
    }
    
    /// One-time polarity migration for the downloads-page
    /// switch (Ann 2026-11-27): the first shipped build
    /// stored it inverted as LCDownloadsPageHidden; the
    /// switch is now LCDownloadsPageEnabled, default on.
    /// Idempotent — after the first run the old key is
    /// gone and this does nothing.
    func migrateDownloadsPageSwitch() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "LCDownloadsPageEnabled") == nil,
           let hidden = defaults.object(forKey: "LCDownloadsPageHidden") as? Bool {
            defaults.set(!hidden, forKey: "LCDownloadsPageEnabled")
            defaults.removeObject(forKey: "LCDownloadsPageHidden")
        }
    }

    /// The standalone build carries no SideStore, so
    /// an expiration warning the bundled SideStore
    /// scheduled under this app's name before the
    /// user overwrote a combined build would still
    /// fire on time (Ann 2026-11-30). Only that one
    /// reminder is cancelled, named exactly: its
    /// request identifier is the SideStore source's
    /// own constant (AppManager
    /// .expirationWarningNotificationID), and its
    /// warning titles ("SideStore Expiring Soon" /
    /// "…Extremely Soon") are the second net.
    /// Everything else stays: delivered notifications
    /// are never touched (Ann: some may matter to
    /// her), and LC itself schedules no notifications
    /// at all — there is no "LiveContainer expiring"
    /// reminder that could be caught by this. A
    /// combined build (SideStore present) is
    /// untouched — over there, reminding is
    /// SideStore's own job.
    func clearSideStoreLeftoverNotifications() {
        guard !UserDefaults.sideStoreExist() else { return }
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let ids = requests.filter { request in
                request.identifier.hasPrefix("sidestore-expiration-warning")
                    || request.content.title.hasPrefix("SideStore Expiring")
                    || request.content.title.hasPrefix("SideStore 即将")
                    || request.content.title.hasPrefix("SideStore 将在")
            }.map(\.identifier)
            if !ids.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
    }

    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        
        guard let errorStr else {
            return
        }
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }
        
        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
    
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "Failed to create bookmark for Documents folder?"
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}

extension View {
    @ViewBuilder
    func lcTransparentTabBar() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.hidden, for: .tabBar)
        } else {
            self
        }
    }
}
