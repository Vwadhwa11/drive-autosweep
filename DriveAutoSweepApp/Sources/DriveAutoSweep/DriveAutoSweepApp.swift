import DriveAutoSweepCore
import SwiftUI

@main
struct DriveAutoSweepApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Drive Auto-Sweep", id: "main") {
            MainContentView()
                .environmentObject(appState)
                .frame(minWidth: 940, minHeight: 620)
                .onAppear {
                    appState.handleAppDidLaunch()
                }
        }
        .defaultSize(width: 1040, height: 680)

        MenuBarExtra {
            MenuBarContentView(openMainWindow: {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            })
            .environmentObject(appState)
        } label: {
            Label("Drive Auto-Sweep", systemImage: appState.isSweeping ? "icloud.and.arrow.up.fill" : "externaldrive.badge.icloud")
        }
    }
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case dashboard = "Dashboard"
    case vault = "Swept Vault"
    case settings = "Settings"
    case activity = "Activity Log"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.33percent"
        case .vault: return "archivebox"
        case .settings: return "slider.horizontal.3"
        case .activity: return "list.bullet.rectangle"
        }
    }
}

struct MainContentView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectedTab: SidebarTab = .dashboard

    var body: some View {
        NavigationSplitView {
            List(SidebarTab.allCases, selection: $selectedTab) { tab in
                Label {
                    HStack {
                        Text(tab.rawValue)
                        Spacer()
                        if tab == .dashboard && !appState.candidates.isEmpty {
                            Text("\(appState.candidates.count)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.blue.opacity(0.18))
                                .clipShape(Capsule())
                        } else if tab == .vault && appState.vaultCount > 0 {
                            Text("\(appState.vaultCount)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.secondary.opacity(0.18))
                                .clipShape(Capsule())
                        }
                    }
                } icon: {
                    Image(systemName: tab.icon)
                }
                .tag(tab)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                if let err = appState.errorBanner {
                    BannerBar(text: err, isError: true) {
                        appState.errorBanner = nil
                    }
                } else if let info = appState.statusBanner {
                    BannerBar(text: info, isError: false) {
                        appState.statusBanner = nil
                    }
                }

                switch selectedTab {
                case .dashboard:
                    DashboardView(openSettings: { selectedTab = .settings })
                case .vault:
                    VaultView()
                case .settings:
                    SettingsView()
                case .activity:
                    ActivityLogView()
                }
            }
        }
        .sheet(isPresented: $appState.showLaunchConfirmSheet) {
            LaunchSweepPromptSheet()
                .environmentObject(appState)
        }
    }
}

private struct BannerBar: View {
    let text: String
    let isError: Bool
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
            Text(text)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("Dismiss", action: dismiss)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(isError ? Color.red.opacity(0.12) : Color.green.opacity(0.12))
    }
}

private struct LaunchSweepPromptSheet: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.title)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading) {
                    Text("Auto-Sweep Ready")
                        .font(.headline)
                    Text("Files unused for more than \(appState.config.staleDays) days (\(appState.config.staleDays / 7) weeks)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Text(
                "Found \(appState.candidates.count) stale files totaling \(formatByteSize(appState.scanStats.totalStaleBytes)). " +
                "Sweeping will upload them to Google Drive, verify checksums, and leave a \(appState.config.shortcutStyle.rawValue) shortcut in place."
            )
            .font(.body)

            HStack {
                Button("Review in Dashboard") {
                    appState.showLaunchConfirmSheet = false
                }
                Spacer()
                Button("Sweep All Now") {
                    appState.showLaunchConfirmSheet = false
                    Task { await appState.runSweep(onlySelected: false) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}

private struct MenuBarContentView: View {
    @EnvironmentObject private var appState: AppState
    let openMainWindow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Free Space: \(formatByteSize(appState.diskFreeBytes))")
                .font(.headline)
            Text("Recoverable (> \(appState.config.staleDays)d): \(formatByteSize(appState.scanStats.totalStaleBytes)) (\(appState.candidates.count) files)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("In Vault: \(appState.vaultCount) files (\(formatByteSize(appState.vaultBytes)))")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            Button(appState.isScanning ? "Scanning..." : "Scan Now") {
                Task { await appState.runScan() }
            }
            .disabled(appState.isScanning || appState.isSweeping)

            Button(appState.isSweeping ? "Sweeping..." : "Auto-Sweep Eligible Files") {
                Task { await appState.runSweep(onlySelected: false) }
            }
            .disabled(appState.isScanning || appState.isSweeping || appState.candidates.isEmpty)

            Divider()

            Button("Open Drive Auto-Sweep Dashboard") {
                openMainWindow()
            }

            Button("Quit") {
                NSApp.terminate(nil)
            }
        }
        .padding(6)
    }
}
