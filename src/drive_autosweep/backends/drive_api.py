"""Google Drive REST API v3 backend with OAuth2 PKCE, multipart, 32 MiB resumable uploads, and Range downloads."""

from __future__ import annotations

import base64
import hashlib
import http.server
import json
import mimetypes
import os
import secrets
import threading
import time
import urllib.parse
import uuid
import webbrowser
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import requests
from requests.adapters import HTTPAdapter

from ..config import SweepConfig
from ..scanner import CandidateFile
from ..utils import md5_file
from .base import DriveBackend, UploadResult

DRIVE_SCOPE = "https://www.googleapis.com/auth/drive"
DRIVE_FILES_URL = "https://www.googleapis.com/drive/v3/files"
DRIVE_UPLOAD_URL = "https://www.googleapis.com/upload/drive/v3/files"
DRIVE_ABOUT_URL = "https://www.googleapis.com/drive/v3/about"
MULTIPART_THRESHOLD_BYTES = 5 * 1024 * 1024
UPLOAD_CHUNK_BYTES = 16 * 1024 * 1024  # Multiple of 256 KiB
PARALLEL_DOWNLOAD_THRESHOLD_BYTES = 16 * 1024 * 1024


def _escape_drive_query(value: str) -> str:
    return value.replace("\\", "\\\\").replace("'", "\\'")


def _read_client_config(credentials_file: Path) -> dict[str, str]:
    with credentials_file.open("r", encoding="utf-8") as fh:
        raw = json.load(fh)
    section = raw.get("installed") or raw.get("web") or raw
    client_id = section.get("client_id")
    if not client_id:
        raise ValueError(f"Missing client_id in {credentials_file}")
    return {
        "client_id": client_id,
        "client_secret": section.get("client_secret", ""),
        "auth_uri": section.get("auth_uri", "https://accounts.google.com/o/oauth2/v2/auth"),
        "token_uri": section.get("token_uri", "https://oauth2.googleapis.com/token"),
    }


def run_oauth_login(credentials_file: Path, token_file: Path, timeout_sec: int = 180) -> dict[str, Any]:
    """Perform loopback OAuth2 Authorization Code + PKCE login and save token.json."""
    if not credentials_file.exists():
        raise FileNotFoundError(
            f"OAuth credentials file not found at {credentials_file}. "
            "Download a Desktop App OAuth client JSON from Google Cloud Console and save it there."
        )

    client_cfg = _read_client_config(credentials_file)
    code_verifier = base64.urlsafe_b64encode(secrets.token_bytes(32)).rstrip(b"=").decode("ascii")
    code_challenge = (
        base64.urlsafe_b64encode(hashlib.sha256(code_verifier.encode("ascii")).digest())
        .rstrip(b"=")
        .decode("ascii")
    )
    state_token = secrets.token_urlsafe(24)

    result_box: dict[str, str] = {}
    done_event = threading.Event()

    class _CallbackHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            params = urllib.parse.parse_qs(parsed.query)
            if params.get("state", [""])[0] != state_token:
                self.send_response(400)
                self.end_headers()
                self.wfile.write(b"Invalid OAuth state.")
                return
            if "error" in params:
                result_box["error"] = params["error"][0]
            elif "code" in params:
                result_box["code"] = params["code"][0]

            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(
                b"<html><body><h2>Drive Auto-Sweep authenticated.</h2>"
                b"<p>You can close this tab and return to your terminal.</p></body></html>"
            )
            done_event.set()

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002
            return

    server = http.server.HTTPServer(("127.0.0.1", 0), _CallbackHandler)
    port = server.server_address[1]
    redirect_uri = f"http://127.0.0.1:{port}"

    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        auth_params = {
            "client_id": client_cfg["client_id"],
            "redirect_uri": redirect_uri,
            "response_type": "code",
            "scope": DRIVE_SCOPE,
            "access_type": "offline",
            "prompt": "consent",
            "code_challenge": code_challenge,
            "code_challenge_method": "S256",
            "state": state_token,
        }
        auth_url = f"{client_cfg['auth_uri']}?{urllib.parse.urlencode(auth_params)}"
        opened = webbrowser.open(auth_url)
        if not opened:
            print(f"Open this URL in your browser to authorize:\n{auth_url}")

        if not done_event.wait(timeout=timeout_sec):
            raise TimeoutError("Timed out waiting for OAuth callback in browser.")
        if "error" in result_box:
            raise RuntimeError(f"OAuth authorization failed: {result_box['error']}")
        if "code" not in result_box:
            raise RuntimeError("No authorization code received.")

        token_payload: dict[str, str] = {
            "client_id": client_cfg["client_id"],
            "code": result_box["code"],
            "code_verifier": code_verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirect_uri,
        }
        if client_cfg["client_secret"]:
            token_payload["client_secret"] = client_cfg["client_secret"]

        resp = requests.post(client_cfg["token_uri"], data=token_payload, timeout=30)
        resp.raise_for_status()
        tok = resp.json()
        token_data = {
            "access_token": tok["access_token"],
            "refresh_token": tok.get("refresh_token"),
            "expires_at": time.time() + int(tok.get("expires_in", 3600)) - 60,
            "client_id": client_cfg["client_id"],
            "client_secret": client_cfg["client_secret"],
            "token_uri": client_cfg["token_uri"],
            "scope": tok.get("scope", DRIVE_SCOPE),
        }
        token_file.parent.mkdir(parents=True, exist_ok=True)
        with token_file.open("w", encoding="utf-8") as fh:
            json.dump(token_data, fh, indent=2)
        os.chmod(token_file, 0o600)
        return token_data
    finally:
        server.shutdown()
        server.server_close()


class DriveApiBackend(DriveBackend):
    name = "drive_api"

    def __init__(self, config: SweepConfig) -> None:
        self.config = config
        self._folder_cache: dict[tuple[str, str], str] = {}
        self._folder_files_cache: dict[str, dict[tuple[str, str], dict[str, Any]]] = {}
        self._folder_lock = threading.Lock()
        self._token_lock = threading.Lock()
        self._session = requests.Session()
        adapter = HTTPAdapter(pool_connections=32, pool_maxsize=32)
        self._session.mount("https://", adapter)
        self._token_data: dict[str, Any] | None = None
        self._account_email: str | None = None

    def _load_token(self) -> dict[str, Any] | None:
        if self._token_data is not None:
            return self._token_data
        if not self.config.token_file.exists():
            return None
        with self.config.token_file.open("r", encoding="utf-8") as fh:
            self._token_data = json.load(fh)
        return self._token_data

    def _ensure_access_token(self) -> str:
        with self._token_lock:
            tok = self._load_token()
            if tok is None:
                raise RuntimeError(
                    f"Not authenticated with Google Drive API (missing {self.config.token_file}). "
                    "Run `drive-sweep auth` first."
                )
            if time.time() < float(tok.get("expires_at", 0)) and tok.get("access_token"):
                return tok["access_token"]

            refresh_token = tok.get("refresh_token")
            if not refresh_token:
                raise RuntimeError("OAuth token expired and no refresh_token is available. Re-run `drive-sweep auth`.")

            payload: dict[str, str] = {
                "client_id": tok["client_id"],
                "refresh_token": refresh_token,
                "grant_type": "refresh_token",
            }
            if tok.get("client_secret"):
                payload["client_secret"] = tok["client_secret"]

            resp = self._session.post(
                tok.get("token_uri", "https://oauth2.googleapis.com/token"),
                data=payload,
                timeout=30,
            )
            resp.raise_for_status()
            refreshed = resp.json()
            tok["access_token"] = refreshed["access_token"]
            tok["expires_at"] = time.time() + int(refreshed.get("expires_in", 3600)) - 60
            with self.config.token_file.open("w", encoding="utf-8") as fh:
                json.dump(tok, fh, indent=2)
            os.chmod(self.config.token_file, 0o600)
            return tok["access_token"]

    def _headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self._ensure_access_token()}"}

    def _request_with_retry(
        self,
        method: str,
        url: str,
        *,
        accept_308: bool = False,
        max_attempts: int = 4,
        **kwargs: Any,
    ) -> requests.Response:
        for attempt in range(1, max_attempts + 1):
            resp = self._session.request(method, url, **kwargs)
            if accept_308 and resp.status_code == 308:
                return resp
            if resp.status_code in (429, 500, 502, 503, 504) and attempt < max_attempts:
                time.sleep(2 ** (attempt - 1))
                continue
            resp.raise_for_status()
            return resp
        raise RuntimeError(f"Request failed after {max_attempts} attempts: {method} {url}")

    def is_ready(self) -> tuple[bool, str]:
        if not self.config.token_file.exists():
            if not self.config.credentials_file.exists():
                return (
                    False,
                    f"Google Drive API not configured (place OAuth credentials at {self.config.credentials_file} and run `drive-sweep auth`).",
                )
            return False, "Google Drive API credentials found, run `drive-sweep auth` to sign in."
        try:
            self._ensure_access_token()
        except Exception as exc:
            return False, f"Google Drive API token error: {exc}"
        return True, "Google Drive API authenticated and ready"

    def get_account_email(self) -> str | None:
        if self._account_email is not None:
            return self._account_email
        try:
            resp = self._session.get(
                DRIVE_ABOUT_URL,
                headers=self._headers(),
                params={"fields": "user(emailAddress)"},
                timeout=15,
            )
            if resp.ok:
                self._account_email = resp.json().get("user", {}).get("emailAddress")
        except requests.RequestException:
            pass
        return self._account_email

    def _get_or_create_folder(self, parent_id: str, name: str) -> str:
        key = (parent_id, name)
        with self._folder_lock:
            if key in self._folder_cache:
                return self._folder_cache[key]

            escaped = _escape_drive_query(name)
            q = (
                f"name = '{escaped}' and '{parent_id}' in parents "
                "and mimeType = 'application/vnd.google-apps.folder' and trashed = false"
            )
            resp = self._request_with_retry(
                "GET",
                DRIVE_FILES_URL,
                headers=self._headers(),
                params={"q": q, "fields": "files(id,name)", "pageSize": 1},
                timeout=30,
            )
            files = resp.json().get("files", [])
            if files:
                folder_id = files[0]["id"]
                self._folder_cache[key] = folder_id
                return folder_id

            create_resp = self._request_with_retry(
                "POST",
                DRIVE_FILES_URL,
                headers={**self._headers(), "Content-Type": "application/json"},
                json={
                    "name": name,
                    "mimeType": "application/vnd.google-apps.folder",
                    "parents": [parent_id],
                },
                params={"fields": "id"},
                timeout=30,
            )
            folder_id = create_resp.json()["id"]
            self._folder_cache[key] = folder_id
            return folder_id

    def _ensure_folder_hierarchy(self, parts: list[str]) -> str:
        parent_id = "root"
        for part in parts:
            parent_id = self._get_or_create_folder(parent_id, part)
        return parent_id

    def _find_existing_file(self, parent_id: str, filename: str, md5_hex: str) -> dict[str, Any] | None:
        with self._folder_lock:
            cached_map = self._folder_files_cache.get(parent_id)
        if cached_map is None:
            listing: dict[tuple[str, str], dict[str, Any]] = {}
            page_token: str | None = None
            while True:
                params: dict[str, Any] = {
                    "q": f"'{parent_id}' in parents and trashed = false",
                    "fields": "nextPageToken,files(id,name,md5Checksum,size,webViewLink)",
                    "pageSize": 1000,
                }
                if page_token:
                    params["pageToken"] = page_token
                resp = self._request_with_retry(
                    "GET",
                    DRIVE_FILES_URL,
                    headers=self._headers(),
                    params=params,
                    timeout=30,
                )
                payload = resp.json()
                for item in payload.get("files", []):
                    fname = item.get("name")
                    fmd5 = item.get("md5Checksum")
                    if fname and fmd5:
                        listing[(fname, fmd5)] = item
                page_token = payload.get("nextPageToken")
                if not page_token:
                    break
            with self._folder_lock:
                self._folder_files_cache[parent_id] = listing
                cached_map = listing
        return cached_map.get((filename, md5_hex))

    def upload_file(self, candidate: CandidateFile) -> UploadResult:
        small_bytes: bytes | None = None
        if candidate.size_bytes <= MULTIPART_THRESHOLD_BYTES:
            small_bytes = candidate.path.read_bytes()
            local_md5 = hashlib.md5(small_bytes).hexdigest()
        else:
            local_md5 = md5_file(candidate.path)

        root_label = candidate.root_path.name or "root"
        rel_parent_parts = list(candidate.relative_path.parent.parts)
        folder_parts = [self.config.drive_root_folder, root_label, *rel_parent_parts]
        parent_id = self._ensure_folder_hierarchy(folder_parts)

        existing = self._find_existing_file(parent_id, candidate.path.name, local_md5)
        if existing is not None:
            file_id = existing["id"]
            web_url = existing.get("webViewLink") or f"https://drive.google.com/file/d/{file_id}/view"
            return UploadResult(
                backend_name=self.name,
                drive_file_id=file_id,
                drive_url=web_url,
                drive_path="/".join([*folder_parts, candidate.path.name]),
                md5_checksum=local_md5,
                size_bytes=candidate.size_bytes,
                verified=True,
                account_email=self.get_account_email(),
            )

        mime_type, _ = mimetypes.guess_type(str(candidate.path))
        mime_type = mime_type or "application/octet-stream"

        if small_bytes is not None:
            remote = self._upload_multipart(candidate.path.name, small_bytes, parent_id, mime_type)
        else:
            remote = self._upload_resumable(candidate.path, candidate.size_bytes, parent_id, mime_type)

        remote_size = int(remote.get("size", -1))
        remote_md5 = remote.get("md5Checksum")
        if self.config.verify_checksum:
            if remote_size != candidate.size_bytes:
                raise RuntimeError(
                    f"Size mismatch after upload for {candidate.path}: "
                    f"local={candidate.size_bytes}, remote={remote_size}"
                )
            if remote_md5 and remote_md5 != local_md5:
                raise RuntimeError(
                    f"MD5 mismatch after upload for {candidate.path}: "
                    f"local={local_md5}, remote={remote_md5}"
                )

        file_id = remote["id"]
        web_url = remote.get("webViewLink") or f"https://drive.google.com/file/d/{file_id}/view"
        return UploadResult(
            backend_name=self.name,
            drive_file_id=file_id,
            drive_url=web_url,
            drive_path="/".join([*folder_parts, candidate.path.name]),
            md5_checksum=local_md5,
            size_bytes=candidate.size_bytes,
            verified=True,
            account_email=self.get_account_email(),
        )

    def _upload_multipart(
        self, filename: str, file_bytes: bytes, parent_id: str, mime_type: str
    ) -> dict[str, Any]:
        boundary = f"DriveAutoSweep_{uuid.uuid4().hex}"
        meta_bytes = json.dumps({"name": filename, "parents": [parent_id]}).encode("utf-8")
        body = (
            f"--{boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".encode("utf-8")
            + meta_bytes
            + f"\r\n--{boundary}\r\nContent-Type: {mime_type}\r\n\r\n".encode("utf-8")
            + file_bytes
            + f"\r\n--{boundary}--\r\n".encode("utf-8")
        )
        resp = self._request_with_retry(
            "POST",
            DRIVE_UPLOAD_URL,
            headers={
                **self._headers(),
                "Content-Type": f"multipart/related; boundary={boundary}",
                "Content-Length": str(len(body)),
            },
            params={
                "uploadType": "multipart",
                "fields": "id,name,md5Checksum,size,webViewLink",
            },
            data=body,
            timeout=90,
        )
        return resp.json()

    def _upload_resumable(
        self, src_path: Path, total_size: int, parent_id: str, mime_type: str
    ) -> dict[str, Any]:
        init_headers = {
            **self._headers(),
            "Content-Type": "application/json; charset=UTF-8",
            "X-Upload-Content-Type": mime_type,
            "X-Upload-Content-Length": str(total_size),
        }
        init_resp = self._request_with_retry(
            "POST",
            DRIVE_UPLOAD_URL,
            headers=init_headers,
            params={
                "uploadType": "resumable",
                "fields": "id,name,md5Checksum,size,webViewLink",
            },
            json={"name": src_path.name, "parents": [parent_id]},
            timeout=30,
        )
        upload_uri = init_resp.headers["Location"]
        offset = 0
        with src_path.open("rb") as fh:
            while offset < total_size:
                chunk = fh.read(UPLOAD_CHUNK_BYTES)
                if not chunk:
                    break
                end = offset + len(chunk) - 1
                headers = {
                    "Content-Length": str(len(chunk)),
                    "Content-Range": f"bytes {offset}-{end}/{total_size}",
                    "Content-Type": mime_type,
                }
                resp = self._request_with_retry(
                    "PUT",
                    upload_uri,
                    accept_308=True,
                    headers=headers,
                    data=chunk,
                    timeout=180,
                )
                if resp.status_code in (200, 201):
                    return resp.json()
                offset = end + 1
        raise RuntimeError(f"Resumable upload ended without completion metadata for {src_path}")

    def download_file(
        self,
        drive_file_id: str | None,
        drive_path: str | None,
        dest_path: Path,
        expected_md5: str | None = None,
    ) -> Path:
        if not drive_file_id:
            raise RuntimeError("Missing drive_file_id for drive_api restore.")

        dest_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_dest = dest_path.with_name(f".{dest_path.name}.restore_tmp")
        url = f"{DRIVE_FILES_URL}/{drive_file_id}"
        try:
            remote_size = 0
            try:
                meta = self._request_with_retry(
                    "GET",
                    url,
                    headers=self._headers(),
                    params={"fields": "size"},
                    timeout=20,
                )
                remote_size = int(meta.json().get("size", 0))
            except Exception:
                remote_size = 0

            used_parallel = False
            if remote_size >= PARALLEL_DOWNLOAD_THRESHOLD_BYTES:
                used_parallel = self._parallel_range_download(url, remote_size, tmp_dest)

            if not used_parallel:
                with self._session.get(
                    url,
                    headers=self._headers(),
                    params={"alt": "media"},
                    stream=True,
                    timeout=180,
                ) as resp:
                    resp.raise_for_status()
                    with tmp_dest.open("wb") as fh:
                        for chunk in resp.iter_content(chunk_size=1024 * 1024):
                            if chunk:
                                fh.write(chunk)

            if expected_md5 and md5_file(tmp_dest) != expected_md5:
                raise RuntimeError("Checksum mismatch while restoring file from Google Drive API.")
            os.replace(tmp_dest, dest_path)
        finally:
            if tmp_dest.exists():
                tmp_dest.unlink(missing_ok=True)
        return dest_path

    def _parallel_range_download(
        self, url: str, total_size: int, tmp_dest: Path, segments: int = 4
    ) -> bool:
        with tmp_dest.open("wb") as fh:
            fh.truncate(total_size)

        seg_size = (total_size + segments - 1) // segments
        fd = os.open(tmp_dest, os.O_RDWR)

        def _fetch_segment(start: int, end: int) -> bool:
            headers = {**self._headers(), "Range": f"bytes={start}-{end}"}
            with self._request_with_retry(
                "GET",
                url,
                headers=headers,
                params={"alt": "media"},
                stream=True,
                timeout=180,
            ) as resp:
                if resp.status_code != 206:
                    return False
                write_offset = start
                for chunk in resp.iter_content(chunk_size=512 * 1024):
                    if chunk:
                        os.pwrite(fd, chunk, write_offset)
                        write_offset += len(chunk)
            return True

        ranges = [
            (idx * seg_size, min(total_size - 1, (idx + 1) * seg_size - 1))
            for idx in range(segments)
            if idx * seg_size < total_size
        ]
        try:
            with ThreadPoolExecutor(max_workers=len(ranges)) as pool:
                results = list(pool.map(lambda r: _fetch_segment(r[0], r[1]), ranges))
            return all(results)
        finally:
            os.close(fd)
