# Relay: notes for contributors and agents

- `docs/API.md` is the contract between `hub/` and `mac/`. Change it deliberately and update both sides.
- Hub: `cd hub && go test ./... && go build -o bin/relay-hub ./cmd/relay-hub`
- Mac: `cd mac && swift build && swift test`
- Before calling a change done, run `mac/scripts/gate.sh` (builds, Swift and Go tests, lab scenarios, crash check). It must print GATE PASS.
- Dev builds (`swift build`, `mac/scripts/build-app.sh --dev`) need `RELAY_DEV_DIR`; their config, store and caches live there. Never point dev or test runs at a real hub or real data. Use `relay-hub seed` and `relay-hub serve --no-google`.
- Never commit secrets: hub tokens, OAuth clients, cert pins, message data. They live in `.secrets/` (gitignored). Personal notes go in `CLAUDE.local.md` (gitignored).
- No silent fallbacks. Errors must surface as visible text.
- Be conservative with Google: one session per phone, request rates at or below mautrix-gmessages defaults (constants in `hub/internal/gm/sync.go` and `actions.go`). No polling loops or bursts.
- Pushing to `main` ships: `release.yml` tests and publishes, then Macs (`Updater.swift`) and hubs (`deploy/relay-hub-update`) install it within about 10 minutes.
- Errors become incidents (`hub/internal/incident`, `Incidents.swift`) and start the fixer (`fix.yml`, `.github/FIXER.md`). Log a hub problem at error level only if code should change because of it.
