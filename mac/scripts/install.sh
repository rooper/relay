#!/bin/bash
# Copies build/Relay.app to /Applications and strips the quarantine flag
# (needed when the app was copied from another Mac via AirDrop/download).
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="${1:-build/Relay.app}"
[ -d "$SRC" ] || { echo "ERROR: $SRC not found. Run scripts/build-app.sh first." >&2; exit 1; }
if pgrep -x Relay >/dev/null; then
    echo "==> quitting running Relay"
    osascript -e 'tell application "Relay" to quit' || true
    sleep 1
fi
rm -rf /Applications/Relay.app
cp -R "$SRC" /Applications/Relay.app
xattr -dr com.apple.quarantine /Applications/Relay.app 2>/dev/null || true
echo "==> installed /Applications/Relay.app"
open /Applications/Relay.app
