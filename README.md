# Drive Auto-Sweep

A native macOS SwiftUI application (`DriveAutoSweep.app`) and Python CLI (`drive-sweep`) that automatically reclaims local SSD space by sweeping unused files to **Google Drive**, verifying checksums, and leaving clickable shortcuts in their place.

---

## Download & Install (macOS 13+)

### Option 1: Download Prebuilt `DriveAutoSweep.app` DMG (Recommended)
1. Download **`DriveAutoSweep-macOS-arm64.dmg`** from the [Latest GitHub Release](https://github.com/Vwadhwa11/drive-autosweep/releases/latest).
2. Double-click the `.dmg` and drag **`DriveAutoSweep.app`** into the **`Applications`** folder.
3. If macOS shows an unverified developer prompt (ad-hoc signed build), run once in Terminal or use **Right-Click → Open**:
   ```bash
   xattr -cr /Applications/DriveAutoSweep.app
   open /Applications/DriveAutoSweep.app
   ```

### Option 2: Build & Install from Source
Requires macOS 13+ with Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/Vwadhwa11/drive-autosweep.git
cd drive-autosweep
./install.sh              # Builds DriveAutoSweep.app, installs to /Applications, and opens it
# Or include the Python CLI too:
./install.sh --with-cli
```

### Option 3: Python CLI Only
```bash
git clone https://github.com/Vwadhwa11/drive-autosweep.git
cd drive-autosweep
python3 -m pip install -e .
drive-sweep status
```

---

## Setup: Connecting Google Drive

Drive Auto-Sweep supports two backends (configured in **Settings → Sync Backend**):

### Option A: `Google Drive.app` (Zero OAuth Setup)
1. Install and sign into [Google Drive for Desktop](https://www.google.com/drive/download/).
2. Open **Drive Auto-Sweep** — it automatically detects your active `~/Library/CloudStorage/GoogleDrive-<email>/My Drive` mount.

### Option B: Google Drive REST API (Turbo Multi-Stream Mode — Best for 10 GB–100 GB+)
`Google Drive.app` throttles background uploads and caches files locally on your SSD. For **8–16x parallel torrent-style uploads** with **0 bytes of local staging cache**:
1. In [Google Cloud Console](https://console.cloud.google.com/), create a project and enable the **Google Drive API**.
2. Go to **APIs & Services → Credentials → Create Credentials → OAuth client ID → Desktop app**, then download the JSON file.
3. In **Drive Auto-Sweep → Settings → Google Drive REST API**:
   - Click **Load OAuth credentials.json...** and select the downloaded JSON.
   - Click **Sign In with Google Drive** and complete OAuth in your browser.
   - *(CLI equivalent: save the JSON to `~/.drive-autosweep/credentials.json` and run `drive-sweep auth`.)*

---

## Key Features

- **Smart macOS Utilization Detection**: Uses Spotlight (`kMDItemLastUsedDate` via CoreServices `MDItem`) combined with modified/created dates instead of raw `atime` (which background macOS daemons touch).
- **Configurable Rules**:
  - Default threshold: **12 weeks (`84` days)** unused and **1 MB** minimum file size (presets for `2w`, `4w`, `8w`, `12w`, `6m`, or custom `1–730` days).
  - Customizable **Watched Folders** (`~/Desktop`, `~/Downloads`, `~/Documents`, etc.).
  - Optional **Auto-sweep on launch**, **Launch at Login**, and periodic background scheduling (`1h`, `6h`, `24h`, `7d`).
- **Folder-Grouped Dashboard & Swept Vault**:
  - Sorted **Largest First** and grouped by folder so the biggest space hogs appear at the top.
  - Master **Select All / Unselect All** checkbox + folder-level checkboxes + live `MB/s` throughput & ETA.
- **Torrent-Style Parallel Transfers**:
  - Concurrent multi-stream uploads (`4–16` workers), single-request `multipart` for files `<= 5 MB`, `32 MiB` resumable chunks for larger files, and `4`-segment parallel `Range` downloads when restoring files `>= 16 MB`.
- **Shortcuts & Auto-Conversion**:
  - **`.glink`** (Google Drive.app link), **`.webloc`** (browser redirect with Finder `"Google Drive Only"` blue tag), or **`symlink`** (`Google Drive.app` CloudStorage symlink).
  - Changing shortcut style in Settings automatically converts existing shortcuts in `~/.drive-autosweep/manifest.db`.
- **Safety Guards & Auto-Retry Queue**:
  - Excludes `.git`, `node_modules`, `.venv`, macOS `.app`/`.xcodeproj`/`.photoslibrary` bundles, `CloudStorage` mounts/symlinks, active downloads, and files below minimum size.
  - Verifies MD5 checksums and waits for cloud ID confirmation before deleting local originals; failed/low-disk items stay safe locally and queue into `pending_sweeps` for automatic retry.

---

## CLI Quick Reference

```bash
drive-sweep status                       # Disk space, Google Drive.app & API status, manifest summary
drive-sweep scan                         # Dry-run scan (largest stale files first)
drive-sweep run --execute                # Sweep eligible files to Google Drive
drive-sweep convert --shortcut glink     # Convert existing local shortcuts (.webloc / .glink / symlink)
drive-sweep list                         # List swept files in ~/.drive-autosweep/manifest.db
drive-sweep restore <path_or_shortcut>   # Download, MD5-verify, and restore a swept file locally
drive-sweep schedule install --hours 24  # Install macOS launchd background job
```

## Running Tests

```bash
# Python CLI & engine tests
python3 -m pytest -v

# Swift Core tests
cd DriveAutoSweepApp && swift run DriveAutoSweepSelfTest
```
