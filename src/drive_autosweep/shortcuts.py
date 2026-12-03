"""Local shortcut creators (.webloc, .glink, symlink) with macOS Finder annotations."""

from __future__ import annotations

import json
import os
import plistlib
from datetime import datetime, timezone
from pathlib import Path

from .backends.base import UploadResult
from .config import ShortcutStyle


def _set_finder_annotations(path: Path, comment: str, tag: str = "Google Drive Only\n4") -> None:
    """Attach macOS Finder comment and blue tag via extended attributes (best-effort)."""
    if not hasattr(os, "setxattr"):
        return
    try:
        comment_bplist = plistlib.dumps(comment, fmt=plistlib.FMT_BINARY)
        os.setxattr(
            path,
            "com.apple.metadata:kMDItemFinderComment",
            comment_bplist,
            follow_symlinks=False,
        )
        tags_bplist = plistlib.dumps([tag], fmt=plistlib.FMT_BINARY)
        os.setxattr(
            path,
            "com.apple.metadata:_kMDItemUserTags",
            tags_bplist,
            follow_symlinks=False,
        )
    except OSError:
        pass


def shortcut_path_for(original_path: Path, style: ShortcutStyle) -> Path:
    if style == "webloc":
        return original_path.with_name(f"{original_path.name} [Google Drive].webloc")
    if style == "glink":
        return original_path.with_name(f"{original_path.name}.glink")
    if style == "symlink":
        return original_path
    raise ValueError(f"Unsupported shortcut style: {style}")


def _write_webloc(dest: Path, result: UploadResult, original_path: Path) -> Path:
    tmp = dest.with_name(f".{dest.name}.tmp")
    with tmp.open("wb") as fh:
        plistlib.dump({"URL": result.drive_url}, fh, fmt=plistlib.FMT_XML)
    os.replace(tmp, dest)
    when = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    _set_finder_annotations(
        dest,
        comment=(
            f"Referenced in Google Drive only (swept on {when}). "
            f"Original: {original_path.name} | Drive: {result.drive_path} | URL: {result.drive_url}"
        ),
    )
    return dest


def _write_glink(dest: Path, result: UploadResult, original_path: Path) -> Path:
    payload = {
        "url": result.drive_url,
        "doc_id": result.drive_file_id or "",
        "email": result.account_email or "",
        "original_path": str(original_path),
        "drive_path": result.drive_path,
        "note": "Referenced in Google Drive only (Drive Auto-Sweep).",
    }
    tmp = dest.with_name(f".{dest.name}.tmp")
    with tmp.open("w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
    os.replace(tmp, dest)
    when = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    _set_finder_annotations(
        dest,
        comment=f"Google Drive shortcut (.glink) swept on {when}. Drive: {result.drive_path}",
    )
    return dest


def _write_symlink(dest: Path, result: UploadResult, original_path: Path) -> Path:
    target = Path(result.drive_path)
    if not target.is_absolute():
        raise ValueError(
            "symlink shortcut style requires drive_app backend (a local CloudStorage target path)."
        )
    tmp = dest.with_name(f".{dest.name}.symlink_tmp")
    if tmp.exists() or tmp.is_symlink():
        tmp.unlink()
    os.symlink(target, tmp)
    os.replace(tmp, dest)
    _set_finder_annotations(
        dest,
        comment=f"Symlink to Google Drive CloudStorage ({target}).",
    )
    return dest


_SHORTCUT_WRITERS = {
    "webloc": _write_webloc,
    "glink": _write_glink,
    "symlink": _write_symlink,
}


def create_shortcut(
    original_path: Path,
    result: UploadResult,
    style: ShortcutStyle,
) -> Path:
    """Create the configured local shortcut referencing the Google Drive copy."""
    writer = _SHORTCUT_WRITERS.get(style)
    if writer is None:
        raise ValueError(f"Unsupported shortcut style: {style}")
    dest = shortcut_path_for(original_path, style)
    return writer(dest, result, original_path)
