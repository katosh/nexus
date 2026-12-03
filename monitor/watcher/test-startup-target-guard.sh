#!/usr/bin/env bash
# test-startup-target-guard.sh — the watcher probes the orchestrator during its
# own startup sweep (your-org/nexus-code#1931).
#
# WHY THIS EXISTS. `target_window` is registered with the scheduler only AFTER
# the startup sweep, so for the whole sweep nothing probed the orchestrator. On
# 2026-10-23 a cc update restarted the watcher and killed the orchestrator a
# minute later for that watcher to revive; the sweep ran 616 s at load ~90 and
# the orchestrator was down 19 minutes. main.sh now runs a startup target guard
# that feeds the SAME decision tree the scheduler task feeds, from before the
# sweep until the scheduler takes over.
#
# WHAT IS PINNED, and each arm is the bytes main.sh ships (extracted, not
# restated):
#   A  while running, an absent window reaches the decision tree once per tick,
#      and a present window resets the streak without calling it;
#   B  the stop is COOPERATIVE: it waits out an observation in flight (a launch
#      is never cut in half), then no further observation happens;
#   C  a stop that cannot finish within its bound is escalated and logged;
#   D  the guard exits by itself when the watcher it serves dies;
#   E  MONITOR_STARTUP_TARGET_GUARD=0 starts nothing;
#   F  in main.sh the guard starts BEFORE the sweep and stops BEFORE the
#      scheduler's target_window task is registered, each exactly once, and
#      it calls the real decision tree;
#   G  the HAND-OFF, against the REAL monitor/watcher/_respawn_async.sh
#      (your-org/nexus-code#1937 F2): a guard that launched a respawn and
#      exited leaves on-disk in-flight state the scheduler honours — in-flight
#      rc 0, a second launch refused rc 1, the reap rc 0, and ONE spawn;
#   H  a TERM landing between the launch's fork and its pid write (the stop's
#      escalation kill, #1937 F3) is DEFERRED past the write: the pid file
#      names the live child, a second launch is still refused, ONE spawn, and
#      the launcher still dies of the TERM.
#
# Run: bash monitor/watcher/test-startup-target-guard.sh
# Hermetic: A-F stub the probe and the decision tree; G-H source the real
# async respawn module and stub only respawn_agent. No tmux, no real respawn.

set -uo pipefail

# shellcheck source=monitor/watcher/_test_helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"

PASS=0; FAIL=0; SKIP=0

_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MAIN="$_dir/main.sh"
[[ -r "$MAIN" ]] || th_abort "main.sh not readable at $MAIN"

WORK=$(mktemp -d -t nexus-stg-XXXXXX)
trap 'rm -rf "$WORK"' EXIT

# The guard block, verbatim: from its first variable through the stop function.
_guard_src=$(sed -n '/^_STARTUP_TARGET_GUARD_PID=0$/,/^_start_startup_target_guard$/p' "$MAIN" | sed '$d')
[[ -n "$_guard_src" ]] || th_abort "could not extract the startup target guard block from main.sh"

# _drive <case-dir> <script>: run the extracted guard with stubs, in a child
# bash so its background loop and globals cannot touch this suite.
#   $C/rc     the probe's rc (0 present, 2 absent); read on every probe
#   $C/obs    one line per decision-tree call: the streak it was handed
#   $C/slow   if present, the decision-tree call sleeps that many seconds
#   $C/log    everything `log` wrote
_drive() {
    local c="$1" body="$2"
    mkdir -p "$c"
    {
        printf 'set -uo pipefail\n'
        printf 'STATE_DIR=%q; TARGET=orchestrator; C=%q\n' "$c" "$c"
        printf 'log() { printf "%%s\\n" "$*" >> "$C/log"; }\n'
        printf '_close_inherited_locks() { :; }\n'
        printf '_target_window_present() { return "$(cat "$C/rc" 2>/dev/null || echo 2)"; }\n'
        printf '_watcher_handle_target_absent_observation() {\n'
        printf '    missing_target_polls=$(( missing_target_polls + 1 ))\n'
        printf '    [[ -f "$C/slow" ]] && { sleep "$(cat "$C/slow")"; echo done >> "$C/slow-done"; }\n'
        printf '    printf "%%s\\n" "$missing_target_polls" >> "$C/obs"\n'
        printf '}\n'
        printf '%s\n' "$_guard_src"
        printf '%s\n' "$body"
    } > "$c/drive.sh"
    bash "$c/drive.sh"
}
# Line count; 0 for a missing file. NOT `grep -c . f || echo 0`: on an EMPTY
# file grep prints its own 0 and exits 1, so that form prints two zeroes.
_n() { if [[ -f "$1" ]]; then grep -c . "$1" || true; else echo 0; fi; }

echo "=== A: while running, absence reaches the decision tree once per tick ==="
C="$WORK/a"; mkdir -p "$C"; echo 2 > "$C/rc"
_drive "$C" '
MONITOR_STARTUP_TARGET_GUARD_TICK=1 _STARTUP_TARGET_GUARD_TICK=1
_start_startup_target_guard
sleep 3.5
echo "$_STARTUP_TARGET_GUARD_PID" > "$C/pid"
_stop_startup_target_guard
'
a_obs=$(_n "$C/obs")
if (( a_obs >= 3 && a_obs <= 5 )); then
    printf '  PASS: A1 an absent window is observed once per tick (got %s in ~3.5 s at 1 s)\n' "$a_obs"; PASS=$((PASS+1))
else
    printf '  FAIL: A1 observations per tick: got %s in ~3.5 s at 1 s, want 3..5\n' "$a_obs" >&2; FAIL=$((FAIL+1))
fi
assert_eq "A2 …and the streak it hands the tree is consecutive (1,2,3)" \
    "$(head -n 3 "$C/obs" | tr '\n' ',')" "1,2,3,"
assert_contains "A3 …and the start is logged with its pid and cadence" \
    "$(cat "$C/log")" "startup target guard: probing 'orchestrator' every 1s"

C="$WORK/a4"; mkdir -p "$C"; echo 2 > "$C/rc"
_drive "$C" '
_STARTUP_TARGET_GUARD_TICK=1
_start_startup_target_guard
sleep 2.5
echo 0 > "$C/rc"
sleep 2.5
cp "$C/obs" "$C/obs.at-present"
sleep 2.2
_stop_startup_target_guard
'
assert_eq "A4 a PRESENT window calls the tree no more (count frozen while present)" \
    "$(_n "$C/obs")" "$(_n "$C/obs.at-present")"

echo "=== B: the stop is cooperative and final ==="
C="$WORK/b"; mkdir -p "$C"; echo 2 > "$C/rc"; echo 3 > "$C/slow"
_drive "$C" '
_STARTUP_TARGET_GUARD_TICK=1
_start_startup_target_guard
sleep 1
_stop_startup_target_guard
echo "$_STARTUP_TARGET_GUARD_PID" > "$C/pid-after"
cp "$C/obs" "$C/obs.at-stop" 2>/dev/null || : > "$C/obs.at-stop"
sleep 2.5
'
assert_eq "B1 an observation IN FLIGHT at the stop is completed, not cut" \
    "$(_n "$C/slow-done")" "1"
assert_not_contains "B2 …so the stop did not have to kill it" "$(cat "$C/log")" "did not stop within"
assert_eq "B3 after the stop no further observation happens" \
    "$(_n "$C/obs")" "$(_n "$C/obs.at-stop")"
assert_eq "B4 …the pid is cleared" "$(cat "$C/pid-after")" "0"
assert_eq "B5 …and the stop file is removed" \
    "$(find "$C" -maxdepth 1 -name 'startup-target-guard.*.stop' | wc -l | tr -d ' ')" "0"
assert_contains "B6 …and the hand-over is logged" "$(cat "$C/log")" "the scheduler's target_window task owns the probe"

echo "=== C: a stop that cannot finish within its bound is escalated ==="
C="$WORK/c"; mkdir -p "$C"; echo 2 > "$C/rc"; echo 20 > "$C/slow"
_drive "$C" '
_STARTUP_TARGET_GUARD_TICK=1 MONITOR_STARTUP_TARGET_GUARD_STOP_WAIT=1
_start_startup_target_guard
p=$_STARTUP_TARGET_GUARD_PID
sleep 1
_stop_startup_target_guard
kill -0 "$p" 2>/dev/null && echo alive > "$C/after" || echo gone > "$C/after"
'
assert_contains "C1 a guard that overruns the stop bound is killed, and it says so" \
    "$(cat "$C/log")" "did not stop within 1s; killing it"
assert_eq "C2 …and it is gone afterwards" "$(cat "$C/after")" "gone"

echo "=== D: the guard exits when the watcher it serves dies ==="
C="$WORK/d"; mkdir -p "$C"; echo 0 > "$C/rc"
_drive "$C" '
_STARTUP_TARGET_GUARD_TICK=1
sleep 30 & host=$!
_startup_target_guard_loop "$host" & g=$!
sleep 1.5
kill "$host"; wait "$host" 2>/dev/null
for i in 1 2 3 4 5 6; do kill -0 "$g" 2>/dev/null || break; sleep 1; done
kill -0 "$g" 2>/dev/null && { echo alive > "$C/after"; kill "$g"; } || echo gone > "$C/after"
'
assert_eq "D1 a dead watcher's guard exits within a few ticks, unstopped" "$(cat "$C/after")" "gone"

echo "=== E: the off switch ==="
C="$WORK/e"; mkdir -p "$C"; echo 2 > "$C/rc"
_drive "$C" '
MONITOR_STARTUP_TARGET_GUARD=0 _start_startup_target_guard
echo "$_STARTUP_TARGET_GUARD_PID" > "$C/pid"
sleep 1.5
'
assert_eq "E1 MONITOR_STARTUP_TARGET_GUARD=0 starts no guard" "$(cat "$C/pid")" "0"
assert_eq "E2 …and nothing is observed" "$(_n "$C/obs")" "0"

echo "=== F: placement in main.sh ==="
_ln() { grep -n -x -F -- "$1" "$MAIN" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//'; }
start_ln=$(_ln '_start_startup_target_guard')
stop_ln=$(_ln '_stop_startup_target_guard')
sweep_ln=$(_ln 'log "startup-sweep start"')
reg_ln=$(grep -n -E '^_schedule_task target_window ' "$MAIN" | cut -d: -f1)
assert_eq "F1 the guard is started exactly once" "$(wc -w <<<"$start_ln" | tr -d ' ')" "1"
assert_eq "F2 the guard is stopped exactly once" "$(wc -w <<<"$stop_ln" | tr -d ' ')" "1"
if [[ "$start_ln" =~ ^[0-9]+$ && "$sweep_ln" =~ ^[0-9]+$ ]] && (( start_ln < sweep_ln )); then
    printf '  PASS: F3 it starts BEFORE the startup sweep (%s < %s)\n' "$start_ln" "$sweep_ln"; PASS=$((PASS+1))
else
    printf '  FAIL: F3 start (%s) is not before the sweep (%s)\n' "$start_ln" "$sweep_ln" >&2; FAIL=$((FAIL+1))
fi
if [[ "$stop_ln" =~ ^[0-9]+$ && "$reg_ln" =~ ^[0-9]+$ && "$sweep_ln" =~ ^[0-9]+$ ]] \
   && (( sweep_ln < stop_ln && stop_ln < reg_ln )); then
    printf '  PASS: F4 it stops AFTER the sweep and BEFORE target_window is registered (%s < %s < %s)\n' "$sweep_ln" "$stop_ln" "$reg_ln"; PASS=$((PASS+1))
else
    printf '  FAIL: F4 stop (%s) not between the sweep (%s) and the registration (%s)\n' "$stop_ln" "$sweep_ln" "$reg_ln" >&2; FAIL=$((FAIL+1))
fi
assert_contains "F5 the guard feeds the REAL decision tree, not a copy of it" \
    "$_guard_src" "2)   _watcher_handle_target_absent_observation ;;"

ASYNC="$_dir/_respawn_async.sh"
[[ -r "$ASYNC" ]] || th_abort "_respawn_async.sh not readable at $ASYNC"

# _drive_async <case-dir> < script: run the script on STDIN in a child bash with
# the REAL async respawn module sourced and ONLY respawn_agent stubbed. The
# body is a quoted-delimiter HEREDOC, not a string argument: its calls are
# fixture text for the child, and undefined-helper-lint (which strips heredocs)
# otherwise read them as calls THIS file makes to helpers it never sources.
#   $C/spawns   one line per respawn_agent call
#   $C/release  respawn_agent blocks until this exists (bounded: 30 s)
_drive_async() {
    local c="$1" body
    body=$(cat)
    mkdir -p "$c"
    {
        printf 'set -uo pipefail\n'
        printf 'STATE_DIR=%q; C=%q\n' "$c" "$c"
        printf '. %q\n' "$ASYNC"
        printf 'respawn_agent() {\n'
        printf '    echo spawn >> "$C/spawns"\n'
        printf '    local i; for (( i = 0; i < 300; i++ )); do [[ -e "$C/release" ]] && break; sleep 0.1; done\n'
        printf '    return 0\n'
        printf '}\n'
        printf '_await_file() { local i; for (( i = 0; i < 100; i++ )); do [[ -e "$1" ]] && return 0; sleep 0.1; done; return 1; }\n'
        printf '%s\n' "$body"
    } > "$c/drive.sh"
    bash "$c/drive.sh"
}

echo "=== G: the guard-to-scheduler hand-off, against the real scheduler module (#1937 F2) ==="
C="$WORK/g"
_drive_async "$C" <<'DRIVE'
# The guard: a backgrounded subshell that launches the respawn and exits.
( _respawn_async_launch orchestrator; echo "$?" > "$C/guard-launch-rc" ) &
wait "$!"
_await_file "$C/spawns"
_respawn_async_in_flight; echo "$?" > "$C/inflight-rc"
_respawn_async_launch orchestrator; echo "$?" > "$C/second-rc"
: > "$C/release"
_await_file "$STATE_DIR/respawn-bg/rc"
out=$(_respawn_async_reap); echo "$?" > "$C/reap-rc"; printf "%s\n" "$out" > "$C/reap-out"
DRIVE
assert_eq "G1 the guard launched (rc 0) and exited" "$(cat "$C/guard-launch-rc" 2>/dev/null)" "0"
assert_eq "G2 the scheduler sees the guard's respawn in flight (rc 0)" "$(cat "$C/inflight-rc" 2>/dev/null)" "0"
assert_eq "G3 …and its own launch is refused (rc 1)" "$(cat "$C/second-rc" 2>/dev/null)" "1"
assert_eq "G4 the scheduler reaps the guard's respawn (rc 0)" "$(cat "$C/reap-rc" 2>/dev/null)" "0"
assert_eq "G5 …harvesting the child's exit code 0" "$(cat "$C/reap-out" 2>/dev/null)" "0"
assert_eq "G6 EXACTLY ONE spawn" "$(_n "$C/spawns")" "1"

echo "=== H: a TERM between the launch's fork and its pid write is deferred, not lost (#1937 F3) ==="
C="$WORK/h"
_drive_async "$C" <<'DRIVE'
# The seam fires between `) &` and the pid write: the instant the old code
# lost the pid file when the stop escalated to a kill.
_respawn_async_post_fork_hook() { echo "$1" > "$C/child-pid"; kill -TERM "$BASHPID"; }
( _respawn_async_launch orchestrator; echo returned > "$C/launcher-returned" ) &
wait "$!" 2>/dev/null; echo "$?" > "$C/launcher-wait-rc"
unset -f _respawn_async_post_fork_hook
_await_file "$C/spawns"
cp "$STATE_DIR/respawn-bg/pid" "$C/pid-at-check" 2>/dev/null || :
_respawn_async_in_flight; echo "$?" > "$C/inflight-rc"
_respawn_async_launch orchestrator; echo "$?" > "$C/second-rc"
: > "$C/release"
_await_file "$STATE_DIR/respawn-bg/rc"
sleep 0.5
_respawn_async_reap >/dev/null
DRIVE
assert_eq "H1 the pid file names the live respawn child" \
    "$(cat "$C/pid-at-check" 2>/dev/null || echo MISSING)" "$(cat "$C/child-pid" 2>/dev/null)"
assert_eq "H2 …so the respawn is seen in flight (rc 0)" "$(cat "$C/inflight-rc" 2>/dev/null)" "0"
assert_eq "H3 …and a second launch is refused (rc 1)" "$(cat "$C/second-rc" 2>/dev/null)" "1"
assert_eq "H4 EXACTLY ONE spawn" "$(_n "$C/spawns")" "1"
assert_eq "H5 the launcher still died of the TERM (wait rc 143), deferred, not swallowed" \
    "$(cat "$C/launcher-wait-rc" 2>/dev/null)" "143"
assert_eq "H6 …and never ran past the launch" "$([[ -e "$C/launcher-returned" ]] && echo returned || echo dead)" "dead"

C="$WORK/h7"
_drive_async "$C" <<'DRIVE'
trap "echo handled > \"\$C/handled\"" TERM
trap -p TERM INT HUP > "$C/traps-before"
_respawn_async_launch orchestrator
trap -p TERM INT HUP > "$C/traps-after"
: > "$C/release"
_await_file "$STATE_DIR/respawn-bg/rc"
_respawn_async_reap >/dev/null
DRIVE
assert_eq "H7 an undisturbed launch restores the caller's own traps exactly" \
    "$(cat "$C/traps-after" 2>/dev/null)" "$(cat "$C/traps-before" 2>/dev/null)"

# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
EXPECTED=33
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi

th_summary_and_exit
