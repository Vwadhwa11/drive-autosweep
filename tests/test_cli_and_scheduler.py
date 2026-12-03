"""Tests for CLI commands and LaunchAgent plist generation."""

from __future__ import annotations

from pathlib import Path

from drive_autosweep.cli import main
from drive_autosweep.config import SweepConfig
from drive_autosweep.scheduler import build_launch_agent_plist


def test_cli_init_and_status(tmp_path: Path, capsys) -> None:
    state_dir = tmp_path / "state"
    watch_dir = tmp_path / "Desktop"
    watch_dir.mkdir()

    rc = main(
        [
            "--state-dir",
            str(state_dir),
            "init",
            "--watch",
            str(watch_dir),
            "--days",
            "56",
            "--shortcut",
            "webloc",
        ]
    )
    assert rc == 0
    assert (state_dir / "config.json").exists()

    rc2 = main(["--state-dir", str(state_dir), "status"])
    assert rc2 == 0
    out = capsys.readouterr().out
    assert "Google Drive.app Integration" in out
    assert "56 days" in out


def test_launch_agent_plist_structure(tmp_path: Path) -> None:
    cfg = SweepConfig(state_dir=str(tmp_path / "state"))
    plist = build_launch_agent_plist(cfg, interval_seconds=43200, execute=True)
    assert plist["Label"] == "com.drive-autosweep.agent"
    assert plist["StartInterval"] == 43200
    assert "--execute" in plist["ProgramArguments"]
    assert "run" in plist["ProgramArguments"]
