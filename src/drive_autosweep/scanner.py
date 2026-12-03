"""Scanner for identifying locally unutilized files older than the configured threshold."""

from __future__ import annotations

import fnmatch
import os
import shutil
import subprocess
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from .config import SweepConfig


@dataclass(frozen=True)
class CandidateFile:
    path: Path
    root_path: Path
    relative_path: Path
    size_bytes: int
    mtime: float
    birthtime: float
    spotlight_last_used: float | None
    effective_last_used: float
    age_days: float


@dataclass
class ScanStats:
    scanned_files: int = 0
    skipped_excluded: int = 0
    skipped_too_small: int = 0
    skipped_recent: int = 0
    skipped_open: int = 0
    stale_count: int = 0
    total_stale_bytes: int = 0


def _parse_mdls_timestamp(raw_value: str) -> float | None:
    text = raw_value.strip()
    if not text or text == "(null)":
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%d %H:%M:%S %z").timestamp()
    except ValueError:
        return None


def query_spotlight_last_used(paths: list[Path], chunk_size: int = 200) -> dict[Path, float | None]:
    """Batch-query macOS Spotlight kMDItemLastUsedDate via `mdls`."""
    results: dict[Path, float | None] = {}
    if not paths or shutil.which("mdls") is None:
        return results

    for i in range(0, len(paths), chunk_size):
        chunk = paths[i : i + chunk_size]
        cmd = ["mdls", "-raw", "-name", "kMDItemLastUsedDate", *[str(p) for p in chunk]]
        try:
            proc = subprocess.run(cmd, capture_output=True, check=False, timeout=15)
        except (OSError, subprocess.SubprocessError):
            continue
        if proc.returncode != 0:
            # Retry individually so one inaccessible path doesn't poison the batch.
            if len(chunk) > 1:
                for single in chunk:
                    results.update(query_spotlight_last_used([single], chunk_size=1))
            continue
        parts = proc.stdout.decode("utf-8", errors="replace").split("\x00")
        if len(parts) != len(chunk):
            continue
        for path, raw_val in zip(chunk, parts):
            results[path] = _parse_mdls_timestamp(raw_val)
    return results


def get_open_file_paths() -> set[str]:
    """Return paths currently held open by processes on the system."""
    if shutil.which("lsof") is None:
        return set()
    try:
        proc = subprocess.run(
            ["lsof", "-F", "n"],
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return set()
    open_paths: set[str] = set()
    for line in proc.stdout.splitlines():
        if line.startswith("n/"):
            open_paths.add(line[1:])
    return open_paths


def _matches_any_glob(path_str: str, globs: list[str]) -> bool:
    return any(fnmatch.fnmatch(path_str, pat) for pat in globs)


def _is_excluded_dir(name: str, full_path: Path, config: SweepConfig) -> bool:
    if name.startswith("."):
        return True
    if name in config.exclude_dir_names:
        return True
    lower = name.lower()
    if any(lower.endswith(ext.lower()) for ext in config.exclude_bundle_extensions):
        return True
    if config.exclude_path_globs and _matches_any_glob(str(full_path), config.exclude_path_globs):
        return True
    return False


def _is_excluded_file(name: str, full_path: Path, config: SweepConfig) -> bool:
    if name.startswith("."):
        return True
    if name in config.exclude_filenames:
        return True
    lower = name.lower()
    if any(lower.endswith(ext.lower()) for ext in config.exclude_file_extensions):
        return True
    if "[Google Drive]" in name:
        return True
    if config.exclude_path_globs and _matches_any_glob(str(full_path), config.exclude_path_globs):
        return True
    return False


def scan_stale_files(
    config: SweepConfig,
    now: float | None = None,
    check_open_files: bool | None = None,
) -> tuple[list[CandidateFile], ScanStats]:
    """Scan configured watch_paths and return files unused for > config.stale_days."""
    current_time = now if now is not None else time.time()
    stale_seconds = config.stale_days * 86400.0
    stats = ScanStats()

    preliminary: list[tuple[Path, Path, Path, os.stat_result, float]] = []

    cloud_storage_root = (Path.home() / "Library/CloudStorage").resolve()

    for root in config.resolved_watch_paths():
        if root == cloud_storage_root or cloud_storage_root in root.parents:
            continue
        if not root.exists() or not root.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(root, topdown=True, followlinks=False):
            current_dir = Path(dirpath)
            # Prune excluded directories and symlinks in-place
            kept_dirs: list[str] = []
            for dname in dirnames:
                dpath = current_dir / dname
                if dpath.is_symlink() or _is_excluded_dir(dname, dpath, config):
                    stats.skipped_excluded += 1
                    continue
                kept_dirs.append(dname)
            dirnames[:] = kept_dirs

            for fname in filenames:
                fpath = current_dir / fname
                stats.scanned_files += 1
                if fpath.is_symlink() or _is_excluded_file(fname, fpath, config):
                    stats.skipped_excluded += 1
                    continue
                try:
                    st = fpath.lstat()
                except OSError:
                    stats.skipped_excluded += 1
                    continue
                if not os.path.isfile(fpath):
                    stats.skipped_excluded += 1
                    continue
                if st.st_size < config.min_file_size_bytes:
                    stats.skipped_too_small += 1
                    continue

                birthtime = getattr(st, "st_birthtime", st.st_mtime)
                fs_ts = max(st.st_mtime, birthtime)
                if config.include_atime:
                    fs_ts = max(fs_ts, st.st_atime)

                if (current_time - fs_ts) <= stale_seconds:
                    stats.skipped_recent += 1
                    continue

                rel = fpath.relative_to(root)
                preliminary.append((fpath, root, rel, st, fs_ts))

    spotlight_map: dict[Path, float | None] = {}
    if config.use_spotlight_last_used and preliminary:
        spotlight_map = query_spotlight_last_used([item[0] for item in preliminary])

    should_check_open = config.skip_open_files if check_open_files is None else check_open_files
    open_paths = get_open_file_paths() if (should_check_open and preliminary) else set()

    candidates: list[CandidateFile] = []
    for fpath, root, rel, st, fs_ts in preliminary:
        spotlight_ts = spotlight_map.get(fpath)
        effective_ts = max(fs_ts, spotlight_ts) if spotlight_ts is not None else fs_ts
        if (current_time - effective_ts) <= stale_seconds:
            stats.skipped_recent += 1
            continue
        if open_paths and str(fpath) in open_paths:
            stats.skipped_open += 1
            continue

        birthtime = getattr(st, "st_birthtime", st.st_mtime)
        age_days = (current_time - effective_ts) / 86400.0
        candidates.append(
            CandidateFile(
                path=fpath,
                root_path=root,
                relative_path=rel,
                size_bytes=st.st_size,
                mtime=st.st_mtime,
                birthtime=birthtime,
                spotlight_last_used=spotlight_ts,
                effective_last_used=effective_ts,
                age_days=age_days,
            )
        )
        stats.stale_count += 1
        stats.total_stale_bytes += st.st_size

    candidates.sort(key=lambda c: (-c.size_bytes, c.effective_last_used))
    return candidates, stats
