import DriveAutoSweepCore
import SwiftUI

private enum CandidateSortOrder: String, CaseIterable, Identifiable {
    case largestFirst = "Largest First"
    case oldestFirst = "Oldest First"
    case nameAsc = "Name A–Z"

    var id: String { rawValue }
}

private struct FolderGroup: Identifiable {
    let id: String
    let displayPath: String
    let items: [CandidateFile]
    let totalBytes: Int64
    let oldestDate: Date
}

struct DashboardView: View {
    @EnvironmentObject private var appState: AppState
    let openSettings: () -> Void
    @State private var searchText: String = ""
    @State private var sortOrder: CandidateSortOrder = .largestFirst
    @State private var groupByFolder: Bool = true
    @State private var expandedFolders: Set<String> = []
    @State private var cachedFiltered: [CandidateFile] = []
    @State private var cachedFilteredIDs: Set<String> = []
    @State private var cachedGroups: [FolderGroup] = []
    @State private var cachedSelectedBytes: Int64 = 0

    private func recomputeListCache() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [CandidateFile]
        if trimmed.isEmpty {
            base = appState.candidates
        } else {
            let q = trimmed.lowercased()
            base = appState.candidates.filter {
                $0.url.lastPathComponent.lowercased().contains(q)
                    || $0.relativePath.lowercased().contains(q)
                    || $0.url.deletingLastPathComponent().path.lowercased().contains(q)
            }
        }
        let sorted = sortCandidates(base)
        cachedFiltered = sorted
        cachedFilteredIDs = Set(sorted.map(\.id))

        if groupByFolder {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let grouped = Dictionary(grouping: sorted) {
                $0.url.deletingLastPathComponent().path
            }
            let groups: [FolderGroup] = grouped.map { folderPath, items in
                let totalBytes = items.reduce(0) { $0 + $1.sizeBytes }
                let oldest = items.map(\.effectiveLastUsedAt).min() ?? Date()
                let display = folderPath.hasPrefix(home)
                    ? "~" + folderPath.dropFirst(home.count)
                    : folderPath
                return FolderGroup(
                    id: folderPath,
                    displayPath: display,
                    items: items,
                    totalBytes: totalBytes,
                    oldestDate: oldest
                )
            }
            switch sortOrder {
            case .largestFirst:
                cachedGroups = groups.sorted {
                    if $0.totalBytes != $1.totalBytes { return $0.totalBytes > $1.totalBytes }
                    return $0.displayPath < $1.displayPath
                }
            case .oldestFirst:
                cachedGroups = groups.sorted {
                    if $0.oldestDate != $1.oldestDate { return $0.oldestDate < $1.oldestDate }
                    return $0.totalBytes > $1.totalBytes
                }
            case .nameAsc:
                cachedGroups = groups.sorted {
                    $0.displayPath.localizedStandardCompare($1.displayPath) == .orderedAscending
                }
            }
        } else {
            cachedGroups = []
        }
    }

    private func recomputeSelectedBytes() {
        let selected = appState.selectedCandidateIDs
        var total: Int64 = 0
        for item in appState.candidates where selected.contains(item.id) {
            total += item.sizeBytes
        }
        cachedSelectedBytes = total
    }

    private func sortCandidates(_ items: [CandidateFile]) -> [CandidateFile] {
        switch sortOrder {
        case .largestFirst:
            return items.sorted {
                if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
                return $0.effectiveLastUsedAt < $1.effectiveLastUsedAt
            }
        case .oldestFirst:
            return items.sorted {
                if $0.effectiveLastUsedAt != $1.effectiveLastUsedAt {
                    return $0.effectiveLastUsedAt < $1.effectiveLastUsedAt
                }
                return $0.sizeBytes > $1.sizeBytes
            }
        case .nameAsc:
            return items.sorted {
                $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
            }
        }
    }

    private var diskUsedRatio: Double {
        guard appState.diskTotalBytes > 0 else { return 0 }
        let used = Double(appState.diskTotalBytes - appState.diskFreeBytes)
        return min(max(used / Double(appState.diskTotalBytes), 0), 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSummaryCards

            quickRuleBar

            if appState.pendingCount > 0 && !appState.isSweeping {
                HStack {
                    Label(
                        "\(appState.pendingCount) queued file(s) waiting for space or Google Drive sync.",
                        systemImage: "clock.arrow.circlepath"
                    )
                    .font(.callout)
                    Spacer()
                    Button("Retry Queued Now") {
                        Task { await appState.retryPendingSweepsIfReady() }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }

            if appState.isSweeping {
                sweepProgressCard
            }

            candidateListSection
        }
        .padding(20)
        .onAppear {
            recomputeListCache()
            recomputeSelectedBytes()
        }
        .onChange(of: appState.candidates) { _ in
            recomputeListCache()
            recomputeSelectedBytes()
        }
        .onChange(of: appState.selectedCandidateIDs) { _ in
            recomputeSelectedBytes()
        }
        .onChange(of: searchText) { _ in recomputeListCache() }
        .onChange(of: sortOrder) { _ in recomputeListCache() }
        .onChange(of: groupByFolder) { _ in recomputeListCache() }
    }

    private var headerSummaryCards: some View {
        HStack(spacing: 12) {
            // Local Storage card
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Local Disk", systemImage: "internaldrive")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(formatByteSize(appState.diskFreeBytes)) free")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(appState.diskFreeBytes < 5_000_000_000 ? .red : .secondary)
                }
                ProgressView(value: diskUsedRatio)
                    .tint(diskUsedRatio > 0.9 ? .red : (diskUsedRatio > 0.75 ? .orange : .blue))
                Text("\(formatByteSize(max(0, appState.diskTotalBytes - appState.diskFreeBytes))) used of \(formatByteSize(appState.diskTotalBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            // Recoverable card
            VStack(alignment: .leading, spacing: 6) {
                Label("Eligible to Sweep", systemImage: "sparkles.rectangle.stack")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(formatByteSize(appState.scanStats.totalStaleBytes))
                    .font(.title2.weight(.bold).monospacedDigit())
                Text("\(appState.candidates.count) files unused > \(appState.config.staleDays) days")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

            // Google Drive Connection card
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Google Drive", systemImage: "icloud")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Circle()
                        .fill((appState.driveApiReady || appState.driveAppStatus.isReady) ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                }
                if appState.driveApiReady {
                    Text("Drive API Ready")
                        .font(.subheadline.weight(.semibold))
                    Text("Direct cloud upload (0 local cache)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if appState.driveAppStatus.isReady {
                    Text("Google Drive.app Active")
                        .font(.subheadline.weight(.semibold))
                    Text(appState.driveAppStatus.accountEmail ?? "FileProvider mounted")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not Connected")
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        if appState.driveAppStatus.installed && !appState.driveAppStatus.running {
                            Button("Open Drive.app") {
                                appState.openGoogleDriveApp()
                            }
                            .font(.caption)
                            .buttonStyle(.link)
                        }
                        Button("Setup in Settings") {
                            openSettings()
                        }
                        .font(.caption)
                        .buttonStyle(.link)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var quickRuleBar: some View {
        HStack(spacing: 12) {
            Text("Inactivity Rule:")
                .font(.callout.weight(.medium))

            Picker("Stale Threshold", selection: Binding(
                get: { appState.config.staleDays },
                set: { newDays in
                    appState.config.staleDays = newDays
                    appState.saveConfig()
                    Task { await appState.runScan() }
                }
            )) {
                Text("2 Weeks (14d)").tag(14)
                Text("4 Weeks (28d)").tag(28)
                Text("8 Weeks (56d)").tag(56)
                Text("12 Weeks (84d)").tag(84)
                if ![14, 28, 56, 84].contains(appState.config.staleDays) {
                    Text("\(appState.config.staleDays) Days").tag(appState.config.staleDays)
                }
            }
            .labelsHidden()
            .frame(width: 150)

            Toggle("Auto-sweep on launch", isOn: Binding(
                get: { appState.config.autoSweepOnLaunch },
                set: { val in
                    appState.config.autoSweepOnLaunch = val
                    appState.saveConfig()
                }
            ))
            .toggleStyle(.checkbox)

            Spacer()

            Button {
                if appState.isScanning {
                    appState.cancelScan()
                } else {
                    Task { await appState.runScan() }
                }
            } label: {
                Label(
                    appState.isScanning ? "Stop Scan (\(appState.scannedSoFar))" : "Scan Now",
                    systemImage: appState.isScanning ? "stop.circle" : "arrow.clockwise"
                )
            }
            .disabled(appState.isSweeping)

            Button {
                Task { await appState.runSweep(onlySelected: true) }
            } label: {
                Label(
                    "Sweep Selected (\(appState.selectedCandidateIDs.count))",
                    systemImage: "icloud.and.arrow.up"
                )
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                appState.isScanning
                    || appState.isSweeping
                    || appState.selectedCandidateIDs.isEmpty
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
    }

    private var sweepProgressCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Sweeping to Google Drive: \(appState.sweepCurrentFileName)")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("\(appState.sweepProgressIndex) / \(appState.sweepProgressTotal)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Stop", role: .destructive) {
                    appState.cancelSweep()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
            ProgressView(
                value: Double(appState.sweepProgressIndex),
                total: Double(max(appState.sweepProgressTotal, 1))
            )
            if !appState.sweepThroughputSummary.isEmpty {
                Text(appState.sweepThroughputSummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private var candidateListSection: some View {
        let filtered = cachedFiltered
        let filteredIDs = cachedFilteredIDs
        let selectedInFiltered = filteredIDs.intersection(appState.selectedCandidateIDs).count
        let allSelected = !filteredIDs.isEmpty && selectedInFiltered == filteredIDs.count
        let masterTickIcon = selectedInFiltered == 0
            ? "square"
            : (allSelected ? "checkmark.square.fill" : "minus.square.fill")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Filter eligible files by name or path...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180, maxWidth: 320)

                Picker("Sort", selection: $sortOrder) {
                    ForEach(CandidateSortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 135)

                Toggle("Group by Folder", isOn: $groupByFolder)
                    .toggleStyle(.checkbox)

                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    if allSelected {
                        appState.selectedCandidateIDs.subtract(filteredIDs)
                    } else {
                        appState.selectedCandidateIDs.formUnion(filteredIDs)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: masterTickIcon)
                            .foregroundStyle(selectedInFiltered > 0 ? .blue : .secondary)
                        Text(allSelected ? "Unselect All" : "Select All")
                            .font(.callout.weight(.medium))
                    }
                }
                .buttonStyle(.plain)
                .disabled(filtered.isEmpty)

                Text("•")
                    .foregroundStyle(.secondary)

                Button("Select All") {
                    appState.selectedCandidateIDs.formUnion(filteredIDs)
                }
                .buttonStyle(.borderless)
                .disabled(filtered.isEmpty || allSelected)

                Button("Unselect All") {
                    appState.selectedCandidateIDs.subtract(filteredIDs)
                }
                .buttonStyle(.borderless)
                .disabled(selectedInFiltered == 0)

                Spacer()

                Text("Selected: \(appState.selectedCandidateIDs.count) files (\(formatByteSize(cachedSelectedBytes)))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))

            if filtered.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: appState.isScanning ? "magnifyingglass" : "checkmark.seal")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(appState.isScanning ? "Scanning watched folders..." : "No unused files older than \(appState.config.staleDays) days found.")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groupByFolder {
                let groups = cachedGroups
                List {
                    ForEach(groups.prefix(300)) { group in
                        FolderGroupRow(
                            group: group,
                            isExpanded: expandedFolders.contains(group.id),
                            selectedIDs: appState.selectedCandidateIDs,
                            onToggleExpand: {
                                if expandedFolders.contains(group.id) {
                                    expandedFolders.remove(group.id)
                                } else {
                                    expandedFolders.insert(group.id)
                                }
                            },
                            onToggleSelectFolder: {
                                let ids = Set(group.items.map(\.id))
                                let allSelected = ids.isSubset(of: appState.selectedCandidateIDs)
                                if allSelected {
                                    appState.selectedCandidateIDs.subtract(ids)
                                } else {
                                    appState.selectedCandidateIDs.formUnion(ids)
                                }
                            },
                            onToggleItem: { itemID in
                                if appState.selectedCandidateIDs.contains(itemID) {
                                    appState.selectedCandidateIDs.remove(itemID)
                                } else {
                                    appState.selectedCandidateIDs.insert(itemID)
                                }
                            }
                        )
                    }
                    if groups.count > 300 {
                        Text("Showing top 300 of \(groups.count) folders. Use search to narrow down.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                List {
                    ForEach(filtered.prefix(500)) { item in
                        CandidateRow(
                            item: item,
                            isSelected: appState.selectedCandidateIDs.contains(item.id),
                            toggle: {
                                if appState.selectedCandidateIDs.contains(item.id) {
                                    appState.selectedCandidateIDs.remove(item.id)
                                } else {
                                    appState.selectedCandidateIDs.insert(item.id)
                                }
                            }
                        )
                    }
                    if filtered.count > 500 {
                        Text("Showing top 500 of \(filtered.count) eligible files (\(sortOrder.rawValue)). Use search to filter or Sweep Selected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

private struct FolderGroupRow: View {
    let group: FolderGroup
    let isExpanded: Bool
    let selectedIDs: Set<String>
    let onToggleExpand: () -> Void
    let onToggleSelectFolder: () -> Void
    let onToggleItem: (String) -> Void

    private var selectionIcon: String {
        let ids = group.items.map(\.id)
        let selectedCount = ids.filter { selectedIDs.contains($0) }.count
        if selectedCount == 0 { return "square" }
        if selectedCount == ids.count { return "checkmark.square.fill" }
        return "minus.square.fill"
    }

    private var hasAnySelected: Bool {
        group.items.contains { selectedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button(action: onToggleSelectFolder) {
                    Image(systemName: selectionIcon)
                        .foregroundStyle(hasAnySelected ? .blue : .secondary)
                }
                .buttonStyle(.plain)

                Button(action: onToggleExpand) {
                    HStack(spacing: 8) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)

                        Image(systemName: "folder.fill")
                            .foregroundStyle(.blue)

                        Text(group.displayPath)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        Text("\(group.items.count) files")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text(formatByteSize(group.totalBytes))
                            .font(.callout.weight(.bold).monospacedDigit())
                            .frame(minWidth: 78, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 3)

            if isExpanded {
                VStack(spacing: 2) {
                    ForEach(group.items.prefix(200)) { item in
                        CandidateRow(
                            item: item,
                            isSelected: selectedIDs.contains(item.id),
                            toggle: { onToggleItem(item.id) }
                        )
                        .padding(.leading, 26)
                    }
                    if group.items.count > 200 {
                        Text("Showing top 200 of \(group.items.count) files in this folder.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 26)
                    }
                }
            }
        }
    }
}

private struct CandidateRow: View {
    let item: CandidateFile
    let isSelected: Bool
    let toggle: () -> Void

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        return df
    }()

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? .blue : .secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.url.lastPathComponent)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(item.url.deletingLastPathComponent().path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(formatByteSize(item.sizeBytes))
                    .font(.callout.monospacedDigit())
                Text("\(Int(item.ageDays))d ago (\(Self.dateFormatter.string(from: item.effectiveLastUsedAt)))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
