//
//  ModuleUpdateCenter.swift
//  LiveContainerSwiftUI
//

import Foundation
import Observation
import SwiftUI

/// The red count badge module updates wear on the Settings
/// icon and the rows leading to module management, as iOS
/// badges Software Update.
struct ModuleUpdateBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.red))
                .accessibilityLabel("有 \(count) 个模块更新")
        }
    }
}

/// The one place module updates surface outside module
/// management (2.0.0.9): checks every declared module at launch
/// and when Settings opens, and holds what it found so the
/// Settings icon, the Advanced row, the module-management row
/// and the module list all show the same badge. The per-module
/// work stays in ModuleSettingsStore — its cache, throttle and
/// known-update record are shared, so a check here and a check
/// in a module's settings page never disagree.
@MainActor
@Observable
final class ModuleUpdateCenter {
    static let shared = ModuleUpdateCenter()

    /// Modules with a newer version waiting, by declaration id.
    private(set) var updates: [String: String] = [:]

    /// How many modules have an update, for badges.
    var updateCount: Int { updates.count }

    @ObservationIgnored private var isChecking = false

    private init() {}

    /// Shows the last known updates at once, without the network:
    /// the badge is right from the first frame after launch.
    func refreshKnown() {
        var known: [String: String] = [:]
        for module in Self.declaredModules() {
            let store = ModuleSettingsStore(declaration: module.declaration, itemURL: module.url)
            store.load()
            if let version = store.updateVersion {
                known[module.declaration.id] = version
            }
        }
        updates = known
    }

    /// Checks every declared module (throttled per module by the
    /// store's own cache) and republishes the result.
    func checkAll() async {
        guard !isChecking else {
            return
        }
        isChecking = true
        defer { isChecking = false }
        var found: [String: String] = [:]
        for module in Self.declaredModules() {
            let store = ModuleSettingsStore(declaration: module.declaration, itemURL: module.url)
            store.load()
            await store.checkForUpdate()
            if let version = store.updateVersion {
                found[module.declaration.id] = version
            }
        }
        updates = found
    }

    /// The update waiting for a module, if any.
    func updateVersion(for declaration: ModuleDeclaration) -> String? {
        updates[declaration.id]
    }

    /// Every enabled module file under the tweaks folder that
    /// carries a settings declaration with an update feed.
    private static func declaredModules() -> [(declaration: ModuleDeclaration, url: URL)] {
        let fm = FileManager.default
        let root = LCPath.tweakPath
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var modules: [(ModuleDeclaration, URL)] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard !name.hasSuffix(LCTweakItem.disabledSuffix),
                  name.hasSuffix(".dylib") || name.hasSuffix(".framework") else {
                continue
            }
            if name.hasSuffix(".framework") {
                enumerator.skipDescendants()
            }
            guard let declaration = ModuleDeclarationLoader.declaration(for: url),
                  declaration.updateURL != nil else {
                continue
            }
            modules.append((declaration, url))
        }
        return modules
    }
}
