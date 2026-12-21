import Foundation
import Combine

struct LCAppStorageItem: Identifiable {
    let id: UUID

    let appModel: LCAppModel
    let bundleSize: Int64?
    let containersSize: Int64

    let totalSize: Int64

    let containerDetails: [LCAppStorageContainerItem]
}

struct LCAppStorageContainerItem: Identifiable {
    let id: UUID
    let name: String
    let size: Int64
    let isExternalContainer: Bool
}

struct LCStorageTrashItem: Identifiable, Sendable {
    let id: UUID
    let name: String
    let url: URL
    let size: Int64
    let modifiedAt: Date?
    let isGroupTrash: Bool
}

struct LCStorageOrphanItem: Identifiable, Sendable {
    enum Kind: Sendable {
        case container
        case bundle
    }

    let id: UUID
    let kind: Kind
    /// The folder name on disk: a container folder name or an
    /// `.app` folder name.
    let name: String
    /// What the folder's own metadata says it belonged to,
    /// when it still names an app.
    let ownerLabel: String?
    let url: URL
    let size: Int64
    let modifiedAt: Date?
    let isSharedRoot: Bool
}

struct LCStorageNamedSize: Identifiable, Sendable {
    let id: UUID
    let name: String
    let size: Int64
}

struct LCStorageOtherDetail: Sendable {
    let trashItems: [LCStorageTrashItem]
    let trashSize: Int64
    let orphanContainers: [LCStorageOrphanItem]
    let orphanBundles: [LCStorageOrphanItem]
    let zcModulesSize: Int64
    let zcModuleItems: [LCStorageNamedSize]
    let ddiSize: Int64
    let libraryItems: [LCStorageNamedSize]
    let wallpaperTendiesSize: Int64
    let logsSize: Int64
    /// What is left of Other after every named bucket above
    /// is taken out. Hidden apps sit here while locked.
    let remainderSize: Int64
}

struct LCStorageBreakdown {
    let totalSize: Int64
    let appBundleSize: Int64
    let containersSize: Int64
    let temporaryFilesSize: Int64
    let appGroupSize: Int64
    let tweaksSize: Int64
    let sideStoreDataSize: Int64
    let otherSize: Int64
    /// Hidden apps exist but are locked, so their bundles and
    /// containers sit in Other instead of the app rows.
    let hiddenAppsExcluded: Bool
    /// Orphan cleanup is off in a secondary zContainer, the
    /// same rule data management follows.
    let canDeleteOrphans: Bool

    let appItems: [LCAppStorageItem]
    let otherDetail: LCStorageOtherDetail
}

@MainActor
final class LCStorageManagementModel: ObservableObject {
    @Published var breakdown: LCStorageBreakdown?
    @Published var isCalculating = false
    @Published var errorInfo: String?

    /// The app lists the last refresh saw. Cleanup re-derives
    /// what is registered from these at delete time, so an
    /// app installed after the scan is never deleted as an
    /// orphan.
    private var lastApps: [LCAppModel] = []
    private var lastHiddenApps: [LCAppModel] = []

    func refresh(apps: [LCAppModel], hiddenApps: [LCAppModel]) async {
        guard !isCalculating else {
            return
        }

        lastApps = apps
        lastHiddenApps = hiddenApps
        isCalculating = true
        defer { isCalculating = false }
        errorInfo = nil
        breakdown = nil

        do {
            breakdown = try await Self.calculateBreakdown(apps: apps, hiddenApps: hiddenApps)
        } catch {
            errorInfo = error.localizedDescription
        }
    }

    // MARK: Cleanup

    /// Deletes one trash item for good. Returns an error
    /// message, or nil when the item is gone.
    func deleteTrashItem(_ item: LCStorageTrashItem) async -> String? {
        let registered = Self.makeRegisteredSnapshot(apps: lastApps, hiddenApps: lastHiddenApps)
        return await Task.detached(priority: .userInitiated) {
            Self.deleteTrashItems([item], registered: registered)
        }.value
    }

    func emptyTrash(items: [LCStorageTrashItem]) async -> String? {
        let registered = Self.makeRegisteredSnapshot(apps: lastApps, hiddenApps: lastHiddenApps)
        return await Task.detached(priority: .userInitiated) {
            Self.deleteTrashItems(items, registered: registered)
        }.value
    }

    func deleteOrphan(_ item: LCStorageOrphanItem) async -> String? {
        let registered = Self.makeRegisteredSnapshot(apps: lastApps, hiddenApps: lastHiddenApps)
        return await Task.detached(priority: .userInitiated) {
            Self.deleteOrphan(item, registered: registered)
        }.value
    }

    private enum StorageCategory {
        case appBundle
        case containers
        case temporaryFiles
        case appGroup
        case tweaks
    }

    nonisolated private static func calculateBreakdown(apps: [LCAppModel], hiddenApps: [LCAppModel]) async throws -> LCStorageBreakdown {
        let allApps: [LCAppModel]
        if DataManager.shared.model.isHiddenAppUnlocked {
            allApps = apps + hiddenApps
        } else {
            allApps = apps
        }

        // Apps without a bundle path report no bundle size.
        let appItems = try await calculateAppItems(
            from: allApps
        )

        var sizesByCategory: [StorageCategory: Int64] = [:]
        
        let knownRoots = uniquePaths([LCPath.docPath, LCPath.lcGroupDocPath])
        let appGroupRoots = uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath])
        let tweakRoots = uniquePaths([LCPath.tweakPath, LCPath.lcGroupTweakPath])
        
        
        sizesByCategory[.appBundle] = 0
        sizesByCategory[.containers] = 0
        
        for appItem in appItems {
            sizesByCategory[.appBundle]! += appItem.bundleSize ?? 0
            
            for containerDetail in appItem.containerDetails {
                if containerDetail.isExternalContainer {
                    continue
                }
                sizesByCategory[.containers]! += containerDetail.size
            }
        }

        try await withThrowingTaskGroup(of: (StorageCategory, Int64).self) { group in

            group.addTask(priority: .utility) {
                (.temporaryFiles, try await calculateSize(at: FileManager.default.temporaryDirectory))
            }

            group.addTask(priority: .utility) {
                (.appGroup, try await calculateCombinedSize(of: appGroupRoots))
            }

            group.addTask(priority: .utility) {
                // Surface tweaks as a top-level bucket so managed tweak storage does not disappear into Other.
                (.tweaks, try await calculateCombinedSize(of: tweakRoots))
            }

            for try await (category, size) in group {
                sizesByCategory[category] = size
            }
        }

        let appBundleSize = sizesByCategory[.appBundle] ?? 0
        let containersSize = sizesByCategory[.containers] ?? 0
        let temporaryFilesSize = sizesByCategory[.temporaryFiles] ?? 0
        let appGroupSize = sizesByCategory[.appGroup] ?? 0
        let tweaksSize = sizesByCategory[.tweaks] ?? 0
        let knownRootsSize = try await calculateCombinedSize(of: knownRoots)
        let library = try await scanLibrary()
        // SideStore's database and download inbox live at the
        // app group root, outside the known roots, and its
        // guest container at Documents/SideStore used to fall
        // into Other. Both count as SideStore data now; the
        // group part is new to the total, the container part
        // only moves out of Other.
        let sideStoreGroupSize = try await calculateCombinedSize(of: sideStoreGroupURLs())
        let sideStoreContainerSize = try await calculateSize(at: ZCSideStoreSupport.containerURL)
        let sideStoreDataSize = sideStoreGroupSize + sideStoreContainerSize
        // Other is the residual after explicit categories are removed from the known storage roots, plus the host Library.
        let residualOtherSize = knownRootsSize - appBundleSize - containersSize - appGroupSize - tweaksSize - sideStoreContainerSize
        var otherSize = residualOtherSize + library.totalSize
        if otherSize < 0 {
            LCUtils.zcLog("[ZC] storage-detail other negative residual=\(residualOtherSize) library=\(library.totalSize)")
            otherSize = 0
        }

        let registered = makeRegisteredSnapshot(apps: apps, hiddenApps: hiddenApps)
        let otherDetail = try await calculateOtherDetail(
            registered: registered,
            otherSize: otherSize,
            library: library
        )

        return LCStorageBreakdown(
            totalSize: appBundleSize + containersSize + temporaryFilesSize + appGroupSize + tweaksSize + sideStoreDataSize + otherSize,
            appBundleSize: appBundleSize,
            containersSize: containersSize,
            temporaryFilesSize: temporaryFilesSize,
            appGroupSize: appGroupSize,
            tweaksSize: tweaksSize,
            sideStoreDataSize: sideStoreDataSize,
            otherSize: otherSize,
            hiddenAppsExcluded: !DataManager.shared.model.isHiddenAppUnlocked && !hiddenApps.isEmpty,
            canDeleteOrphans: registered.canDeleteOrphans,
            appItems: appItems,
            otherDetail: otherDetail
        )
    }

    nonisolated private static func calculateAppItem(
        from input: LCAppModel,
    ) async throws -> LCAppStorageItem {
        var containerDetails: [LCAppStorageContainerItem] = []
        containerDetails.reserveCapacity(input.uiContainers.count)

        var containersSize: Int64 = 0
        for container in input.uiContainers {
            if container.bookmarkResolved {
                let _ = container.containerURL.startAccessingSecurityScopedResource()
            }
            
            let size = try await calculateSize(at: container.containerURL)
            
            if container.bookmarkResolved {
                container.containerURL.stopAccessingSecurityScopedResource()
            }
            
            if container.storageBookMark == nil {
                containersSize += size
            }
            containerDetails.append(
                LCAppStorageContainerItem(
                    id: UUID(),
                    name: container.name,
                    size: size,
                    isExternalContainer: container.storageBookMark != nil
                )
            )
        }


        let bundleSize: Int64?
        if let bundlePath = input.appInfo.bundlePath() {
            bundleSize = try await calculateSize(at: URL(fileURLWithPath: bundlePath))
        } else {
            bundleSize = nil
        }
        
        let totalSize = (bundleSize ?? 0) + containersSize

        return LCAppStorageItem(
            id: UUID(),
            appModel: input,
            bundleSize: bundleSize,
            containersSize: containersSize,
            totalSize: totalSize,
            containerDetails: containerDetails
        )
    }

    nonisolated private static func calculateAppItems(
        from inputs: [LCAppModel]
    ) async throws -> [LCAppStorageItem] {
        var appItems: [LCAppStorageItem] = []
        appItems.reserveCapacity(inputs.count)

        try await withThrowingTaskGroup(of: LCAppStorageItem.self) { group in
            for input in inputs {
                group.addTask(priority: .utility) {
                    try await calculateAppItem(
                        from: input
                    )
                }
            }

            for try await item in group {
                appItems.append(item)
            }
        }

        return appItems.sorted {
            if $0.totalSize == $1.totalSize {
                return ($0.appModel.displayName).localizedCaseInsensitiveCompare($1.appModel.displayName) == .orderedAscending
            }
            return $0.totalSize > $1.totalSize
        }
    }

    nonisolated private static func calculateCombinedSize(of urls: [URL]) async throws -> Int64 {
        try await withThrowingTaskGroup(of: Int64.self) { group in
            for url in uniquePaths(urls) {
                group.addTask(priority: .utility) {
                    try await calculateSize(at: url)
                }
            }

            var totalSize: Int64 = 0
            for try await size in group {
                totalSize += size
            }
            return totalSize
        }
    }

    nonisolated private static func uniquePaths(_ urls: [URL]) -> [URL] {
        var seenPaths = Set<String>()
        var uniqueURLs: [URL] = []

        for url in urls {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted else {
                continue
            }
            uniqueURLs.append(url)
        }

        return uniqueURLs
    }

    nonisolated private static func calculateSize(at url: URL) async throws -> Int64 {
        let fileManager = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()

            let resourceValues = try fileURL.resourceValues(forKeys: resourceKeys)
            guard resourceValues.isRegularFile == true else {
                continue
            }

            let fileSize = resourceValues.totalFileAllocatedSize
                ?? resourceValues.fileAllocatedSize
                ?? resourceValues.fileSize
                ?? 0
            totalSize += Int64(fileSize)
        }

        return totalSize
    }

    // MARK: Other detail

    /// What the app lists register: bundle paths and IDs,
    /// container paths, and container folder names per data
    /// root. Hidden apps are always in, locked or not, so a
    /// locked hidden app's folders are never orphans.
    private struct RegisteredSnapshot: Sendable {
        var containerPaths: Set<String> = []
        var containerNamesByRoot: [String: Set<String>] = [:]
        var bundlePaths: Set<String> = []
        var bundleIDs: Set<String> = []
        var canDeleteOrphans: Bool = true
    }

    nonisolated private static func makeRegisteredSnapshot(apps: [LCAppModel], hiddenApps: [LCAppModel]) -> RegisteredSnapshot {
        var snapshot = RegisteredSnapshot()
        snapshot.canDeleteOrphans = DataManager.shared.model.multiLCStatus != 2
        snapshot.containerPaths.insert(ZCSideStoreSupport.containerURL.standardizedFileURL.path)
        for app in apps + hiddenApps {
            if let bundleID = app.appInfo.bundleIdentifier() {
                snapshot.bundleIDs.insert(bundleID)
            }
            if let bundlePath = app.appInfo.bundlePath() {
                snapshot.bundlePaths.insert(URL(fileURLWithPath: bundlePath).standardizedFileURL.path)
            }
            for container in app.uiContainers {
                snapshot.containerPaths.insert(container.containerURL.standardizedFileURL.path)
                guard !container.folderName.isEmpty else {
                    continue
                }
                let root = container.isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
                snapshot.containerNamesByRoot[root.standardizedFileURL.path, default: []].insert(container.folderName)
            }
        }
        return snapshot
    }

    nonisolated private static func sideStoreGroupURLs() -> [URL] {
        guard let groupURL = LCSharedUtils.appGroupPath() else {
            return []
        }
        return [
            groupURL.appendingPathComponent("Database", isDirectory: true),
            groupURL.appendingPathComponent("BackgroundDownloads", isDirectory: true),
        ]
    }

    /// The trash folders zContainer can see. Nothing in the
    /// host deletes into them — every host deletion is a
    /// `removeItem` — they fill from the Files app (file
    /// sharing is on) and from guest file managers.
    nonisolated private static func trashRoots() -> [(url: URL, isGroup: Bool)] {
        var roots: [(url: URL, isGroup: Bool)] = [
            (LCPath.docPath.appendingPathComponent(".Trash", isDirectory: true), false)
        ]
        if let groupURL = LCSharedUtils.appGroupPath() {
            roots.append((groupURL.appendingPathComponent(".Trash", isDirectory: true), true))
        }
        var seen = Set<String>()
        return roots.filter { seen.insert($0.url.standardizedFileURL.path).inserted }
    }

    nonisolated private static func logURLs() -> [URL] {
        uniquePaths([
            LCPath.docPath.appendingPathComponent("Logs", isDirectory: true),
            LCPath.lcGroupDocPath.appendingPathComponent("Logs", isDirectory: true),
        ])
    }

    nonisolated private static func calculateOtherDetail(
        registered: RegisteredSnapshot,
        otherSize: Int64,
        library: LibraryScan
    ) async throws -> LCStorageOtherDetail {
        let trashItems = try await scanTrash()
        let trashSize = trashItems.reduce(0) { $0 + $1.size }
        let orphanContainers = try await scanOrphanContainers(registered: registered)
        let orphanBundles = try await scanOrphanBundles(registered: registered)
        let zcModules = try await scanZCModules()
        let logsSize = try await calculateCombinedSize(of: logURLs())

        // Every named bucket is a disjoint subtree of Other,
        // so what is left is genuinely unattributed.
        let attributedSize = trashSize
            + orphanContainers.reduce(0) { $0 + $1.size }
            + orphanBundles.reduce(0) { $0 + $1.size }
            + zcModules.totalSize
            + logsSize
            + library.totalSize
        var remainderSize = otherSize - attributedSize
        if remainderSize < 0 {
            LCUtils.zcLog("[ZC] storage-detail remainder negative other=\(otherSize) attributed=\(attributedSize)")
            remainderSize = 0
        }

        return LCStorageOtherDetail(
            trashItems: trashItems,
            trashSize: trashSize,
            orphanContainers: orphanContainers,
            orphanBundles: orphanBundles,
            zcModulesSize: zcModules.totalSize,
            zcModuleItems: zcModules.items,
            ddiSize: zcModules.ddiSize,
            libraryItems: library.items,
            wallpaperTendiesSize: library.wallpaperTendiesSize,
            logsSize: logsSize,
            remainderSize: remainderSize
        )
    }

    nonisolated private static func scanTrash() async throws -> [LCStorageTrashItem] {
        var items: [LCStorageTrashItem] = []
        for root in trashRoots() {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.url.path)) ?? []
            for name in names {
                guard isSafeComponentName(name) else {
                    continue
                }
                let url = root.url.appendingPathComponent(name)
                items.append(LCStorageTrashItem(
                    id: UUID(),
                    name: name,
                    url: url,
                    size: try await sizeOfItem(at: url),
                    modifiedAt: modificationDate(of: url),
                    isGroupTrash: root.isGroup
                ))
            }
        }
        return items.sorted { $0.size > $1.size }
    }

    nonisolated private static func scanOrphanContainers(registered: RegisteredSnapshot) async throws -> [LCStorageOrphanItem] {
        var items: [LCStorageOrphanItem] = []
        for (root, isShared) in dedupedRoots([(LCPath.dataPath, false), (LCPath.lcGroupDataPath, true)]) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            let registeredNames = registered.containerNamesByRoot[root.standardizedFileURL.path] ?? []
            for name in names {
                guard isOrphanComponentName(name) else {
                    continue
                }
                let url = root.appendingPathComponent(name, isDirectory: true)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    continue
                }
                guard !registered.containerPaths.contains(url.standardizedFileURL.path),
                      !registeredNames.contains(name) else {
                    continue
                }
                let info = plist(at: url.appendingPathComponent("LCContainerInfo.plist"))
                let ownerID = info?["appIdentifier"] as? String
                // A folder whose own metadata still names a
                // registered app is not an orphan, even when
                // its folder name is unregistered.
                if let ownerID, registered.bundleIDs.contains(ownerID) {
                    continue
                }
                let ownerName = info?["name"] as? String
                items.append(LCStorageOrphanItem(
                    id: UUID(),
                    kind: .container,
                    name: name,
                    ownerLabel: ownerID ?? (ownerName != name ? ownerName : nil),
                    url: url,
                    size: try await sizeOfItem(at: url),
                    modifiedAt: modificationDate(of: url),
                    isSharedRoot: isShared
                ))
            }
        }
        return items.sorted { $0.size > $1.size }
    }

    nonisolated private static func scanOrphanBundles(registered: RegisteredSnapshot) async throws -> [LCStorageOrphanItem] {
        var items: [LCStorageOrphanItem] = []
        for (root, isShared) in dedupedRoots([(LCPath.bundlePath, false), (LCPath.lcGroupBundlePath, true)]) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            for name in names where name.hasSuffix(".app") {
                guard isOrphanComponentName(name) else {
                    continue
                }
                let url = root.appendingPathComponent(name, isDirectory: true)
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    continue
                }
                guard !registered.bundlePaths.contains(url.standardizedFileURL.path) else {
                    continue
                }
                let bundleID = plist(at: url.appendingPathComponent("LCAppInfo.plist"))?["bundleIdentifier"] as? String
                    ?? plist(at: url.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String
                if let bundleID, registered.bundleIDs.contains(bundleID) {
                    continue
                }
                let infoPlist = plist(at: url.appendingPathComponent("Info.plist"))
                let displayName = infoPlist?["CFBundleDisplayName"] as? String
                    ?? infoPlist?["CFBundleName"] as? String
                items.append(LCStorageOrphanItem(
                    id: UUID(),
                    kind: .bundle,
                    name: name,
                    ownerLabel: displayName ?? bundleID,
                    url: url,
                    size: try await sizeOfItem(at: url),
                    modifiedAt: modificationDate(of: url),
                    isSharedRoot: isShared
                ))
            }
        }
        return items.sorted { $0.size > $1.size }
    }

    private struct ZCModulesScan {
        let items: [LCStorageNamedSize]
        let totalSize: Int64
        let ddiSize: Int64
    }

    nonisolated private static func scanZCModules() async throws -> ZCModulesScan {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: LCPath.zcModulesPath.path)) ?? []
        var items: [LCStorageNamedSize] = []
        var totalSize: Int64 = 0
        for name in names {
            let size = try await sizeOfItem(at: LCPath.zcModulesPath.appendingPathComponent(name))
            totalSize += size
            if size > 0 {
                items.append(LCStorageNamedSize(id: UUID(), name: name, size: size))
            }
        }
        items.sort { $0.size > $1.size }
        let ddiSize = try await sizeOfItem(at: LCPath.stikJITPath.appendingPathComponent("DDI", isDirectory: true))
        return ZCModulesScan(items: items, totalSize: totalSize, ddiSize: ddiSize)
    }

    private struct LibraryScan {
        let items: [LCStorageNamedSize]
        let wallpaperTendiesSize: Int64
        let totalSize: Int64
    }

    /// The host Library by top-level folder. Wallpaper files
    /// and Tendies packages live inside Application Support;
    /// they are counted once, in their own row, and the
    /// Application Support row is shown without them.
    nonisolated private static func scanLibrary() async throws -> LibraryScan {
        guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return LibraryScan(items: [], wallpaperTendiesSize: 0, totalSize: 0)
        }
        let appSupportURL = libraryURL.appendingPathComponent("Application Support", isDirectory: true)
        var wallpaperTendiesSize = try await sizeOfItem(at: appSupportURL.appendingPathComponent("Tendies", isDirectory: true))
        let appSupportNames = (try? FileManager.default.contentsOfDirectory(atPath: appSupportURL.path)) ?? []
        for name in appSupportNames where name.hasPrefix("Wallpaper") {
            wallpaperTendiesSize += try await sizeOfItem(at: appSupportURL.appendingPathComponent(name))
        }

        let names = (try? FileManager.default.contentsOfDirectory(atPath: libraryURL.path)) ?? []
        var items: [LCStorageNamedSize] = []
        var totalSize: Int64 = 0
        for name in names {
            let url = libraryURL.appendingPathComponent(name)
            var size = try await sizeOfItem(at: url)
            totalSize += size
            if url.standardizedFileURL.path == appSupportURL.standardizedFileURL.path {
                size = max(0, size - wallpaperTendiesSize)
            }
            if size > 0 {
                items.append(LCStorageNamedSize(id: UUID(), name: name, size: size))
            }
        }
        items.sort { $0.size > $1.size }
        return LibraryScan(items: items, wallpaperTendiesSize: wallpaperTendiesSize, totalSize: totalSize)
    }

    // MARK: Cleanup guards

    /// One path component that can be named in a deletion:
    /// no separators, no traversal, no NUL.
    nonisolated private static func isSafeComponentName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\0")
    }

    /// Orphan folders are never dot-prefixed; a dot entry is
    /// left alone rather than offered for deletion.
    nonisolated private static func isOrphanComponentName(_ name: String) -> Bool {
        isSafeComponentName(name) && !name.hasPrefix(".")
    }

    nonisolated private static func isTweaksPath(_ path: String) -> Bool {
        [LCPath.tweakPath, LCPath.lcGroupTweakPath].contains { root in
            let rootPath = root.standardizedFileURL.path
            return path == rootPath || path.hasPrefix(rootPath + "/")
        }
    }

    nonisolated private static func deleteTrashItems(_ items: [LCStorageTrashItem], registered: RegisteredSnapshot) -> String? {
        let roots = trashRoots()
        var firstError: String?
        var removed = 0
        var freed: Int64 = 0
        for item in items {
            let path = item.url.standardizedFileURL.path
            let parent = item.url.deletingLastPathComponent().standardizedFileURL.path
            func refuse(_ why: String) {
                LCUtils.zcLog("[ZC] storage-cleanup trash refused (\(why)): \(path)")
                if firstError == nil {
                    firstError = "lc.storage.cleanupRefused".loc
                }
            }
            guard let root = roots.first(where: { $0.url.standardizedFileURL.path == parent }) else {
                refuse("outside trash roots")
                continue
            }
            if root.isGroup && !registered.canDeleteOrphans {
                refuse("group trash in secondary instance")
                continue
            }
            guard isSafeComponentName(item.name), !isTweaksPath(path) else {
                refuse("bad name")
                continue
            }
            do {
                try FileManager.default.removeItem(at: item.url)
                removed += 1
                freed += item.size
                LCUtils.zcLog("[ZC] storage-cleanup trash removed \(item.name) size=\(item.size): \(path)")
            } catch {
                LCUtils.zcLog("[ZC] storage-cleanup trash FAILED \(item.name): \(path) \(error.localizedDescription)")
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }
        LCUtils.zcLog("[ZC] storage-cleanup trash done removed=\(removed) freed=\(freed)")
        return firstError
    }

    nonisolated private static func deleteOrphan(_ item: LCStorageOrphanItem, registered: RegisteredSnapshot) -> String? {
        let path = item.url.standardizedFileURL.path
        func refuse(_ why: String) -> String {
            LCUtils.zcLog("[ZC] storage-cleanup orphan refused (\(why)): \(path)")
            return "lc.storage.cleanupRefused".loc
        }
        guard registered.canDeleteOrphans else {
            return refuse("secondary instance")
        }
        guard isOrphanComponentName(item.name) else {
            return refuse("bad name")
        }
        guard !isTweaksPath(path) else {
            return refuse("tweaks")
        }
        let parent = item.url.deletingLastPathComponent().standardizedFileURL.path
        switch item.kind {
        case .container:
            let roots = [LCPath.dataPath, LCPath.lcGroupDataPath].map { $0.standardizedFileURL.path }
            guard roots.contains(parent) else {
                return refuse("outside data roots")
            }
            guard !registered.containerPaths.contains(path) else {
                return refuse("registered container")
            }
            guard !(registered.containerNamesByRoot[parent]?.contains(item.name) ?? false) else {
                return refuse("registered name")
            }
            if let ownerID = plist(at: item.url.appendingPathComponent("LCContainerInfo.plist"))?["appIdentifier"] as? String,
               registered.bundleIDs.contains(ownerID) {
                return refuse("metadata names registered app")
            }
        case .bundle:
            let roots = [LCPath.bundlePath, LCPath.lcGroupBundlePath].map { $0.standardizedFileURL.path }
            guard roots.contains(parent) else {
                return refuse("outside bundle roots")
            }
            guard item.name.hasSuffix(".app") else {
                return refuse("not an app bundle")
            }
            guard !registered.bundlePaths.contains(path) else {
                return refuse("registered bundle")
            }
            let bundleID = plist(at: item.url.appendingPathComponent("LCAppInfo.plist"))?["bundleIdentifier"] as? String
                ?? plist(at: item.url.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String
            if let bundleID, registered.bundleIDs.contains(bundleID) {
                return refuse("metadata names registered app")
            }
        }
        guard FileManager.default.fileExists(atPath: path) else {
            LCUtils.zcLog("[ZC] storage-cleanup orphan already gone: \(path)")
            return nil
        }
        do {
            try FileManager.default.removeItem(at: item.url)
            LCUtils.zcLog("[ZC] storage-cleanup removed orphan \(item.kind == .container ? "container" : "bundle") \(item.name) size=\(item.size): \(path)")
            if item.kind == .container {
                LCUtils.removeAppKeychain(dataUUID: item.name)
            }
            return nil
        } catch {
            LCUtils.zcLog("[ZC] storage-cleanup FAILED orphan \(item.name): \(path) \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    // MARK: Scan helpers

    nonisolated private static func dedupedRoots(_ roots: [(URL, Bool)]) -> [(URL, Bool)] {
        var seen = Set<String>()
        return roots.filter { seen.insert($0.0.standardizedFileURL.path).inserted }
    }

    nonisolated private static func sizeOfItem(at url: URL) async throws -> Int64 {
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey,
        ])
        if values?.isDirectory == true {
            return try await calculateSize(at: url)
        }
        return Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? values?.fileSize ?? 0)
    }

    nonisolated private static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    nonisolated private static func plist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
