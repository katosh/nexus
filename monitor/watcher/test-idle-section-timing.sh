#!/usr/bin/env bash
# test-idle-section-timing.sh — the recording sweep's timing record
# (your-org/nexus-code#1953 item 2): one line per sweep in
# $STATE_DIR/idle-section-timing.tsv, a killed sweep summarised by its
# successor as complete=0, and the per-probe wall appended at the probe site.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/b45it.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
export STATE_DIR="$WORK/state" NEXUS_STATE_DIR="$WORK/state"; mkdir -p "$STATE_DIR"
# A stub pane-state.sh under a fixture NEXUS_ROOT: the probe site is real, the probe is not.
export NEXUS_ROOT="$WORK/root"; mkdir -p "$NEXUS_ROOT/monitor"
printf '#!/bin/bash\nsleep 0.3\necho "state=idle active=0 window=$1 name=w$1"\n' > "$NEXUS_ROOT/monitor/pane-state.sh"
chmod +x "$NEXUS_ROOT/monitor/pane-state.sh"
# shellcheck source=_idle_probe.sh
source "$_test_dir/_idle_probe.sh" 2>/dev/null
OUT="$STATE_DIR/idle-section-timing.tsv"
field() { awk -F'\t' -v n="$2" -v r="$1" 'NR == r { print $n }' "$OUT"; }

# --- T1: a completed sweep of three probes --------------------------------------
_idle_timing_begin
for w in 1 2 3; do _idle_pane_state_line "$w" >/dev/null; done
_idle_timing_end
assert_eq "T1 one record per sweep" "$(wc -l < "$OUT" | tr -d ' ')" 1
assert_eq "T1 complete=1" "$(field 1 2)" 1
assert_eq "T1 the three probes were timed AT THE PROBE SITE" "$(field 1 3)" 3
assert_eq "T1 each probe's wall is its own (p50 >= the stub's 0.3 s)" \
    "$(awk -v v="$(field 1 5)" 'BEGIN { print (v >= 0.3 ? "yes" : "no:" v) }')" yes
assert_eq "T1 the sweep wall covers the probes (wall >= sum)" \
    "$(awk -v w="$(field 1 7)" -v s="$(field 1 4)" 'BEGIN { print (w + 0.05 >= s ? "yes" : "no:" w "<" s) }')" yes
assert_eq "T1 load1 is recorded" "$([[ "$(field 1 8)" =~ ^[0-9.]+$ ]] && echo yes)" yes
assert_eq "T1 the per-probe file is gone after the sweep" "$([[ -e "$STATE_DIR/idle-probe-timing.cur" ]] && echo left || echo gone)" gone
assert_eq "T1 outside a sweep the probe site appends nothing" \
    "$(_idle_pane_state_line 9 >/dev/null; [[ -e "$STATE_DIR/idle-probe-timing.cur" ]] && echo appended || echo none)" none

# --- T2: a KILLED sweep is summarised by the next one, as complete=0 -------------
{ ( _idle_timing_begin; _idle_pane_state_line 4 >/dev/null; _idle_pane_state_line 5 >/dev/null; kill -9 $BASHPID ); } 2>/dev/null
_idle_timing_begin
_idle_pane_state_line 6 >/dev/null
_idle_timing_end
assert_eq "T2 two more records (the killed sweep's, then this one's)" "$(wc -l < "$OUT" | tr -d ' ')" 3
assert_eq "T2 the killed sweep reads complete=0" "$(field 2 2)" 0
assert_eq "T2 …with its two probes" "$(field 2 3)" 2
assert_eq "T2 the successor reads complete=1 with its own one probe" "$(field 3 2):$(field 3 3)" "1:1"

# --- T3: an unwritable state dir never fails the probe ---------------------------
NEXUS_IDLE_PROBE_TIMING_FILE="$WORK/no/such/dir/x"
line=$(_idle_pane_state_line 7 2>"$WORK/t3.err"); rc=$?
unset NEXUS_IDLE_PROBE_TIMING_FILE
assert_eq "T3 a failed timing append leaves the probe's answer intact" "$rc:${line%% *}" "0:state=idle"
assert_eq "T3 …and says nothing on stderr (the watcher's log)" "$(wc -c < "$WORK/t3.err" | tr -d ' ')" 0

EXPECTED=14
if (( PASS + FAIL != EXPECTED )); then
    echo "ASSERTION COUNT MISMATCH — $(( PASS + FAIL )) ran, $EXPECTED expected" >&2
    FAIL=$(( FAIL + 1 ))
fi
th_summary_and_exit
