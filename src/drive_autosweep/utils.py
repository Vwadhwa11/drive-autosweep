"""Shared filesystem, hashing, and formatting helpers."""

from __future__ import annotations

import hashlib
from pathlib import Path

CHUNK_SIZE = 4 * 1024 * 1024  # 4 MiB


def md5_file(path: Path) -> str:
    """Compute hex MD5 digest of a file in streaming chunks."""
    digest = hashlib.md5()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(CHUNK_SIZE)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def human_size(num_bytes: int) -> str:
    """Format byte counts into a compact human-readable string."""
    size = float(num_bytes)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if size < 1024.0 or unit == "TB":
            if unit == "B":
                return f"{int(size)} B"
            return f"{size:.2f} {unit}"
        size /= 1024.0
    return f"{num_bytes} B"
