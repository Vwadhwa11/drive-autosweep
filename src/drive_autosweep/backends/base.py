"""Abstract interface and result types for Google Drive backends."""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from pathlib import Path

from ..scanner import CandidateFile


@dataclass(frozen=True)
class UploadResult:
    backend_name: str
    drive_file_id: str | None
    drive_url: str
    drive_path: str
    md5_checksum: str
    size_bytes: int
    verified: bool
    account_email: str | None = None


class DriveBackend(ABC):
    name: str

    @abstractmethod
    def is_ready(self) -> tuple[bool, str]:
        """Return (ready, human_readable_status_or_reason)."""

    @abstractmethod
    def upload_file(self, candidate: CandidateFile) -> UploadResult:
        """Upload/move candidate to Google Drive and verify integrity before returning."""

    @abstractmethod
    def download_file(
        self,
        drive_file_id: str | None,
        drive_path: str | None,
        dest_path: Path,
        expected_md5: str | None = None,
    ) -> Path:
        """Download or copy a swept file back to dest_path and verify checksum if known."""
