import AppKit
import CryptoKit
import Foundation
import SQLite3

public struct DriveAppStatus {
    public let installed: Bool
    public let running: Bool
    public let accountToken: String?
    public let accountEmail: String?
    public let mountPoint: URL?
    public let myDriveURL: URL?
    public let ipcSocketActive: Bool

    public var isReady: Bool {
        installed && running && myDriveURL != nil
    }

    public var summaryMessage: String {
        if !installed {
            return "Google Drive.app is not installed in /Applications."
        }
        if !running {
            return "Google Drive.app is installed but not running."
        }
        if myDriveURL == nil {
            return "Google Drive.app is running, but 'My Drive' is not mounted or signed in yet."
        }
        return "Connected to Google Drive.app (\(accountEmail ?? "active account"))"
    }
}

public protocol SweepBackend {
    var name: String { get }
    func uploadFile(_ candidate: CandidateFile, config: AppSweepConfig) async throws -> UploadResult
    func downloadFile(
        driveFileId: String?,
        drivePath: String,
        to destinationURL: URL,
        expectedMD5: String?
    ) async throws -> URL
}

public final class DriveAppBackend: SweepBackend {
    public let name = "drive_app"

    public init() {}

    public static func detectStatus() -> DriveAppStatus {
        let fm = FileManager.default
        let appURL = URL(fileURLWithPath: "/Applications/Google Drive.app")
        let installed = fm.fileExists(atPath: appURL.path)

        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.google.drivefs" || $0.localizedName == "Google Drive"
        }

        let prefsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let settingsPlist = prefsDir.appendingPathComponent("com.google.drivefs.settings.plist")
        let prefsPlist = prefsDir.appendingPathComponent("com.google.drivefs.plist")

        var mountPoint: URL?
        var accountToken: String?

        if let data = try? Data(contentsOf: settingsPlist),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        {
            accountToken = dict["CurrentAccountToken"] as? String
            if let perAccRaw = dict["PerAccountPreferences"] as? String,
               let perAccData = perAccRaw.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: perAccData) as? [String: Any],
               let entries = parsed["per_account_preferences"] as? [[String: Any]]
            {
                for entry in entries {
                    if let tok = accountToken, (entry["key"] as? String) != tok {
                        continue
                    }
                    if let val = entry["value"] as? [String: Any],
                       let mp = val["mount_point_path"] as? String
                    {
                        mountPoint = URL(fileURLWithPath: mp)
                        break
                    }
                }
            }
        }

        if mountPoint == nil, let tok = accountToken {
            let myDriveLink = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Google/DriveFS")
                .appendingPathComponent(tok)
                .appendingPathComponent("my-drive")
            let resolved = myDriveLink.resolvingSymlinksInPath()
            if resolved.lastPathComponent == "My Drive",
               (try? fm.contentsOfDirectory(atPath: resolved.path)) != nil
            {
                mountPoint = resolved.deletingLastPathComponent()
            }
        }

        if mountPoint == nil {
            let cloudDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
            if let children = try? fm.contentsOfDirectory(at: cloudDir, includingPropertiesForKeys: nil) {
                for child in children where child.lastPathComponent.hasPrefix("GoogleDrive-") {
                    // Preserved backup domains carry a " (DD-MM-YY HH:MM)" suffix or marker file.
                    if child.lastPathComponent.contains(" (") {
                        continue
                    }
                    let marker = child.appendingPathComponent(".drive_fs_ignore_preserved_domain")
                    let myDrive = child.appendingPathComponent("My Drive")
                    if !fm.fileExists(atPath: marker.path),
                       (try? fm.contentsOfDirectory(atPath: myDrive.path)) != nil
                    {
                        mountPoint = child
                        break
                    }
                }
            }
        }

        var email: String?
        if let mp = mountPoint, mp.lastPathComponent.hasPrefix("GoogleDrive-") {
            let raw = String(mp.lastPathComponent.dropFirst("GoogleDrive-".count))
            email = raw.components(separatedBy: " (").first
        }

        var myDriveURL: URL?
        if let mp = mountPoint {
            let candidate = mp.appendingPathComponent("My Drive")
            if (try? fm.contentsOfDirectory(atPath: candidate.path)) != nil {
                myDriveURL = candidate
            }
        }

        var ipcActive = false
        if let data = try? Data(contentsOf: prefsPlist),
           let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let ipcPath = dict["ShellIpcPath"] as? String
        {
            ipcActive = fm.fileExists(atPath: ipcPath)
        }

        return DriveAppStatus(
            installed: installed,
            running: running,
            accountToken: accountToken,
            accountEmail: email,
            mountPoint: mountPoint,
            myDriveURL: myDriveURL,
            ipcSocketActive: ipcActive
        )
    }

    public static func driveFSMetadataDB(accountToken: String?) -> URL? {
        guard let token = accountToken, !token.isEmpty else { return nil }
        let db = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/DriveFS")
            .appendingPathComponent(token)
            .appendingPathComponent("metadata_sqlite_db")
        return FileManager.default.fileExists(atPath: db.path) ? db : nil
    }

    public static func resolveCloudDocId(accountToken: String?, myDriveRelativeParts: [String]) -> String? {
        guard let dbURL = driveFSMetadataDB(accountToken: accountToken) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }

        let rootSQL = """
        SELECT i.stable_id
        FROM items i
        LEFT JOIN stable_parents p ON i.stable_id = p.item_stable_id
        WHERE i.local_title = 'My Drive'
          AND p.parent_stable_id IS NULL
          AND i.is_tombstone = 0
          AND i.trashed = 0
        LIMIT 1;
        """
        var rootStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, rootSQL, -1, &rootStmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(rootStmt) }
        guard sqlite3_step(rootStmt) == SQLITE_ROW else { return nil }

        var currentStableId = sqlite3_column_int64(rootStmt, 0)
        var resolvedId: String?

        let childSQL = """
        SELECT i.stable_id, i.id
        FROM items i
        JOIN stable_parents p ON i.stable_id = p.item_stable_id
        WHERE p.parent_stable_id = ?
          AND i.local_title = ?
          AND i.is_tombstone = 0
          AND i.trashed = 0
        LIMIT 1;
        """
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        for part in myDriveRelativeParts {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, childSQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, currentStableId)
            sqlite3_bind_text(stmt, 2, part, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            currentStableId = sqlite3_column_int64(stmt, 0)
            if let cStr = sqlite3_column_text(stmt, 1) {
                resolvedId = String(cString: cStr)
            } else {
                resolvedId = nil
            }
        }

        if let id = resolvedId, !id.isEmpty, !id.hasPrefix("local-") {
            return id
        }
        return nil
    }

    private static func waitForCloudDocId(
        accountToken: String?,
        myDriveRelativeParts: [String],
        timeoutSeconds: TimeInterval = 45.0
    ) async -> String? {
        guard driveFSMetadataDB(accountToken: accountToken) != nil else { return nil }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() <= deadline {
            if let cloudId = resolveCloudDocId(accountToken: accountToken, myDriveRelativeParts: myDriveRelativeParts) {
                return cloudId
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }

    private struct StagedItem {
        let candidate: CandidateFile
        let dest: URL
        let relParts: [String]
        let localMD5: String
    }

    private static func copyAndHash(from src: URL, to dest: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: src)
        defer { try? reader.close() }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let writer = try FileHandle(forWritingTo: dest)
        defer { try? writer.close() }

        var hasher = Insecure.MD5()
        let bufferBytes = 4 * 1024 * 1024
        while autoreleasepool(invoking: {
            let chunk = reader.readData(ofLength: bufferBytes)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            writer.write(chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stageItem(
        _ candidate: CandidateFile,
        status: DriveAppStatus,
        myDrive: URL,
        config: AppSweepConfig
    ) throws -> StagedItem {
        let fm = FileManager.default
        let rootLabel = candidate.rootURL.lastPathComponent.isEmpty ? "root" : candidate.rootURL.lastPathComponent
        var dest = myDrive
            .appendingPathComponent(config.driveRootFolder)
            .appendingPathComponent(rootLabel)
            .appendingPathComponent(candidate.relativePath)

        let minFloorBytes = Int64(max(128, config.minFreeDiskMB)) * 1024 * 1024
        if !fm.fileExists(atPath: dest.path) {
            let vals = try? myDrive.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            let freeBytes = vals?.volumeAvailableCapacityForImportantUsage ?? 0
            let needed = candidate.sizeBytes + minFloorBytes
            if freeBytes > 0 && freeBytes < needed {
                throw NSError(
                    domain: "DriveAutoSweep.DriveApp",
                    code: 10,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Low disk safety pause (\(formatByteSize(freeBytes)) free, keeping \(config.minFreeDiskMB) MB buffer); queued for retry."
                    ]
                )
            }
        }

        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        var localMD5: String
        if fm.fileExists(atPath: dest.path) {
            localMD5 = try ChecksumHelper.md5Hex(of: candidate.url)
            let existingSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? -1
            let existingMD5 = (try? ChecksumHelper.md5Hex(of: dest)) ?? ""
            if existingSize != candidate.sizeBytes || existingMD5 != localMD5 {
                let dir = dest.deletingLastPathComponent()
                let ext = dest.pathExtension
                let stem = dest.deletingPathExtension().lastPathComponent
                var idx = 1
                while fm.fileExists(atPath: dest.path) {
                    let fname = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
                    dest = dir.appendingPathComponent(fname)
                    idx += 1
                }
            }
        } else {
            localMD5 = ""
        }

        if !fm.fileExists(atPath: dest.path) {
            let tmpDest = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).autosweep_tmp")
            try? fm.removeItem(at: tmpDest)
            localMD5 = try Self.copyAndHash(from: candidate.url, to: tmpDest)
            if config.verifyChecksum {
                let copiedMD5 = try ChecksumHelper.md5Hex(of: tmpDest)
                guard copiedMD5 == localMD5 else {
                    try? fm.removeItem(at: tmpDest)
                    throw NSError(
                        domain: "DriveAutoSweep.DriveApp",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch while copying to Google Drive mount."]
                    )
                }
            }
            if Darwin.rename(tmpDest.path, dest.path) != 0 {
                try? fm.removeItem(at: tmpDest)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        let myDrivePrefix = myDrive.path.hasSuffix("/") ? myDrive.path : myDrive.path + "/"
        let relStr = dest.path.hasPrefix(myDrivePrefix)
            ? String(dest.path.dropFirst(myDrivePrefix.count))
            : dest.lastPathComponent
        let relParts = relStr.split(separator: "/").map(String.init)
        return StagedItem(candidate: candidate, dest: dest, relParts: relParts, localMD5: localMD5)
    }

    private func buildResult(
        staged: StagedItem,
        cloudId: String?,
        status: DriveAppStatus,
        config: AppSweepConfig
    ) -> UploadResult {
        if config.evictInDriveApp {
            try? FileManager.default.evictUbiquitousItem(at: staged.dest)
        }
        let driveURL: String
        if let cid = cloudId {
            driveURL = "https://drive.google.com/file/d/\(cid)/view"
        } else {
            let escapedName = staged.dest.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
                ?? staged.dest.lastPathComponent
            driveURL = "https://drive.google.com/drive/search?q=\(escapedName)"
        }
        return UploadResult(
            backendName: name,
            driveFileId: cloudId,
            driveURL: driveURL,
            drivePath: staged.dest.path,
            md5Checksum: staged.localMD5,
            sizeBytes: staged.candidate.sizeBytes,
            verified: true,
            accountEmail: status.accountEmail
        )
    }

    public func uploadFile(_ candidate: CandidateFile, config: AppSweepConfig) async throws -> UploadResult {
        let status = Self.detectStatus()
        guard status.isReady, let myDrive = status.myDriveURL else {
            throw NSError(
                domain: "DriveAutoSweep.DriveApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: status.summaryMessage]
            )
        }

        let staged = try stageItem(candidate, status: status, myDrive: myDrive, config: config)
        var cloudId: String?
        if Self.driveFSMetadataDB(accountToken: status.accountToken) != nil {
            let syncTimeout = min(900.0, max(90.0, 45.0 + Double(candidate.sizeBytes) / 500_000.0))
            cloudId = await Self.waitForCloudDocId(
                accountToken: status.accountToken,
                myDriveRelativeParts: staged.relParts,
                timeoutSeconds: syncTimeout
            )
            if cloudId == nil {
                throw NSError(
                    domain: "DriveAutoSweep.DriveApp",
                    code: 11,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Google Drive.app has not finished uploading \(staged.dest.lastPathComponent) to the cloud yet; local file kept safe and queued."
                    ]
                )
            }
        }
        return buildResult(staged: staged, cloudId: cloudId, status: status, config: config)
    }

    /// Stage all candidates in a packet into DriveFS together so Google Drive.app uploads them in parallel,
    /// finalizing each file as soon as its cloud doc_id appears in metadata_sqlite_db.
    public func uploadPacket(
        _ packet: [CandidateFile],
        config: AppSweepConfig,
        onItemResult: (CandidateFile, Result<UploadResult, Error>) -> Void
    ) async {
        let status = Self.detectStatus()
        guard status.isReady, let myDrive = status.myDriveURL else {
            let err = NSError(
                domain: "DriveAutoSweep.DriveApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: status.summaryMessage]
            )
            for cand in packet {
                onItemResult(cand, .failure(err))
            }
            return
        }

        var stagedList: [StagedItem] = []
        for cand in packet {
            do {
                let staged = try stageItem(cand, status: status, myDrive: myDrive, config: config)
                stagedList.append(staged)
            } catch {
                onItemResult(cand, .failure(error))
            }
        }

        guard !stagedList.isEmpty else { return }

        if Self.driveFSMetadataDB(accountToken: status.accountToken) == nil {
            for staged in stagedList {
                onItemResult(
                    staged.candidate,
                    .success(buildResult(staged: staged, cloudId: nil, status: status, config: config))
                )
            }
            return
        }

        let totalBytes = stagedList.reduce(Int64(0)) { $0 + $1.candidate.sizeBytes }
        let packetTimeout = min(1200.0, max(120.0, 60.0 + Double(totalBytes) / 400_000.0))
        let deadline = Date().addingTimeInterval(packetTimeout)
        var remaining = stagedList

        while !remaining.isEmpty && Date() <= deadline {
            var stillWaiting: [StagedItem] = []
            for staged in remaining {
                if let cloudId = Self.resolveCloudDocId(
                    accountToken: status.accountToken,
                    myDriveRelativeParts: staged.relParts
                ) {
                    onItemResult(
                        staged.candidate,
                        .success(buildResult(staged: staged, cloudId: cloudId, status: status, config: config))
                    )
                } else {
                    stillWaiting.append(staged)
                }
            }
            remaining = stillWaiting
            if !remaining.isEmpty {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }

        for staged in remaining {
            let err = NSError(
                domain: "DriveAutoSweep.DriveApp",
                code: 11,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Google Drive.app has not finished uploading \(staged.dest.lastPathComponent) to the cloud yet; local file kept safe and queued."
                ]
            )
            onItemResult(staged.candidate, .failure(err))
        }
    }

    public func downloadFile(
        driveFileId: String?,
        drivePath: String,
        to destinationURL: URL,
        expectedMD5: String?
    ) async throws -> URL {
        let src = URL(fileURLWithPath: drivePath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else {
            throw NSError(
                domain: "DriveAutoSweep.DriveApp",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "File not found in Google Drive mount: \(src.path). Open Google Drive.app first."]
            )
        }
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).restore_tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)
        if let expectedMD5 {
            let actual = try ChecksumHelper.md5Hex(of: tmp)
            guard actual == expectedMD5 else {
                try? fm.removeItem(at: tmp)
                throw NSError(
                    domain: "DriveAutoSweep.DriveApp",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch while restoring from Google Drive mount."]
                )
            }
        }
        if Darwin.rename(tmp.path, destinationURL.path) != 0 {
            try? fm.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return destinationURL
    }
}
