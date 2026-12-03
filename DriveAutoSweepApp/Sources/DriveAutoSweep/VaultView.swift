import AppKit
import DriveAutoSweepCore
import SwiftUI

private enum VaultSortOrder: String, CaseIterable, Identifiable {
    case largestFirst = "Largest First"
    case recentFirst = "Recently Swept"
    case nameAsc = "Name A–Z"

    var id: String { rawValue }
}

private struct VaultFolderGroup: Identifiable {
    let id: String
    let displayPath: String
    let records: [SweptRecord]
    let totalBytes: Int64
    let latestSweptAt: Date
}

struct VaultView: View {
    @EnvironmentObject private var appState: AppState
    @State private var searchText: String = ""
    @State private var sortOrder: VaultSortOrder = .largestFirst
    @State private var groupByFolder: Bool = true
    @State private var expandedFolders: Set<String> = []
    @State private var cachedRecords: [SweptRecord] = []
    @State private var cachedGroups: [VaultFolderGroup] = []

    private func recomputeVaultCache() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [SweptRecord]
        if trimmed.isEmpty {
            base = appState.sweptRecords
        } else {
            let q = trimmed.lowercased()
            base = appState.sweptRecords.filter {
                $0.originalPath.lowercased().contains(q)
                    || $0.drivePath.lowercased().contains(q)
            }
        }
        let sorted = sortRecords(base)
        cachedRecords = sorted

        if groupByFolder {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let grouped = Dictionary(grouping: sorted) {
                URL(fileURLWithPath: $0.originalPath).deletingLastPathComponent().path
            }
            let groups: [VaultFolderGroup] = grouped.map { folderPath, items in
                let totalBytes = items.reduce(0) { $0 + $1.sizeBytes }
                let latest = items.map(\.sweptAt).max() ?? .distantPast
                let display = folderPath.hasPrefix(home)
                    ? "~" + folderPath.dropFirst(home.count)
                    : folderPath
                return VaultFolderGroup(
                    id: folderPath,
                    displayPath: display,
                    records: items,
                    totalBytes: totalBytes,
                    latestSweptAt: latest
                )
            }
            switch sortOrder {
            case .largestFirst:
                cachedGroups = groups.sorted {
                    if $0.totalBytes != $1.totalBytes { return $0.totalBytes > $1.totalBytes }
                    return $0.displayPath < $1.displayPath
                }
            case .recentFirst:
                cachedGroups = groups.sorted {
                    if $0.latestSweptAt != $1.latestSweptAt { return $0.latestSweptAt > $1.latestSweptAt }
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

    private func sortRecords(_ items: [SweptRecord]) -> [SweptRecord] {
        switch sortOrder {
        case .largestFirst:
            return items.sorted {
                if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
                return $0.sweptAt > $1.sweptAt
            }
        case .recentFirst:
            return items.sorted {
                if $0.sweptAt != $1.sweptAt { return $0.sweptAt > $1.sweptAt }
                return $0.sizeBytes > $1.sizeBytes
            }
        case .nameAsc:
            return items.sorted {
                URL(fileURLWithPath: $0.originalPath).lastPathComponent
                    .localizedStandardCompare(URL(fileURLWithPath: $1.originalPath).lastPathComponent) == .orderedAscending
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Swept Vault")
                        .font(.title2.weight(.bold))
                    Text("\(appState.vaultCount) files offloaded to Google Drive (\(formatByteSize(appState.vaultBytes)) saved locally)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    appState.refreshVault()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }

            HStack(spacing: 10) {
                TextField("Search swept files...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180, maxWidth: 280)

                Picker("Sort", selection: $sortOrder) {
                    ForEach(VaultSortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
                .labelsHidden()
                .frame(width: 140)

                Toggle("Group by Folder", isOn: $groupByFolder)
                    .toggleStyle(.checkbox)

                Spacer()
            }

            if cachedRecords.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "archivebox")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No swept files yet")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Files swept to Google Drive will appear here so you can open or restore them anytime.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groupByFolder {
                List(cachedGroups) { group in
                    VaultFolderRow(
                        group: group,
                        isExpanded: expandedFolders.contains(group.id),
                        onToggleExpand: {
                            if expandedFolders.contains(group.id) {
                                expandedFolders.remove(group.id)
                            } else {
                                expandedFolders.insert(group.id)
                            }
                        },
                        onRestoreFolder: {
                            Task { await appState.restoreRecords(group.records) }
                        },
                        onRestoreRecord: { rec in
                            Task { await appState.restoreRecord(rec) }
                        }
                    )
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                List(cachedRecords) { record in
                    VaultCompactRow(record: record, showPath: true) {
                        Task { await appState.restoreRecord(record) }
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(20)
        .onAppear { recomputeVaultCache() }
        .onChange(of: appState.sweptRecords) { _ in recomputeVaultCache() }
        .onChange(of: searchText) { _ in recomputeVaultCache() }
        .onChange(of: sortOrder) { _ in recomputeVaultCache() }
        .onChange(of: groupByFolder) { _ in recomputeVaultCache() }
    }
}

private struct VaultFolderRow: View {
    let group: VaultFolderGroup
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onRestoreFolder: () -> Void
    let onRestoreRecord: (SweptRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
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

                        Text("\(group.records.count) files")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text(formatByteSize(group.totalBytes))
                            .font(.callout.weight(.bold).monospacedDigit())
                            .frame(minWidth: 70, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button("Restore Folder", action: onRestoreFolder)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
            }
            .padding(.vertical, 3)

            if isExpanded {
                VStack(spacing: 2) {
                    ForEach(group.records.prefix(200)) { record in
                        VaultCompactRow(record: record, showPath: false) {
                            onRestoreRecord(record)
                        }
                        .padding(.leading, 22)
                    }
                    if group.records.count > 200 {
                        Text("Showing top 200 of \(group.records.count) files in this folder.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 22)
                    }
                }
            }
        }
    }
}

private struct VaultCompactRow: View {
    let record: SweptRecord
    let showPath: Bool
    let onRestore: () -> Void

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        return df
    }()

    var body: some View {
        let origURL = URL(fileURLWithPath: record.originalPath)
        HStack(spacing: 10) {
            Image(systemName: "doc.badge.gearshape")
                .font(.callout)
                .foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 1) {
                Text(origURL.lastPathComponent)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if showPath {
                    Text(origURL.deletingLastPathComponent().path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Swept \(Self.dateFormatter.string(from: record.sweptAt)) • .\(record.shortcutStyle)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Text(formatByteSize(record.sizeBytes))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 62, alignment: .trailing)

            Button {
                let url = URL(fileURLWithPath: record.shortcutPath)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "folder")
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help("Show Shortcut in Finder")

            Button {
                if let url = URL(string: record.driveURL) {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Image(systemName: "arrow.up.right.square")
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .help("Open in Google Drive")

            Button("Restore", action: onRestore)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 2)
    }
}
