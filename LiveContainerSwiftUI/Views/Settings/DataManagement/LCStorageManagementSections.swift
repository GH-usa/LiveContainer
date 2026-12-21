import SwiftUI

private enum LCStorageSummaryCategory {
    case appBundle
    case containers
    case appGroup
    case tweaks
    case sideStore
    case temporaryFiles
    case other
}

private struct LCStorageSummaryDisplayItem: Identifiable {
    let category: LCStorageSummaryCategory
    let size: Int64

    var id: LCStorageSummaryCategory { category }

    var title: String {
        switch category {
        case .appBundle:
            return "lc.storage.appBundle".loc
        case .containers:
            return "lc.storage.containers".loc
        case .appGroup:
            return "lc.storage.appGroupData".loc
        case .tweaks:
            return "lc.storage.tweaks".loc
        case .sideStore:
            return "lc.storage.signingData".loc
        case .temporaryFiles:
            return "lc.storage.temporaryFiles".loc
        case .other:
            return "lc.storage.other".loc
        }
    }

    var color: Color {
        switch category {
        case .appBundle:
            return .blue
        case .containers:
            return .green
        case .appGroup:
            return .purple
        case .tweaks:
            return .pink
        case .sideStore:
            return .teal
        case .temporaryFiles:
            return .orange
        case .other:
            return .gray
        }
    }
}

private struct LCStorageSummaryBarView: View {
    let items: [LCStorageSummaryDisplayItem]

    private var totalSize: Int64 {
        items.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        if totalSize > 0 {
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(items) { item in
                        Rectangle()
                            .fill(item.color)
                            .frame(width: segmentWidth(for: item, totalWidth: geometry.size.width))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .frame(height: 8)
            .accessibilityHidden(true)
        }
    }

    private func segmentWidth(for item: LCStorageSummaryDisplayItem, totalWidth: CGFloat) -> CGFloat {
        guard totalSize > 0 else { return 0 }

        let spacing: CGFloat = 2
        let totalSpacing = max(0, CGFloat(items.count - 1) * spacing)
        let availableWidth = max(0, totalWidth - totalSpacing)

        return max(0, availableWidth * CGFloat(item.size) / CGFloat(totalSize))
    }
}

struct LCStorageSummarySection: View {
    @ObservedObject var model: LCStorageManagementModel
    let breakdown: LCStorageBreakdown?
    let isCalculating: Bool
    let errorInfo: String?
    let onRefresh: () async -> Void

    var body: some View {
        Section("lc.storage.totalStorage".loc) {
            VStack(alignment: .leading, spacing: 12) {
                if isCalculating {
                    HStack {
                        Spacer()
                        ProgressView("lc.storage.calculating".loc)
                            .controlSize(.regular)
                        Spacer()
                    }
                }

                if let breakdown {
                    Text(formatStorageSize(breakdown.totalSize))
                        .font(.system(.title2))
                        .fontWeight(.semibold)
                }

                if let errorInfo {
                    Text(errorInfo)
                        .font(.system(.footnote))
                        .foregroundStyle(.red)
                }

                if let breakdown {
                    let displayItems = self.displayItems

                    if !displayItems.isEmpty {
                        LCStorageSummaryBarView(items: displayItems)
                            .padding(.top, 2)
                    }

                    // Keep the larger category set flattened into one settings-style summary so total-first scanning still works.
                    VStack(spacing: 0) {
                        // Hide zero-sized categories to keep the expanded summary readable even with the larger category set.
                        ForEach(displayItems) { item in
                            if item.category == .other {
                                NavigationLink {
                                    LCStorageOtherDetailView(model: model, onRefresh: onRefresh)
                                } label: {
                                    storageRow(title: item.title, size: item.size, color: item.color)
                                }
                            } else {
                                storageRow(title: item.title, size: item.size, color: item.color)
                            }
                        }
                    }
                    .padding(.top, 4)

                    if breakdown.hiddenAppsExcluded {
                        Text("lc.storage.hiddenAppsExcluded".loc)
                            .font(.system(.footnote))
                            .foregroundStyle(.secondary)
                            .padding(.top, 6)
                    }

                    Text("lc.storage.allocatedSizeNote".loc)
                        .font(.system(.footnote))
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var displayItems: [LCStorageSummaryDisplayItem] {
        guard let breakdown else {
            return []
        }

        var items: [LCStorageSummaryDisplayItem] = []

        if breakdown.appBundleSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .appBundle,
                    size: breakdown.appBundleSize
                )
            )
        }

        if breakdown.containersSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .containers,
                    size: breakdown.containersSize
                )
            )
        }

        if breakdown.temporaryFilesSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .temporaryFiles,
                    size: breakdown.temporaryFilesSize
                )
            )
        }

        if breakdown.appGroupSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .appGroup,
                    size: breakdown.appGroupSize
                )
            )
        }

        if breakdown.tweaksSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .tweaks,
                    size: breakdown.tweaksSize
                )
            )
        }

        if breakdown.sideStoreDataSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .sideStore,
                    size: breakdown.sideStoreDataSize
                )
            )
        }

        // Treat Other as the residual bucket now that more explicit categories are broken out above.
        if breakdown.otherSize > 0 {
            items.append(
                LCStorageSummaryDisplayItem(
                    category: .other,
                    size: breakdown.otherSize
                )
            )
        }

        return items
    }

    @ViewBuilder
    private func storageRow(title: String, size: Int64, color: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(color ?? .clear)
                    .frame(width: 8, height: 8)
                    .opacity(color == nil ? 0 : 1)
                    .accessibilityHidden(true)

                Text(title)
            }

            Spacer(minLength: 12)

            Text(formatStorageSize(size))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 4)
    }
}

struct LCInstalledAppsSection: View {
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon
    let breakdown: LCStorageBreakdown?

    var body: some View {
        Section("lc.storage.installedApps".loc) {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        if let breakdown {
            if breakdown.appItems.isEmpty {
                Text("lc.storage.noAppStorageData".loc)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(breakdown.appItems, id: \.id) { appItem in
                    appRow(appItem)
                }
            }
        }
    }

    private func appRow(_ appItem: LCAppStorageItem) -> some View {
        NavigationLink {
            LCAppStorageDetailView(appItem: appItem)
        } label: {
            HStack(spacing: 12) {
                IconImageView(icon: appItem.appModel.homeScreenIcon(isDark: darkModeIcon) ?? UIImage())
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(appItem.appModel.displayName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if let lastUsedAt = appItem.appModel.appInfo.lastLaunched {
                        Text("lc.appList.sort.lastLaunched".loc + ": \(formatStorageDate(lastUsedAt))")
                            .font(.system(.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer()

                Text(formatStorageSize(appItem.totalSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct LCAppStorageSummaryHeaderView: View {
    let appItem: LCAppStorageItem

    @ScaledMetric(relativeTo: .title) private var iconSize: CGFloat = 58
    @Environment(\.prefersDarkAppIcons) private var darkModeIcon
    
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            IconImageView(icon: appItem.appModel.homeScreenIcon(isDark: darkModeIcon) ?? UIImage())
                .frame(width: iconSize, height: iconSize)

            VStack(alignment: .leading) {
                HStack(spacing: 5) {
                    Text(appItem.appModel.displayName)
                        .font(.system(.headline))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(appItem.appModel.version)
                    .font(.system(.footnote))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let bundleIdentifier = appItem.appModel.appInfo.bundleIdentifier() {
                    Text(bundleIdentifier)
                        .font(.system(.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding([.leading], 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }
}

private struct LCAppStorageDetailView: View {
    let appItem: LCAppStorageItem

    var body: some View {
        Form {
            Section {
                LCAppStorageSummaryHeaderView(appItem: appItem)

                if let bundleSize = appItem.bundleSize {
                    HStack(spacing: 12) {
                        Text("lc.storage.appBundle".loc)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 12)

                        Text(formatStorageSize(bundleSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 12) {
                    Text("lc.storage.containers".loc)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 12)

                    Text(formatStorageSize(appItem.containersSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

            }

            if !appItem.containerDetails.isEmpty {
                Section("lc.storage.containers".loc) {
                    ForEach(appItem.containerDetails, id: \.id) { container in
                        appContainerRow(container)
                    }
                }
            }
        }
        .navigationTitle(appItem.appModel.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private func appContainerRow(_ container: LCAppStorageContainerItem) -> some View {
    HStack(spacing: 12) {
        Text(container.name)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)

        Spacer(minLength: 12)

        Text(formatStorageSize(container.size))
            .strikethrough(container.isExternalContainer)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
    .padding(.vertical, 2)
}

private func formatStorageDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .none
    return formatter.string(from: date)
}

private func formatStorageSize(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
}

// MARK: Other detail

struct LCStorageOtherDetailView: View {
    @ObservedObject var model: LCStorageManagementModel
    let onRefresh: () async -> Void
    @Environment(AppLaunchCoordinator.self) private var coordinator

    @State private var pendingTrashItem: LCStorageTrashItem?
    @State private var pendingOrphan: LCStorageOrphanItem?
    @State private var showEmptyTrash = false
    @State private var isDeleting = false
    @State private var errorInfo: String?

    private var detail: LCStorageOtherDetail? {
        model.breakdown?.otherDetail
    }

    private var canDeleteOrphans: Bool {
        (model.breakdown?.canDeleteOrphans ?? false) && !coordinator.isInstalling
    }

    var body: some View {
        Form {
            if let detail {
                trashSection(detail)
                orphanSection(title: "lc.storage.orphanContainers".loc, items: detail.orphanContainers)
                orphanSection(title: "lc.storage.orphanBundles".loc, items: detail.orphanBundles)
                zcModulesSection(detail)
                librarySection(detail)
                Section {
                    detailRow(title: "lc.storage.logs".loc, size: detail.logsSize)
                    if detail.remainderSize > 0 {
                        detailRow(title: "lc.storage.unattributed".loc, size: detail.remainderSize)
                    }
                } footer: {
                    if model.breakdown?.hiddenAppsExcluded == true {
                        Text("lc.storage.hiddenAppsExcluded".loc)
                    }
                }
            } else {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }
            }
        }
        .navigationTitle("lc.storage.otherDetail".loc)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "lc.storage.trash".loc,
            isPresented: Binding(
                get: { pendingTrashItem != nil },
                set: { if !$0 { pendingTrashItem = nil } }
            ),
            presenting: pendingTrashItem
        ) { item in
            Button("lc.common.delete".loc, role: .destructive) {
                deleteTrash(item)
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: { item in
            Text("lc.storage.deleteItemConfirm".localizeWithFormat(item.name, formatStorageSize(item.size)))
        }
        .confirmationDialog(
            "lc.storage.emptyTrash".loc,
            isPresented: $showEmptyTrash
        ) {
            Button("lc.common.delete".loc, role: .destructive) {
                emptyTrash()
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: {
            if let detail {
                Text("lc.storage.emptyTrashConfirm".localizeWithFormat(
                    detail.trashItems.count,
                    formatStorageSize(detail.trashSize),
                    detail.trashItems.map(\.name).joined(separator: "\n")
                ))
            }
        }
        .confirmationDialog(
            "lc.storage.otherDetail".loc,
            isPresented: Binding(
                get: { pendingOrphan != nil },
                set: { if !$0 { pendingOrphan = nil } }
            ),
            presenting: pendingOrphan
        ) { item in
            Button("lc.common.delete".loc, role: .destructive) {
                deleteOrphan(item)
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: { item in
            Text("lc.storage.deleteItemConfirm".localizeWithFormat(
                item.ownerLabel ?? item.name,
                formatStorageSize(item.size)
            ))
        }
        .alert("lc.common.error".loc, isPresented: Binding(
            get: { errorInfo != nil },
            set: { if !$0 { errorInfo = nil } }
        )) {
        } message: {
            Text(errorInfo ?? "")
        }
    }

    @ViewBuilder
    private func trashSection(_ detail: LCStorageOtherDetail) -> some View {
        Section {
            detailRow(title: "lc.storage.trash".loc, size: detail.trashSize)
            ForEach(detail.trashItems) { item in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(subtitle(modifiedAt: item.modifiedAt, isGroup: item.isGroupTrash))
                            .font(.system(.footnote))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 12)
                    Text(formatStorageSize(item.size))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button(role: .destructive) {
                        pendingTrashItem = item
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(isDeleting || (item.isGroupTrash && !(model.breakdown?.canDeleteOrphans ?? false)))
                }
            }
            if !detail.trashItems.isEmpty {
                Button(role: .destructive) {
                    showEmptyTrash = true
                } label: {
                    Text("lc.storage.emptyTrash".loc)
                }
                .disabled(isDeleting)
            }
        } footer: {
            if model.breakdown?.canDeleteOrphans == false {
                Text("lc.storage.trashNote".loc + "\n" + "lc.storage.cleanupUnavailable".loc)
            } else {
                Text("lc.storage.trashNote".loc)
            }
        }
    }

    @ViewBuilder
    private func orphanSection(title: String, items: [LCStorageOrphanItem]) -> some View {
        Section {
            if items.isEmpty {
                Text("lc.storage.none".loc)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.ownerLabel ?? item.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(orphanSubtitle(item))
                                .font(.system(.footnote))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 12)
                        Text(formatStorageSize(item.size))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if canDeleteOrphans {
                            Button(role: .destructive) {
                                pendingOrphan = item
                            } label: {
                                Image(systemName: "trash")
                            }
                            .disabled(isDeleting)
                        }
                    }
                }
            }
        } header: {
            Text(title)
        } footer: {
            if model.breakdown?.canDeleteOrphans == false {
                Text("lc.storage.cleanupUnavailable".loc)
            } else if coordinator.isInstalling {
                Text("lc.storage.installingNote".loc)
            } else {
                Text("lc.storage.orphanNote".loc)
            }
        }
    }

    @ViewBuilder
    private func zcModulesSection(_ detail: LCStorageOtherDetail) -> some View {
        Section("lc.storage.zcModules".loc) {
            if detail.zcModuleItems.isEmpty {
                Text("lc.storage.none".loc)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(detail.zcModuleItems) { item in
                    if item.name == "StikJIT", detail.ddiSize > 0 {
                        detailRow(title: item.name, size: max(0, item.size - detail.ddiSize))
                        detailRow(title: "lc.storage.ddiCache".loc, size: detail.ddiSize, indented: true)
                    } else {
                        detailRow(title: item.name, size: item.size)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func librarySection(_ detail: LCStorageOtherDetail) -> some View {
        Section("lc.storage.library".loc) {
            ForEach(detail.libraryItems) { item in
                detailRow(title: item.name, size: item.size)
            }
            if detail.wallpaperTendiesSize > 0 {
                detailRow(title: "lc.storage.wallpaperTendies".loc, size: detail.wallpaperTendiesSize)
            }
        }
    }

    private func detailRow(title: String, size: Int64, indented: Bool = false) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(indented ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, indented ? 16 : 0)
            Spacer(minLength: 12)
            Text(formatStorageSize(size))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func subtitle(modifiedAt: Date?, isGroup: Bool) -> String {
        var parts = [isGroup ? "lc.storage.groupRoot".loc : "lc.storage.privateRoot".loc]
        if let modifiedAt {
            parts.append(formatStorageDate(modifiedAt))
        }
        return parts.joined(separator: " · ")
    }

    private func orphanSubtitle(_ item: LCStorageOrphanItem) -> String {
        var parts: [String] = []
        if item.ownerLabel != nil {
            parts.append(item.name)
        }
        parts.append(item.isSharedRoot ? "lc.storage.groupRoot".loc : "lc.storage.privateRoot".loc)
        if let modifiedAt = item.modifiedAt {
            parts.append(formatStorageDate(modifiedAt))
        }
        return parts.joined(separator: " · ")
    }

    private func deleteTrash(_ item: LCStorageTrashItem) {
        pendingTrashItem = nil
        Task {
            await runDelete { await model.deleteTrashItem(item) }
        }
    }

    private func emptyTrash() {
        guard let items = detail?.trashItems else {
            return
        }
        Task {
            await runDelete { await model.emptyTrash(items: items) }
        }
    }

    private func deleteOrphan(_ item: LCStorageOrphanItem) {
        pendingOrphan = nil
        Task {
            await runDelete { await model.deleteOrphan(item) }
        }
    }

    private func runDelete(_ operation: () async -> String?) async {
        guard !isDeleting else {
            return
        }
        isDeleting = true
        let error = await operation()
        isDeleting = false
        if let error {
            errorInfo = error
        }
        await onRefresh()
    }
}
