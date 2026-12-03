"""Core sweep and restore orchestration engine."""

from __future__ import annotations

import logging
import shutil
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from pathlib import Path

from .backends import DriveApiBackend, DriveAppBackend, DriveBackend, UploadResult, detect_drive_app
from .backends.drive_app import resolve_drivefs_cloud_id
from .config import ShortcutStyle, SweepConfig
from .manifest import SweepManifest
from .scanner import CandidateFile, ScanStats, scan_stale_files
from .shortcuts import create_shortcut, shortcut_path_for


@dataclass
class SweepFailure:
    path: Path
    error: str


@dataclass
class SweepReport:
    dry_run: bool
    backend_name: str
    scan_stats: ScanStats
    candidates: list[CandidateFile] = field(default_factory=list)
    swept_count: int = 0
    swept_bytes: int = 0
    failures: list[SweepFailure] = field(default_factory=list)


def select_backend(config: SweepConfig, require_ready: bool = True) -> DriveBackend:
    """Choose the requested backend, or auto-detect between drive_api and drive_app."""
    if config.backend == "drive_api":
        backend: DriveBackend = DriveApiBackend(config)
        if require_ready:
            ok, msg = backend.is_ready()
            if not ok:
                raise RuntimeError(msg)
        return backend

    if config.backend == "drive_app":
        backend = DriveAppBackend(config)
        if require_ready:
            ok, msg = backend.is_ready()
            if not ok:
                raise RuntimeError(msg)
        return backend

    # Auto mode: prefer drive_api if authenticated (0 local cache overhead), else drive_app if active.
    api = DriveApiBackend(config)
    api_ok, api_msg = api.is_ready()
    if api_ok:
        return api

    app = DriveAppBackend(config)
    app_ok, app_msg = app.is_ready()
    if app_ok:
        return app

    if not require_ready:
        return api

    raise RuntimeError(
        "No Google Drive backend is ready.\n"
        f"  - drive_api: {api_msg}\n"
        f"  - drive_app: {app_msg}"
    )


def _configure_logger(config: SweepConfig) -> logging.Logger:
    config.state_path.mkdir(parents=True, exist_ok=True)
    logger = logging.getLogger("drive_autosweep")
    if not logger.handlers:
        logger.setLevel(logging.INFO)
        handler = logging.FileHandler(config.log_file, encoding="utf-8")
        handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(message)s"))
        logger.addHandler(handler)
    return logger


def run_sweep(
    config: SweepConfig,
    *,
    execute: bool = False,
    limit: int | None = None,
    backend_override: DriveBackend | None = None,
) -> SweepReport:
    """Scan for stale files and optionally sweep them to Google Drive."""
    candidates, stats = scan_stale_files(config, check_open_files=config.skip_open_files)
    if limit is not None and limit >= 0:
        candidates = candidates[:limit]

    backend = backend_override or select_backend(config, require_ready=execute)
    if config.shortcut_style == "symlink" and backend.name != "drive_app":
        raise RuntimeError(
            "shortcut_style='symlink' requires backend='drive_app'. Use 'webloc' or 'glink' for drive_api."
        )

    report = SweepReport(
        dry_run=not execute,
        backend_name=backend.name,
        scan_stats=stats,
        candidates=candidates,
    )
    if not execute:
        return report

    manifest = SweepManifest(config.manifest_db)
    logger = _configure_logger(config)

    # First retry any previously queued sweeps if they aren't already in this run's candidate list.
    candidate_paths = {str(c.path) for c in candidates}
    for pending in manifest.list_pending():
        p = Path(pending.file_path)
        if not p.exists() or not p.is_file():
            manifest.remove_pending(p)
            continue
        if pending.file_path in candidate_paths:
            continue
        root = Path(pending.root_path)
        try:
            rel = p.relative_to(root)
        except ValueError:
            root = p.parent
            rel = Path(p.name)
        st = p.stat()
        candidates.insert(
            0,
            CandidateFile(
                path=p,
                root_path=root,
                relative_path=rel,
                size_bytes=st.st_size,
                mtime=st.st_mtime,
                birthtime=getattr(st, "st_birthtime", st.st_mtime),
                spotlight_last_used=None,
                effective_last_used=st.st_mtime,
                age_days=max(0.0, (st.st_mtime and 0.0) or 0.0),
            ),
        )
        candidate_paths.add(pending.file_path)

    def _build_packets(items: list[CandidateFile]) -> list[list[CandidateFile]]:
        is_app = isinstance(backend, DriveAppBackend)
        max_items = 40 if is_app else 128
        if is_app:
            free_bytes = shutil.disk_usage(Path.home()).free
            max_bytes = min(1536 * 1024 * 1024, max(128 * 1024 * 1024, free_bytes // 2))
        else:
            max_bytes = 1024 * 1024 * 1024
        packets: list[list[CandidateFile]] = []
        current: list[CandidateFile] = []
        current_bytes = 0
        for item in items:
            if current and (len(current) >= max_items or current_bytes + item.size_bytes > max_bytes):
                packets.append(current)
                current = []
                current_bytes = 0
            current.append(item)
            current_bytes += item.size_bytes
        if current:
            packets.append(current)
        return packets

    def _finalize(cand: CandidateFile, outcome: UploadResult | Exception) -> None:
        if isinstance(outcome, Exception):
            manifest.enqueue_pending(cand.path, cand.root_path, last_error=str(outcome))
            report.failures.append(SweepFailure(path=cand.path, error=str(outcome)))
            logger.error("FAILED %s (queued): %s", cand.path, outcome)
            return
        try:
            if not outcome.verified:
                raise RuntimeError(f"Upload verification failed for {cand.path}")
            shortcut_path = create_shortcut(cand.path, outcome, config.shortcut_style)
            manifest.record_sweep(
                original_path=cand.path,
                shortcut_path=shortcut_path,
                shortcut_style=config.shortcut_style,
                backend=outcome.backend_name,
                drive_file_id=outcome.drive_file_id,
                drive_url=outcome.drive_url,
                drive_path=outcome.drive_path,
                md5_checksum=outcome.md5_checksum,
                size_bytes=outcome.size_bytes,
                last_used_at=cand.effective_last_used,
            )
            if config.shortcut_style != "symlink" and cand.path.exists():
                cand.path.unlink()
            manifest.remove_pending(cand.path)

            report.swept_count += 1
            report.swept_bytes += cand.size_bytes
            logger.info(
                "SWEPT %s (%d bytes) -> %s [%s]",
                cand.path,
                cand.size_bytes,
                outcome.drive_url,
                shortcut_path,
            )
        except Exception as exc:
            manifest.enqueue_pending(cand.path, cand.root_path, last_error=str(exc))
            report.failures.append(SweepFailure(path=cand.path, error=str(exc)))
            logger.error("FAILED %s (queued): %s", cand.path, exc)

    max_workers = max(1, min(16, config.max_concurrent_uploads))
    for packet in _build_packets(candidates):
        if isinstance(backend, DriveAppBackend):
            for cand, res in backend.upload_packet(packet):
                _finalize(cand, res)
        else:
            with ThreadPoolExecutor(max_workers=max_workers) as pool:
                future_map = {pool.submit(backend.upload_file, cand): cand for cand in packet}
                for fut in as_completed(future_map):
                    cand = future_map[fut]
                    try:
                        _finalize(cand, fut.result())
                    except Exception as exc:
                        _finalize(cand, exc)

    return report


def convert_all_shortcuts(
    config: SweepConfig,
    new_style: ShortcutStyle | None = None,
) -> tuple[int, list[str]]:
    """Convert all existing swept shortcuts to new_style and refresh Drive direct URLs."""
    target_style = new_style or config.shortcut_style
    manifest = SweepManifest(config.manifest_db)
    records = manifest.list_swept(limit=10000)
    app_info = detect_drive_app()
    converted = 0
    errors: list[str] = []

    for rec in records:
        orig = Path(rec.original_path)
        old_shortcut = Path(rec.shortcut_path)
        if not orig.parent.exists():
            continue

        file_id = rec.drive_file_id
        drive_url = rec.drive_url
        if not file_id and rec.backend == "drive_app" and app_info.my_drive_path:
            try:
                rel_parts = Path(rec.drive_path).relative_to(app_info.my_drive_path).parts
                resolved = resolve_drivefs_cloud_id(app_info.account_token, rel_parts)
                if resolved:
                    file_id = resolved
                    drive_url = f"https://drive.google.com/file/d/{resolved}/view"
            except ValueError:
                pass

        new_shortcut = shortcut_path_for(orig, target_style)
        if (
            rec.shortcut_style == target_style
            and old_shortcut == new_shortcut
            and new_shortcut.exists()
            and file_id == rec.drive_file_id
            and drive_url == rec.drive_url
        ):
            continue

        if target_style == "symlink" and not Path(rec.drive_path).is_absolute():
            errors.append(f"{orig.name}: symlink requires a local drive_app path")
            continue

        upload_res = UploadResult(
            backend_name=rec.backend,
            drive_file_id=file_id,
            drive_url=drive_url,
            drive_path=rec.drive_path,
            md5_checksum=rec.md5_checksum,
            size_bytes=rec.size_bytes,
            verified=True,
            account_email=app_info.account_email,
        )

        try:
            created = create_shortcut(orig, upload_res, target_style)
            if old_shortcut != created and (old_shortcut.exists() or old_shortcut.is_symlink()):
                old_shortcut.unlink()
            manifest.update_shortcut(
                rec.id,
                shortcut_path=created,
                shortcut_style=target_style,
                drive_file_id=file_id,
                drive_url=drive_url,
            )
            converted += 1
        except Exception as exc:
            errors.append(f"{orig.name}: {exc}")

    return converted, errors


def restore_item(
    config: SweepConfig,
    target: Path,
    *,
    keep_shortcut: bool = False,
    backend_override: DriveBackend | None = None,
) -> Path:
    """Restore a swept file from Google Drive back to its original local path."""
    manifest = SweepManifest(config.manifest_db)
    record = manifest.find_by_path(target)
    if record is None:
        raise FileNotFoundError(f"No swept manifest entry found for: {target}")

    if backend_override is not None:
        backend = backend_override
    elif record.backend == "drive_api":
        backend = DriveApiBackend(config)
    elif record.backend == "drive_app":
        backend = DriveAppBackend(config)
    else:
        raise RuntimeError(f"Unknown backend in manifest: {record.backend}")

    orig = Path(record.original_path)
    shortcut = Path(record.shortcut_path)

    # If symlink occupies original_path, remove symlink before placing restored file there.
    if shortcut == orig and shortcut.is_symlink():
        shortcut.unlink()

    restored_path = backend.download_file(
        drive_file_id=record.drive_file_id,
        drive_path=record.drive_path,
        dest_path=orig,
        expected_md5=record.md5_checksum,
    )

    if not keep_shortcut and shortcut != orig and (shortcut.exists() or shortcut.is_symlink()):
        shortcut.unlink()

    manifest.mark_restored(record.id)
    logger = _configure_logger(config)
    logger.info("RESTORED %s from %s", restored_path, record.drive_url)
    return restored_path
