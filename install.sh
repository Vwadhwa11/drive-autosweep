#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DEST="/Applications/DriveAutoSweep.app"

echo "==> Building DriveAutoSweep.app..."
bash "$REPO_ROOT/DriveAutoSweepApp/build_app.sh"

echo "==> Installing to $APP_DEST..."
osascript -e 'tell application id "com.vaibhavwadhwa.driveautosweep" to quit' 2>/dev/null || true
sleep 1
rm -rf "$APP_DEST"
ditto "$REPO_ROOT/dist/DriveAutoSweep.app" "$APP_DEST"
codesign --verify --deep --strict "$APP_DEST"

if [[ "${1:-}" == "--with-cli" ]]; then
  echo "==> Installing drive-sweep CLI..."
  python3 -m pip install -e "$REPO_ROOT" --no-build-isolation --no-deps
fi

echo "==> Installed successfully: $APP_DEST"
open "$APP_DEST"
