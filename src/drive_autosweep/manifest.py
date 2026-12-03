"""SQLite manifest tracking swept files, Drive targets, and local shortcuts."""

from __future__ import annotations

import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class SweptRecord:
    id: int
    original_path: str
    shortcut_path: str
    shortcut_style: str
    backend: str
    drive_file_id: str | None
    drive_url: str
    drive_path: str
    md5_checksum: str
    size_bytes: int
    last_used_at: float
    swept_at: float
    status: str


@dataclass(frozen=True)
class PendingSweep:
    id: int
    file_path: str
    root_path: str
    added_at: float
    attempts: int
    last_error: str | None


class SweepManifest:
    def __init__(self, db_path: Path) -> None:
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=10.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA synchronous=NORMAL;")
        conn.execute("PRAGMA busy_timeout=5000;")
        return conn

    def _init_schema(self) -> None:
        with self._connect() as conn:
            conn.execute(
                """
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
                )
                """
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_swept_shortcut ON swept_files(shortcut_path)"
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS pending_sweeps (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    file_path TEXT UNIQUE NOT NULL,
                    root_path TEXT NOT NULL,
                    added_at REAL NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT
                )
                """
            )

    def record_sweep(
        self,
        *,
        original_path: Path,
        shortcut_path: Path,
        shortcut_style: str,
        backend: str,
        drive_file_id: str | None,
        drive_url: str,
        drive_path: str,
        md5_checksum: str,
        size_bytes: int,
        last_used_at: float,
    ) -> None:
        now = time.time()
        with self._connect() as conn:
            conn.execute(
                """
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
                    status='swept'
                """,
                (
                    str(original_path),
                    str(shortcut_path),
                    shortcut_style,
                    backend,
                    drive_file_id,
                    drive_url,
                    drive_path,
                    md5_checksum,
                    size_bytes,
                    last_used_at,
                    now,
                ),
            )

    def find_by_path(self, target: Path) -> SweptRecord | None:
        # Use os.path.abspath-style resolution without resolving symlinks to target.
        candidates = {str(target), str(target.expanduser()), str(target.expanduser().absolute())}
        try:
            candidates.add(str(target.expanduser().resolve()))
        except OSError:
            pass
        placeholders = ",".join("?" for _ in candidates)
        vals = list(candidates)
        with self._connect() as conn:
            row = conn.execute(
                f"""
                SELECT * FROM swept_files
                WHERE status = 'swept'
                  AND (original_path IN ({placeholders}) OR shortcut_path IN ({placeholders}))
                LIMIT 1
                """,
                [*vals, *vals],
            ).fetchone()
        return SweptRecord(**dict(row)) if row else None

    def mark_restored(self, record_id: int) -> None:
        with self._connect() as conn:
            conn.execute(
                "UPDATE swept_files SET status = 'restored' WHERE id = ?",
                (record_id,),
            )

    def list_swept(self, limit: int = 200) -> list[SweptRecord]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT * FROM swept_files WHERE status = 'swept' ORDER BY swept_at DESC LIMIT ?",
                (limit,),
            ).fetchall()
        return [SweptRecord(**dict(r)) for r in rows]

    def summary(self) -> tuple[int, int]:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT COUNT(*) AS cnt, COALESCE(SUM(size_bytes), 0) AS total FROM swept_files WHERE status = 'swept'"
            ).fetchone()
        return int(row["cnt"]), int(row["total"])

    def update_shortcut(
        self,
        record_id: int,
        *,
        shortcut_path: Path,
        shortcut_style: str,
        drive_file_id: str | None,
        drive_url: str,
    ) -> None:
        with self._connect() as conn:
            conn.execute(
                """
                UPDATE swept_files
                SET shortcut_path = ?,
                    shortcut_style = ?,
                    drive_file_id = COALESCE(?, drive_file_id),
                    drive_url = ?
                WHERE id = ?
                """,
                (str(shortcut_path), shortcut_style, drive_file_id, drive_url, record_id),
            )

    def enqueue_pending(self, file_path: Path, root_path: Path, last_error: str | None = None) -> None:
        now = time.time()
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO pending_sweeps (file_path, root_path, added_at, attempts, last_error)
                VALUES (?, ?, ?, 1, ?)
                ON CONFLICT(file_path) DO UPDATE SET
                    attempts = pending_sweeps.attempts + 1,
                    last_error = excluded.last_error
                """,
                (str(file_path), str(root_path), now, last_error),
            )

    def list_pending(self, limit: int = 500) -> list[PendingSweep]:
        with self._connect() as conn:
            rows = conn.execute(
                "SELECT * FROM pending_sweeps ORDER BY added_at ASC LIMIT ?",
                (limit,),
            ).fetchall()
        return [PendingSweep(**dict(r)) for r in rows]

    def remove_pending(self, file_path: Path) -> None:
        with self._connect() as conn:
            conn.execute("DELETE FROM pending_sweeps WHERE file_path = ?", (str(file_path),))
