"""Tests for sweeping, shortcut creation, failure safety, and restore."""

from __future__ import annotations

import json
import os
import plistlib
import time
from pathlib import Path

from drive_autosweep.backends import DriveAppBackend, DriveAppInfo, DriveBackend, UploadResult
from drive_autosweep.config import SweepConfig
from drive_autosweep.manifest import SweepManifest
from drive_autosweep.scanner import CandidateFile
from drive_autosweep.sweeper import convert_all_shortcuts, restore_item, run_sweep
from drive_autosweep.utils import md5_file


class _FakeApiBackend(DriveBackend):
    name = "drive_api"

    def __init__(self, cloud_dir: Path, fail_names: set[str] | None = None) -> None:
        self.cloud_dir = cloud_dir
        self.cloud_dir.mkdir(parents=True, exist_ok=True)
        self.fail_names = fail_names or set()

    def is_ready(self) -> tuple[bool, str]:
        return True, "fake ready"

    def upload_file(self, candidate: CandidateFile) -> UploadResult:
        if candidate.path.name in self.fail_names:
            raise RuntimeError("simulated upload error")
        data = candidate.path.read_bytes()
        fid = f"id_{candidate.path.stem}"
        (self.cloud_dir / fid).write_bytes(data)
        return UploadResult(
            backend_name=self.name,
            drive_file_id=fid,
            drive_url=f"https://drive.google.com/file/d/{fid}/view",
            drive_path=f"MacAutoSweep/{candidate.root_path.name}/{candidate.relative_path}",
            md5_checksum=md5_file(candidate.path),
            size_bytes=len(data),
            verified=True,
            account_email="user@example.com",
        )

    def download_file(
        self,
        drive_file_id: str | None,
        drive_path: str | None,
        dest_path: Path,
        expected_md5: str | None = None,
    ) -> Path:
        assert drive_file_id is not None
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        dest_path.write_bytes((self.cloud_dir / drive_file_id).read_bytes())
        return dest_path


def _make_old_file(path: Path, content: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    old_ts = time.time() - (70 * 86400.0)
    os.utime(path, (old_ts, old_ts))


def test_webloc_sweep_and_restore_roundtrip(tmp_path: Path) -> None:
    watch = tmp_path / "Desktop"
    target = watch / "archive" / "budget.xlsx"
    payload = b"important spreadsheet bytes" * 100
    _make_old_file(target, payload)

    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=100,
        shortcut_style="webloc",
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )
    fake_backend = _FakeApiBackend(tmp_path / "cloud")

    dry = run_sweep(cfg, execute=False, backend_override=fake_backend)
    assert dry.dry_run is True
    assert len(dry.candidates) == 1
    assert target.exists()

    report = run_sweep(cfg, execute=True, backend_override=fake_backend)
    assert report.swept_count == 1
    assert not target.exists()

    shortcut = target.with_name("budget.xlsx [Google Drive].webloc")
    assert shortcut.exists()
    with shortcut.open("rb") as fh:
        plist_data = plistlib.load(fh)
    assert plist_data["URL"] == "https://drive.google.com/file/d/id_budget/view"

    manifest = SweepManifest(cfg.manifest_db)
    cnt, total_bytes = manifest.summary()
    assert cnt == 1
    assert total_bytes == len(payload)

    restored = restore_item(cfg, shortcut, backend_override=fake_backend)
    assert restored == target.resolve()
    assert target.read_bytes() == payload
    assert not shortcut.exists()
    assert manifest.summary() == (0, 0)


def test_failed_upload_preserves_local_file(tmp_path: Path) -> None:
    watch = tmp_path / "Downloads"
    good = watch / "good.pdf"
    bad = watch / "bad.pdf"
    _make_old_file(good, b"good" * 500)
    _make_old_file(bad, b"bad" * 500)

    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=100,
        shortcut_style="glink",
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )
    fake_backend = _FakeApiBackend(tmp_path / "cloud", fail_names={"bad.pdf"})
    report = run_sweep(cfg, execute=True, backend_override=fake_backend)

    assert report.swept_count == 1
    assert len(report.failures) == 1
    assert bad.exists()
    assert not good.exists()

    glink = good.with_name("good.pdf.glink")
    data = json.loads(glink.read_text(encoding="utf-8"))
    assert data["doc_id"] == "id_good"
    assert data["email"] == "user@example.com"


def test_drive_app_backend_with_symlink_and_restore(tmp_path: Path) -> None:
    watch = tmp_path / "Documents"
    doc = watch / "notes.txt"
    content = b"hello drive app" * 200
    _make_old_file(doc, content)

    mount = tmp_path / "CloudStorage" / "GoogleDrive-test@gmail.com"
    my_drive = mount / "My Drive"
    my_drive.mkdir(parents=True)

    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=100,
        backend="drive_app",
        shortcut_style="symlink",
        evict_in_drive_app=False,
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )
    info = DriveAppInfo(
        installed=True,
        running=True,
        mount_point=mount,
        my_drive_path=my_drive,
        account_token="tok",
        account_email="test@gmail.com",
        machine_root_doc_id="root123",
        shell_ipc_path=None,
        ipc_socket_active=False,
    )
    backend = DriveAppBackend(cfg, info=info)
    report = run_sweep(cfg, execute=True, backend_override=backend)

    assert report.swept_count == 1
    assert doc.is_symlink()
    drive_copy = my_drive / "MacAutoSweep" / "Documents" / "notes.txt"
    assert drive_copy.exists()
    assert doc.resolve() == drive_copy.resolve()

    restored = restore_item(cfg, doc, backend_override=backend)
    assert restored == doc.resolve()
    assert not doc.is_symlink()
    assert doc.read_bytes() == content


def test_pending_queue_and_shortcut_conversion(tmp_path: Path) -> None:
    watch = tmp_path / "Desktop"
    f = watch / "queued.pdf"
    _make_old_file(f, b"queued" * 400)

    cfg = SweepConfig(
        watch_paths=[str(watch)],
        stale_days=56,
        min_file_size_bytes=100,
        shortcut_style="webloc",
        use_spotlight_last_used=False,
        skip_open_files=False,
        state_dir=str(tmp_path / "state"),
    )

    failing = _FakeApiBackend(tmp_path / "cloud", fail_names={"queued.pdf"})
    fail_rep = run_sweep(cfg, execute=True, backend_override=failing)
    assert fail_rep.swept_count == 0
    assert f.exists()

    manifest = SweepManifest(cfg.manifest_db)
    assert len(manifest.list_pending()) == 1

    # Retry succeeds automatically when backend is ready again
    working = _FakeApiBackend(tmp_path / "cloud")
    ok_rep = run_sweep(cfg, execute=True, backend_override=working)
    assert ok_rep.swept_count == 1
    assert not f.exists()
    assert len(manifest.list_pending()) == 0
    webloc = watch / "queued.pdf [Google Drive].webloc"
    assert webloc.exists()

    # Convert .webloc -> .glink
    converted, errors = convert_all_shortcuts(cfg, new_style="glink")
    assert converted == 1
    assert not errors
    assert not webloc.exists()
    glink = watch / "queued.pdf.glink"
    assert glink.exists()
    assert json.loads(glink.read_text())["doc_id"] == "id_queued"
