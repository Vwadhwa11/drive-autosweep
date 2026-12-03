import DriveAutoSweepCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var preset: InactivityPreset = .twelveWeeks
    @State private var customFolderInput: String = ""
    @State private var showHomeFoldersSheet: Bool = false

    private func syncPresetFromConfig() {
        if let matched = InactivityPreset(rawValue: appState.config.staleDays), matched != .custom {
            preset = matched
        } else {
            preset = .custom
        }
    }

    var body: some View {
        Form {
            Section("Launch & Automation") {
                Toggle("Auto-sweep automatically when Drive Auto-Sweep launches", isOn: Binding(
                    get: { appState.config.autoSweepOnLaunch },
                    set: {
                        appState.config.autoSweepOnLaunch = $0
                        appState.saveConfig()
                    }
                ))

                if appState.config.autoSweepOnLaunch {
                    Toggle("Execute immediately on launch without asking first", isOn: Binding(
                        get: { appState.config.autoSweepExecutesWithoutPrompt },
                        set: {
                            appState.config.autoSweepExecutesWithoutPrompt = $0
                            appState.saveConfig()
                        }
                    ))
                    .padding(.leading, 18)
                }

                Picker("Periodic Background Auto-Sweep", selection: Binding(
                    get: { appState.config.backgroundIntervalHours },
                    set: {
                        appState.config.backgroundIntervalHours = $0
                        appState.saveConfig()
                    }
                )) {
                    Text("Manual / Launch Only").tag(0)
                    Text("Every 1 Hour").tag(1)
                    Text("Every 6 Hours").tag(6)
                    Text("Every 24 Hours (Daily)").tag(24)
                    Text("Every 7 Days (Weekly)").tag(168)
                }

                Toggle("Launch Drive Auto-Sweep at Mac Login", isOn: Binding(
                    get: { appState.config.launchAtLogin },
                    set: { appState.updateLaunchAtLogin($0) }
                ))
            }

            Section("Inactivity & Utilization Rules") {
                Picker("Sweep files unused for more than", selection: $preset) {
                    ForEach(InactivityPreset.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .onChange(of: preset) { newPreset in
                    if newPreset != .custom {
                        appState.config.staleDays = newPreset.rawValue
                        appState.saveConfig()
                    }
                }

                HStack {
                    Text("Exact threshold (days)")
                    Spacer()
                    Stepper(
                        "\(appState.config.staleDays) days (\(String(format: "%.1f", Double(appState.config.staleDays) / 7.0)) weeks)",
                        value: Binding(
                            get: { appState.config.staleDays },
                            set: {
                                appState.config.staleDays = max(1, $0)
                                syncPresetFromConfig()
                                appState.saveConfig()
                            }
                        ),
                        in: 1...730
                    )
                }

                Picker("How Utilization Is Measured", selection: Binding(
                    get: { appState.config.utilizationMetric },
                    set: {
                        appState.config.utilizationMetric = $0
                        appState.saveConfig()
                    }
                )) {
                    ForEach(UtilizationMetric.allCases) { metric in
                        Text(metric.displayName).tag(metric)
                    }
                }

                Picker("Minimum File Size to Sweep", selection: Binding(
                    get: { appState.config.minFileSizeBytes },
                    set: {
                        appState.config.minFileSizeBytes = $0
                        appState.saveConfig()
                    }
                )) {
                    Text("All files (0 B)").tag(Int64(0))
                    Text("1 KB+").tag(Int64(1024))
                    Text("100 KB+").tag(Int64(102_400))
                    Text("1 MB+").tag(Int64(1_048_576))
                    Text("10 MB+").tag(Int64(10_485_760))
                }
            }

            Section("Watched Folders") {
                ForEach(appState.config.watchPaths, id: \.self) { path in
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(.blue)
                        Text(path)
                        Spacer()
                        Button(role: .destructive) {
                            appState.removeWatchFolder(path)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                HStack(spacing: 8) {
                    TextField("Enter folder path (e.g. ~/Projects or /Users/vaibhavwadhwa/)", text: $customFolderInput)
                        .textFieldStyle(.roundedBorder)
                    Button("Add Path") {
                        appState.addWatchPath(customFolderInput)
                        customFolderInput = ""
                    }
                    .disabled(customFolderInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                HStack(spacing: 12) {
                    Button {
                        appState.addWatchFolder()
                    } label: {
                        Label("Choose Folder...", systemImage: "folder.badge.plus")
                    }

                    Button {
                        showHomeFoldersSheet = true
                    } label: {
                        Label("Browse Home (~) Folders...", systemImage: "house")
                    }
                }
            }

            Section("Google Drive Destination & Shortcut Style") {
                Picker("Sync Backend", selection: Binding(
                    get: { appState.config.backend },
                    set: {
                        appState.config.backend = $0
                        appState.saveConfig()
                    }
                )) {
                    ForEach(BackendMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Shortcut Left Locally", selection: Binding(
                    get: { appState.config.shortcutStyle },
                    set: { appState.changeShortcutStyle($0) }
                )) {
                    ForEach(ShortcutStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }

                TextField("Google Drive Root Folder", text: Binding(
                    get: { appState.config.driveRootFolder },
                    set: {
                        appState.config.driveRootFolder = $0
                        appState.saveConfig()
                    }
                ))

                Picker("Parallel Transfer Streams", selection: Binding(
                    get: { appState.config.maxConcurrentUploads },
                    set: {
                        appState.config.maxConcurrentUploads = $0
                        appState.saveConfig()
                    }
                )) {
                    Text("2 Streams (Low CPU / RAM)").tag(2)
                    Text("4 Streams (Balanced)").tag(4)
                    Text("8 Streams (Fast)").tag(8)
                    Text("12 Streams").tag(12)
                    Text("16 Streams (Max)").tag(16)
                }

                Picker("Upload Chunk Size", selection: Binding(
                    get: { appState.config.uploadChunkSizeMB },
                    set: {
                        appState.config.uploadChunkSizeMB = $0
                        appState.saveConfig()
                    }
                )) {
                    Text("8 MB (Low RAM)").tag(8)
                    Text("16 MB (Recommended)").tag(16)
                    Text("32 MB (High Speed)").tag(32)
                }

                Picker("Low-Disk Safety Buffer (Drive.app)", selection: Binding(
                    get: { appState.config.minFreeDiskMB },
                    set: {
                        appState.config.minFreeDiskMB = $0
                        appState.saveConfig()
                    }
                )) {
                    Text("256 MB").tag(256)
                    Text("512 MB (Recommended)").tag(512)
                    Text("1 GB").tag(1024)
                }

                if !appState.driveApiReady {
                    Text("Tip: Google Drive.app throttles uploads (~1–3 MB/s). For 45 GB+ in ~20 mins with 0 local cache, sign into Google Drive REST API below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Verify MD5 checksum before deleting local original", isOn: Binding(
                    get: { appState.config.verifyChecksum },
                    set: {
                        appState.config.verifyChecksum = $0
                        appState.saveConfig()
                    }
                ))

                Toggle("Evict local FileProvider cache when using Google Drive.app", isOn: Binding(
                    get: { appState.config.evictInDriveApp },
                    set: {
                        appState.config.evictInDriveApp = $0
                        appState.saveConfig()
                    }
                ))
            }

            Section("Google Drive.app Status") {
                LabeledContent("Status", value: appState.driveAppStatus.summaryMessage)
                if let mp = appState.driveAppStatus.mountPoint {
                    LabeledContent("Mount Point", value: mp.path)
                }
                HStack {
                    Button("Refresh Status") {
                        appState.refreshSystemStatus()
                    }
                    if appState.driveAppStatus.installed && !appState.driveAppStatus.running {
                        Button("Launch Google Drive.app") {
                            appState.openGoogleDriveApp()
                        }
                    }
                }
            }

            Section("Google Drive REST API (OAuth2 Direct Upload)") {
                LabeledContent("API Status", value: appState.driveApiMessage)
                HStack {
                    Button("Load OAuth credentials.json...") {
                        appState.importOAuthCredentials()
                    }

                    if appState.driveApiReady {
                        Button("Sign Out", role: .destructive) {
                            appState.signOutDriveApi()
                        }
                    } else {
                        Button(appState.isAuthenticating ? "Waiting for Browser..." : "Sign In with Google Drive") {
                            Task { await appState.signInDriveApi() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(appState.isAuthenticating || !FileManager.default.fileExists(atPath: appState.config.credentialsURL.path))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            syncPresetFromConfig()
            appState.refreshSystemStatus()
        }
        .sheet(isPresented: $showHomeFoldersSheet) {
            HomeFoldersPickerSheet()
                .environmentObject(appState)
        }
    }
}

private struct HomeFoldersPickerSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let homeSubfolders = appState.discoverHomeSubfolders()
        let homeURL = FileManager.default.homeDirectoryForCurrentUser

        VStack(alignment: .leading, spacing: 14) {
            Text("Add Folders from \(homeURL.path)")
                .font(.headline)
            Text("Select top-level folders in your Home directory (or your entire Home folder with Library & CloudStorage safely excluded).")
                .font(.caption)
                .foregroundStyle(.secondary)

            List {
                Toggle(isOn: Binding(
                    get: { appState.config.watchPaths.contains("~") },
                    set: { enabled in
                        if enabled {
                            appState.addWatchPath(homeURL.path)
                        } else {
                            appState.removeWatchFolder("~")
                        }
                    }
                )) {
                    Label("Entire Home Base (~) — Safe Mode", systemImage: "house.fill")
                        .fontWeight(.semibold)
                }

                ForEach(homeSubfolders, id: \.path) { folderURL in
                    let display = appState.normalizedDisplayPath(for: folderURL)
                    Toggle(isOn: Binding(
                        get: { appState.config.watchPaths.contains(display) },
                        set: { enabled in
                            if enabled {
                                appState.addWatchPath(folderURL.path)
                            } else {
                                appState.removeWatchFolder(display)
                            }
                        }
                    )) {
                        Label(folderURL.lastPathComponent, systemImage: "folder")
                    }
                }
            }
            .frame(height: 300)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
