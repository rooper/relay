# Relay

Native macOS client for Google Messages (SMS and RCS from an Android phone), backed by a small self-hosted hub.

Unofficial and not affiliated with Google. It uses a reverse-engineered protocol and may break at any time. Use at your own risk.

Google allows one web session per phone. The hub holds it, stores your history, and serves any number of Macs.

## Requirements

- macOS 14 or later
- Go 1.26 or later, to install the hub
- A Linux host for the hub, reachable from your Macs
- An Android phone with Google Messages

## Hub

1. Get a Linux server with systemd and TCP 443 open.
2. Create `.secrets/deploy.env`:
   ```
   RELAY_HOST=203.0.113.5
   RELAY_SSH=root@203.0.113.5
   ```
   ARM server: add `RELAY_ARCH=arm64`. GCP VM over IAP: set `GCP_PROJECT`, `GCP_ZONE`, `GCP_VM` instead of `RELAY_SSH`.
3. Run `deploy/deploy.sh --setup`. It prints the Hub URL, token and certificate SHA-256 for the app.

The hub updates itself from this repo's releases. Reprint settings: `deploy/deploy.sh --pin`.

## Mac app

1. Download `Relay.zip` from [Releases](https://github.com/rooper/relay/releases/latest), unzip, move Relay to Applications.
2. Run `xattr -dr com.apple.quarantine /Applications/Relay.app` (Relay isn't notarized).

It updates itself.

In Relay, open Settings → Hub, enter the Hub URL, token and certificate SHA-256, then Save & Reconnect.

To build it yourself (Swift 6): `mac/scripts/build-app.sh`, then `mac/scripts/install.sh`. Local builds don't update themselves.

## Pair your phone

1. In Relay, open Settings → Connection → Pair Phone….
2. Sign in with the Google account your phone uses for Google Messages.
3. Tap the matching emoji on your phone.

The hub keeps the Google session cookies from this sign-in. They give access to your whole Google account: keep the server and `/var/lib/relay-hub` private.

## Google Contacts (optional)

See [docs/GOOGLE_CONTACTS.md](docs/GOOGLE_CONTACTS.md).

## Self-repair (optional, for forks)

Errors go to your hub, redacted. The hub can start [fix.yml](.github/workflows/fix.yml), where Claude fixes the cause and releases the update.

1. Repo secrets: `ANTHROPIC_API_KEY`, `SIGNING_P12` (base64), `SIGNING_PASS`. Variable: `RELAY_BUNDLE_ID`.
2. Save a fine-grained GitHub token (this repo only, Actions: write) as `.secrets/fixer-token`, then run `deploy/deploy.sh --fixer`.

## License

Copyright © 2026 Logan Rooper. AGPL-3.0, see [LICENSE](LICENSE).

Uses libgm (`go.mau.fi/mautrix-gmessages/pkg/libgm`) from [mautrix-gmessages](https://github.com/mautrix/gmessages), AGPL-3.0.
