import Foundation
import ServiceManagement

public struct SweepExecutionReport {
    public let sweptCount: Int
    public let sweptBytes: Int64
    public let failures: [(URL, String)]
}

public struct ShortcutConversionReport {
    public let convertedCount: Int
    public let errors: [String]
}

public final class SweepEngine {
    public init() {}

    public func selectBackend(config: AppSweepConfig) throws -> SweepBackend {
        let api = DriveApiBackend(config: config)
        let app = DriveAppBackend()

        switch config.backend {
        case .driveApi:
            let (ok, msg) = api.isReady()
            if !ok {
                throw NSError(domain: "DriveAutoSweep", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            return api
        case .driveApp:
            let status = DriveAppBackend.detectStatus()
            if !status.isReady {
                throw NSError(domain: "DriveAutoSweep", code: 2, userInfo: [NSLocalizedDescriptionKey: status.summaryMessage])
            }
            return app
        case .auto:
            if api.isReady().ready {
                return api
            }
            let status = DriveAppBackend.detectStatus()
            if status.isReady {
                return app
            }
            throw NSError(
                domain: "DriveAutoSweep",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Neither Google Drive API nor Google Drive.app is ready. Open & sign into Google Drive.app, or configure OAuth in Settings."
                ]
            )
        }
    }

    private static func buildPackets(
        from candidates: [CandidateFile],
        isDriveApp: Bool,
        minFreeDiskMB: Int
    ) -> [[CandidateFile]] {
        let maxItemsPerPacket = isDriveApp ? 40 : 128
        let maxPacketBytes: Int64
        if isDriveApp {
            let homeURL = FileManager.default.homeDirectoryForCurrentUser
            let vals = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            let freeBytes = vals?.volumeAvailableCapacityForImportantUsage ?? (1_024 * 1_024 * 1_024)
            let floorBytes = Int64(max(128, minFreeDiskMB)) * 1024 * 1024
            let safeHeadroom = max(Int64(64 * 1024 * 1024), (freeBytes - floorBytes) / 2)
            maxPacketBytes = min(Int64(1_536 * 1024 * 1024), safeHeadroom)
        } else {
            maxPacketBytes = Int64(1_024 * 1024 * 1024)
        }

        var packets: [[CandidateFile]] = []
        var current: [CandidateFile] = []
        var currentBytes: Int64 = 0

        for cand in candidates {
            if !current.isEmpty
                && (current.count >= maxItemsPerPacket || currentBytes + cand.sizeBytes > maxPacketBytes)
            {
                packets.append(current)
                current = []
                currentBytes = 0
            }
            current.append(cand)
            currentBytes += cand.sizeBytes
        }
        if !current.isEmpty {
            packets.append(current)
        }
        return packets
    }

    public func executeSweep(
        candidates: [CandidateFile],
        config: AppSweepConfig,
        backendOverride: SweepBackend? = nil,
        progressHandler: ((Int, Int, CandidateFile) -> Void)? = nil,
        onItemCompleted: ((CandidateFile, Bool) -> Void)? = nil
    ) async throws -> SweepExecutionReport {
        let backend = try backendOverride ?? selectBackend(config: config)
        if config.shortcutStyle == .symlink && backend.name != "drive_app" {
            throw NSError(
                domain: "DriveAutoSweep",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Symlink shortcut style requires the Google Drive.app backend."]
            )
        }

        let manifest = try ManifestStore(dbURL: config.manifestDBURL)
        var sweptCount = 0
        var sweptBytes: Int64 = 0
        var failures: [(URL, String)] = []
        var completedCount = 0
        let totalCount = candidates.count

        func finalizeItem(_ candidate: CandidateFile, result: Result<UploadResult, Error>) {
            completedCount += 1
            progressHandler?(completedCount, totalCount, candidate)
            switch result {
            case .success(let upload):
                do {
                    guard upload.verified else {
                        throw NSError(
                            domain: "DriveAutoSweep",
                            code: 5,
                            userInfo: [NSLocalizedDescriptionKey: "Upload verification failed"]
                        )
                    }
                    let shortcutURL = try ShortcutCreator.create(
                        originalURL: candidate.url,
                        upload: upload,
                        style: config.shortcutStyle
                    )
                    try manifest.recordSweep(
                        originalURL: candidate.url,
                        shortcutURL: shortcutURL,
                        shortcutStyle: config.shortcutStyle,
                        upload: upload,
                        lastUsedAt: candidate.effectiveLastUsedAt
                    )
                    if config.shortcutStyle != .symlink && FileManager.default.fileExists(atPath: candidate.url.path) {
                        try FileManager.default.removeItem(at: candidate.url)
                    }
                    try? manifest.removePending(fileURL: candidate.url)
                    sweptCount += 1
                    sweptBytes += candidate.sizeBytes
                    onItemCompleted?(candidate, true)
                } catch {
                    try? manifest.enqueuePending(
                        fileURL: candidate.url,
                        rootURL: candidate.rootURL,
                        lastError: error.localizedDescription
                    )
                    failures.append((candidate.url, error.localizedDescription))
                    onItemCompleted?(candidate, false)
                }
            case .failure(let error):
                try? manifest.enqueuePending(
                    fileURL: candidate.url,
                    rootURL: candidate.rootURL,
                    lastError: error.localizedDescription
                )
                failures.append((candidate.url, error.localizedDescription))
                onItemCompleted?(candidate, false)
            }
        }

        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Sweeping files to Google Drive"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let isDriveApp = backend is DriveAppBackend
        let packets = Self.buildPackets(
            from: candidates,
            isDriveApp: isDriveApp,
            minFreeDiskMB: config.minFreeDiskMB
        )
        for packet in packets {
            if Task.isCancelled { break }
            if let first = packet.first {
                progressHandler?(completedCount, totalCount, first)
            }
            if let driveApp = backend as? DriveAppBackend {
                await driveApp.uploadPacket(packet, config: config) { cand, res in
                    finalizeItem(cand, result: res)
                }
            } else {
                // Concurrent multi-stream upload per packet.
                let maxConcurrent = max(1, min(16, config.maxConcurrentUploads))
                var nextIdx = 0
                await withTaskGroup(of: (CandidateFile, Result<UploadResult, Error>).self) { group in
                    let initial = min(maxConcurrent, packet.count)
                    for i in 0..<initial {
                        let cand = packet[i]
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                let res = try await backend.uploadFile(cand, config: config)
                                return (cand, .success(res))
                            } catch {
                                return (cand, .failure(error))
                            }
                        }
                    }
                    nextIdx = initial

                    while let (cand, res) = await group.next() {
                        finalizeItem(cand, result: res)
                        if Task.isCancelled { continue }
                        if nextIdx < packet.count {
                            let nextCand = packet[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                do {
                                    try Task.checkCancellation()
                                    let nextRes = try await backend.uploadFile(nextCand, config: config)
                                    return (nextCand, .success(nextRes))
                                } catch {
                                    return (nextCand, .failure(error))
                                }
                            }
                        }
                    }
                }
            }
        }

        return SweepExecutionReport(
            sweptCount: sweptCount,
            sweptBytes: sweptBytes,
            failures: failures
        )
    }

    public func executePendingSweeps(
        config: AppSweepConfig,
        backendOverride: SweepBackend? = nil,
        progressHandler: ((Int, Int, CandidateFile) -> Void)? = nil,
        onItemCompleted: ((CandidateFile, Bool) -> Void)? = nil
    ) async throws -> SweepExecutionReport {
        let manifest = try ManifestStore(dbURL: config.manifestDBURL)
        let pending = try manifest.listPending()
        guard !pending.isEmpty else {
            return SweepExecutionReport(sweptCount: 0, sweptBytes: 0, failures: [])
        }

        let fm = FileManager.default
        var candidates: [CandidateFile] = []
        for item in pending {
            let fileURL = URL(fileURLWithPath: item.filePath)
            guard fm.fileExists(atPath: fileURL.path) else {
                try? manifest.removePending(fileURL: fileURL)
                continue
            }
            let rootURL = URL(fileURLWithPath: item.rootPath)
            let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
            let rel = fileURL.path.hasPrefix(rootPrefix)
                ? String(fileURL.path.dropFirst(rootPrefix.count))
                : fileURL.lastPathComponent
            let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs?[.modificationDate] as? Date) ?? Date()
            let ctime = (attrs?[.creationDate] as? Date) ?? mtime
            let lastUsed = FileScanner.spotlightLastUsedDate(for: fileURL) ?? mtime
            let eff = max(lastUsed, mtime)
            candidates.append(
                CandidateFile(
                    url: fileURL,
                    rootURL: rootURL,
                    relativePath: rel,
                    sizeBytes: size,
                    modifiedAt: mtime,
                    createdAt: ctime,
                    spotlightLastUsedAt: lastUsed,
                    effectiveLastUsedAt: eff,
                    ageDays: Date().timeIntervalSince(eff) / 86_400.0
                )
            )
        }
        guard !candidates.isEmpty else {
            return SweepExecutionReport(sweptCount: 0, sweptBytes: 0, failures: [])
        }
        return try await executeSweep(
            candidates: candidates,
            config: config,
            backendOverride: backendOverride,
            progressHandler: progressHandler,
            onItemCompleted: onItemCompleted
        )
    }

    public func convertAllShortcuts(
        config: AppSweepConfig,
        to newStyle: ShortcutStyle
    ) throws -> ShortcutConversionReport {
        let manifest = try ManifestStore(dbURL: config.manifestDBURL)
        let records = try manifest.listSwept(limit: 10_000)
        let appStatus = DriveAppBackend.detectStatus()
        let fm = FileManager.default

        var converted = 0
        var errors: [String] = []

        for rec in records {
            let origURL = URL(fileURLWithPath: rec.originalPath)
            let oldShortcutURL = URL(fileURLWithPath: rec.shortcutPath)
            guard fm.fileExists(atPath: origURL.deletingLastPathComponent().path) else {
                continue
            }

            var fileId = rec.driveFileId
            var driveURL = rec.driveURL

            if fileId == nil && rec.backend == "drive_app", let myDrive = appStatus.myDriveURL {
                let prefix = myDrive.path.hasSuffix("/") ? myDrive.path : myDrive.path + "/"
                if rec.drivePath.hasPrefix(prefix) {
                    let rel = String(rec.drivePath.dropFirst(prefix.count))
                    let parts = rel.split(separator: "/").map(String.init)
                    if let resolved = DriveAppBackend.resolveCloudDocId(
                        accountToken: appStatus.accountToken,
                        myDriveRelativeParts: parts
                    ) {
                        fileId = resolved
                        driveURL = "https://drive.google.com/file/d/\(resolved)/view"
                    }
                }
            }

            let targetShortcutURL = ShortcutCreator.shortcutURL(for: origURL, style: newStyle)
            let alreadyMatches = rec.shortcutStyle == newStyle.rawValue
                && oldShortcutURL.path == targetShortcutURL.path
                && fm.fileExists(atPath: targetShortcutURL.path)
                && fileId == rec.driveFileId
                && driveURL == rec.driveURL

            if alreadyMatches {
                continue
            }

            if newStyle == .symlink && !rec.drivePath.hasPrefix("/") {
                errors.append("\(origURL.lastPathComponent): symlink requires a local drive_app path")
                continue
            }

            let upload = UploadResult(
                backendName: rec.backend,
                driveFileId: fileId,
                driveURL: driveURL,
                drivePath: rec.drivePath,
                md5Checksum: rec.md5Checksum,
                sizeBytes: rec.sizeBytes,
                verified: true,
                accountEmail: appStatus.accountEmail
            )

            do {
                let created = try ShortcutCreator.create(
                    originalURL: origURL,
                    upload: upload,
                    style: newStyle
                )
                if oldShortcutURL.path != created.path {
                    try? fm.removeItem(at: oldShortcutURL)
                }
                try manifest.updateShortcut(
                    recordId: rec.id,
                    shortcutURL: created,
                    shortcutStyle: newStyle,
                    driveFileId: fileId,
                    driveURL: driveURL
                )
                converted += 1
            } catch {
                errors.append("\(origURL.lastPathComponent): \(error.localizedDescription)")
            }
        }

        return ShortcutConversionReport(convertedCount: converted, errors: errors)
    }

    public func restoreRecord(
        _ record: SweptRecord,
        config: AppSweepConfig,
        keepShortcut: Bool = false,
        backendOverride: SweepBackend? = nil
    ) async throws -> URL {
        let backend: SweepBackend
        if let override = backendOverride {
            backend = override
        } else if record.backend == "drive_api" {
            backend = DriveApiBackend(config: config)
        } else {
            backend = DriveAppBackend()
        }

        let origURL = URL(fileURLWithPath: record.originalPath)
        let shortcutURL = URL(fileURLWithPath: record.shortcutPath)

        if shortcutURL.path == origURL.path {
            let vals = try? shortcutURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                try? FileManager.default.removeItem(at: shortcutURL)
            }
        }

        let restored = try await backend.downloadFile(
            driveFileId: record.driveFileId,
            drivePath: record.drivePath,
            to: origURL,
            expectedMD5: record.md5Checksum
        )

        if !keepShortcut && shortcutURL.path != origURL.path {
            try? FileManager.default.removeItem(at: shortcutURL)
        }

        let manifest = try ManifestStore(dbURL: config.manifestDBURL)
        try manifest.markRestored(recordId: record.id)
        return restored
    }

    public func restoreRecordsParallel(
        _ records: [SweptRecord],
        config: AppSweepConfig,
        maxConcurrent: Int = 6,
        onEachRestored: ((SweptRecord, Result<URL, Error>) -> Void)? = nil
    ) async -> (restored: Int, failed: Int) {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Restoring files from Google Drive"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let workers = max(1, min(12, maxConcurrent))
        var nextIdx = 0
        var restoredCount = 0
        var failedCount = 0

        await withTaskGroup(of: (SweptRecord, Result<URL, Error>).self) { group in
            let initial = min(workers, records.count)
            for i in 0..<initial {
                let rec = records[i]
                group.addTask {
                    do {
                        let url = try await self.restoreRecord(rec, config: config)
                        return (rec, .success(url))
                    } catch {
                        return (rec, .failure(error))
                    }
                }
            }
            nextIdx = initial

            while let (rec, res) = await group.next() {
                switch res {
                case .success: restoredCount += 1
                case .failure: failedCount += 1
                }
                onEachRestored?(rec, res)
                if nextIdx < records.count {
                    let nextRec = records[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        do {
                            let url = try await self.restoreRecord(nextRec, config: config)
                            return (nextRec, .success(url))
                        } catch {
                            return (nextRec, .failure(error))
                        }
                    }
                }
            }
        }
        return (restoredCount, failedCount)
    }

    public static func setLaunchAtLogin(enabled: Bool) -> String? {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        return nil
    }
}
