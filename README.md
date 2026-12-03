# Drive Auto-Sweep

A macOS utility that automatically identifies local files unutilized for more than **8 weeks (56 days)**, uploads/moves them safely to **Google Drive**, verifies checksums, and leaves a **local shortcut** in place showing that the file now lives in Google Drive only.

## Features

- **Accurate macOS Utilization Detection**: Uses macOS Spotlight (`kMDItemLastUsedDate` via `mdls`) combined with `mtime`/`birthtime` instead of raw `atime` (which background macOS indexers/Time Machine routinely touch).
- **Dual Google Drive Integration**:
  - **`drive_api` (Google Drive REST API v3)**: OAuth2 PKCE + streaming resumable upload + MD5/size verification before local removal. Consumes **0 bytes** of extra local cache during upload and works even when `Google Drive.app` is closed.
  - **`drive_app` (Google Drive for Desktop / FileProvider)**: Reads `com.google.drivefs.settings.plist` to locate `~/Library/CloudStorage/GoogleDrive-<email>/My Drive`, copies & verifies files, and calls `NSFileManager.evictUbiquitousItemAtURL:` to free local FileProvider cache space.
- **Local Shortcuts in Place**:
  - `webloc` *(default)*: `<filename> [Google Drive].webloc` with macOS Finder blue tag `"Google Drive Only"` and Finder comment pointing directly to the Google Drive URL. Double-clicking opens the file in Google Drive.
  - `glink`: `<filename>.glink` JSON shortcut recognized by `Google Drive.app`.
  - `symlink`: Symlink into `~/Library/CloudStorage/GoogleDrive-<email>/My Drive/...` (when using `drive_app` mode).
- **Safe by Default & Full Restore**:
  - `scan` / `run` performs a **dry-run** unless `--execute` is passed.
  - Excludes `.git`, `node_modules`, `.venv`, macOS `.app`/`.xcodeproj` bundles, open files (`lsof`), and existing shortcuts.
  - Tracks every swept item in `~/.drive-autosweep/manifest.db` so `drive-sweep restore <path>` downloads and verifies it back to its exact original location.
- **Background Scheduler**: Installs a macOS `launchd` LaunchAgent (`drive-sweep schedule install`).

## Quick Start

```bash
# 1. Install in editable mode (or run with PYTHONPATH=src python3 -m drive_autosweep.cli)
python3 -m pip install -e .

# 2. Check disk space, Google Drive.app state, and API readiness
drive-sweep status

# 3. Preview what files haven't been used in > 8 weeks (56 days)
drive-sweep scan

# 4a. Option A: Authenticate Google Drive REST API (recommended when low on disk)
# Place Desktop OAuth client JSON at ~/.drive-autosweep/credentials.json, then:
drive-sweep auth

# 4b. Option B: Or open & sign into Google Drive.app in /Applications

# 5. Execute sweep
drive-sweep run --execute

# 6. Restore any swept file back locally
drive-sweep restore "~/Desktop/report.pdf [Google Drive].webloc"

# 7. Enable daily automatic sweeping via macOS launchd
drive-sweep schedule install --hours 24
```
