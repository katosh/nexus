#!/usr/bin/env bash
# monitor/watcher/test-perf-fastpaths.sh — the fast paths of #1924 are TAKEN,
# and falling back from one is SAID (skeptic F2 on #1948).
#
# Run: bash monitor/watcher/test-perf-fastpaths.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.
#
# THE DEFECT CLASS. Each fast path below keeps the old code as its fallback,
# and the fallback gives the RIGHT answer at the OLD cost. So a fast path that
# silently stopped working fails no value assertion: #1917's config batch was a
# no-op for its whole life for exactly that reason (test-longjob-cfg-batch.sh).
# This suite therefore asserts COUNTS, next to the value they produce:
#
#   P  pane-state.sh asks tmux ONE combined display-message, not five; a tmux
#      that answers only single keys still classifies, and the switch is said
#      on stderr. EVERY tmux call of the probe is counted too, by verb, so a
#      change that moves the cost to another verb still goes red
#      (your-org/nexus-code#1953 item 4).
#   L  pane-state.sh's longjob ledger verdict loads the config with ONE
#      `config/load.sh` per probe (11 before #1948), and with none when there
#      is no ledger to judge.
#   R  _run_bounded (main.sh) forks no `sleep` and no `date` while it waits; a
#      shell with no fd to spare still bounds the wait, and says so in the log.
#   V  _version_watcher_source_set (_version_restart.sh) resolves each
#      DIRECTORY once, not each candidate file. It has no slower fallback to
#      announce: the memo is the only path.
#
# The obligations batch (`_OL_HAVE`) is counted in monitor/test-obligations.sh
# section 13, beside the ledger fixtures it needs.
#
# NO REAL tmux AND NO REAL STATE: a stub tmux on a private PATH, and a scratch
# NEXUS_STATE_DIR.
#
# WHICH LAYER THE tmux COUNTS MEASURE: the calls pane-state.sh itself makes,
# with the resolver it sources, and nothing below them. In an agent shell the
# exported BASH_ENV prelude re-fronts the PRIMARY clone's monitor/tmuxwrap at
# the start of every bash, ahead of the stub, so each call would also cross
# that shim and its own `show -s command-alias` (measured 2026-10-24: 4 calls
# logged as 8, and the shim was another tree's code). CI has no such prelude.
# So the probe runs with BASH_ENV unset and every */tmuxwrap entry dropped from
# PATH, and the stub records which script called it: a call from anything but
# pane-state.sh is a layer that leaked in, asserted to be zero. The shim's own
# cost is your-org/nexus-code#1953 item 1, not this suite.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MON=$(cd "$_test_dir/.." && pwd)
PANE_STATE="$MON/pane-state.sh"
MAIN_SH="$_test_dir/main.sh"
VR="$_test_dir/_version_restart.sh"
LJ="$MON/longjob-watch.sh"
REAL_LOAD="$(cd "$MON/.." && pwd)/config/load.sh"
LJ_FIX="$_test_dir/fixtures/idle-longjob-dispatcher-armed-realmodel-272.ansi"

# ---- POPULATION DECLARATION (your-org/nexus-code#1078) --------------------
. "$_test_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' "$PANE_STATE" "$MAIN_SH" "$VR" "$LJ" "$REAL_LOAD"
}
gp_handle "$@"

. "$_test_dir/_test_helpers.sh"
PASS=0; FAIL=0; SKIP=0

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-perf-fastpaths.XXXXXX")
cleanup() {
    # The setsid'd fixture leads its own process group: end the group, so its
    # `sleep 300` child is not left behind.
    [[ -n "${LIVE_PID:-}" ]] && { kill -- "-$LIVE_PID" 2>/dev/null || kill "$LIVE_PID" 2>/dev/null; }
    [[ -n "${CLAUDE_PID:-}" ]] && kill "$CLAUDE_PID" 2>/dev/null
    rm -rf "${WORK:?}"
}
trap cleanup EXIT
mkdir -p "$WORK/bin" "$WORK/state"

# ===========================================================================
echo "=== P: pane-state.sh — one combined display-message ==="
# The stub logs every display-message FORMAT it is asked, one per line, and
# answers the combined `a|b|c|d|name` format only when STUB_COMBINED=1. It also
# logs EVERY call as `<verb> TAB <caller>`, the caller being the basename of
# the parent's argv[1] (argv[0..1] only). capture-pane serves $NX_CAPTURE when
# it is set, else a blank pane.
DMLOG="$WORK/dm.log"; TLOG="$WORK/tmux.log"
cat > "$WORK/bin/tmux" <<'STUB'
#!/usr/bin/env bash
# A COMMAND LIST (argv words that are exactly `;`, as #1953's combined read
# sends) is ONE invocation: logged as one line whose verb field joins the
# sub-commands' verbs with `+`, answered sub-command by sub-command.
# argv[1] of the parent (pane-state.sh's path; a shim in the chain would be
# another), by `read` builtins only so the stub is a provable mock, with stderr
# redirected BEFORE the /proc read so a vanished parent is silent.
_n=0; _caller=""
while IFS= read -r -d '' _w; do
  _n=$((_n + 1)); [ "$_n" = 2 ] && _caller="$_w"
done 2>/dev/null < "/proc/$PPID/cmdline"
_one() {
  case "${1:-}" in
    list-windows)
      _fmt=""; for _a in "$@"; do _fmt="$_a"; done
      case "$_fmt" in
        NXS*)                printf '%s\n' "$_fmt" ;;   # #1953's list nonce: once per window (one here)
        *'#{session_name}'*) printf 'pfp|0|w0\n' ;;
        *)                   printf '0|w0\n' ;;
      esac ;;
    display-message)
      fmt=""; shift
      while [ $# -gt 0 ]; do
        case "$1" in -t) shift 2 ;; -p) shift ;; *) fmt="$1"; shift ;; esac
      done
      printf '%s\n' "$fmt" >> "$DMLOG"
      _nx=""
      case "$fmt" in NX*'|'*) _nx="${fmt%%|*}|"; fmt="${fmt#*|}" ;; NX*E) printf '%s\n' "$fmt"; return 0 ;; esac
      case "$fmt" in
        '#{window_index}')  printf '0\n' ;;
        '#{window_name}')   printf 'w0\n' ;;
        '#{window_active}') printf '0\n' ;;
        '#{pane_pid}')      printf '%s\n' "$NX_LIVE_PID" ;;
        '#{pane_dead}')     printf '0\n' ;;
        *'|'*) if [ "${STUB_COMBINED:-0}" = 1 ]; then printf '%s0|0|%s|0|w0\n' "$_nx" "$NX_LIVE_PID"; else printf '\n'; fi ;;
        *) printf '\n' ;;
      esac ;;
    capture-pane) if [ -n "${NX_CAPTURE:-}" ]; then cat "$NX_CAPTURE"; else printf '\n'; fi ;;
  esac
}
_verbs=""; _cur=()
for _a in "$@" ';'; do
  if [ "$_a" = ';' ]; then
    _verbs="${_verbs:+$_verbs+}${_cur[0]:-}"; _one ${_cur[@]+"${_cur[@]}"}; _cur=()
  else _cur=(${_cur[@]+"${_cur[@]}"} "$_a"); fi
done
printf '%s\t%s\n' "$_verbs" "${_caller##*/}" >> "$TLOG"
exit 0
STUB
chmod +x "$WORK/bin/tmux"
setsid bash -c 'sleep 300 & wait' >/dev/null 2>&1 &
LIVE_PID=$!
disown "$LIVE_PID" 2>/dev/null
export NX_LIVE_PID="$LIVE_PID" DMLOG TLOG

# The probe's PATH: the stub, then the caller's PATH without any */tmuxwrap
# entry (the header says why the shim is not the layer counted here).
PROBE_PATH="$WORK/bin"
while IFS= read -r -d: _pe; do
    [[ -z "$_pe" || "$_pe" == */tmuxwrap || "$_pe" == */tmuxwrap/ ]] && continue
    PROBE_PATH+=":$_pe"
done <<<"$PATH:"
unset _pe

# ps_probe <key> [VAR=value...] [-- <pane-state flags>...] -> OUT, ERR, and the
# tmux calls of THIS probe: TM_TOTAL, TM_LW (list-windows), TM_DM
# (display-message), TM_CP (capture-pane), TM_OTHER (any other verb) and
# TM_FOREIGN (calls whose caller is not pane-state.sh). A command list is ONE
# call: it counts toward each verb it holds, and TM_DMCP counts #1953's
# fields+END+capture list.
ps_probe() {
    local key="$1"; shift
    local -a envs=() flags=()
    while (( $# )); do
        [[ "$1" == -- ]] && { shift; flags=("$@"); break; }
        envs+=("$1"); shift
    done
    : > "$DMLOG"; : > "$TLOG"
    OUT=$(env -u BASH_ENV PATH="$PROBE_PATH" NEXUS_STATE_DIR="$WORK/state" "${envs[@]}" \
          bash "$PANE_STATE" "$key" "${flags[@]}" 2>"$WORK/ps.err")
    ERR=$(cat "$WORK/ps.err")
    TM_TOTAL=$(grep -c . "$TLOG")
    TM_LW=$(grep -cE $'^([a-z-]+[+])*list-windows([+][a-z-]+)*\t' "$TLOG")
    TM_DM=$(grep -cE $'^([a-z-]+[+])*display-message([+][a-z-]+)*\t' "$TLOG")
    TM_CP=$(grep -cE $'^([a-z-]+[+])*capture-pane([+][a-z-]+)*\t' "$TLOG")
    TM_DMCP=$(grep -cxE $'display-message[+]display-message[+]capture-pane\t.*' "$TLOG")
    TM_OTHER=$(grep -cvE $'^((list-windows|display-message|capture-pane)[+]?)+\t' "$TLOG")
    TM_FOREIGN=$(grep -cvF $'\tpane-state.sh' "$TLOG")
}
ps_run() {   # <combined 0|1> -> ps_probe's results, plus SINGLES, COMBINED
    ps_probe 0 STUB_COMBINED="$1"
    SINGLES=$(grep -cxE '#\{(window_index|window_name|window_active|pane_pid|pane_dead)\}' "$DMLOG")
    COMBINED=$(grep -c '|' "$DMLOG")
}
ps_run 1
OUT_FAST=$OUT
assert_contains "P the probe classifies the window (the counts below are of a real probe)" "$OUT" "state="
assert_eq "P ONE five-field display-message (the fields of the #1953 list)" "$COMBINED" "1"
assert_eq "P ZERO single-field display-messages (the slow path: 5)" "$SINGLES" "0"
assert_not_contains "P nothing said about a fallback when the combined call answered" "$ERR" "combined display-message"
# EVERY tmux call of this one probe, by verb (your-org/nexus-code#1953 item 4).
# An index key: ONE call carrying the ambiguity check's scoped and cross-session
# lists, and ONE carrying the fields AND the capture (#1953 item 2). Before
# #1948 the display-messages were 5 and every list and capture its own call, so
# 8 in all; between #1948 and #1953, 4.
assert_eq "P index-key probe: 1 call carries the list-windows (scoped + -a, one list)" "$TM_LW" "1"
assert_eq "P index-key probe: 1 call carries display-message (before #1948: 5)" "$TM_DM" "1"
assert_eq "P index-key probe: 1 call carries capture-pane" "$TM_CP" "1"
assert_eq "P index-key probe: …and it is the SAME call, fields+END+capture (#1953)" "$TM_DMCP" "1"
assert_eq "P index-key probe: no other tmux verb" "$TM_OTHER" "0"
assert_eq "P index-key probe: 2 tmux calls in all (before #1948: 8; before #1953: 4)" "$TM_TOTAL" "2"
assert_eq "P index-key probe: every call came from pane-state.sh (no shim in the counted chain)" "$TM_FOREIGN" "0"

# The NAME spelling resolves through resolve_window_index, not the ambiguity
# check, so its list-windows count is its own and is pinned separately.
ps_probe w0 STUB_COMBINED=1
assert_contains "P name-key probe classifies the window" "$OUT" "state="
assert_eq "P name-key probe: 1 list-windows (the scoped resolve, no ambiguity sweep)" "$TM_LW" "1"
assert_eq "P name-key probe: 1 call carries display-message (before #1948: 5)" "$TM_DM" "1"
assert_eq "P name-key probe: 2 tmux calls in all (before #1948: 7; before #1953: 3)" "$TM_TOTAL" "2"
assert_eq "P name-key probe: every call came from pane-state.sh" "$TM_FOREIGN" "0"

# NEGATIVE CONTROL: a tmux that answers single keys only. The fallback must
# still classify, as before, cost the five single calls, and say so.
ps_run 0
assert_eq "P fallback: the same state as the fast path" "${OUT%% *}" "${OUT_FAST%% *}"
assert_eq "P fallback: the five single-field display-messages" "$SINGLES" "5"
assert_contains "P fallback: the switch is SAID on stderr" "$ERR" "the combined display-message gave no five-field reply for window 0"
# The window list, the fields+capture list (unparsed), the five-field call,
# the five singles, the capture again.
assert_eq "P fallback: 7 calls carry display-message (the list, the combined one, five singles)" "$TM_DM" "7"
assert_eq "P fallback: the capture is asked AGAIN on its own (the list's answer was discarded)" "$TM_CP" "2"
assert_eq "P fallback: 9 tmux calls in all (the counter sees the slow path)" "$TM_TOTAL" "9"

# ===========================================================================
echo "=== L: pane-state.sh — ONE config/load.sh for the probe's ledger verdict ==="
# pane-state.sh asks `longjob-watch.sh ledger-verdict` once per probe when the
# raw state is idle and the heartbeat leads to a dispatcher ledger
# (_longjob_dispatcher_verdict). The verb loads the longjob config: ONE batched
# `config/load.sh --get` since #1948, eleven before it with every key at its
# default. test-longjob-cfg-batch.sh counts the verb alone; this counts it as
# pane-state.sh reaches it. THE VALUE beside the count: the capture is the real
# idle screen with the dispatcher's `1 monitor` footer, which reads `idle` only
# when the verdict was READ and said armed (the #1535 discount), and
# `working-background` otherwise.
#
# Fixture: a pane process whose exe is named `claude` (a copy of sleep); a
# fresh heartbeat with a session_id; that session's ledger, polled 10 s ago by
# THIS shell (a live pid and its real start time); and a fixture NEXUS_ROOT
# whose config/load.sh counts its calls and execs the real one.
command -v jq >/dev/null 2>&1 || th_abort "jq not on PATH: the L fixture cannot be written"
python3 -c 'import yaml' 2>/dev/null || th_abort "python3 yaml not importable: config/load.sh cannot run"
[[ -f "$LJ_FIX" ]] || th_abort "fixture missing: $LJ_FIX"
# A MONITOR_LONGJOB_* override would bypass the config read under test.
for v in $(compgen -v MONITOR_LONGJOB_); do unset "$v"; done
mkdir -p "$WORK/cbin" "$WORK/root/config" "$WORK/state/heartbeat"
cp "$(type -P sleep)" "$WORK/cbin/claude"
"$WORK/cbin/claude" 300 >/dev/null 2>&1 &
CLAUDE_PID=$!
disown "$CLAUDE_PID" 2>/dev/null
printf 'monitor: {}\n' > "$WORK/root/config/nexus.yml"
LOADLOG="$WORK/load-calls"
printf '#!/usr/bin/env bash\nprintf "x\\n" >> "%s"\nexec "%s" "$@"\n' "$LOADLOG" "$REAL_LOAD" > "$WORK/root/config/load.sh"
chmod +x "$WORK/root/config/load.sh"
L_NOW=$(date +%s); L_SID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
L_LEDGER="$WORK/state/longjob/sid-$L_SID/dispatcher.json"
jq -n --arg s "$L_SID" --argjson now "$L_NOW" \
    '{window:"w0", session_id:$s, state:"idle", last_activity:$now, external_waits:[]}' \
    > "$WORK/state/heartbeat/w0.json"
mkdir -p "${L_LEDGER%/*}/watches"
jq -n --argjson lp "$(( L_NOW - 10 ))" --argjson pid "$$" --arg ps "$(awk '{print $22}' "/proc/$$/stat")" \
    '{version:2, pid:$pid, pid_start:$ps, last_poll:$lp, poll_seconds:20, service:"polling", active:0, muted:0, window:"w0"}' \
    > "$L_LEDGER"
l_probe() {   # -> ps_probe's results, plus STATE and LOADS
    : > "$LOADLOG"
    ps_probe 0 STUB_COMBINED=1 NX_LIVE_PID="$CLAUDE_PID" NX_CAPTURE="$LJ_FIX" NEXUS_ROOT="$WORK/root" \
        -- --now "$L_NOW"
    STATE=$(sed -n 's/^state=\([^ ]*\).*/\1/p' <<<"$OUT")
    LOADS=$(grep -c . "$LOADLOG")
}
l_probe
assert_eq "L the probe reads idle: the ledger verdict was read and said armed" "$STATE" "idle"
assert_eq "L ONE config/load.sh for the whole probe (before #1948: 11)" "$LOADS" "1"
assert_eq "L the same probe: 2 tmux calls in all" "$TM_TOTAL" "2"
# CONTROL: no ledger, so no verdict is read. The handle is kept and no config is
# loaded, so every load.sh counted above belongs to the verdict.
rm -f "$L_LEDGER"
l_probe
assert_eq "L control: no ledger, the dispatcher's handle is kept (working-background)" "$STATE" "working-background"
assert_eq "L control: no ledger, ZERO config/load.sh" "$LOADS" "0"

# ===========================================================================
echo "=== R: _run_bounded — no sleep and no date forks while it waits ==="
_pluck_fn() {  # <fn-name> <file>
    awk -v fn="$1" '
        $0 ~ "^"fn"\\(\\) \\{" { capture=1 }
        capture { print }
        capture && /^\}/ { exit }
    ' "$2"
}
eval "$(_pluck_fn _rb_fallback_log "$MAIN_SH")"
eval "$(_pluck_fn _run_bounded "$MAIN_SH")"
_close_inherited_locks() { :; }
RBLOG="$WORK/rb.log"; FORKLOG="$WORK/forks.log"
log() { printf '%s\n' "$*" >> "$RBLOG"; }
REAL_SLEEP=$(type -P sleep)
for t in sleep date; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s >> "%s"\nexec "%s" "$@"\n' "$t" "$FORKLOG" "$(type -P "$t")" > "$WORK/bin/$t"
    chmod +x "$WORK/bin/$t"
done
_payload() { "$REAL_SLEEP" 1; echo done; }
rb_run() {   # -> RC, OUTF, SLEEPS, DATES, LOGGED
    : > "$FORKLOG"; : > "$RBLOG"; _RB_FALLBACK_SAID=0
    local _saved=$PATH
    PATH="$WORK/bin:$PATH"
    _run_bounded 10 "$WORK/rb.out" _payload; RC=$?
    PATH=$_saved
    SLEEPS=$(grep -cx sleep "$FORKLOG"); DATES=$(grep -cx date "$FORKLOG")
    LOGGED=$(cat "$RBLOG")
}
rb_run
assert_eq "R the payload completed inside the bound (rc 0)" "$RC" "0"
assert_eq "R …and its output was kept" "$(cat "$WORK/rb.out")" "done"
assert_eq "R ZERO sleep forks over a 1 s wait (the slow path forks one per poll)" "$SLEEPS" "0"
assert_eq "R ZERO date forks" "$DATES" "0"
assert_eq "R nothing logged when the fd sleep worked" "$LOGGED" ""

# NEGATIVE CONTROL: no fd to spare. bash allocates `{var}` fds from 10 up, so
# under `ulimit -n 10` the fd sleep cannot open and the forked sleep must take
# over: still bounded, still rc 0, and said once in the log.
(
    ulimit -n 10
    rb_run
    printf '%s\t%s\t%s\n' "$RC" "$(( SLEEPS > 0 ))" "$LOGGED" > "$WORK/rb.ctl"
)
IFS=$'\t' read -r C_RC C_SLEPT C_LOG < "$WORK/rb.ctl"
assert_eq "R fallback: the payload still completes (rc 0)" "$C_RC" "0"
assert_eq "R fallback: the wait forks sleep (the counter can count)" "$C_SLEPT" "1"
assert_contains "R fallback: the switch is LOGGED" "$C_LOG" "_run_bounded: no fd for the read -t sleep"

# ===========================================================================
echo "=== V: _version_watcher_source_set — one cd per directory ==="
# Fixture: main.sh sources four modules in its own directory, and each of
# those sources ../_shared.sh. The walk resolves 12 candidates (main.sh's four
# modules twice, once as its direct list and once as its refs, plus the four
# `../_shared.sh` refs) under two directory strings, `$dir` and `$dir/..`. So
# 2 cds for main.sh's own dir and its parent, then one per distinct directory:
# 4. Without the memo, one per candidate: 2 + 12 = 14 (measured by the
# mutation-gate run that disables it).
FX="$WORK/fx/monitor/watcher"; mkdir -p "$FX"
{
    printf '#!/usr/bin/env bash\n'
    for m in a b c d; do printf 'source "$_script_dir/_m%s.sh"\n' "$m"; done
} > "$FX/main.sh"
for m in a b c d; do printf 'source "${BASH_SOURCE[0]%%/*}/../_shared.sh"\n' > "$FX/_m$m.sh"; done
printf ': shared\n' > "$FX/../_shared.sh"
CDLOG="$WORK/cd.log"
SET=$(
    # shellcheck source=_version_restart.sh
    source "$VR" >/dev/null 2>&1
    cd() { printf 'cd\n' >> "$CDLOG"; builtin cd "$@"; }
    : > "$CDLOG"
    _version_watcher_source_set "$FX/main.sh"
)
FXC=$(cd "$WORK/fx/monitor" && pwd)
WANT=$(printf '%s\n' "$FXC/_shared.sh" "$FXC/watcher/_ma.sh" "$FXC/watcher/_mb.sh" \
       "$FXC/watcher/_mc.sh" "$FXC/watcher/_md.sh" "$FXC/watcher/main.sh" | sort)
assert_eq "V the source set is main.sh, its four modules and the shared one" "$SET" "$WANT"
assert_eq "V FOUR cds: one per distinct directory (without the memo: 14)" "$(grep -c . "$CDLOG")" "4"

EXPECTED_ASSERTIONS=37
echo
if (( PASS + FAIL != EXPECTED_ASSERTIONS )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. Some assertion did not execute.\n' \
        "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS" >&2
    _th_fail
fi
th_summary_and_exit
