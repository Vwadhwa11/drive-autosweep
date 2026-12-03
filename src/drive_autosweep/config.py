"""Configuration management for Drive Auto-Sweep."""

from __future__ import annotations

import json
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Literal

BackendType = Literal["auto", "drive_api", "drive_app"]
ShortcutStyle = Literal["webloc", "glink", "symlink"]

DEFAULT_STATE_DIR = Path.home() / ".drive-autosweep"

DEFAULT_EXCLUDE_DIRS = [
    ".git",
    ".svn",
    ".hg",
    "node_modules",
    ".venv",
    "venv",
    "__pycache__",
    ".Trash",
    "Library",
    ".cache",
    "CloudStorage",
]

DEFAULT_EXCLUDE_BUNDLE_EXTS = [
    ".app",
    ".framework",
    ".bundle",
    ".kext",
    ".plugin",
    ".xpc",
    ".appex",
    ".xcodeproj",
    ".xcworkspace",
    ".photoslibrary",
    ".musiclibrary",
    ".tvlibrary",
    ".vmwarevm",
    ".utm",
    ".sparsebundle",
]

DEFAULT_EXCLUDE_FILE_EXTS = [
    ".webloc",
    ".glink",
    ".gdoc",
    ".gsheet",
    ".gslides",
    ".gdrive",
    ".gsweep",
    ".tmp",
    ".part",
    ".crdownload",
    ".download",
]

DEFAULT_EXCLUDE_FILENAMES = [
    ".DS_Store",
    ".localized",
    "Thumbs.db",
    "desktop.ini",
]


@dataclass
class SweepConfig:
    watch_paths: list[str] = field(
        default_factory=lambda: ["~/Desktop", "~/Downloads", "~/Documents"]
    )
    stale_days: int = 84  # 12 weeks
    backend: BackendType = "auto"
    shortcut_style: ShortcutStyle = "webloc"
    drive_root_folder: str = "MacAutoSweep"
    min_file_size_bytes: int = 1_048_576  # 1 MB
    use_spotlight_last_used: bool = True
    include_atime: bool = False
    evict_in_drive_app: bool = True
    verify_checksum: bool = True
    max_concurrent_uploads: int = 4
    upload_chunk_mb: int = 16
    min_free_disk_mb: int = 512
    skip_open_files: bool = True
    exclude_dir_names: list[str] = field(default_factory=lambda: list(DEFAULT_EXCLUDE_DIRS))
    exclude_bundle_extensions: list[str] = field(
        default_factory=lambda: list(DEFAULT_EXCLUDE_BUNDLE_EXTS)
    )
    exclude_file_extensions: list[str] = field(
        default_factory=lambda: list(DEFAULT_EXCLUDE_FILE_EXTS)
    )
    exclude_filenames: list[str] = field(default_factory=lambda: list(DEFAULT_EXCLUDE_FILENAMES))
    exclude_path_globs: list[str] = field(default_factory=list)
    state_dir: str = str(DEFAULT_STATE_DIR)

    @property
    def state_path(self) -> Path:
        return Path(self.state_dir).expanduser().resolve()

    @property
    def config_file(self) -> Path:
        return self.state_path / "config.json"

    @property
    def manifest_db(self) -> Path:
        return self.state_path / "manifest.db"

    @property
    def credentials_file(self) -> Path:
        return self.state_path / "credentials.json"

    @property
    def token_file(self) -> Path:
        return self.state_path / "token.json"

    @property
    def log_file(self) -> Path:
        return self.state_path / "sweep.log"

    def resolved_watch_paths(self) -> list[Path]:
        paths: list[Path] = []
        for raw in self.watch_paths:
            p = Path(raw).expanduser().resolve()
            if p not in paths:
                paths.append(p)
        return paths

    def save(self, path: Path | None = None) -> Path:
        target = path or self.config_file
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("w", encoding="utf-8") as fh:
            json.dump(asdict(self), fh, indent=2)
        return target

    @classmethod
    def load(cls, path: Path | None = None, state_dir: Path | None = None) -> SweepConfig:
        base_state = (state_dir or DEFAULT_STATE_DIR).expanduser().resolve()
        target = path or (base_state / "config.json")
        if not target.exists():
            cfg = cls(state_dir=str(base_state))
            return cfg
        with target.open("r", encoding="utf-8") as fh:
            raw = json.load(fh)
        if state_dir is not None:
            raw["state_dir"] = str(base_state)
        known = {f.name for f in cls.__dataclass_fields__.values()}
        filtered = {k: v for k, v in raw.items() if k in known}
        return cls(**filtered)
