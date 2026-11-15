#!/bin/bash
# The gate: a build ships only if this exits 0. Runs, in order, and keeps
# going after a failure so the summary shows everything:
#
#   1. swift build (debug)            4. hub: go build + go test
#   2. swift build -c release         5. RelayLabRunner --all (lab scenarios),
#   3. swift test                        release build (what ships); the debug
#                                        build runs too, advisory (WARN only)
#                                     6. app lab: Relay Dev.app RELAY_LAB=all
#                                        against a seeded local dev hub
#                                     7. crash-report check
#                                     8. AppKit internal errors ("!!!" lines,
#                                        e.g. TextKit glyph errors) in any log
#
# Output: mac/build/gate/<timestamp>/ (logs, lab report + snapshots, summary.md).
#
#   scripts/gate.sh
#
# Hermetic: no network, no real data. Tests use in-memory/temp stores; the lab
# runs with RELAY_DEV_DIR pointing into the gate folder. The only hub is a
# local --no-google dev hub on 127.0.0.1:8799 with seeded synthetic data,
# started for step 6 and stopped (SIGTERM) right after it.
set -uo pipefail
cd "$(dirname "$0")/.."   # mac/
MAC="$(pwd)"
HUB="$(cd ../hub && pwd)"

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$MAC/build/gate/$TS"
mkdir -p "$OUT"
START_EPOCH="$(date +%s)"
touch "$OUT/.start"   # crash reports newer than this belong to this run

# Never let a run reach a live hub (PinningTests' live check reads these).
unset RELAY_LIVE_URL RELAY_LIVE_TOKEN RELAY_LIVE_PIN

STEPS=()     # "name|PASS/FAIL/TODO|seconds|detail"
FAILED=0

record() { STEPS+=("$1|$2|$3|$4"); [ "$2" = FAIL ] && FAILED=1; return 0; }

# run <name> <timeout seconds> <command...>: output to $OUT/<name>.log
run() {
    local name="$1" limit="$2"; shift 2
    local log="$OUT/$name.log" t0 status
    t0="$(date +%s)"
    printf '==> %-14s ' "$name"
    perl -e 'alarm shift; exec @ARGV' "$limit" "$@" > "$log" 2>&1
    status=$?
    local secs=$(( $(date +%s) - t0 ))
    if [ $status -eq 0 ]; then
        echo "PASS (${secs}s)"
        record "$name" PASS "$secs" ""
    else
        local why
        why="$(grep -E 'error:|FAIL|failed|panic:' "$log" | grep -v '^\s*|' | sort -u | head -3 | tr '\n' ' ' | cut -c1-160)"
        [ $status -eq 142 ] && why="timed out after ${limit}s. $why"
        echo "FAIL (exit $status, ${secs}s) → $log"
        record "$name" FAIL "$secs" "exit $status. $why"
    fi
    return $status
}

# 1–3. Mac package.
run build-debug 1500 swift build
DEBUG_OK=$?
run build-release 2400 swift build -c release
RELEASE_OK=$?
run swift-test 1500 swift test

# 4. Hub.
run hub-go 900 bash -c "cd '$HUB' && go build ./... && go test ./..."

# 5. Lab scenarios, offscreen, under StallMonitor: the release build (what
# ships) is the gate; the debug build runs too (slower code, thinner margins).
RUNNER=""
[ $DEBUG_OK -eq 0 ] && RUNNER="$(swift build --show-bin-path)/RelayLabRunner"
RELEASE_RUNNER=""
[ $RELEASE_OK -eq 0 ] && RELEASE_RUNNER="$(swift build -c release --show-bin-path)/RelayLabRunner"
LAB_STATUS=0
lab_step() {   # lab_step <name> <runner> <what failed to build>
    if [ -n "$2" ] && [ -x "$2" ]; then
        mkdir -p "$OUT/devdir-$1"
        run "$1" 1800 env RELAY_DEV_DIR="$OUT/devdir-$1" "$2" --all --out "$OUT/$1"
        local st=$?
        [ $st -gt $LAB_STATUS ] && LAB_STATUS=$st
    else
        printf '==> %-14s FAIL (no RelayLabRunner: the %s build failed)\n' "$1" "$3"
        record "$1" FAIL 0 "RelayLabRunner ($3) wasn't built"
    fi
}
lab_step lab "$RELEASE_RUNNER" release
# The debug lab is an early warning, not the gate: unoptimized Swift runs the
# same scenarios ~1.5–2x slower, so a 100 ms span there is ~50–60 ms in the
# build that ships. Its failures are listed as WARN in the summary.
SAVED_FAILED=$FAILED
lab_step lab-debug "$RUNNER" debug
if [ "${STEPS[${#STEPS[@]}-1]}" != "${STEPS[${#STEPS[@]}-1]/|FAIL|/}" ] && [ -n "$RUNNER" ]; then
    STEPS[${#STEPS[@]}-1]="${STEPS[${#STEPS[@]}-1]/|FAIL|/|WARN|}"
    FAILED=$SAVED_FAILED
fi
[ -z "$RUNNER" ] && RUNNER="$RELEASE_RUNNER"   # for the crash check

# 6. App-level scenarios: the real app bundle (Relay Dev.app, release build)
# runs its RELAY_LAB scenarios offscreen against a freshly seeded local dev
# hub (--no-google, loopback only), then the hub is stopped with SIGTERM.
APP_BIN="$MAC/build/Relay Dev.app/Contents/MacOS/Relay Dev"
HUB_BIN="$HUB/bin/relay-hub"
HUB_ADDR="127.0.0.1:8799"
APP_DIR="$OUT/app"
APP_LAB_STATUS=0
HUB_PID=""
stop_hub() {
    if [ -n "$HUB_PID" ]; then
        kill -TERM "$HUB_PID" 2>/dev/null
        wait "$HUB_PID" 2>/dev/null
        HUB_PID=""
    fi
    return 0
}
trap stop_hub EXIT

run app-build 1800 scripts/build-app.sh --dev
APP_BUILD_OK=$?
run hub-build 600 bash -c "cd '$HUB' && go build -o bin/relay-hub ./cmd/relay-hub"
HUB_BUILD_OK=$?
if [ $APP_BUILD_OK -ne 0 ] || [ $HUB_BUILD_OK -ne 0 ]; then
    echo "==> app-lab        FAIL (the app bundle or the hub didn't build)"
    record app-lab FAIL 0 "Relay Dev.app or relay-hub didn't build"
elif nc -z 127.0.0.1 8799 2>/dev/null; then
    echo "==> app-lab        FAIL (something already listens on $HUB_ADDR)"
    record app-lab FAIL 0 "$HUB_ADDR is in use: stop the other dev hub and re-run"
else
    mkdir -p "$APP_DIR/devdir"
    if run hub-seed 600 "$HUB_BIN" seed --data "$APP_DIR/hubdata" --filler 1600 --fuzz; then
        "$HUB_BIN" serve --data "$APP_DIR/hubdata" --no-google --token devtoken --listen "$HUB_ADDR" > "$OUT/hub.log" 2>&1 &
        HUB_PID=$!
        for _ in $(seq 1 100); do
            curl -s -o /dev/null "http://$HUB_ADDR/v1/status" && break
            sleep 0.1
        done
        printf '{"hub_url":"http://%s","token":"devtoken"}\n' "$HUB_ADDR" > "$APP_DIR/devdir/config.json"
        run app-lab 1800 env RELAY_DEV_DIR="$APP_DIR/devdir" RELAY_LAB=all RELAY_LAB_OUT="$OUT/app-lab" "$APP_BIN"
        APP_LAB_STATUS=$?
        stop_hub
    else
        record app-lab FAIL 0 "the dev hub couldn't be seeded (hub-seed.log)"
    fi
fi

# 7. Crash reports from lab or dev processes since the gate started.
if [ $LAB_STATUS -ge 128 ] || [ $APP_LAB_STATUS -ge 128 ]; then
    # The runner died from a signal: ReportCrash writes the report a few seconds later.
    for _ in $(seq 1 20); do
        if find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 2 -newer "$OUT/.start" \
                \( -name 'RelayLabRunner*' -o -name 'Relay Dev*' \) 2>/dev/null | grep -q .; then break; fi
        sleep 1
    done
fi
if [ -n "$RUNNER" ] && [ -x "$RUNNER" ]; then
    run crash-check 60 "$RUNNER" --crash-check "$START_EPOCH"
else
    printf '==> %-14s ' crash-check
    if find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 2 -newer "$OUT/.start" \
            \( -name 'RelayLabRunner*' -o -name 'Relay Dev*' \) 2>/dev/null > "$OUT/crash-check.log" && [ ! -s "$OUT/crash-check.log" ]; then
        echo "PASS"
        record crash-check PASS 0 ""
    else
        echo "FAIL → $OUT/crash-check.log"
        record crash-check FAIL 0 "$(head -3 "$OUT/crash-check.log" | tr '\n' ' ')"
    fi
fi

# 8. AppKit's internal error lines ("!!! _NSLayoutTree… invalid glyph index"
# and friends) mean undefined behaviour inside AppKit, the family of v1's crash.
printf '==> %-14s ' appkit-log
LOGS=()
for f in swift-test lab lab-debug app-lab; do [ -f "$OUT/$f.log" ] && LOGS+=("$OUT/$f.log"); done
# A scenario may allow ONE named message for a stretch, between
# "LAB-APPKIT-ALLOW-BEGIN <symbol>" and "LAB-APPKIT-ALLOW-END" (LabAppKitLog);
# any other "!!!" line, or that one outside the markers, fails.
appkit_errors() {
    awk '/LAB-APPKIT-ALLOW-BEGIN /{allow=$2; next} /LAB-APPKIT-ALLOW-END/{allow=""; next}
         /\] !!! |!!! _NS/{ if (allow != "" && index($0, allow) > 0) next; print FILENAME ":" FNR ": " $0 }' "$@"
}
if [ ${#LOGS[@]} -gt 0 ] && appkit_errors "${LOGS[@]}" > "$OUT/appkit-log.log" 2>/dev/null && [ -s "$OUT/appkit-log.log" ]; then
    echo "FAIL → $OUT/appkit-log.log"
    record appkit-log FAIL 0 "$(head -2 "$OUT/appkit-log.log" | sed 's|.*/||' | tr '\n' ' ' | cut -c1-160)"
else
    echo "PASS"
    record appkit-log PASS 0 ""
fi

# Summary (one screen), also saved as summary.md.
{
    echo "# Gate $TS"
    echo
    echo "| step | result | s | detail |"
    echo "|---|---|---|---|"
    for s in "${STEPS[@]}"; do
        IFS='|' read -r name result secs detail <<< "$s"
        echo "| $name | $result | $secs | ${detail:-} |"
    done
    if [ -f "$OUT/lab-debug/report.md" ] && grep -q '^## ' "$OUT/lab-debug/report.md"; then
        echo
        echo "## Lab, debug build (advisory): failures"
        echo
        grep -E '^## |^- ' "$OUT/lab-debug/report.md" | grep -v '^## Measurements' | head -20
    fi
    if [ -f "$OUT/lab/report.md" ]; then
        echo
        echo "## Lab, release build (max stall, p99 busy span, CPU after, RSS)"
        echo
        awk '/^\| scenario \| result/{on=1} on&&/^$/{exit} on' "$OUT/lab/report.md"
        if grep -q '^## ' "$OUT/lab/report.md"; then
            grep -E '^## |^- ' "$OUT/lab/report.md" | grep -v '^## Measurements' | head -20
        fi
    fi
    if [ -f "$OUT/app-lab/report.md" ]; then
        echo
        echo "## App lab (Relay Dev.app against the local --no-google hub)"
        echo
        awk '/^\| scenario \| result/{on=1} on&&/^$/{exit} on' "$OUT/app-lab/report.md"
        if grep -q '^## ' "$OUT/app-lab/report.md"; then
            grep -E '^## |^- ' "$OUT/app-lab/report.md" | grep -v '^## Measurements' | head -20
        fi
    fi
    if [ -s "$OUT/crash-check.log" ] && grep -q 'CRASH REPORT' "$OUT/crash-check.log"; then
        echo
        grep 'CRASH REPORT' "$OUT/crash-check.log"
    fi
    echo
    if [ $FAILED -eq 0 ]; then
        echo "GATE PASS → $OUT"
    else
        echo "GATE FAIL → $OUT (logs per step; lab details in lab/report.md)"
    fi
} > "$OUT/summary.md"
echo
cat "$OUT/summary.md"
exit $FAILED
