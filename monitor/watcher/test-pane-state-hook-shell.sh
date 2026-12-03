#!/usr/bin/env bash
# test-pane-state-hook-shell.sh — a nexus HOOK the harness is running is not a
# background TASK shell; a tool shell, and anything hook-LIKE that is not
# exactly a hook, still is (your-org/nexus-code#1955 item 1).
#
# THE DEFECT. Claude Code runs every settings hook as `/bin/sh -c <command>`,
# with the command string unexpanded, as a DIRECT child of claude and its own
# session leader: on the live board, `/bin/sh -c $NEXUS_ROOT/monitor/
# worker-heartbeat.sh notify`, sid == pid. That is exactly the shape of a
# detached tool shell, so `_pane_background_shells` counted it as a task-shell
# root whenever a probe caught one mid-run. On the slow filer hooks last long
# enough to be caught: a worker window read `bg_cmd=sh:/bin/sh_-c_NEXUS_ROOT/
# monitor/worker-heartbeat.sh_user_promp`, then was nudged "1 child(ren) idle
# 7554s waiting on a background job", and the nudge was blamed on the longjob
# dispatcher (2026-10-24).
#
# REAL PROCESSES, NOT A STUB: `claude` is a copy of bash under that name, the
# hook root is a real `/bin/sh -c '$NEXUS_ROOT/…'` whose script holds on a FIFO,
# and the tool shell is a real `setsid` session leader. Driven through
# `pane-state.sh --pane-pid`, the shipped entry point.
#
# Cases, and the PREDICTED FLIP for "delete the #1955 skip" (mutation pair):
#   H1  hook + a detached tool shell              count 1  → FLIPS to 2
#   H2  hook alone                                count 0  → FLIPS to 1
#   H3  hook-LIKE root with a 2nd command         count 2  (must not flip)
#   H4  hook-shaped argv but NOT claude's child   count 1  (must not flip)
#
# PRECONDITION, measured rather than assumed: /bin/sh must FORK for a one-word
# `-c` command (dash does) so the hook root keeps its `sh -c` argv. A /bin/sh
# that EXECs instead turns the root into `bash <script>`, which the predicate
# does not match: the old count stands there (the safe direction), and this
# suite SKIPS rather than asserting a skip that cannot happen.
#
# Run: bash monitor/watcher/test-pane-state-hook-shell.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_repo_root=$(cd "$_test_dir/../.." && pwd)
_M_HELPER_REL=monitor/pane-state.sh
HELPER="$_repo_root/$_M_HELPER_REL"
_M_FIX_REL=monitor/watcher/fixtures/idle-empty-synthetic.ansi

. "$_test_dir/../_guard_population.sh"
gp_population() { printf '%s\n' "$_M_HELPER_REL" "$_M_FIX_REL"; }
gp_handle "$@"

. "$_test_dir/_test_helpers.sh"
EXPECTED_ASSERTIONS=7
PASS=0
FAIL=0

ck() { if [[ "$2" == "$3" ]]; then printf '  PASS: %s (%s)\n' "$1" "$2"; _th_pass; else printf '  FAIL: %s — got %s want %s\n' "$1" "$2" "$3" >&2; _th_fail; fi; }

command -v pgrep >/dev/null 2>&1 || th_abort "pgrep required"
command -v setsid >/dev/null 2>&1 || th_abort "setsid required"
[[ -r /proc/$$/stat ]] || th_abort "/proc not readable"
[[ -x /bin/sh ]] || th_abort "/bin/sh required"

WORK=$(mktemp -d -t nexus-hook-shell-XXXXXX)
ROOTS=()
_tree() { local p="$1" k; printf '%s\n' "$p"; for k in $(pgrep -P "$p" 2>/dev/null); do _tree "$k"; done; }
cleanup() {
    local r p
    # Freeze top-down, kill bottom-up (your-org/nexus-code#1543).
    for r in ${ROOTS[@]+"${ROOTS[@]}"}; do
        for p in $(_tree "$r"); do kill -STOP "$p" 2>/dev/null; done
        for p in $(_tree "$r" | tac); do kill -KILL "$p" 2>/dev/null; done
    done
    rm -rf "$WORK"
}
trap cleanup EXIT

_M_FIX="$_repo_root/$_M_FIX_REL"
[[ -x "$HELPER" ]] || th_abort "not executable: $HELPER"
[[ -r "$_M_FIX" ]] || th_abort "fixture missing: $_M_FIX"
export NEXUS_STATE_DIR="$WORK/state"; mkdir -p "$NEXUS_STATE_DIR/heartbeat"
unset NEXUS_WORKER_WINDOW TMUX TMUX_PANE
cp "$(command -v bash)" "$WORK/claude" || th_abort "could not stage a fake claude"
LIFE=$(( $(th_deadline 60) + 30 ))
mkfifo "$WORK/life.fifo"
HOLD="read -r -t $LIFE _ <> $WORK/life.fifo"
# The hook's script, at the path the settings name. It holds on the FIFO.
FAKE_ROOT="$WORK/root"; mkdir -p "$FAKE_ROOT/monitor"
printf '#!/usr/bin/env bash\n%s\n' "$HOLD" > "$FAKE_ROOT/monitor/worker-heartbeat.sh"
chmod +x "$FAKE_ROOT/monitor/worker-heartbeat.sh"
export NEXUS_ROOT_FAKE="$FAKE_ROOT"

# Each plant is a SCRIPT FILE the fake claude runs, so the pieces' quoting is
# the literal text below and nothing else. `$NEXUS_ROOT` stays LITERAL in the
# hook's argv, exactly as the harness passes it.
plant() {   # <script body> → sets CL (the claude pid)
    local f="$WORK/plant.$RANDOM$RANDOM.sh"
    printf 'export NEXUS_ROOT="%s"\n%s\n%s\n' "$FAKE_ROOT" "$1" "$HOLD" > "$f"
    "$WORK/claude" "$f" >/dev/null 2>&1 &
    CL=$!; ROOTS+=("$CL"); disown "$CL" 2>/dev/null || true
}
HOOK="setsid /bin/sh -c '\$NEXUS_ROOT/monitor/worker-heartbeat.sh notify' &"
DETACHED="setsid bash -c '$HOLD' &"
HOOKLIKE="setsid /bin/sh -c '\$NEXUS_ROOT/monitor/worker-heartbeat.sh notify; $HOLD' &"
NESTED="setsid bash -c '/bin/sh -c \"\\\$NEXUS_ROOT/monitor/worker-heartbeat.sh notify\"; true' &"

settle() {   # <claude pid> <n processes expected below it>
    local end=$(( $(date +%s) + 20 )) n=0
    while (( $(date +%s) < end )); do
        n=$(( $(_tree "$1" | wc -l) - 1 ))
        (( n >= $2 )) && return 0
        sleep 0.2
    done
    th_abort "TREE-PLANT TIMEOUT: claude $1 has $n descendants, want $2"
}
_ps_line() { "$HELPER" --fixture "$_M_FIX" --name w1 --now "$(date +%s)" --pane-pid "$1" 2>/dev/null; }
_field() { sed -n "s/.* $2=\([^ ]*\).*/\1/p" <<<"$1"; }
count() { local l c; l=$(_ps_line "$1"); c=$(_field "$l" bg_shells); printf '%s' "${c:-0}"; }
_argv() { tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline" | sed 's/ $//'; }

echo "=== H0: the plant is what the case says it is ==="
plant "$HOOK"$'\n'"$DETACHED"; C1=$CL
# hook: sh → bash(script) ; tool shell: bash. Three below claude.
settle "$C1" 3
_h=''
for p in $(pgrep -P "$C1" 2>/dev/null); do
    [[ "$(_argv "$p")" == '/bin/sh -c $NEXUS_ROOT/monitor/worker-heartbeat.sh notify' ]] && _h=$p
done
if [[ -z "$_h" ]]; then
    th_skip "every hook arm" "/bin/sh EXEC'd the one-word -c command instead of forking, so no root carries the hook argv here (children of $C1: $(for p in $(pgrep -P "$C1"); do printf '[%s] ' "$(_argv "$p")"; done)); the predicate cannot fire and the old count stands — the safe direction"
    th_summary_and_exit
fi
ck "H0 the hook root is a direct child of claude carrying the literal argv" "found" "found"
ck "H0 …and its own session leader, like a detached tool shell" "$(awk '{print $6}' "/proc/$_h/stat")" "$_h"

echo "=== H1: a running hook is NOT counted beside a detached tool shell ==="
ck "H1 one background-shell root (the tool shell), not two" "$(count "$C1")" "1"
_d1=$(desc_l=$(_ps_line "$C1"); _field "$desc_l" bg_cmd)
ck "H1 …and the root named is not the hook" "$([[ "$_d1" == *worker-heartbeat* ]] && echo hook || echo not-hook)" "not-hook"

echo "=== H2: a running hook ALONE leaves no background task ==="
plant "$HOOK"; C2=$CL; settle "$C2" 2
ck "H2 a hook alone does not make the pane working-background" "$(count "$C2")" "0"

echo "=== H3: NEGATIVE — a hook-LIKE root that runs a second command is counted ==="
plant "$HOOKLIKE"$'\n'"$DETACHED"; C3=$CL; settle "$C3" 3
ck "H3 \`sh -c '<hook>; <more>'\` is not a hook: two roots" "$(count "$C3")" "2"

echo "=== H4: NEGATIVE — the hook argv under a TOOL shell is that shell's work ==="
plant "$NESTED"; C4=$CL; settle "$C4" 3
ck "H4 one root (the tool shell that ran it), never zero" "$(count "$C4")" "1"

echo
_ran=$(( PASS + FAIL ))
if (( _ran == EXPECTED_ASSERTIONS )); then
    printf '  PASS: every declared assertion executed (%d)\n' "$EXPECTED_ASSERTIONS"; _th_pass
else
    printf '  FAIL: assertion count drifted — ran %d, expected %d\n' "$_ran" "$EXPECTED_ASSERTIONS" >&2; _th_fail
fi
th_summary_and_exit
