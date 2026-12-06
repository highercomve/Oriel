#!/usr/bin/env bash
# End-to-end check (Linux) of `oriel.tray.hostAvailable`, `oriel.tray.HostWatch`
# and `Window.setHideOnClose`, on a private D-Bus session and a private X
# display (scripts/headless.sh): nothing touches the real desktop.
#
#   (cd examples/smoke && zig build)
#   scripts/test-tray-host.sh [examples/smoke/zig-out/bin/oriel-smoke]
#
# A fake StatusNotifierWatcher (scripts/fake-sni-watcher.py, needs PyGObject)
# comes and goes on the private bus while the smoke app runs
# `--probe-tray-host`. Expected: no watcher, a watcher without a host and a
# watcher without the property are all "no host"; a host registering and
# leaving, and the watcher disappearing, each call the callback once.
# `--probe-hide-on-close` checks that the main window hides on close after
# `setHideOnClose(true)`, keeps the app running, and that the next close,
# after `setHideOnClose(false)`, ends it.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
smoke=${1:-$here/../examples/smoke/zig-out/bin/oriel-smoke}

if [ -z "${ORIEL_TEST_TRAY_INNER:-}" ]; then
    [ -x "$smoke" ] || { echo "no $smoke: build the smoke app first (cd examples/smoke && zig build)" >&2; exit 2; }
    exec env ORIEL_TEST_TRAY_INNER=1 "$here/headless.sh" "$0" "$smoke"
fi

work=$(mktemp -d)
watcher_pid=""
app_pid=""
cleanup() {
    [ -n "$app_pid" ] && kill "$app_pid" 2>/dev/null || true
    [ -n "$watcher_pid" ] && kill "$watcher_pid" 2>/dev/null || true
    exec 3>&- 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
pass() { echo "ok:   $*"; }

# wait_for FILE REGEX SECONDS
wait_for() {
    local file=$1 pattern=$2 limit=$(($3 * 20))
    while [ "$limit" -gt 0 ]; do
        grep -qE "$pattern" "$file" 2>/dev/null && return 0
        sleep 0.05
        limit=$((limit - 1))
    done
    return 1
}

mkfifo "$work/ctl"
exec 3<>"$work/ctl" # read-write: opening a fifo this way doesn't block

start_watcher() { # --host | --no-host | --no-property
    : >"$work/watcher.out"
    python3 "$here/fake-sni-watcher.py" "$1" <&3 >"$work/watcher.out" 2>"$work/watcher.err" &
    watcher_pid=$!
    wait_for "$work/watcher.out" '^READY$' 10 || { cat "$work/watcher.err" >&2; fail "the fake watcher didn't start ($1)"; return 1; }
}

stop_watcher() {
    [ -n "$watcher_pid" ] || return 0
    echo quit >&3
    wait "$watcher_pid" 2>/dev/null || true
    watcher_pid=""
}

# probe MS: the smoke app's tray host probe, output in $work/app.out
probe() {
    "$smoke" "--probe-tray-host=$1" >"$work/app.out" 2>&1 || fail "the smoke app exited with $?"
}

expect_initial() { # DESCRIPTION EXPECTED(true|false)
    if grep -qF "tray-host: host=$2 (watch $2)" "$work/app.out" && ! grep -q "changed" "$work/app.out"; then
        pass "$1: host=$2"
    else
        fail "$1: wanted host=$2 and no change"
        sed 's/^/      /' "$work/app.out" >&2
    fi
}

# 1. No watcher on the bus (GNOME without the extension).
probe 1200
expect_initial "no watcher" false

# 2. A watcher but no host registered.
start_watcher --no-host
probe 1200
expect_initial "watcher without a host" false
stop_watcher

# 3. A watcher with a host (KDE, GNOME with the AppIndicator extension).
start_watcher --host
probe 1200
expect_initial "watcher with a host" true
stop_watcher

# 4. A watcher that doesn't have the property: treated as no host.
start_watcher --no-property
probe 1200
expect_initial "watcher without IsStatusNotifierHostRegistered" false
stop_watcher

# 5. Changes while the app runs: watcher appears, host registers and leaves,
# registers again, the watcher goes away.
: >"$work/app.out"
"$smoke" --probe-tray-host=14000 >"$work/app.out" 2>&1 &
app_pid=$!
wait_for "$work/app.out" 'tray-host: host=false' 15 || fail "the app didn't report its first answer"
start_watcher --no-host
sleep 1
grep -q changed "$work/app.out" && fail "a watcher without a host changed the answer"
echo register >&3
wait_for "$work/app.out" 'changed host=true' 5 || fail "a host registering was not reported"
echo unregister >&3
wait_for "$work/app.out" 'changed host=false' 5 || fail "a host leaving was not reported"
echo register >&3
sleep 0.5
echo quit >&3
wait "$watcher_pid" 2>/dev/null || true
watcher_pid=""
sleep 1
wait "$app_pid" 2>/dev/null || true
app_pid=""
got=$(grep -o 'changed host=[a-z]*' "$work/app.out" | sed 's/changed host=//' | paste -sd' ')
if [ "$got" = "true false true false" ]; then
    pass "changes: register, unregister, register, watcher exit -> $got"
else
    fail "wanted the changes 'true false true false', got '$got'"
    sed 's/^/      /' "$work/app.out" >&2
fi

# 6. The main window hides on close once `setHideOnClose(true)`, and the app
# keeps running until `setHideOnClose(false)` and a second close.
if timeout 30 "$smoke" --probe-hide-on-close >"$work/hide.out" 2>&1; then
    if grep -q 'hide-on-close: default false' "$work/hide.out" &&
        grep -q 'hide-on-close: hidden, app still running' "$work/hide.out" &&
        grep -q 'hide-on-close: closed for good' "$work/hide.out"; then
        pass "setHideOnClose: hides, keeps the app running, then closes for good"
    else
        fail "setHideOnClose: unexpected output"
        sed 's/^/      /' "$work/hide.out" >&2
    fi
else
    fail "setHideOnClose: the app ended early or failed (exit $?)"
    sed 's/^/      /' "$work/hide.out" >&2
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed" >&2
    exit 1
fi
echo "all tray host checks passed"
