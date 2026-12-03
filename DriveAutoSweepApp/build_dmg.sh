#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_BUNDLE="$REPO_ROOT/dist/DriveAutoSweep.app"
DMG_PATH="$REPO_ROOT/dist/DriveAutoSweep-macOS-arm64.dmg"
STAGING_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

if [[ ! -d "$APP_BUNDLE" ]]; then
  bash "$SCRIPT_DIR/build_app.sh"
fi

echo "==> Staging DMG contents..."
ditto "$APP_BUNDLE" "$STAGING_DIR/DriveAutoSweep.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$DMG_PATH"
echo "==> Creating compressed DMG at $DMG_PATH..."
hdiutil create \
  -volname "Drive Auto-Sweep" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

echo "Built macOS DMG installer: $DMG_PATH"
