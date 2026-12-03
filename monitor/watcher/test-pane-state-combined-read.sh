#!/usr/bin/env bash
# test-pane-state-combined-read.sh — pane-state.sh's two command lists
# (your-org/nexus-code#1953 item 2: the scoped + cross-session window list in
# _tmux-window.sh, the field + capture read in pane-state.sh) give the SAME
# answer as the separate calls they replaced, against a REAL tmux server.
#
# Why a real server: the combined read parses tmux's own reply to a three-
# command list. A stub that answers that list is written by the same hand as the
# parser, so it can share the parser's blind spot (a blank pane, a capture that
# holds `|` or blank lines, the trailing-newline rule of `$( )`). Here tmux itself
# answers, and the reference is the code's own separate-call path, forced with
# NEXUS_PS_COMBINED_READ=0, run on the same pane at the same moment.
#
# The server is PRIVATE (its own socket); `$TMUX` points at it only for the
# probes, so nothing here can reach the operator's server.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
PANE_STATE="$_test_dir/../pane-state.sh"
suite_skip() { echo "SKIP: $1"; exit 77; }

# The real tmux BINARY (never a wrapper script: #1105), the fixture library's
# resolver, so a counting wrapper that execs it is provably not the board's path.
# shellcheck source=_tmux-fixture.sh
. "$_test_dir/_tmux-fixture.sh"
REAL=$(nx_real_tmux_bin) || suite_skip "no real tmux binary on PATH"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/b45cr.XXXXXX")
SOCKDIR=$(mktemp -d /tmp/b45c.XXXXXX)     # sun_path holds 107 bytes (#991)
SOCK="$SOCKDIR/p"
th_require_tmux_socket p "$SOCKDIR"     # 107-byte sun_path (#991), measured not assumed
BOARD_SOCK="${TMUX:-}"; BOARD_SOCK="${BOARD_SOCK%%,*}"
[[ "$SOCK" != "$BOARD_SOCK" ]] || { echo "ABORT: fixture socket is the board"; echo "FAILED"; exit 9; }
cleanup() { env -u TMUX "$REAL" -S "$SOCK" kill-server 2>/dev/null || true; rm -rf "$WORK" "$SOCKDIR"; }
trap cleanup EXIT
export NEXUS_STATE_DIR="$WORK/state" STATE_DIR="$WORK/state"; mkdir -p "$WORK/state"

real() { env -u TMUX "$REAL" -S "$SOCK" "$@"; }
# Each pane EXECs a copy of sleep named `claude`, so pane-state sees a live
# claude and classifies FROM THE CAPTURE (no claude reads `absent` without
# looking at it, and this suite would compare nothing). Session `0`: pane-state
# resolves a bare key as `0:<window>` (its line ~4840).
cp "$(command -v sleep)" "$WORK/claude"
real -f /dev/null new-session -d -s 0 -x 100 -y 30 \
    "printf 'line one\\nline two | with a bar\\n\\n  indented\\n> \\n'; exec $WORK/claude 600" 2>/dev/null \
    || suite_skip "could not start a private tmux server"
real new-window -d -t 0:1 "exec $WORK/claude 600"                       # a BLANK pane
real new-window -d -t 0:2 "printf '\\n\\n\\n  x | y\\n'; exec $WORK/claude 600"   # leading blank lines
# No `|` or newline in a NAME: the resolver refuses the whole listing then
# (_tmux_window_check_row), before and after #1953 alike, so such a name never
# reaches the combined read through pane-state.
real rename-window -t 0:0 'w-zero'
SPID=$(real display-message -p '#{pid}' 2>/dev/null)
[[ "$SPID" =~ ^[0-9]+$ ]] || suite_skip "private server did not answer"
# Bounded settle: every pane must have EXEC'd its `claude` (≤30 s); a probe
# before that reads `absent`, decided without the capture.
for w in 0 1 2; do
    for _i in $(seq 1 60); do
        [[ "$(real display-message -p -t "0:$w" '#{pane_current_command}' 2>/dev/null)" == claude ]] && break
        sleep 0.5
    done
done
sleep 1    # …and let them draw

# The probe sees ONLY the real tmux (no shim, no stub): the BASH_ENV prelude
# would put a shim back in front (the #1953 item 4 finding), so it is dropped.
TLOG="$WORK/calls.log"; CBIN="$WORK/cbin"; mkdir -p "$CBIN"
cat > "$CBIN/tmux" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$TLOG"
exec "$REAL" "\$@"
EOF
chmod +x "$CBIN/tmux"
PP="$CBIN"
while IFS= read -r -d: _pe; do
    [[ -z "$_pe" || "$_pe" == */tmuxwrap ]] && continue; PP+=":$_pe"
done <<<"$PATH:"
probe() {   # <window> <combined 0|1> -> stdout of one probe (+ PROBE_RC, PROBE_ERR)
    # <combined> drives BOTH #1953 merges: the field+capture read
    # (NEXUS_PS_COMBINED_READ) and the scoped+cross-session window list
    # (NEXUS_TMUX_COMBINED_LIST). 0 is the separate calls, the reference.
    # Boot grace OFF: a pane seconds old is otherwise `unknown reason=boot-grace`,
    # decided before the capture is read, and this suite would compare nothing.
    env -u BASH_ENV -u WATCHER_WINDOW PATH="$PP" TMUX="$SOCK,$SPID,0" \
        NEXUS_PS_COMBINED_READ="$2" NEXUS_TMUX_COMBINED_LIST="$2" NEXUS_PANE_BOOT_GRACE_SECONDS=0 \
        bash "$PANE_STATE" "$1" 2>"$WORK/probe.err"
}
for w in 0 1 2; do
    : > "$TLOG"; a=$(probe "$w" 1); calls_a=$(grep -c . "$TLOG"); lists=$(grep -c ' ; ' "$TLOG")
    : > "$TLOG"; b=$(probe "$w" 0); calls_b=$(grep -c . "$TLOG")
    assert_contains "W$w the combined calls classify the window" "$a" "state="
    # Read FROM THE CAPTURE, else nothing is compared: a content_hash for a pane
    # that drew something, the empty-capture verdict for the blank one (W1) —
    # the case where a capture-parse slip would turn "blank" into "has rows".
    if [[ $w == 1 ]]; then
        assert_contains "W$w …and from the CAPTURE: a BLANK pane reads as an empty capture" "$a" "site=empty-capture"
    else
        assert_contains "W$w …and from the CAPTURE (a content_hash)" "$a" "content_hash="
    fi
    assert_eq "W$w the combined calls and the separate calls give the SAME line" "$a" "$b"
    assert_eq "W$w the combined probe is TWO command lists (window list; fields+capture)" "$lists" "2"
    assert_eq "W$w …2 tmux calls, against the separate calls' 4" "$calls_a:$calls_b" "2:4"
done
# The name is parsed out of the reply, so check the field directly, too.
assert_contains "W0 the name is read out of the combined reply" "$(probe 0 1)" "name=w-zero"

# A KEY THAT IS AMBIGUOUS ACROSS SESSIONS: a second session holds a window NAMED
# `1`, so the bare key `1` is both that name and session 0's index 1. The
# cross-session sweep must refuse it from the combined list exactly as from the
# separate calls (the #1318 check), or a probe answers about the wrong window.
real -f /dev/null new-session -d -s s2 -n 1 "sleep 600"
a=$(probe 1 1); rc_a=$?; err_a=$(cat "$WORK/probe.err")
b=$(probe 1 0); rc_b=$?; err_b=$(cat "$WORK/probe.err")
assert_contains "X the combined list REFUSES the cross-session collision" "$err_a" "AMBIGUOUS window key 1"
assert_eq "X …with the separate calls' exit code and stdout" "$rc_a|$a" "$rc_b|$b"
assert_eq "X …and their message" "$err_a" "$err_b"

EXPECTED=$(( 5 * 3 + 1 + 3 ))
if (( PASS + FAIL != EXPECTED )); then
    echo "ASSERTION COUNT MISMATCH — $(( PASS + FAIL )) ran, $EXPECTED expected" >&2
    FAIL=$(( FAIL + 1 ))
fi
th_summary_and_exit
