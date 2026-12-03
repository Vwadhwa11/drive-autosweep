import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class ManifestStore {
    public let dbURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    public init(dbURL: URL) throws {
        self.dbURL = dbURL
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try openAndConfigure()
        try initializeSchema()
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        lock.unlock()
    }

    private func openAndConfigure() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &handle, flags, nil) != SQLITE_OK {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown SQLite error"
            sqlite3_close(handle)
            throw NSError(domain: "DriveAutoSweep.SQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle

        let pragmas = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA temp_store=MEMORY;
        PRAGMA cache_size=-8000;
        PRAGMA busy_timeout=5000;
        """
        _ = sqlite3_exec(handle, pragmas, nil, nil, nil)
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let db else {
            throw NSError(domain: "DriveAutoSweep.SQLite", code: 10, userInfo: [NSLocalizedDescriptionKey: "Database closed"])
        }
        return try body(db)
    }

    private func initializeSchema() throws {
        try withDB { db in
            let sql = """
            CREATE TABLE IF NOT EXISTS swept_files (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                original_path TEXT UNIQUE NOT NULL,
                shortcut_path TEXT NOT NULL,
                shortcut_style TEXT NOT NULL,
                backend TEXT NOT NULL,
                drive_file_id TEXT,
                drive_url TEXT NOT NULL,
                drive_path TEXT NOT NULL,
                md5_checksum TEXT NOT NULL,
                size_bytes INTEGER NOT NULL,
                last_used_at REAL NOT NULL,
                swept_at REAL NOT NULL,
                status TEXT NOT NULL DEFAULT 'swept'
            );
            CREATE INDEX IF NOT EXISTS idx_swept_shortcut ON swept_files(shortcut_path);
            CREATE INDEX IF NOT EXISTS idx_swept_status_time ON swept_files(status, swept_at DESC);
            CREATE TABLE IF NOT EXISTS pending_sweeps (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                file_path TEXT UNIQUE NOT NULL,
                root_path TEXT NOT NULL,
                added_at REAL NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0,
                last_error TEXT
            );
            """
            var errMsg: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? "SQLite schema error"
                sqlite3_free(errMsg)
                throw NSError(domain: "DriveAutoSweep.SQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
    }

    public func enqueuePending(fileURL: URL, rootURL: URL, lastError: String?) throws {
        try withDB { db in
            let sql = """
            INSERT INTO pending_sweeps (file_path, root_path, added_at, attempts, last_error)
            VALUES (?, ?, ?, 1, ?)
            ON CONFLICT(file_path) DO UPDATE SET
                attempts = attempts + 1,
                last_error = excluded.last_error;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, fileURL.path, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, rootURL.path, -1, sqliteTransient)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            if let lastError {
                sqlite3_bind_text(stmt, 4, lastError, -1, sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_step(stmt)
        }
    }

    public func removePending(fileURL: URL) throws {
        try withDB { db in
            let sql = "DELETE FROM pending_sweeps WHERE file_path = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, fileURL.path, -1, sqliteTransient)
            sqlite3_step(stmt)
        }
    }

    public func listPending(limit: Int = 500) throws -> [PendingSweepRecord] {
        try withDB { db in
            let sql = """
            SELECT id, file_path, root_path, added_at, attempts, last_error
            FROM pending_sweeps
            ORDER BY added_at ASC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))

            var rows: [PendingSweepRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let filePath = String(cString: sqlite3_column_text(stmt, 1))
                let rootPath = String(cString: sqlite3_column_text(stmt, 2))
                let addedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
                let attempts = Int(sqlite3_column_int(stmt, 4))
                let errPtr = sqlite3_column_text(stmt, 5)
                rows.append(
                    PendingSweepRecord(
                        id: id,
                        filePath: filePath,
                        rootPath: rootPath,
                        addedAt: addedAt,
                        attempts: attempts,
                        lastError: errPtr.map { String(cString: $0) }
                    )
                )
            }
            return rows
        }
    }

    public func recordSweep(
        originalURL: URL,
        shortcutURL: URL,
        shortcutStyle: ShortcutStyle,
        upload: UploadResult,
        lastUsedAt: Date
    ) throws {
        try withDB { db in
            let sql = """
            INSERT INTO swept_files (
                original_path, shortcut_path, shortcut_style, backend,
                drive_file_id, drive_url, drive_path, md5_checksum,
                size_bytes, last_used_at, swept_at, status
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'swept')
            ON CONFLICT(original_path) DO UPDATE SET
                shortcut_path=excluded.shortcut_path,
                shortcut_style=excluded.shortcut_style,
                backend=excluded.backend,
                drive_file_id=excluded.drive_file_id,
                drive_url=excluded.drive_url,
                drive_path=excluded.drive_path,
                md5_checksum=excluded.md5_checksum,
                size_bytes=excluded.size_bytes,
                last_used_at=excluded.last_used_at,
                swept_at=excluded.swept_at,
                status='swept';
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw NSError(
                    domain: "DriveAutoSweep.SQLite",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, originalURL.path, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, shortcutURL.path, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 3, shortcutStyle.rawValue, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 4, upload.backendName, -1, sqliteTransient)
            if let fid = upload.driveFileId {
                sqlite3_bind_text(stmt, 5, fid, -1, sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            sqlite3_bind_text(stmt, 6, upload.driveURL, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 7, upload.drivePath, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 8, upload.md5Checksum, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 9, upload.sizeBytes)
            sqlite3_bind_double(stmt, 10, lastUsedAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 11, Date().timeIntervalSince1970)

            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw NSError(
                    domain: "DriveAutoSweep.SQLite",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
        }
    }

    public func listSwept(limit: Int = 500) throws -> [SweptRecord] {
        try withDB { db in
            let sql = """
            SELECT id, original_path, shortcut_path, shortcut_style, backend,
                   drive_file_id, drive_url, drive_path, md5_checksum,
                   size_bytes, last_used_at, swept_at, status
            FROM swept_files
            WHERE status = 'swept'
            ORDER BY swept_at DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw NSError(
                    domain: "DriveAutoSweep.SQLite",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))]
                )
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(limit))

            var rows: [SweptRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let originalPath = String(cString: sqlite3_column_text(stmt, 1))
                let shortcutPath = String(cString: sqlite3_column_text(stmt, 2))
                let shortcutStyle = String(cString: sqlite3_column_text(stmt, 3))
                let backend = String(cString: sqlite3_column_text(stmt, 4))
                let fidPtr = sqlite3_column_text(stmt, 5)
                let driveFileId = fidPtr.map { String(cString: $0) }
                let driveURL = String(cString: sqlite3_column_text(stmt, 6))
                let drivePath = String(cString: sqlite3_column_text(stmt, 7))
                let md5 = String(cString: sqlite3_column_text(stmt, 8))
                let sizeBytes = sqlite3_column_int64(stmt, 9)
                let lastUsed = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 10))
                let sweptAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
                let status = String(cString: sqlite3_column_text(stmt, 12))

                rows.append(
                    SweptRecord(
                        id: id,
                        originalPath: originalPath,
                        shortcutPath: shortcutPath,
                        shortcutStyle: shortcutStyle,
                        backend: backend,
                        driveFileId: driveFileId,
                        driveURL: driveURL,
                        drivePath: drivePath,
                        md5Checksum: md5,
                        sizeBytes: sizeBytes,
                        lastUsedAt: lastUsed,
                        sweptAt: sweptAt,
                        status: status
                    )
                )
            }
            return rows
        }
    }

    public func updateShortcut(
        recordId: Int64,
        shortcutURL: URL,
        shortcutStyle: ShortcutStyle,
        driveFileId: String?,
        driveURL: String
    ) throws {
        try withDB { db in
            let sql = """
            UPDATE swept_files
            SET shortcut_path = ?,
                shortcut_style = ?,
                drive_file_id = COALESCE(?, drive_file_id),
                drive_url = ?
            WHERE id = ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, shortcutURL.path, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, shortcutStyle.rawValue, -1, sqliteTransient)
            if let fid = driveFileId {
                sqlite3_bind_text(stmt, 3, fid, -1, sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_text(stmt, 4, driveURL, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 5, recordId)
            sqlite3_step(stmt)
        }
    }

    public func markRestored(recordId: Int64) throws {
        try withDB { db in
            let sql = "UPDATE swept_files SET status = 'restored' WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, recordId)
            sqlite3_step(stmt)
        }
    }

    public func summary() throws -> (count: Int, totalBytes: Int64) {
        try withDB { db in
            let sql = "SELECT COUNT(*), COALESCE(SUM(size_bytes), 0) FROM swept_files WHERE status = 'swept';"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return (0, 0)
            }
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return (Int(sqlite3_column_int64(stmt, 0)), sqlite3_column_int64(stmt, 1))
            }
            return (0, 0)
        }
    }
}
