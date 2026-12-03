"""Tests for the stale file utilization scanner."""

from __future__ import annotations

import os
import time
from pathlib import Path
from unittest.mock import patch

from drive_autosweep.config import SweepConfig
from drive_autosweep.scanner import scan_stale_files


def _touch_with_age(path: Path, days_old: float, content: bytes = b"x" * 2048) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    ts = time.time() - (days_old * 86400.0)
    os.utime(path, (ts, ts))


def test_scanner_detects_files_older_than_8_weeks(tmp_path: Path) -> None:
    watch = tmp_path / "Desktop"
    old_file = watch / "old_report.pdf"
    recent_file = watch / "new_notes.txt"
    tiny_file = watch / "tiny.txt"
    shortcut = watch / "old_report.pdf [Google Drive].webloc"
    git_blob = watch / "repo" / ".git" / "objects" / "pack"
    app_bin = watch / "MyApp.app" / "Contents" / "MacOS" / "MyApp"

    _touch_with_age(old_file, 70)
    _touch_with_age(recent_file, 10)
    _touch_with_age(tiny_file, 90, content=b"hi")
    _touch_with_age(shortcut, 90)
    _touch_with_age(git_blob, 90)
    _touch_with_age(app_bin, 90)

    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=1024,
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )

    candidates, stats = scan_stale_files(cfg)
    assert [c.path for c in candidates] == [old_file.resolve()]
    assert stats.stale_count == 1
    assert stats.skipped_recent == 1
    assert stats.skipped_too_small == 1


def test_spotlight_last_used_protects_recently_opened_file(tmp_path: Path) -> None:
    watch = tmp_path / "Downloads"
    opened_recently = watch / "opened_yesterday.pdf"
    truly_stale = watch / "forgotten.zip"

    _touch_with_age(opened_recently, 90)
    _touch_with_age(truly_stale, 90)

    now = time.time()
    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=100,
        use_spotlight_last_used=True,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )

    def fake_spotlight(paths: list[Path], chunk_size: int = 200) -> dict[Path, float | None]:
        return {
            opened_recently.resolve(): now - 86400.0,  # used 1 day ago
            truly_stale.resolve(): now - (80 * 86400.0),
        }

    with patch("drive_autosweep.scanner.query_spotlight_last_used", side_effect=fake_spotlight):
        candidates, _ = scan_stale_files(cfg, now=now)

    assert [c.path for c in candidates] == [truly_stale.resolve()]


def test_scanner_skips_cloudstorage_symlink_watch_root(tmp_path: Path) -> None:
    cloud_root = Path.home() / "Library" / "CloudStorage"
    if not cloud_root.exists():
        return
    symlink_root = tmp_path / "Google Drive"
    symlink_root.symlink_to(cloud_root)

    cfg = SweepConfig(
        watch_paths=[str(symlink_root)],
        stale_days=84,
        min_file_size_bytes=1_048_576,
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )
    candidates, stats = scan_stale_files(cfg)
    assert candidates == []
    assert stats.scanned_files == 0
