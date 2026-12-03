"""macOS launchd LaunchAgent installer for automated periodic sweeping."""

from __future__ import annotations

import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

from .config import SweepConfig

AGENT_LABEL = "com.drive-autosweep.agent"
LAUNCH_AGENTS_DIR = Path.home() / "Library/LaunchAgents"


def agent_plist_path() -> Path:
    return LAUNCH_AGENTS_DIR / f"{AGENT_LABEL}.plist"


def build_launch_agent_plist(
    config: SweepConfig,
    *,
    interval_seconds: int = 86400,
    execute: bool = True,
) -> dict:
    """Construct a macOS LaunchAgent plist dictionary."""
    src_root = str(Path(__file__).resolve().parent.parent)
    args = [sys.executable, "-m", "drive_autosweep.cli"]
    if str(config.state_path) != str(Path.home() / ".drive-autosweep"):
        args.extend(["--state-dir", str(config.state_path)])
    args.append("run")
    if execute:
        args.append("--execute")

    env_vars = {
        "PYTHONPATH": src_root,
        "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
    }

    return {
        "Label": AGENT_LABEL,
        "ProgramArguments": args,
        "EnvironmentVariables": env_vars,
        "StartInterval": interval_seconds,
        "RunAtLoad": False,
        "StandardOutPath": str(config.state_path / "launchd.stdout.log"),
        "StandardErrorPath": str(config.state_path / "launchd.stderr.log"),
    }


def install_launch_agent(
    config: SweepConfig,
    *,
    interval_seconds: int = 86400,
    execute: bool = True,
) -> Path:
    """Write and load the macOS LaunchAgent."""
    config.state_path.mkdir(parents=True, exist_ok=True)
    plist_path = agent_plist_path()
    plist_path.parent.mkdir(parents=True, exist_ok=True)

    plist_data = build_launch_agent_plist(
        config,
        interval_seconds=interval_seconds,
        execute=execute,
    )
    with plist_path.open("wb") as fh:
        plistlib.dump(plist_data, fh, fmt=plistlib.FMT_XML)

    if shutil.which("launchctl"):
        uid = os.getuid()
        subprocess.run(
            ["launchctl", "bootout", f"gui/{uid}/{AGENT_LABEL}"],
            capture_output=True,
            check=False,
        )
        subprocess.run(
            ["launchctl", "bootstrap", f"gui/{uid}", str(plist_path)],
            capture_output=True,
            check=False,
        )
    return plist_path


def uninstall_launch_agent() -> bool:
    """Unload and remove the macOS LaunchAgent if installed."""
    plist_path = agent_plist_path()
    existed = plist_path.exists()
    if shutil.which("launchctl"):
        uid = os.getuid()
        subprocess.run(
            ["launchctl", "bootout", f"gui/{uid}/{AGENT_LABEL}"],
            capture_output=True,
            check=False,
        )
    if existed:
        plist_path.unlink()
    return existed


def launch_agent_status() -> dict[str, object]:
    """Return current LaunchAgent installation and launchctl registration status."""
    plist_path = agent_plist_path()
    loaded = False
    if shutil.which("launchctl"):
        uid = os.getuid()
        proc = subprocess.run(
            ["launchctl", "print", f"gui/{uid}/{AGENT_LABEL}"],
            capture_output=True,
            check=False,
        )
        loaded = proc.returncode == 0
    return {
        "label": AGENT_LABEL,
        "plist_path": str(plist_path),
        "installed": plist_path.exists(),
        "loaded": loaded,
    }
