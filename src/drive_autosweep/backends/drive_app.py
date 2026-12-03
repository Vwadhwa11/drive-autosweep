"""Native Google Drive for Desktop (com.google.drivefs) integration backend."""

from __future__ import annotations

import ctypes
import ctypes.util
import json
import os
import plistlib
import shutil
import sqlite3
import subprocess
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path

from ..config import SweepConfig
from ..scanner import CandidateFile
from ..utils import md5_file
from .base import DriveBackend, UploadResult

DRIVE_APP_PATH = Path("/Applications/Google Drive.app")
DRIVE_SETTINGS_PLIST = Path.home() / "Library/Preferences/com.google.drivefs.settings.plist"
DRIVE_PREFS_PLIST = Path.home() / "Library/Preferences/com.google.drivefs.plist"
CLOUD_STORAGE_DIR = Path.home() / "Library/CloudStorage"


@dataclass(frozen=True)
class DriveAppInfo:
    installed: bool
    running: bool
    mount_point: Path | None
    my_drive_path: Path | None
    account_token: str | None
    account_email: str | None
    machine_root_doc_id: str | None
    shell_ipc_path: str | None
    ipc_socket_active: bool


def _is_drive_app_running() -> bool:
    if shutil.which("pgrep") is None:
        return False
    proc = subprocess.run(
        ["pgrep", "-x", "Google Drive"],
        capture_output=True,
        check=False,
    )
    return proc.returncode == 0


def _read_plist(path: Path) -> dict:
    if not path.exists():
        return {}
    try:
        with path.open("rb") as fh:
            data = plistlib.load(fh)
        return data if isinstance(data, dict) else {}
    except (OSError, plistlib.InvalidFileException):
        return {}


def _is_accessible_dir(path: Path) -> bool:
    if not path.is_dir():
        return False
    try:
        with os.scandir(path) as it:
            next(it, None)
        return True
    except OSError:
        return False


def detect_drive_app() -> DriveAppInfo:
    """Inspect local Google Drive.app configuration and FileProvider mount state."""
    installed = DRIVE_APP_PATH.exists()
    running = _is_drive_app_running()

    settings = _read_plist(DRIVE_SETTINGS_PLIST)
    prefs = _read_plist(DRIVE_PREFS_PLIST)

    account_token = settings.get("CurrentAccountToken")
    shell_ipc_path = prefs.get("ShellIpcPath")
    ipc_socket_active = bool(shell_ipc_path and Path(shell_ipc_path).exists())

    mount_point: Path | None = None
    machine_root_doc_id: str | None = None

    raw_per_acc = settings.get("PerAccountPreferences")
    if isinstance(raw_per_acc, str):
        try:
            parsed = json.loads(raw_per_acc)
            for entry in parsed.get("per_account_preferences", []):
                if account_token and entry.get("key") != account_token:
                    continue
                val = entry.get("value", {})
                mp = val.get("mount_point_path")
                if mp:
                    mount_point = Path(mp)
                machine_root_doc_id = val.get("machine_root_doc_id")
                break
        except json.JSONDecodeError:
            pass

    if mount_point is None and account_token:
        my_drive_link = (
            Path.home()
            / "Library/Application Support/Google/DriveFS"
            / account_token
            / "my-drive"
        )
        if my_drive_link.is_symlink() or my_drive_link.exists():
            resolved = my_drive_link.resolve()
            if resolved.name == "My Drive" and _is_accessible_dir(resolved):
                mount_point = resolved.parent

    if mount_point is None and CLOUD_STORAGE_DIR.exists():
        for child in sorted(CLOUD_STORAGE_DIR.iterdir()):
            if not child.is_dir() or not child.name.startswith("GoogleDrive-"):
                continue
            if " (" in child.name:
                continue
            if (child / ".drive_fs_ignore_preserved_domain").exists():
                continue
            if _is_accessible_dir(child / "My Drive"):
                mount_point = child
                break

    account_email: str | None = None
    if mount_point is not None and mount_point.name.startswith("GoogleDrive-"):
        # Strip any preserved timestamp suffix if present.
        raw_email = mount_point.name[len("GoogleDrive-") :]
        account_email = raw_email.split(" (")[0]

    my_drive_path: Path | None = None
    if mount_point is not None:
        candidate = mount_point / "My Drive"
        if _is_accessible_dir(candidate):
            my_drive_path = candidate

    return DriveAppInfo(
        installed=installed,
        running=running,
        mount_point=mount_point,
        my_drive_path=my_drive_path,
        account_token=account_token,
        account_email=account_email,
        machine_root_doc_id=machine_root_doc_id,
        shell_ipc_path=shell_ipc_path,
        ipc_socket_active=ipc_socket_active,
    )


def evict_fileprovider_item(path: Path) -> tuple[bool, str]:
    """Ask macOS FileProvider / NSFileManager to evict a synced item's local bytes."""
    try:
        objc_path = ctypes.util.find_library("objc")
        foundation_path = "/System/Library/Frameworks/Foundation.framework/Foundation"
        if not objc_path or not Path(foundation_path).exists():
            return False, "Foundation/objc runtime unavailable"

        objc = ctypes.cdll.LoadLibrary(objc_path)
        ctypes.cdll.LoadLibrary(foundation_path)

        objc.objc_getClass.restype = ctypes.c_void_p
        objc.objc_getClass.argtypes = [ctypes.c_char_p]
        objc.sel_registerName.restype = ctypes.c_void_p
        objc.sel_registerName.argtypes = [ctypes.c_char_p]

        # Build typed objc_msgSend wrappers for arm64/x86_64 safety.
        msg_0 = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(
            ("objc_msgSend", objc)
        )
        msg_1_cstr = ctypes.CFUNCTYPE(
            ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p
        )(("objc_msgSend", objc))
        msg_1_ptr = ctypes.CFUNCTYPE(
            ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p
        )(("objc_msgSend", objc))
        msg_2_bool = ctypes.CFUNCTYPE(
            ctypes.c_bool,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_void_p),
        )(("objc_msgSend", objc))

        ns_string_cls = objc.objc_getClass(b"NSString")
        ns_url_cls = objc.objc_getClass(b"NSURL")
        ns_fm_cls = objc.objc_getClass(b"NSFileManager")

        ns_str = msg_1_cstr(
            ns_string_cls,
            objc.sel_registerName(b"stringWithUTF8String:"),
            str(path).encode("utf-8"),
        )
        ns_url = msg_1_ptr(
            ns_url_cls,
            objc.sel_registerName(b"fileURLWithPath:"),
            ns_str,
        )
        fm = msg_0(ns_fm_cls, objc.sel_registerName(b"defaultManager"))
        err_ptr = ctypes.c_void_p(0)
        ok = msg_2_bool(
            fm,
            objc.sel_registerName(b"evictUbiquitousItemAtURL:error:"),
            ns_url,
            ctypes.byref(err_ptr),
        )
        if ok:
            return True, "evicted via NSFileManager"
        if err_ptr:
            desc = msg_0(err_ptr, objc.sel_registerName(b"localizedDescription"))
            cstr_fn = ctypes.CFUNCTYPE(ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p)(
                ("objc_msgSend", objc)
            )
            msg = cstr_fn(desc, objc.sel_registerName(b"UTF8String"))
            return False, msg.decode("utf-8", errors="replace") if msg else "eviction failed"
        return False, "evictUbiquitousItemAtURL returned false"
    except Exception as exc:  # pragma: no cover - defensive macOS FFI guard
        return False, f"eviction error: {exc}"


def _drivefs_metadata_db(account_token: str | None) -> Path | None:
    if not account_token:
        return None
    db = (
        Path.home()
        / "Library/Application Support/Google/DriveFS"
        / account_token
        / "metadata_sqlite_db"
    )
    return db if db.exists() else None


def resolve_drivefs_cloud_id(
    account_token: str | None,
    my_drive_rel_parts: tuple[str, ...],
) -> str | None:
    """Look up the remote Google Drive doc_id from DriveFS metadata_sqlite_db."""
    db_path = _drivefs_metadata_db(account_token)
    if db_path is None:
        return None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
    except sqlite3.Error:
        return None
    try:
        row = conn.execute(
            """
            SELECT i.stable_id
            FROM items i
            LEFT JOIN stable_parents p ON i.stable_id = p.item_stable_id
            WHERE i.local_title = 'My Drive'
              AND p.parent_stable_id IS NULL
              AND i.is_tombstone = 0
              AND i.trashed = 0
            LIMIT 1
            """
        ).fetchone()
        if not row:
            return None
        current_stable_id = row[0]
        item_id: str | None = None
        for part in my_drive_rel_parts:
            child = conn.execute(
                """
                SELECT i.stable_id, i.id
                FROM items i
                JOIN stable_parents p ON i.stable_id = p.item_stable_id
                WHERE p.parent_stable_id = ?
                  AND i.local_title = ?
                  AND i.is_tombstone = 0
                  AND i.trashed = 0
                LIMIT 1
                """,
                (current_stable_id, part),
            ).fetchone()
            if not child:
                return None
            current_stable_id, item_id = child[0], child[1]
        if item_id and not str(item_id).startswith("local-"):
            return str(item_id)
        return None
    except sqlite3.Error:
        return None
    finally:
        conn.close()


def wait_for_drivefs_cloud_id(
    account_token: str | None,
    my_drive_rel_parts: tuple[str, ...],
    timeout_sec: float = 45.0,
    poll_interval: float = 1.0,
) -> str | None:
    """Poll DriveFS metadata_sqlite_db until the file receives a non-local Google Drive ID."""
    if _drivefs_metadata_db(account_token) is None:
        return None
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() <= deadline:
        cloud_id = resolve_drivefs_cloud_id(account_token, my_drive_rel_parts)
        if cloud_id:
            return cloud_id
        time.sleep(poll_interval)
    return None


class DriveAppBackend(DriveBackend):
    name = "drive_app"

    def __init__(self, config: SweepConfig, info: DriveAppInfo | None = None) -> None:
        self.config = config
        self.info = info or detect_drive_app()

    def is_ready(self) -> tuple[bool, str]:
        if not self.info.installed:
            return False, "Google Drive.app is not installed in /Applications."
        if not self.info.running:
            return (
                False,
                "Google Drive.app is installed but not running. Open Google Drive.app or use drive_api backend.",
            )
        if self.info.my_drive_path is None or not self.info.my_drive_path.exists():
            return (
                False,
                "Google Drive FileProvider mount ('My Drive') is not active. Sign in to Google Drive.app first.",
            )
        return True, f"Google Drive.app active at {self.info.my_drive_path}"

    def _target_path_for(self, candidate: CandidateFile) -> Path:
        assert self.info.my_drive_path is not None
        root_label = candidate.root_path.name or "root"
        return (
            self.info.my_drive_path
            / self.config.drive_root_folder
            / root_label
            / candidate.relative_path
        )

    def _stage_item(self, candidate: CandidateFile) -> tuple[Path, tuple[str, ...], str]:
        assert self.info.my_drive_path is not None
        local_md5 = md5_file(candidate.path)
        dest = self._target_path_for(candidate)

        min_headroom = candidate.size_bytes + 50 * 1024 * 1024
        if not dest.exists():
            free_bytes = shutil.disk_usage(self.info.my_drive_path).free
            if free_bytes < min_headroom:
                raise RuntimeError(
                    f"Insufficient free disk space ({free_bytes // (1024 * 1024)} MB) for Google Drive.app staging; queued for retry."
                )

        dest.parent.mkdir(parents=True, exist_ok=True)

        if dest.exists():
            if dest.stat().st_size == candidate.size_bytes and md5_file(dest) == local_md5:
                pass
            else:
                stem = dest.stem
                suffix = dest.suffix
                counter = 1
                while dest.exists():
                    dest = dest.with_name(f"{stem}_{counter}{suffix}")
                    counter += 1

        if not dest.exists():
            tmp_dest = dest.with_name(f".{dest.name}.autosweep_tmp")
            try:
                shutil.copy2(candidate.path, tmp_dest)
                if self.config.verify_checksum and md5_file(tmp_dest) != local_md5:
                    raise RuntimeError(f"Checksum mismatch copying {candidate.path} to {dest}")
                os.replace(tmp_dest, dest)
            finally:
                if tmp_dest.exists():
                    tmp_dest.unlink(missing_ok=True)

        rel_parts = dest.relative_to(self.info.my_drive_path).parts
        return dest, rel_parts, local_md5

    def _build_result(self, candidate: CandidateFile, dest: Path, local_md5: str, cloud_id: str | None) -> UploadResult:
        if self.config.evict_in_drive_app:
            evict_fileprovider_item(dest)
        if cloud_id:
            drive_url = f"https://drive.google.com/file/d/{cloud_id}/view"
        else:
            search_q = urllib.parse.quote(dest.name)
            drive_url = f"https://drive.google.com/drive/search?q={search_q}"
        return UploadResult(
            backend_name=self.name,
            drive_file_id=cloud_id,
            drive_url=drive_url,
            drive_path=str(dest),
            md5_checksum=local_md5,
            size_bytes=candidate.size_bytes,
            verified=True,
            account_email=self.info.account_email,
        )

    def upload_file(self, candidate: CandidateFile) -> UploadResult:
        ready, reason = self.is_ready()
        if not ready:
            raise RuntimeError(reason)

        dest, rel_parts, local_md5 = self._stage_item(candidate)
        has_drivefs_db = _drivefs_metadata_db(self.info.account_token) is not None
        cloud_id: str | None = None
        if has_drivefs_db:
            sync_timeout = min(900.0, max(90.0, 45.0 + candidate.size_bytes / 500_000.0))
            cloud_id = wait_for_drivefs_cloud_id(
                self.info.account_token,
                rel_parts,
                timeout_sec=sync_timeout,
                poll_interval=1.0,
            )
            if not cloud_id:
                raise RuntimeError(
                    f"Google Drive.app has not finished uploading {dest.name} to cloud yet; local file kept safe and queued."
                )

        return self._build_result(candidate, dest, local_md5, cloud_id)

    def upload_packet(
        self, packet: list[CandidateFile]
    ) -> list[tuple[CandidateFile, UploadResult | Exception]]:
        """Stage a packet of files into DriveFS together and wait for cloud IDs in parallel."""
        ready, reason = self.is_ready()
        if not ready:
            err = RuntimeError(reason)
            return [(cand, err) for cand in packet]

        results: list[tuple[CandidateFile, UploadResult | Exception]] = []
        staged: list[tuple[CandidateFile, Path, tuple[str, ...], str]] = []
        for cand in packet:
            try:
                dest, rel_parts, local_md5 = self._stage_item(cand)
                staged.append((cand, dest, rel_parts, local_md5))
            except Exception as exc:
                results.append((cand, exc))

        if not staged:
            return results

        if _drivefs_metadata_db(self.info.account_token) is None:
            for cand, dest, _, local_md5 in staged:
                results.append((cand, self._build_result(cand, dest, local_md5, None)))
            return results

        total_bytes = sum(c.size_bytes for c, _, _, _ in staged)
        packet_timeout = min(1200.0, max(120.0, 60.0 + total_bytes / 400_000.0))
        deadline = time.monotonic() + packet_timeout
        remaining = staged

        while remaining and time.monotonic() <= deadline:
            still_waiting: list[tuple[CandidateFile, Path, tuple[str, ...], str]] = []
            for cand, dest, rel_parts, local_md5 in remaining:
                cid = resolve_drivefs_cloud_id(self.info.account_token, rel_parts)
                if cid:
                    results.append((cand, self._build_result(cand, dest, local_md5, cid)))
                else:
                    still_waiting.append((cand, dest, rel_parts, local_md5))
            remaining = still_waiting
            if remaining:
                time.sleep(1.0)

        for cand, dest, _, _ in remaining:
            results.append(
                (
                    cand,
                    RuntimeError(
                        f"Google Drive.app has not finished uploading {dest.name} to cloud yet; local file kept safe and queued."
                    ),
                )
            )
        return results

    def download_file(
        self,
        drive_file_id: str | None,
        drive_path: str | None,
        dest_path: Path,
        expected_md5: str | None = None,
    ) -> Path:
        if not drive_path:
            raise RuntimeError("No drive_path recorded for drive_app restore.")
        src = Path(drive_path)
        if not src.exists():
            raise FileNotFoundError(
                f"Drive file not found at {src}. Ensure Google Drive.app is running and synced."
            )
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_dest = dest_path.with_name(f".{dest_path.name}.restore_tmp")
        try:
            shutil.copy2(src, tmp_dest)
            if expected_md5 and md5_file(tmp_dest) != expected_md5:
                raise RuntimeError("Checksum mismatch while restoring from Google Drive mount.")
            os.replace(tmp_dest, dest_path)
        finally:
            if tmp_dest.exists():
                tmp_dest.unlink(missing_ok=True)
        return dest_path
