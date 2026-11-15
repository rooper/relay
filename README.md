# Relay

Native macOS client for Google Messages (SMS and RCS from an Android phone), backed by a small self-hosted hub.

Unofficial and not affiliated with Google. It uses a reverse-engineered protocol and may break at any time. Use at your own risk.

Google allows one web session per phone. The hub holds it, stores your history, and serves any number of Macs.

## Requirements

- macOS 14 or later
- Swift 6 toolchain (Xcode 16 or the Command Line Tools)
- Go 1.26 or later, to build the hub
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

Update: `deploy/deploy.sh`. Reprint settings: `deploy/deploy.sh --pin`.

## Mac app

```sh
cd mac
scripts/build-app.sh   # build/Relay.app, ad-hoc signed
scripts/install.sh     # copies it to /Applications and opens it
```

In Relay, open Settings → Hub, enter the Hub URL, token and certificate SHA-256, then Save & Reconnect.

Build options (bundle id, signing identity): see the header of `mac/scripts/build-app.sh`.

## Pair your phone

1. In Relay, open Settings → Connection → Pair Phone….
2. Sign in with the Google account your phone uses for Google Messages.
3. Tap the matching emoji on your phone.

The hub keeps the Google session cookies from this sign-in. They give access to your whole Google account: keep the server and `/var/lib/relay-hub` private.

## Google Contacts (optional)

See [docs/GOOGLE_CONTACTS.md](docs/GOOGLE_CONTACTS.md).

## License

Copyright © 2026 Logan Rooper. AGPL-3.0, see [LICENSE](LICENSE).

Uses libgm (`go.mau.fi/mautrix-gmessages/pkg/libgm`) from [mautrix-gmessages](https://github.com/mautrix/gmessages), AGPL-3.0.
