#!/usr/bin/env bash
# test-fs-blip.sh — short read-only BLIPS vs OUTAGES in the watcher's fs-guard,
# the RESUME broadcast that survives a restart, and the supervisor's cycle
# verdict after a degraded period (your-org/nexus-code#1905, #1906, #1907).
#
# Read-only is planted the way test-fs-guard.sh plants it: a 0555 state dir
# (the probe is errno-agnostic, so a refused create is what it sees), healed by
# a background chmod. Escalation is replaced by a counting stub; delivery by a
# recording paste stub. No real pane, page, issue or tree is touched.
#
# Properties:
#   B1 a failure that clears inside the blip window: NOT degraded, no
#      escalation, no STOP, one fs-readonly-blip row, one log line
#   B2 a failure that outlasts the window: degraded, escalated once, and the
#      ONSET row is buffered OFF-TREE at once (the tree is read-only)
#   B3 MONITOR_FLAP_COUNT blips inside the window: ONE note, one flapping row;
#      the next blip in the same window sends no second note
#   B4 the remount sentinel: a replaced NEXUS_ROOT (real kernel: the directory
#      renamed away and re-created) is detected, recorded, the fd re-opened,
#      and the service-health task fired; an unchanged root is silent
#   B5 the writers' retry ledger: only NEW rows for THIS nexus are reported
#   B6 a STOP a previous watcher sent is followed by RESUME from a fresh one;
#      an unfinished RESUME queue is taken over, not dropped
#   B7 a RESUME drains with its own (larger) budget
#   B8 the heal re-anchors the cycle and progress markers BEFORE the RESUME
#   B9 the paste path looks the session id up in the REAL state dir
#   W1 _watcher_wedged: a predecessor's stale cycle record does not make a
#      young successor WEDGED; the same record written by the live pid does;
#      a successor that outlives the cutoff without a cycle is WEDGED
#
# Run: bash monitor/watcher/test-fs-blip.sh

set -uo pipefail
if [[ -z "${_FS_BLIP_TEST_REEXEC:-}" ]]; then
    export _FS_BLIP_TEST_REEXEC=1
    exec env -u NEXUS_ROOT -u NEXUS_LOCALS -u NEXUS_STATE_DIR bash "${BASH_SOURCE[0]}" "$@"
fi
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# ---- POPULATION DECLARATION (your-org/nexus-code#1078) ----
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' \
        "$_dir/_fs_guard.sh" \
        "$_dir/_lib.sh" \
        "$_dir/main.sh"
}
gp_handle "$@"
. "$_dir/_test_helpers.sh"
[[ "$(id -u)" == 0 ]] && th_skip "root ignores 0555; read-only cannot be planted"

W=$(mktemp -d "${TMPDIR:-/tmp}/fsblip.XXXXXX")
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
export NEXUS_DEGRADED_RUNDIR="$W/rundir"
export NEXUS_FS_INCIDENT_PENDING_DIR="$W/pending"
export NEXUS_RO_RETRY_LOG="$W/ro-retries.tsv"
export NEXUS_FS_OUTAGE_MARKER="$W/outage.roots"
export NEXUS_FS_DEGRADED_ALIVE_DIR="$W/alive"
export MONITOR_ROFS_GITHUB_ESCALATION_ENABLED=false NEXUS_NOTIFY_QUIET=1
export MONITOR_FS_BLIP_POLL_SECONDS=0.2

source "$_dir/_lib.sh"
source "$_dir/_fs_guard.sh"

LOG="$W/log"; : > "$LOG"
log() { printf '%s\n' "$*" >> "$LOG"; }
ESC=0; _fs_escalate_once() { (( FS_ESCALATED )) && return 0; FS_ESCALATED=1; ESC=$(( ESC + 1 )); FS_CHANNELS=stub; }
PASTES="$W/pastes"; : > "$PASTES"
rec_paste() {   # paste stub: target body mode — records target + sid dir, succeeds
    printf '%s\t%s\t%s\n' "$1" "${PASTE_SID_STATE_DIR:-<unset>}" "$(head -c 600 "$2" | tr '\n' ' ')" >> "$PASTES"
    [[ -n "${PASTE_SLEEP:-}" ]] && sleep "$PASTE_SLEEP"
    return 0
}
export FS_NOTE_PASTE_FN=rec_paste
WORKERS="w1 w2 w3"
list_workers() { local w; for w in $WORKERS; do printf '%s\tx\ty\n' "$w"; done; }
export FS_WORKER_LIST_FN=list_workers
FIRED="$W/fired"; : > "$FIRED"
_schedule_fire_now() { echo "$1" >> "$FIRED"; }

ROOT="$W/nexus"; STATE_DIR="$ROOT/monitor/.state"; NEXUS_ROOT="$ROOT"; TARGET=orchestrator
mkdir -p "$STATE_DIR"
fresh() {   # reset all in-memory guard state, as a fresh watcher would have
    FS_DEGRADED=0; FS_ONSET=0; FS_LAST_OK=0; FS_ESCALATED=0; FS_CHANNELS=''; FS_DEGRADED_CYCLES=0
    FS_NOTE_NEXT=0; FS_NOTE_GAP=0; FS_NOTE_COUNT=0
    FS_BC_QUEUE=''; FS_BC_KIND=''; FS_BC_TEXT=''; FS_BC_N=0; FS_BC_OK=0; FS_BC_STOPPED=0
    FS_BLIP_TIMES=''; FS_FLAP_NOTED=0; FS_RETRY_CURSOR=''; FS_BC_RESTORED=0; FS_BC_INHERITED_STOP=0; FS_BC_RESUME_OWED=0
    [[ -n "$FS_SENTINEL_FD" ]] && { exec {FS_SENTINEL_FD}<&-; } 2>/dev/null; FS_SENTINEL_FD=''; FS_SENTINEL_BASE=''
    ESC=0; : > "$LOG"; : > "$PASTES"; : > "$FIRED"
}
ro()    { chmod 0555 "$STATE_DIR"; }
rw()    { chmod 0755 "$STATE_DIR"; }
heal_after() { ( sleep "$1"; chmod 0755 "$STATE_DIR" ) </dev/null >/dev/null 2>&1 & HEALER=$!; }
inc() { cat "$STATE_DIR/fs-incidents.jsonl" "$NEXUS_FS_INCIDENT_PENDING_DIR/fs-incidents.jsonl" 2>/dev/null; }

echo "== B1 a blip that clears inside the window"
fresh; rm -f "$STATE_DIR/fs-incidents.jsonl"
ro; heal_after 1
MONITOR_FS_BLIP_SECONDS=10 _fs_guard_tick; rc=$?; wait "$HEALER" 2>/dev/null
assert_rc "B1 the tick reports writable (rc 0)" "$rc" 0
assert_eq "B1 not degraded" "$FS_DEGRADED" 0
assert_eq "B1 no escalation (no page, no issue)" "$ESC" 0
assert_eq "B1 no STOP pasted anywhere" "$(grep -c . "$PASTES")" 0
assert_contains "B1 one blip row" "$(inc)" '"event":"fs-readonly-blip"'
assert_contains "B1 one quiet log line" "$(cat "$LOG")" "read-only BLIP (probe)"

echo "== B2 a failure that outlasts the window is an outage"
fresh; rm -rf "$NEXUS_FS_INCIDENT_PENDING_DIR"
rm -f "$STATE_DIR/fs-incidents.jsonl"   # a 0555 dir still lets an EXISTING file be appended
ro
MONITOR_FS_BLIP_SECONDS=1 _fs_guard_tick; rc=$?
assert_rc "B2 the tick reports degraded (rc 1)" "$rc" 1
assert_eq "B2 degraded" "$FS_DEGRADED" 1
assert_eq "B2 escalated once" "$ESC" 1
assert_contains "B2 the onset row is buffered OFF-TREE at once" \
    "$(cat "$NEXUS_FS_INCIDENT_PENDING_DIR/fs-incidents.jsonl" 2>/dev/null)" '"event":"fs-readonly-onset"'
assert_eq "B2 the outage is DECLARED off-tree for the retry helper (skeptic F3)" "$(cat "$NEXUS_FS_OUTAGE_MARKER" 2>/dev/null)" "$ROOT"
MONITOR_FS_BLIP_SECONDS=1 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick
assert_eq "B2 the second failed poll broadcasts STOP to every worker" "$(grep -c 'READ-ONLY' "$PASTES")" 3
rw
_fs_guard_tick; rc=$?
assert_rc "B2 heal: rc 0" "$rc" 0
assert_eq "B2 RESUME to every worker" "$(grep -c 'RESUME:' "$PASTES")" 3
assert_eq "B2 the heal CLEARS the outage marker" "$(cat "$NEXUS_FS_OUTAGE_MARKER" 2>/dev/null)" ""
assert_contains "B2 the buffered onset reached the tree" "$(cat "$STATE_DIR/fs-incidents.jsonl")" '"event":"fs-readonly-onset"'

echo "== B3 flapping is reported once per window, never as a STOP"
fresh
for i in 1 2 3 4; do
    ro; heal_after 0.5
    MONITOR_FS_BLIP_SECONDS=10 MONITOR_FS_BLIP_FLAP_COUNT=3 MONITOR_FS_BLIP_FLAP_WINDOW_SECONDS=600 _fs_guard_tick
    wait "$HEALER" 2>/dev/null
done
assert_eq "B3 never degraded" "$FS_DEGRADED" 0
assert_eq "B3 exactly ONE flap note, to the orchestrator" "$(grep -c '^orchestrator.*went read-only 3 times' "$PASTES")" 1
assert_eq "B3 no STOP" "$(grep -c 'READ-ONLY' "$PASTES")" 0
assert_contains "B3 a flapping row" "$(inc)" '"event":"fs-readonly-flapping"'

echo "== B4 the remount sentinel"
fresh
_err_before=$(readlink "/proc/$BASHPID/fd/2")
_fs_guard_tick >/dev/null    # opens the sentinel
assert_eq "B4 the sentinel is open on NEXUS_ROOT" "$FS_SENTINEL_BASE" "$ROOT"
_fs_guard_tick
assert_eq "B4 unchanged root: nothing recorded" "$(grep -c 'REPLACED' "$LOG")" 0
# REAL kernel: the directory the fd holds is moved away and re-created, so the
# fd no longer reads as NEXUS_ROOT (a detached mount reads as `/` or `/work/x`).
mv "$ROOT" "$W/nexus.old"; mkdir -p "$ROOT"; cp -a "$W/nexus.old/monitor" "$ROOT/"
_fs_guard_tick
assert_contains "B4 a replaced root is detected" "$(cat "$LOG")" "project mount was REPLACED"
assert_contains "B4 …recorded as a remount" "$(inc)" '"event":"fs-remount"'
assert_eq "B4 …bracketed by the last tick that found the tree writable (#1923)" "$(inc | grep -cE '"last_ok":[1-9][0-9]{9}')" 1
assert_eq "B4 …the service-health task is fired at once" "$(cat "$FIRED")" "service_health"
assert_eq "B4 …and the sentinel re-opened on the live root" "$(readlink "/proc/$BASHPID/fd/$FS_SENTINEL_FD")" "$ROOT"
: > "$LOG"; _fs_guard_tick
assert_eq "B4 the next tick is quiet again" "$(grep -c 'REPLACED' "$LOG")" 0
rm -rf "$W/nexus.old"
# `exec {fd}<x 2>/dev/null` with no command makes the 2>/dev/null PERMANENT:
# the watcher's log is its stderr, so that form would silence it for good.
assert_eq "B4 opening/closing the sentinel leaves the shell's stderr where it was" \
    "$(readlink "/proc/$BASHPID/fd/2")" "$_err_before"
MONITOR_FS_REMOUNT_SENTINEL=0 _fs_remount_check 1; assert_rc "B4 the knob off: never fires" "$?" 1
# B4t the heartbeat ticker's own sentinel (your-org/nexus-code#1917): it beats
# every tick OUTSIDE the slow main loop, so it records the replacement the tick
# it happens, with the previous tick as `last_ok`, told apart by `context`.
: > "$STATE_DIR/fs-incidents.jsonl"
sleep 30 & _b4t_watch=$!
( _watcher_heartbeat_ticker_loop "$STATE_DIR/b4t-hb" "$_b4t_watch" 1 orchestrator ) & _b4t_tick=$!
for _ in $(seq 1 50); do [[ -s "$STATE_DIR/b4t-hb" ]] && break; sleep 0.1; done
mv "$ROOT" "$W/nexus.old"; mkdir -p "$ROOT"; cp -a "$W/nexus.old/monitor" "$ROOT/"
for _ in $(seq 1 60); do grep -qF 'heartbeat ticker' "$ROOT/monitor/.state/fs-incidents.jsonl" 2>/dev/null && break; sleep 0.1; done
kill "$_b4t_watch" 2>/dev/null; wait "$_b4t_watch" 2>/dev/null; wait "$_b4t_tick" 2>/dev/null
assert_contains "B4t the ticker records the replacement on its own cadence" "$(cat "$ROOT/monitor/.state/fs-incidents.jsonl" 2>/dev/null)" '"context":"watcher heartbeat ticker"'
assert_eq "B4t …bracketed by its previous tick" "$(grep -F 'heartbeat ticker' "$ROOT/monitor/.state/fs-incidents.jsonl" 2>/dev/null | grep -cE '"last_ok":[1-9][0-9]{9}')" 1
rm -rf "$W/nexus.old"; rm -f "$ROOT/monitor/.state/b4t-hb"

echo "== B5 the writers' retry ledger"
fresh; : > "$NEXUS_RO_RETRY_LOG"
printf '1\thealed\t2\t900\told\t%s\n' "$STATE_DIR" >> "$NEXUS_RO_RETRY_LOG"
_fs_guard_tick                      # first tick: cursor at the end, history not re-reported
assert_eq "B5 history is not re-reported" "$(grep -c 'rode out' "$LOG")" 0
printf '2\thealed\t3\t1200\tng-send-stamp\t%s\n' "$STATE_DIR" >> "$NEXUS_RO_RETRY_LOG"
printf '3\texhausted\t6\t8000\taction-log\t%s\n' "$STATE_DIR" >> "$NEXUS_RO_RETRY_LOG"
printf '4\thealed\t2\t500\tforeign\t/some/other/nexus/monitor/.state\n' >> "$NEXUS_RO_RETRY_LOG"
_fs_guard_tick
assert_contains "B5 new rows for THIS nexus are counted" "$(cat "$LOG")" "1 state write(s) rode out a read-only blip, 1 gave up"
assert_not_contains "B5 a foreign nexus's row is not" "$(cat "$LOG")" "foreign"
assert_contains "B5 an incident row" "$(inc)" '"event":"fs-write-retries"'

echo "== B6 the broadcast survives a watcher restart"
fresh
ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=1 _fs_guard_tick >/dev/null
assert_eq "B6 precondition: STOP went out" "$(grep -c 'READ-ONLY' "$PASTES")" 3
assert_contains "B6 the owed state is recorded" "$(cat "$NEXUS_DEGRADED_RUNDIR"/*.broadcast)" "stopped=1"
rw
fresh                                # a NEW watcher: memory gone, the record not
_fs_guard_tick; rc=$?
assert_rc "B6 the new watcher's tick: writable" "$rc" 0
assert_eq "B6 it sends the RESUME the old one owed" "$(grep -c 'RESUME:' "$PASTES")" 3
assert_contains "B6 …saying the outage outlived a restart" "$(cat "$PASTES")" "outlived a watcher"
assert_eq "B6 and the record is gone once nothing is owed" "$(ls "$NEXUS_DEGRADED_RUNDIR"/*.broadcast 2>/dev/null | wc -l)" 0
# An unfinished RESUME queue is taken over.
fresh
FS_BC_STOPPED=1; _fs_bc_save
MONITOR_FS_RESUME_BUDGET_SECONDS=0 _fs_broadcast_workers resume 42   # budget 0: one pane per drain
assert_eq "B6 precondition: one RESUME pane went out" "$(grep -c 'RESUME:' "$PASTES")" 1
fresh
_fs_guard_tick
assert_eq "B6 the new watcher finishes the queue (the 2 left), no duplicates" "$(grep -c 'RESUME:' "$PASTES")" 2
assert_contains "B6 …with the ORIGINAL text" "$(cat "$PASTES")" "after 42s"

echo "== B6s the STOP twin: a restart mid-STOP-drain still reaches every pane once (skeptic S1 on #1913)"
fresh; WORKERS="w1 w2 w3 w4"
ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=1 MONITOR_FS_BROADCAST_BUDGET_SECONDS=0 _fs_guard_tick >/dev/null
assert_eq "B6s precondition: one STOP pane went out before the restart" "$(grep -c 'READ-ONLY' "$PASTES")" 1
first=$(cut -f1 "$PASTES")
fresh; WORKERS="w1 w2 w3 w4"          # a NEW watcher; the tree is still read-only
for i in 1 2 3 4; do MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=1 MONITOR_FS_BROADCAST_BUDGET_SECONDS=0 _fs_guard_tick >/dev/null; done
assert_eq "B6s the new watcher sends STOP to exactly the 3 panes still owed" "$(grep -c 'READ-ONLY' "$PASTES")" 3
assert_eq "B6s …never to the pane the old watcher already told" "$(grep -c "^${first}"$'\t' "$PASTES")" 0
assert_contains "B6s …and says it took the queue over" "$(cat "$LOG")" "taking over a STOP broadcast"
rw; _fs_guard_tick >/dev/null
assert_eq "B6s at the heal, RESUME to all 4" "$(grep -c 'RESUME:' "$PASTES")" 4
WORKERS="w1 w2 w3"

echo "== B6r a restored RESUME is dropped, not pasted, when the tree is read-only again (skeptic S3 on #1913)"
fresh
FS_BC_STOPPED=0; FS_BC_KIND=resume; FS_BC_TEXT="[nexus watcher] RESUME: x"; FS_BC_QUEUE=$'w1\nw2\nw3\n'; _fs_bc_save
fresh; ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
assert_eq "B6r no RESUME is pasted onto a read-only tree" "$(grep -c 'RESUME:' "$PASTES")" 0
assert_contains "B6r …the queue is dropped, said out loud" "$(cat "$LOG")" "RESUME still queued"
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
assert_eq "B6r …and the STOP follows to every worker" "$(grep -c 'READ-ONLY' "$PASTES")" 3
rw; _fs_guard_tick >/dev/null

# B6r2/B6r3 (skeptic B1 on #1914): the new outage HEALS BEFORE its own onset
# STOP (onset needs 2 failed polls; here only 1). The dropped panes are still
# STOPPED from the outage before, so a RESUME is OWED at the heal: in-process,
# and across a restart while the tree is read-only.
fresh
FS_BC_STOPPED=0; FS_BC_KIND=resume; FS_BC_TEXT="[nexus watcher] RESUME: x"; FS_BC_QUEUE=$'w2\nw3\n'; _fs_bc_save
fresh; ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
rw; _fs_guard_tick >/dev/null; _fs_guard_tick >/dev/null
assert_eq "B6r2 an outage that heals before its onset STOP still owes the dropped panes RESUME" "$(grep -c 'RESUME:' "$PASTES")" 3
assert_contains "B6r2 …w2 is resumed" "$(grep 'RESUME:' "$PASTES" | cut -f1 | tr '\n' ' ')" "w2"
assert_not_contains "B6r2 …and the heal does not say none is owed" "$(cat "$LOG")" "no RESUME is owed"
fresh
FS_BC_STOPPED=0; FS_BC_KIND=resume; FS_BC_TEXT="[nexus watcher] RESUME: x"; FS_BC_QUEUE=$'w2\nw3\n'; _fs_bc_save
fresh; ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
fresh                                   # a restart while still read-only
rw; _fs_guard_tick >/dev/null
assert_eq "B6r3 …the owed RESUME survives a restart (persisted)" "$(grep -c 'RESUME:' "$PASTES")" 3

# B6r4 (your-org/nexus-code#1917; the trade-off #1914 accepted): a RESTART inside the window
# between the drop and the onset STOP. The new outage still owes ITS OWN STOP
# (to every worker), and the dropped panes' RESUME stays owed independently.
fresh
FS_BC_STOPPED=0; FS_BC_KIND=resume; FS_BC_TEXT="[nexus watcher] RESUME: x"; FS_BC_QUEUE=$'w2\nw3\n'; _fs_bc_save
fresh; ro
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
assert_contains "B6r4 the drop persists resume_owed, not stopped" "$(cat "$NEXUS_DEGRADED_RUNDIR"/*.broadcast)" "resume_owed=1"
assert_contains "B6r4 …and stopped=0 (no STOP has gone out for this outage)" "$(cat "$NEXUS_DEGRADED_RUNDIR"/*.broadcast)" "stopped=0"
fresh                                   # a restart inside the ~15 s window, still read-only
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
assert_eq "B6r4 one poll after the restart: no STOP yet (hysteresis restarts)" "$(grep -c 'READ-ONLY' "$PASTES")" 0
MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=2 _fs_guard_tick >/dev/null
assert_eq "B6r4 the restarted watcher still sends THIS outage's STOP to every worker" "$(grep -c 'READ-ONLY' "$PASTES")" 3
rw; _fs_guard_tick >/dev/null
assert_eq "B6r4 at the heal, RESUME to every worker exactly once" "$(grep -c 'RESUME:' "$PASTES")" 3
assert_eq "B6r4 and the record is gone once nothing is owed" "$(ls "$NEXUS_DEGRADED_RUNDIR"/*.broadcast 2>/dev/null | wc -l)" 0

echo "== B12 the degraded-alive stamp (skeptic S2 on #1913)"
fresh; ro
MONITOR_FS_BLIP_SECONDS=0 _fs_guard_tick >/dev/null
assert_eq "B12 a degraded tick stamps the off-tree file" "$(ls "$NEXUS_FS_DEGRADED_ALIVE_DIR"/*.degraded-alive 2>/dev/null | wc -l)" 1
rw; _fs_guard_tick >/dev/null
assert_eq "B12 the heal removes it" "$(ls "$NEXUS_FS_DEGRADED_ALIVE_DIR"/*.degraded-alive 2>/dev/null | wc -l)" 0

echo "== B7 a RESUME drains with its own budget"
fresh
FS_BC_STOPPED=1
PASTE_SLEEP=1 MONITOR_FS_BROADCAST_BUDGET_SECONDS=1 MONITOR_FS_RESUME_BUDGET_SECONDS=30 \
    _fs_broadcast_workers resume 5
assert_eq "B7 all 3 panes in one drain (the STOP budget alone would carry 2)" "$(grep -c 'RESUME:' "$PASTES")" 3

echo "== B8 the heal re-anchors the liveness markers before the RESUME"
fresh
ORDER="$W/order"; : > "$ORDER"
_cycle_reset()   { echo cycle_reset >> "$ORDER"; }
_progress_bump() { echo "progress:$1" >> "$ORDER"; }
_b8_paste() { echo paste >> "$ORDER"; return 0; }
ro
FS_NOTE_PASTE_FN=_b8_paste MONITOR_FS_BLIP_SECONDS=0 MONITOR_FS_BROADCAST_ONSET_CYCLES=1 _fs_guard_tick >/dev/null
: > "$ORDER"; rw
FS_NOTE_PASTE_FN=_b8_paste _fs_guard_tick
assert_eq "B8 cycle reset, then progress, then the RESUME pastes" "$(head -3 "$ORDER" | tr '\n' ' ')" "cycle_reset progress:fs-heal paste "
unset -f _cycle_reset _progress_bump

echo "== B9 the paste path reads the session id from the REAL state dir"
fresh
_fs_note_deliver "hello" w1 >/dev/null
assert_eq "B9 PASTE_SID_STATE_DIR is the real state dir" "$(cut -f2 "$PASTES")" "$STATE_DIR"
assert_eq "B9 main.sh's lookup honours it" \
    "$(grep -cF 'se_session_id_for_window "$target" "${PASTE_SID_STATE_DIR:-${STATE_DIR:-}}"' "$_dir/main.sh")" 1

echo "== W1 the supervisor's cycle verdict"
SD="$W/wsd"; mkdir -p "$SD"
mk() {   # <hb-pid> <cycle-pid> <cycle-age-seconds>
    printf 'pid=%s\nts=%s\n' "$1" "$(date -Is)" > "$SD/watcher-heartbeat"
    printf 'pid=%s\nepoch=%s\nperiod_s=0\nema_s=0\n' "$2" "$(( $(date +%s) - $3 ))" > "$SD/watcher-cycle"
    touch -d "@$(( $(date +%s) - $3 ))" "$SD/watcher-cycle"
    : > "$SD/watcher-progress"            # fresh progress: only the cycle branch can fire
}
age30()   { printf 30; }
age9000() { printf 9000; }
mk 4242 1111 7200
WATCHER_PROCESS_AGE_FN=age30 _watcher_wedged "$SD" 60; rc=$?
assert_rc "W1 a predecessor's 2 h cycle record, a 30 s old successor: NOT wedged" "$rc" 1
mk 4242 4242 7200
WATCHER_PROCESS_AGE_FN=age30 _watcher_wedged "$SD" 60; rc=$?
assert_rc "W1 the live pid's own 2 h old cycle: WEDGED" "$rc" 0
mk 4242 1111 7200
WATCHER_PROCESS_AGE_FN=age9000 _watcher_wedged "$SD" 60; rc=$?
assert_rc "W1 a successor alive past the cutoff with no cycle of its own: WEDGED" "$rc" 0

# W2 (skeptic S2 on #1913): a FRESH degraded-alive stamp keeps the cycle
# branch from judging a degraded watcher; a STALE one does not mask a wedge.
af="$NEXUS_FS_DEGRADED_ALIVE_DIR/$(printf '%s' "$SD" | tr -c 'A-Za-z0-9._-' '_').degraded-alive"
mkdir -p "$NEXUS_FS_DEGRADED_ALIVE_DIR"
mk 4242 4242 7200; date +%s > "$af"
WATCHER_PROCESS_AGE_FN=age30 _watcher_wedged "$SD" 60; rc=$?
assert_rc "W2 the live pid's 2 h old cycle, but a FRESH degraded stamp: NOT wedged" "$rc" 1
touch -d "@$(( $(date +%s) - 600 ))" "$af"
WATCHER_PROCESS_AGE_FN=age30 _watcher_wedged "$SD" 60; rc=$?
assert_rc "W2 the same with a STALE stamp (600 s): WEDGED" "$rc" 0
rm -f "$af"

# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
EXPECTED=74
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi


th_summary_and_exit
