#!/bin/bash
# Builds build/Relay.app (release, universal) and signs it. Fails loudly.
#
#   scripts/build-app.sh          # build/Relay.app
#   scripts/build-app.sh --dev    # build/Relay Dev.app
#
# Environment (../.secrets/build.env is sourced first if it exists):
#   RELAY_BUNDLE_ID          default com.example.relay
#   RELAY_SIGN_IDENTITY      codesign identity; default "-" (ad-hoc)
#   RELAY_CONFIG             hub config to embed: {"hub_url": "...", "token": "..."}
#   RELAY_GOOGLE_OAUTH_FILE  Google OAuth Desktop client; default ../.secrets/google-oauth.json
#   RELAY_VERSION            default 0.1.0
#   RELAY_BUILD              build number; default the UTC time, yyyymmddHHMM
#   RELAY_UPDATE_URL         manifest.json the app updates itself from (default: no updates)
#   RELAY_SIGN_P12, RELAY_SIGN_PASS_FILE   sign with this certificate instead of RELAY_SIGN_IDENTITY
#
# Ad-hoc signed apps lose Keychain access on every rebuild (macOS asks again).
#
# --dev: bundle id <RELAY_BUNDLE_ID>.dev, name "Relay Dev", ad-hoc signed,
# host architecture only, no embedded config or OAuth client. It requires
# RELAY_DEV_DIR and refuses non-loopback hubs (DevEnv.safetyProblem).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -f ../.secrets/build.env ]; then
    echo "==> sourcing ../.secrets/build.env"
    # shellcheck source=/dev/null
    . ../.secrets/build.env
fi

DEV=0
for arg in "$@"; do
    case "$arg" in
        --dev) DEV=1 ;;
        *) echo "ERROR: unknown argument: $arg (usage: scripts/build-app.sh [--dev])" >&2; exit 2 ;;
    esac
done

VERSION="${RELAY_VERSION:-0.1.0}"
BUILD_NUM="${RELAY_BUILD:-$(date -u +%Y%m%d%H%M)}"
BASE_ID="${RELAY_BUNDLE_ID:-com.example.relay}"
if ! [[ "$BASE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    echo "ERROR: RELAY_BUNDLE_ID=$BASE_ID is not a reverse-DNS id (e.g. com.example.relay)" >&2
    exit 1
fi
if [[ "$BASE_ID" == *.dev ]]; then
    echo "ERROR: RELAY_BUNDLE_ID must not end in .dev (reserved for --dev builds)" >&2
    exit 1
fi
if [ "$DEV" = 1 ]; then
    if [ -n "${RELAY_CONFIG:-}" ]; then
        echo "ERROR: --dev builds never embed a hub config; unset RELAY_CONFIG (the dev app reads \$RELAY_DEV_DIR/config.json)" >&2
        exit 1
    fi
    APP="build/Relay Dev.app"
    NAME="Relay Dev"
    BUNDLE_ID="$BASE_ID.dev"
    IDENTITY="-"
    ARCH_FLAGS=()
else
    APP=build/Relay.app
    NAME="Relay"
    BUNDLE_ID="$BASE_ID"
    IDENTITY="${RELAY_SIGN_IDENTITY:--}"
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

echo "==> swift build -c release${ARCH_FLAGS[*]:+ ${ARCH_FLAGS[*]}}"
mkdir -p build
set +e
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} > build/swift-build.log 2>&1
status=$?
set -e
grep -E 'error:' build/swift-build.log | sort -u || true
if [ $status -ne 0 ]; then
    echo "ERROR: swift build failed (exit $status). Full log: build/swift-build.log" >&2
    exit $status
fi
BIN="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)/Relay"
[ -x "$BIN" ] || { echo "ERROR: release binary not found at $BIN" >&2; exit 1; }

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$NAME"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Google Contacts OAuth client (Desktop app type). Dev builds never embed it:
# their Contacts section says it isn't set up, and the lab uses a fake.
if [ "$DEV" = 1 ]; then
    echo "==> no Google OAuth client in dev builds"
else
    GOOGLE_OAUTH="${RELAY_GOOGLE_OAUTH_FILE:-../.secrets/google-oauth.json}"
    if [ -f "$GOOGLE_OAUTH" ]; then python3 - "$GOOGLE_OAUTH" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])).get("installed") or {}
assert c.get("client_id") and c.get("client_secret"), "google-oauth.json: needs a Desktop app client"
PY
    cp "$GOOGLE_OAUTH" "$APP/Contents/Resources/google-oauth.json"; echo "==> embedded Google OAuth client"
    else echo "==> no google-oauth.json: Google Contacts will say it isn't set up in this build"; fi
fi

UPDATE_KEY=""
if [ "$DEV" = 0 ] && [ -n "${RELAY_UPDATE_URL:-}" ]; then
    UPDATE_KEY="<key>RelayUpdateURL</key><string>${RELAY_UPDATE_URL}</string>"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${NAME}</string>
    <key>CFBundleDisplayName</key><string>${NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>${NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD_NUM}</string>
    ${UPDATE_KEY}
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.social-networking</string>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticTermination</key><false/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <!-- The hub's certificate is self-signed and pinned (PinnedTrustDelegate); ATS would refuse it. -->
        <key>NSAllowsArbitraryLoads</key><true/>
    </dict>
</dict>
</plist>
PLIST

if [ -n "${RELAY_CONFIG:-}" ]; then
    [ -f "$RELAY_CONFIG" ] || { echo "ERROR: RELAY_CONFIG=$RELAY_CONFIG does not exist" >&2; exit 1; }
    python3 - "$RELAY_CONFIG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c.get("hub_url", "").startswith(("https://", "http://127.0.0.1", "http://localhost")), "config.json: hub_url must be an https URL"
assert c.get("token"), "config.json: token is empty"
PY
    cp "$RELAY_CONFIG" "$APP/Contents/Resources/config.json"
    echo "==> embedded hub config from $RELAY_CONFIG"
elif [ "$DEV" = 1 ]; then
    echo "==> no embedded config: Relay Dev reads \$RELAY_DEV_DIR/config.json"
else
    echo "==> no RELAY_CONFIG: the app will ask for the hub URL and token in Settings"
fi

# codesign only finds identities in keychains on the search list, so the
# certificate's own keychain joins the list while signing.
if [ "$DEV" = 0 ] && [ -n "${RELAY_SIGN_P12:-}" ]; then
    KEYCHAIN="$PWD/build/signing.keychain-db"
    PASS="$(cat "${RELAY_SIGN_PASS_FILE:?set RELAY_SIGN_PASS_FILE}")"
    if [ ! -f "$KEYCHAIN" ]; then
        security create-keychain -p "$PASS" "$KEYCHAIN"
        security import "$RELAY_SIGN_P12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASS" "$KEYCHAIN" >/dev/null
    fi
    security unlock-keychain -p "$PASS" "$KEYCHAIN"
    IDENTITY="$(security find-identity -p codesigning "$KEYCHAIN" | awk '$2 ~ /^[0-9A-F]{40}$/ {print $2; exit}')"
    [ -n "$IDENTITY" ] || { echo "ERROR: no signing identity in $RELAY_SIGN_P12" >&2; exit 1; }
    OLD_LIST=()
    while IFS= read -r k; do OLD_LIST+=("$k"); done < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
    restore_keychains() { security list-keychains -d user -s "${OLD_LIST[@]}"; }
    trap restore_keychains EXIT
    security list-keychains -d user -s "${OLD_LIST[@]}" "$KEYCHAIN"
fi

if [ "$IDENTITY" = "-" ]; then
    echo "==> ad-hoc signing $BUNDLE_ID"
else
    echo "==> signing $BUNDLE_ID with \"$IDENTITY\""
fi
if ! codesign --force --deep --options runtime --timestamp=none --sign "$IDENTITY" "$APP"; then
    echo "ERROR: code signing failed. List identities: security find-identity -v -p codesigning" >&2
    exit 1
fi
codesign --verify --strict "$APP"
echo "==> built $APP ($(du -sh "$APP" | cut -f1))"
