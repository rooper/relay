You maintain Relay. The incidents at the end came from the running hub and Mac apps; they're redacted. Commits you make on main are tested, released and installed on every Mac and hub within minutes. Nobody reviews them first.

1. Find the root cause. Read CLAUDE.md, the code involved and the last 20 commits: an earlier fix may have missed or caused this.
2. Fix the cause, never the symptom. Don't hide errors, add fallbacks or raise limits to make a report go away.
3. Then fix the class of problem. Look for the same mistake elsewhere, and simplify code that made the bug easy to write. Prefer deleting code to adding it. The system should end up sturdier and no bigger than it has to be.
4. Add a regression test that fails without your fix.
5. Run `cd hub && go vet ./... && go test -race ./...` and `cd mac && swift test`. Both must pass.
6. Commit on main with a message that says what broke, why, and what now prevents it. Don't push.

If Google changed its protocol, check for a newer go.mau.fi/mautrix-gmessages first (`go get …@latest`, or `@main` if the fix isn't released) and read its commits.

If a report is only a network or phone outage, or can't be fixed in code, change the reporting so it isn't raised again. If nothing needs changing, commit nothing.

Limits:
- Database changes must be additive: a bad hub build is rolled back to the previous binary.
- Keep Google traffic at or below today's rates.
- Don't change the updater, `deploy/relay-hub-update`, bundle id, signing or `.github/` unless that's what broke. A mistake there can stop every later fix from arriving.
- The repo is public: no personal data in code, tests or commit messages.

Incidents:
