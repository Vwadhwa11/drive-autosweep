import AppKit
import Combine
import DriveAutoSweepCore
import Foundation

@MainActor
public final class AppState: ObservableObject {
    @Published public var config: AppSweepConfig
    @Published public var candidates: [CandidateFile] = []
    @Published public var selectedCandidateIDs: Set<String> = []
    @Published public var scanStats: ScanStats = ScanStats()
    @Published public var sweptRecords: [SweptRecord] = []
    @Published public var vaultCount: Int = 0
    @Published public var vaultBytes: Int64 = 0
    @Published public var pendingCount: Int = 0

    @Published public var diskTotalBytes: Int64 = 0
    @Published public var diskFreeBytes: Int64 = 0
    @Published public var driveAppStatus: DriveAppStatus = DriveAppBackend.detectStatus()
    @Published public var driveApiReady: Bool = false
    @Published public var driveApiMessage: String = ""

    @Published public var isScanning: Bool = false
    @Published public var scannedSoFar: Int = 0
    @Published public var isSweeping: Bool = false
    @Published public var sweepProgressIndex: Int = 0
    @Published public var sweepProgressTotal: Int = 0
    @Published public var sweepCurrentFileName: String = ""
    @Published public var sweepBytesCompleted: Int64 = 0
    @Published public var sweepTotalBytes: Int64 = 0
    @Published public var sweepStartDate: Date?
    @Published public var isAuthenticating: Bool = false

    @Published public var statusBanner: String?
    @Published public var errorBanner: String?
    @Published public var showLaunchConfirmSheet: Bool = false
    @Published public var activities: [ActivityEntry] = []

    private var backgroundTimer: Timer?
    private var didRunLaunchAutoSweep = false
    private var cachedManifest: ManifestStore?
    private var activeScanTask: Task<(candidates: [CandidateFile], stats: ScanStats), Never>?
    private var activeSweepTask: Task<SweepExecutionReport, Error>?
    private var pendingCompletedIDs: Set<String> = []
    private var lastProgressUITime: CFAbsoluteTime = 0
    private var lastBatchFlushTime: CFAbsoluteTime = 0

    private func getManifest() throws -> ManifestStore {
        if let cachedManifest {
            return cachedManifest
        }
        let store = try ManifestStore(dbURL: config.manifestDBURL)
        cachedManifest = store
        return store
    }

    public init() {
        self.config = AppSweepConfig.load()
        refreshSystemStatus()
        refreshVault()
        configureBackgroundTimer()
    }

    public func handleAppDidLaunch() {
        guard !didRunLaunchAutoSweep else { return }
        didRunLaunchAutoSweep = true

        if config.autoSweepOnLaunch {
            log("INFO", "App launched with Auto-Sweep on Launch enabled.")
            Task {
                await retryPendingSweepsIfReady()
                await runScan()
                guard !candidates.isEmpty else { return }
                if config.autoSweepExecutesWithoutPrompt {
                    await runSweep(onlySelected: false)
                } else {
                    showLaunchConfirmSheet = true
                }
            }
        } else {
            Task {
                await retryPendingSweepsIfReady()
                await runScan()
            }
        }
    }

    public func saveConfig() {
        do {
            try config.save()
            configureBackgroundTimer()
            refreshSystemStatus()
        } catch {
            errorBanner = "Failed saving settings: \(error.localizedDescription)"
        }
    }

    public func configureBackgroundTimer() {
        backgroundTimer?.invalidate()
        backgroundTimer = nil
        guard config.backgroundIntervalHours > 0 else { return }
        let interval = TimeInterval(config.backgroundIntervalHours) * 3600.0
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.log("INFO", "Scheduled background sweep triggered.")
                await self.retryPendingSweepsIfReady()
                await self.runScan()
                if !self.candidates.isEmpty {
                    await self.runSweep(onlySelected: false)
                }
            }
        }
    }

    public func refreshSystemStatus() {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        if let vals = try? homeURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            diskTotalBytes = Int64(vals.volumeTotalCapacity ?? 0)
            diskFreeBytes = vals.volumeAvailableCapacityForImportantUsage ?? 0
        }
        driveAppStatus = DriveAppBackend.detectStatus()
        let api = DriveApiBackend(config: config)
        let res = api.isReady()
        driveApiReady = res.ready
        driveApiMessage = res.message
    }

    public func refreshVault() {
        do {
            let store = try getManifest()
            sweptRecords = try store.listSwept(limit: 500)
            let sum = try store.summary()
            vaultCount = sum.count
            vaultBytes = sum.totalBytes
            pendingCount = (try? store.listPending().count) ?? 0
        } catch {
            log("ERROR", "Failed reading manifest: \(error.localizedDescription)")
        }
    }

    public func cancelScan() {
        activeScanTask?.cancel()
        activeScanTask = nil
        isScanning = false
        log("WARN", "Scan cancelled by user.")
    }

    public func cancelSweep() {
        activeSweepTask?.cancel()
        activeSweepTask = nil
        flushPendingUIUpdates(force: true)
        isSweeping = false
        statusBanner = "Sweep paused/cancelled. Completed files remain safely on Google Drive."
        log("WARN", "Sweep cancelled by user.")
        refreshVault()
        refreshSystemStatus()
    }

    public func retryPendingSweepsIfReady() async {
        guard pendingCount > 0, !isSweeping else { return }
        guard diskFreeBytes >= 100 * 1024 * 1024 else { return }
        guard driveApiReady || driveAppStatus.isReady else { return }

        isSweeping = true
        sweepProgressIndex = 0
        sweepProgressTotal = pendingCount
        sweepBytesCompleted = 0
        sweepTotalBytes = 0
        sweepStartDate = Date()
        sweepCurrentFileName = ""
        let cfg = config
        let engine = SweepEngine()
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try await engine.executePendingSweeps(
                    config: cfg,
                    progressHandler: { idx, total, cand in
                        Task { @MainActor [weak self] in
                            self?.sweepProgressIndex = idx
                            self?.sweepProgressTotal = total
                            self?.sweepCurrentFileName = cand.url.lastPathComponent
                        }
                    },
                    onItemCompleted: { cand, ok in
                        Task { @MainActor [weak self] in
                            self?.applyLiveItemResult(cand, succeeded: ok)
                        }
                    }
                )
            }.value
            isSweeping = false
            if report.sweptCount > 0 {
                statusBanner = "Auto-swept \(report.sweptCount) queued files (\(formatByteSize(report.sweptBytes)))."
                log("INFO", statusBanner ?? "Queued sweeps processed.")
            }
            refreshVault()
            refreshSystemStatus()
        } catch {
            isSweeping = false
            log("WARN", "Queued sweep retry deferred: \(error.localizedDescription)")
        }
    }

    private func recordThrottledProgress(idx: Int, total: Int, fileName: String) {
        let now = CFAbsoluteTimeGetCurrent()
        if idx >= total || (now - lastProgressUITime) >= 0.1 {
            lastProgressUITime = now
            sweepProgressIndex = idx
            sweepProgressTotal = total
            sweepCurrentFileName = fileName
        }
    }

    private func applyLiveItemResult(_ candidate: CandidateFile, succeeded: Bool) {
        if succeeded {
            sweepBytesCompleted += candidate.sizeBytes
            vaultCount += 1
            vaultBytes += candidate.sizeBytes
            pendingCompletedIDs.insert(candidate.id)
            log("INFO", "Uploaded & swept \(candidate.url.lastPathComponent) (\(formatByteSize(candidate.sizeBytes)))")
            flushPendingUIUpdates(force: false)
        }
    }

    private func flushPendingUIUpdates(force: Bool) {
        guard !pendingCompletedIDs.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard force || pendingCompletedIDs.count >= 25 || (now - lastBatchFlushTime) >= 0.4 else {
            return
        }
        lastBatchFlushTime = now
        let doneIDs = pendingCompletedIDs
        pendingCompletedIDs.removeAll(keepingCapacity: true)
        selectedCandidateIDs.subtract(doneIDs)
        candidates.removeAll { doneIDs.contains($0.id) }
        scanStats.staleCount = candidates.count
        scanStats.totalStaleBytes = candidates.reduce(0) { $0 + $1.sizeBytes }
        refreshDiskSpaceOnly()
    }

    public var sweepThroughputSummary: String {
        guard let start = sweepStartDate else { return "" }
        let elapsed = max(0.5, Date().timeIntervalSince(start))
        let bytesPerSec = Double(sweepBytesCompleted) / elapsed
        let mbPerSec = bytesPerSec / (1024.0 * 1024.0)
        var parts = ["\(formatByteSize(sweepBytesCompleted)) / \(formatByteSize(sweepTotalBytes))"]
        if mbPerSec >= 0.05 {
            parts.append(String(format: "%.1f MB/s", mbPerSec))
            let remaining = Double(max(0, sweepTotalBytes - sweepBytesCompleted))
            let etaSec = remaining / bytesPerSec
            if etaSec >= 3600 {
                parts.append(String(format: "~%.1fh left", etaSec / 3600.0))
            } else if etaSec >= 60 {
                parts.append(String(format: "~%dm left", Int(etaSec / 60.0)))
            } else {
                parts.append(String(format: "~%ds left", max(1, Int(etaSec))))
            }
        }
        return parts.joined(separator: " • ")
    }

    private func refreshDiskSpaceOnly() {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        if let vals = try? homeURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            diskTotalBytes = Int64(vals.volumeTotalCapacity ?? 0)
            diskFreeBytes = vals.volumeAvailableCapacityForImportantUsage ?? 0
        }
    }

    public func changeShortcutStyle(_ newStyle: ShortcutStyle) {
        config.shortcutStyle = newStyle
        saveConfig()
        let cfg = config
        Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try SweepEngine().convertAllShortcuts(config: cfg, to: newStyle)
                }.value
                refreshVault()
                if report.convertedCount > 0 {
                    statusBanner = "Updated \(report.convertedCount) local shortcuts to \(newStyle.rawValue)."
                    log("INFO", statusBanner ?? "Converted shortcuts.")
                }
                if !report.errors.isEmpty {
                    errorBanner = "Some shortcuts could not convert: \(report.errors.prefix(3).joined(separator: "; "))"
                }
            } catch {
                errorBanner = "Shortcut update failed: \(error.localizedDescription)"
            }
        }
    }

    public func runScan() async {
        guard !isScanning && !isSweeping else { return }
        isScanning = true
        scannedSoFar = 0
        errorBanner = nil
        let cfg = config
        var lastScanTick: CFAbsoluteTime = 0

        let task = Task.detached(priority: .userInitiated) {
            let scanner = FileScanner()
            return scanner.scan(config: cfg, progressHandler: { count in
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastScanTick >= 0.12 {
                    lastScanTick = now
                    Task { @MainActor [weak self] in
                        self?.scannedSoFar = count
                    }
                }
            })
        }
        activeScanTask = task
        let result = await task.value
        activeScanTask = nil

        candidates = result.0
        scanStats = result.1
        selectedCandidateIDs = Set(result.0.map(\.id))
        isScanning = false
        refreshSystemStatus()
        log(
            "INFO",
            "Scan complete: \(result.1.scannedFiles) scanned, \(result.0.count) eligible (> \(cfg.staleDays) days, \(formatByteSize(result.1.totalStaleBytes)))."
        )
    }

    public func runSweep(onlySelected: Bool) async {
        guard !isSweeping else { return }
        let items = onlySelected
            ? candidates.filter { selectedCandidateIDs.contains($0.id) }
            : candidates
        guard !items.isEmpty else {
            statusBanner = "No files selected to sweep."
            return
        }

        isSweeping = true
        errorBanner = nil
        statusBanner = nil
        sweepProgressIndex = 0
        sweepProgressTotal = items.count
        sweepBytesCompleted = 0
        sweepTotalBytes = items.reduce(0) { $0 + $1.sizeBytes }
        sweepStartDate = Date()
        sweepCurrentFileName = ""
        pendingCompletedIDs.removeAll(keepingCapacity: true)

        let cfg = config
        let engine = SweepEngine()

        let task = Task.detached(priority: .userInitiated) {
            try await engine.executeSweep(
                candidates: items,
                config: cfg,
                progressHandler: { idx, total, cand in
                    Task { @MainActor [weak self] in
                        self?.recordThrottledProgress(idx: idx, total: total, fileName: cand.url.lastPathComponent)
                    }
                },
                onItemCompleted: { cand, ok in
                    Task { @MainActor [weak self] in
                        self?.applyLiveItemResult(cand, succeeded: ok)
                    }
                }
            )
        }
        activeSweepTask = task

        do {
            let report = try await task.value
            activeSweepTask = nil
            flushPendingUIUpdates(force: true)
            isSweeping = false
            if report.failures.isEmpty {
                statusBanner = "Swept \(report.sweptCount) files (\(formatByteSize(report.sweptBytes))) to Google Drive."
            } else {
                errorBanner = "Swept \(report.sweptCount) files; \(report.failures.count) failed (e.g. \(report.failures[0].1))."
            }
            log(
                report.failures.isEmpty ? "INFO" : "WARN",
                "Sweep finished: \(report.sweptCount) swept (\(formatByteSize(report.sweptBytes))), \(report.failures.count) failures."
            )
            for (url, msg) in report.failures.prefix(10) {
                log("ERROR", "Failed \(url.lastPathComponent): \(msg)")
            }
            refreshVault()
            refreshSystemStatus()
        } catch {
            activeSweepTask = nil
            flushPendingUIUpdates(force: true)
            isSweeping = false
            errorBanner = error.localizedDescription
            log("ERROR", "Sweep aborted: \(error.localizedDescription)")
            refreshVault()
        }
    }

    public func restoreRecord(_ record: SweptRecord) async {
        errorBanner = nil
        let cfg = config
        let engine = SweepEngine()
        do {
            let restored = try await Task.detached(priority: .userInitiated) {
                try await engine.restoreRecord(record, config: cfg)
            }.value
            statusBanner = "Restored \(restored.lastPathComponent) to original location."
            log("INFO", "Restored \(restored.path)")
            refreshVault()
            refreshSystemStatus()
        } catch {
            errorBanner = "Restore failed: \(error.localizedDescription)"
            log("ERROR", "Restore failed for \(record.originalPath): \(error.localizedDescription)")
        }
    }

    public func restoreRecords(_ records: [SweptRecord]) async {
        guard !records.isEmpty else { return }
        errorBanner = nil
        let cfg = config
        let engine = SweepEngine()
        let workers = min(8, max(2, cfg.maxConcurrentUploads))
        let result = await Task.detached(priority: .userInitiated) {
            await engine.restoreRecordsParallel(records, config: cfg, maxConcurrent: workers) { rec, res in
                Task { @MainActor [weak self] in
                    switch res {
                    case .success(let url):
                        self?.log("INFO", "Restored \(url.path)")
                    case .failure(let err):
                        self?.log("ERROR", "Restore failed for \(rec.originalPath): \(err.localizedDescription)")
                    }
                }
            }
        }.value
        refreshVault()
        refreshSystemStatus()
        if result.failed == 0 {
            statusBanner = "Restored \(result.restored) files to their original folder."
        } else {
            errorBanner = "Restored \(result.restored) files; \(result.failed) failed (see Activity Log)."
        }
    }

    public func importOAuthCredentials() {
        let panel = NSOpenPanel()
        panel.title = "Select Google Cloud Desktop OAuth credentials.json"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let srcURL = panel.url else { return }
        do {
            try FileManager.default.createDirectory(at: config.stateURL, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: config.credentialsURL.path) {
                try FileManager.default.removeItem(at: config.credentialsURL)
            }
            try FileManager.default.copyItem(at: srcURL, to: config.credentialsURL)
            refreshSystemStatus()
            log("INFO", "Imported OAuth credentials from \(srcURL.lastPathComponent)")
        } catch {
            errorBanner = "Failed importing credentials: \(error.localizedDescription)"
        }
    }

    public func signInDriveApi() async {
        isAuthenticating = true
        errorBanner = nil
        let api = DriveApiBackend(config: config)
        do {
            let email = try await api.authenticate()
            isAuthenticating = false
            refreshSystemStatus()
            statusBanner = "Signed into Google Drive API\(email.map { " as \($0)" } ?? "")."
            log("INFO", statusBanner ?? "Signed into Google Drive API")
        } catch {
            isAuthenticating = false
            errorBanner = "Google Sign-In failed: \(error.localizedDescription)"
            log("ERROR", "Google Sign-In failed: \(error.localizedDescription)")
        }
    }

    public func signOutDriveApi() {
        DriveApiBackend(config: config).signOut()
        refreshSystemStatus()
        log("INFO", "Signed out of Google Drive API.")
    }

    public func openGoogleDriveApp() {
        let appURL = URL(fileURLWithPath: "/Applications/Google Drive.app")
        NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.refreshSystemStatus()
            }
        }
    }

    public func isCloudStorageURL(_ url: URL) -> Bool {
        let cloudPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/CloudStorage")
            .resolvingSymlinksInPath()
            .path
        let resolved = url.resolvingSymlinksInPath().path
        return resolved == cloudPath || resolved.hasPrefix(cloudPath + "/")
    }

    public func discoverHomeSubfolders() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        guard let items = try? fm.contentsOfDirectory(
            at: home,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items.filter { url in
            let name = url.lastPathComponent
            if name == "Library" || name == "Public" { return false }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard vals?.isDirectory == true else { return false }
            return !isCloudStorageURL(url)
        }.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    public func normalizedDisplayPath(for url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if url.path == home { return "~" }
        return url.path.hasPrefix(home + "/")
            ? "~/" + url.path.dropFirst(home.count + 1)
            : url.path
    }

    public func addWatchPath(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        if isCloudStorageURL(url) {
            errorBanner = "Skipped '\(trimmed)' because it points inside Google Drive/CloudStorage (already in cloud)."
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            errorBanner = "Folder does not exist: \(url.path)"
            return
        }
        let display = normalizedDisplayPath(for: url)
        if !config.watchPaths.contains(display) {
            config.watchPaths.append(display)
            saveConfig()
        }
    }

    public func addWatchFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Watch for Unused Files"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            addWatchPath(url.path)
        }
    }

    public func removeWatchFolder(_ raw: String) {
        config.watchPaths.removeAll { $0 == raw }
        saveConfig()
    }

    public func updateLaunchAtLogin(_ enabled: Bool) {
        config.launchAtLogin = enabled
        if let err = SweepEngine.setLaunchAtLogin(enabled: enabled) {
            log("WARN", "Launch at Login update note: \(err)")
        }
        saveConfig()
    }

    public func log(_ level: String, _ message: String) {
        let entry = ActivityEntry(level: level, message: message)
        activities.insert(entry, at: 0)
        if activities.count > 400 {
            activities.removeLast(activities.count - 400)
        }
    }
}
