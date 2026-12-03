#!/usr/bin/env bash
# Guard suite for your-org/nexus-code#2016: a text paste aimed at the svc.sh
# cockpit must not act, and must not reach a non-agent pane at all.
#
# THE INCIDENT (2026-11-11). `paste-followup.sh services --file <772 chars>`
# pasted a message into the `services` window, which runs the svc.sh cockpit.
# The cockpit read the prose as single-key commands; every digit ran
# `_follow_split`, whose untargeted `split-window` opened in whatever window
# the operator's client was viewing, and whose untargeted `list-panes` reuse
# check never found its earlier split again. More than 7 stray log panes.
#
# THREE LAYERS, one part each, all against a REAL tmux server:
#   L1  svc.sh pins the log split and its reuse lookup to the cockpit's OWN
#       window ($TMUX_PANE), with a client attached to ANOTHER window — the
#       shape that reproduces the incident (measured on tmux 2.6: untargeted,
#       the split lands in the client's window).
#   L2  the cockpit discards a paste (bracketed or not) without acting: no
#       split, no close, no quit; typed keys still work afterwards.
#   L3  paste-followup.sh refuses a non-agent pane with rc 5 BEFORE stamping or
#       pasting, still pastes into an agent pane, and --force-raw overrides.
#
# ISOLATION. Every server is private (a fixture TMUX_TMPDIR plus a `-L` socket
# in it), every bare `tmux` the code under test runs goes through a shim pinned
# to that socket (nx_write_tmux_shim), and the pin is asserted from a child
# shell before anything is pasted (#1105). The live board is never addressed.
#
# Run: bash monitor/watcher/test-cockpit-paste-guard.sh
# Expected: ALL TESTS PASSED, exit 0. 69 = the machine cannot host the fixture.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MON=$(cd "$_test_dir/.." && pwd)

# ---- population (guards-for-diff, your-org/nexus-code#1301) -----------------
# The fixture root's copy lists (below) are the ONE enumeration of what svc.sh
# needs, and gp_population derives from them, so the two cannot drift. L3 runs
# the repo's own paste-followup.sh and what it sources. Declared above the
# first line of output, because gp_handle EXITS on --population.
CPG_MON_FILES=(svc.sh bootstrap-recover.sh _fs_probe.sh _ro_retry.sh _cc_transcript_roots.sh
               _ledger_path.sh _requests_dir.sh _autocontinue_plan.sh _cwd_heal.sh
               _dropped_manifest.sh _labsh_build_evidence.sh _log-mode.sh)
CPG_WATCHER_FILES=(_lib.sh _auth_hold.sh _idle_probe.sh _version_restart.sh)
. "$MON/_guard_population.sh"
gp_population() {
    printf "$MON/%s\n" "${CPG_MON_FILES[@]}"
    printf "$MON/watcher/%s\n" "${CPG_WATCHER_FILES[@]}"
    printf "$MON/%s\n" paste-followup.sh _agent-proc.sh _paste-deliver.sh _tmux-window.sh \
        _nexus-root.sh _submit_evidence.sh
    printf '%s\n' "$_test_dir/_test_helpers.sh" "$_test_dir/_tmux-fixture.sh"
}
gp_handle "$@"

. "$_test_dir/_test_helpers.sh"
. "$_test_dir/_tmux-fixture.sh"

command -v script >/dev/null 2>&1 || { echo "ENV-FAIL: util-linux script(1) not on PATH (needed for an attached client)" >&2; exit 69; }
TMUX_BIN=$(nx_real_tmux_bin) || { echo "ENV-FAIL: no real tmux binary on PATH (only wrappers); refusing (#1105)" >&2; exit 69; }

WORK=$(mktemp -d -t nexus-cpg-XXXXXX)
th_trap_exit "rm -rf $(printf '%q' "$WORK")"
nx_tmux_fixture_init "$WORK" || { echo "ENV-FAIL: nx_tmux_fixture_init failed (reason above)" >&2; exit 69; }
SOCK="cpg-$$"
th_require_tmux_socket "$SOCK" "$NX_TMUX_TMPDIR"
nx_write_tmux_shim "$WORK/bin" "$TMUX_BIN" "$SOCK" || { echo "ENV-FAIL: could not write the private-tmux shim" >&2; exit 69; }
export PATH="$WORK/bin:$PATH"
tx() { env -u TMUX "$TMUX_BIN" -L "$SOCK" "$@"; }

# Bounded poll: wait_for <seconds> <command...>
wait_for() {
    local t="$1"; shift
    local end=$(( SECONDS + t ))
    while (( SECONDS < end )); do "$@" && return 0; sleep 0.1; done
    "$@"
}
panes_in() { tx list-panes -t "t:$1" -F '#{pane_id}' 2>/dev/null | wc -l | tr -d ' '; }
cap() { tx capture-pane -p -t "$COCKPIT_PANE" 2>/dev/null; }

# ---- fixture nexus root (the minimal tree svc.sh sources) -------------------
ROOT="$WORK/root"
mkdir -p "$ROOT/monitor/watcher" "$ROOT/monitor/.state/services" "$ROOT/config" "$ROOT/wd" "$ROOT/logs"
# Exactly what svc.sh, bootstrap-recover.sh and watcher/_lib.sh source (an
# enumerated list, never a glob: a glob would install _respawn.sh, which
# test-guard-closure-boundary.sh holds to its own template contract).
for f in "${CPG_MON_FILES[@]}"; do
    cp "$MON/$f" "$ROOT/monitor/"
done
for f in "${CPG_WATCHER_FILES[@]}"; do
    cp "$MON/watcher/$f" "$ROOT/monitor/watcher/"
done
printf '#!/usr/bin/env bash\necho "${2:-}"\n' > "$ROOT/config/load.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/monitor/watcher/launcher.sh"
chmod +x "$ROOT/config/load.sh" "$ROOT/monitor/watcher/launcher.sh" "$ROOT/monitor/svc.sh"
: > "$ROOT/logs/alpha.log"; : > "$ROOT/logs/beta.log"
printf '%s\t%s\t%s\t%s\t%s\n' \
    alpha "$ROOT/wd" 'echo noop' 'true' "$ROOT/logs/alpha.log" \
    beta  "$ROOT/wd" 'echo noop' 'true' "$ROOT/logs/beta.log" \
    > "$ROOT/monitor/services.registry"
CTMP="$WORK/ctmp"; mkdir -p "$CTMP"

# The cockpit's pane command. BASH_ENV is dropped so no force-front displaces
# the shim inside the pane (#1105); $TMUX/$TMUX_PANE are tmux's own.
cat > "$WORK/cockpit.sh" <<EOF
#!/usr/bin/env bash
unset BASH_ENV
export PATH=$(printf '%q' "$WORK/bin:$PATH") NEXUS_ROOT=$(printf '%q' "$ROOT") TMPDIR=$(printf '%q' "$CTMP")
export SVC_REFRESH=1 TERM=xterm
[[ "\${1:-}" == no-pane ]] && unset TMUX_PANE
bash $(printf '%q' "$ROOT/monitor/svc.sh")
echo "COCKPIT-EXITED rc=\$?"
sleep 600
EOF
chmod +x "$WORK/cockpit.sh"

# ---- the isolation alarm, first --------------------------------------------
tx -f /dev/null new-session -d -s t -n other -x 160 -y 50 'sleep 600' || { echo "ENV-FAIL: private tmux server did not start" >&2; exit 69; }
_want_sock="${TMUX_TMPDIR}/tmux-$(id -u)/${SOCK}"
if ! nx_assert_tmux_pinned "$WORK/bin" "$_want_sock"; then
    assert_eq "ISOLATION: a child shell reaches the FIXTURE socket (#1105)" "displaced" "pinned"
    th_summary_and_exit
fi
assert_eq "ISOLATION: a child shell reaches the FIXTURE socket (#1105)" "pinned" "pinned"

# Attached client viewing window `other`: the incident's shape. Untargeted
# tmux commands from the cockpit resolve against THIS client's window.
start_cockpit() {   # <window-name> [no-pane]
    tx new-window -d -t t -n "$1" "$WORK/cockpit.sh ${2:-}"
    COCKPIT_PANE=$(tx list-panes -t "t:$1" -F '#{pane_id}' | awk 'NR==1')
    wait_for 15 eval 'grep -q "re-probe" <<<"$(cap)"'
    [[ "${2:-}" == no-pane ]] || wait_for 15 eval 'grep -q beta <<<"$(cap)"'   # registry rows are in
}
# TERM is set explicitly: a `tmux attach` client refuses to start without a
# usable terminal type, and a Slurm job under --export=NONE has none
# (measured: the client never attached, and the precondition below went red).
( env -u TMUX TERM=xterm-256color script -qfec "$TMUX_BIN -L $SOCK attach -t t:other" /dev/null < /dev/null > /dev/null 2>&1 & )
wait_for 10 eval '[[ -n "$(tx list-clients -F x 2>/dev/null)" ]]'
CLIENT_WIN=$(tx list-clients -F '#{window_name}' 2>/dev/null | awk 'NR==1')
assert_eq "PRECONDITION: a client is attached and viewing window 'other'" "$CLIENT_WIN" "other"

# =============================================================================
echo '=== L1: the log split opens in the cockpit window, never the viewed one ==='
# =============================================================================
start_cockpit cockpit
assert_contains "PRECONDITION: the cockpit rendered its key prompt" "$(cap)" "re-probe"
tx send-keys -t "$COCKPIT_PANE" 1
wait_for 5 eval '[[ $(panes_in cockpit) -ge 2 ]]'
assert_eq "L1: typed '1' opened ONE split in the cockpit window" "$(panes_in cockpit)" "2"
assert_eq "L1: ...and NOTHING in the window the client views" "$(panes_in other)" "1"
LOGPANE=$(tx list-panes -t t:cockpit -F '#{pane_id}' | grep -vxF "$COCKPIT_PANE")
# Without this, the "same pane" check below compares two EMPTY strings and
# passes on a cockpit that never opened a split (seen on tmux 3.4 in CI).
assert_eq "L1: PRECONDITION the split has a pane id" "$([[ "$LOGPANE" =~ ^%[0-9]+$ ]] && echo yes || echo "no ('$LOGPANE')")" "yes"
sleep 0.4
tx send-keys -t "$COCKPIT_PANE" 2
sleep 1.5
assert_eq "L1: typed '2' REUSED the split (the lookup lists the cockpit's window)" "$(panes_in cockpit)" "2"
assert_eq "L1: ...still nothing in the viewed window" "$(panes_in other)" "1"
assert_eq "L1: ...and it is the same pane, now tailing beta" \
    "$(tx list-panes -t t:cockpit -F '#{pane_id}' | grep -vxF "$COCKPIT_PANE")" "$LOGPANE"
assert_eq "L1: the client still views 'other' (no focus steal)" \
    "$(tx list-clients -F '#{window_name}' | awk 'NR==1')" "other"

# =============================================================================
echo '=== L2: a paste into the cockpit fires nothing ==='
# =============================================================================
# Ordinary prose that holds every live cockpit key: digits (follow), x (close
# the split), n/p (page), r and newlines (re-probe), q (QUIT).
PROSE="$WORK/prose.txt"
printf '%s\n' \
    'Quick note for the next run: restart 2 services, then check 1 and 3.' \
    'Please do not exit; queue the x-ray job at 09:25 and report back.' > "$PROSE"
paste_into() {   # <flags> <file>
    tx load-buffer -b P "$2" && tx paste-buffer $1 -d -b P -t "$COCKPIT_PANE"
}
paste_into -p "$PROSE"
# The MSG line lives for ONE frame (render clears it), so poll for it.
wait_for 10 eval 'grep -q "ignored [0-9]* characters" <<<"$(cap)"'
assert_contains "L2: bracketed paste — the cockpit says it ignored the input" "$(cap)" "characters of pasted/burst input"
sleep 1
assert_not_contains "L2: bracketed paste — the cockpit did NOT quit on its q" "$(cap)" "COCKPIT-EXITED"
assert_eq "L2: bracketed paste — x did not close the split, digits opened none" "$(panes_in cockpit)" "2"
assert_eq "L2: bracketed paste — nothing opened in the viewed window" "$(panes_in other)" "1"

paste_into "" "$PROSE"     # raw: no markers, newlines arrive as CR
sleep 1.5
assert_not_contains "L2: raw paste — the cockpit did NOT quit" "$(cap)" "COCKPIT-EXITED"
assert_eq "L2: raw paste — split count unchanged" "$(panes_in cockpit)" "2"
assert_eq "L2: raw paste — nothing in the viewed window" "$(panes_in other)" "1"

printf q > "$WORK/q.txt"
paste_into -p "$WORK/q.txt"   # ONE character, bracketed: only the markers betray it
sleep 1.2
assert_not_contains "L2: a one-character bracketed paste of 'q' does not quit" "$(cap)" "COCKPIT-EXITED"

# Controls: TYPED keys still act after the pastes.
# Keys act only when they arrive ALONE, so each control key gets its own
# window: on a loaded node a slow render can queue two keys sent close
# together, and two queued keys are (by design) a burst.
tx send-keys -t "$COCKPIT_PANE" Up      # a cursor key: ignored, not a command
sleep 2
# The split must be open BEFORE x, or "x closed it" is vacuous.
assert_eq "L2 control: PRECONDITION the split is still open before x" "$(panes_in cockpit)" "2"
tx send-keys -t "$COCKPIT_PANE" x
wait_for 10 eval '[[ $(panes_in cockpit) -eq 1 ]]'
assert_eq "L2 control: a typed x still closes the split" "$(panes_in cockpit)" "1"
sleep 2   # q alone, never within the burst window of x
tx send-keys -t "$COCKPIT_PANE" q
wait_for 5 eval 'grep -q COCKPIT-EXITED <<<"$(cap)"'
assert_contains "L2 control: a typed q still quits" "$(cap)" "COCKPIT-EXITED rc=0"
tx kill-window -t t:cockpit

# =============================================================================
echo '=== L1b: no $TMUX_PANE -> no split anywhere ==='
# =============================================================================
# Driven through the sourced follow_log: the full cockpit never gets this far
# without $TMUX_PANE, because its wrong-launch guard (which excludes its own
# pane BY $TMUX_PANE) then mistakes itself for a peer and refuses (rc 4).
cat > "$WORK/l1b.sh" <<L1B
#!/usr/bin/env bash
unset BASH_ENV TMUX_PANE
export PATH=$(printf '%q' "$WORK/bin:$PATH") NEXUS_ROOT=$(printf '%q' "$ROOT")
source $(printf '%q' "$ROOT/monitor/svc.sh")
follow_log alpha $(printf '%q' "$ROOT/logs/alpha.log")
printf 'L1B-DONE split=[%s] follow=[%s] msg=[%s]\n' "\$SVC_LOG_PANE" "\$SVC_FOLLOW" "\$MSG" > $(printf '%q' "$WORK/l1b.out")
sleep 600
L1B
chmod +x "$WORK/l1b.sh"
tx new-window -d -t t -n l1b "$WORK/l1b.sh"
wait_for 15 eval '[[ -s "$WORK/l1b.out" ]]'
L1B_OUT=$(cat "$WORK/l1b.out" 2>/dev/null)
assert_contains "L1b: PRECONDITION follow_log ran" "$L1B_OUT" "L1B-DONE"
assert_eq "L1b: no split in the driver's window" "$(panes_in l1b)" "1"
assert_eq "L1b: no split in the viewed window" "$(panes_in other)" "1"
assert_contains "L1b: no pane recorded, no follow claimed" "$L1B_OUT" "split=[] follow=[]"
assert_contains "L1b: the message says why" "$L1B_OUT" "log split NOT opened"
tx kill-window -t t:l1b

# =============================================================================
echo '=== L3: paste-followup.sh refuses a non-agent pane before pasting ==='
# =============================================================================
# An "agent": a copy of cat whose exe basename is `claude` (the identity test
# reads /proc/<pid>/exe, so a symlink or a script named claude would NOT pass).
mkdir -p "$WORK/agentbin"
cp "$(command -v cat)" "$WORK/agentbin/claude"
tx new-window -d -t t -n agentw "$WORK/agentbin/claude"
tx new-window -d -t t -n shellw "$(command -v cat)"
# The production shape: the agent is a GRANDCHILD of the pane process
# (login shell -> launcher -> claude), so the verdict must walk the tree. The
# trailing `; :` stops bash from exec-ing its last command away, keeping both
# intermediate shells alive.
tx new-window -d -t t -n agentnest "bash -c $(printf '%q' "bash -c $(printf '%q' "$WORK/agentbin/claude; :"); :")"
sleep 0.5
PF_STATE="$WORK/state"; mkdir -p "$PF_STATE"
pf() {
    env -u BASH_ENV NEXUS_STATE_DIR="$PF_STATE" NEXUS_CC_HOME="$WORK/cc" PASTE_NG_BIN=/bin/true \
        bash "$MON/paste-followup.sh" "$@" 2>&1
}
printf 'cpg-fixture INERT TEST DATA (your-org/nexus-code#2016)\n' > "$WORK/msg.txt"

out=$(pf shellw --file "$WORK/msg.txt" --no-enter); rc=$?
assert_rc "L3: non-agent pane (cat) -> rc 5" "$rc" 5
assert_contains "L3: ...names the refusal" "$out" "REFUSED"
assert_contains "L3: ...says nothing was pasted" "$out" "NOTHING WAS PASTED"
sleep 0.5
assert_not_contains "L3: ...and the pane received no byte" "$(tx capture-pane -p -t t:shellw)" "cpg-fixture"
assert_eq "L3: ...and no ledger row was stamped" \
    "$(awk -F'\t' '$1 == "shellw"' "$PF_STATE/machine-input.tsv" 2>/dev/null | wc -l | tr -d ' ')" "0"

out=$(pf agentw --file "$WORK/msg.txt" --no-enter); rc=$?
assert_rc "L3: agent pane (exe basename claude) -> pasted, rc 0" "$rc" 0
wait_for 3 eval 'grep -q cpg-fixture <<<"$(tx capture-pane -p -t t:agentw)"'
assert_contains "L3: ...the bytes arrived" "$(tx capture-pane -p -t t:agentw)" "cpg-fixture"

out=$(pf agentnest --file "$WORK/msg.txt" --no-enter); rc=$?
assert_rc "L3: agent two levels below the pane process (shell -> launcher -> claude) -> pasted, rc 0" "$rc" 0
wait_for 3 eval 'grep -q cpg-fixture <<<"$(tx capture-pane -p -t t:agentnest)"'
assert_contains "L3: ...the bytes arrived in the nested agent's pane" "$(tx capture-pane -p -t t:agentnest)" "cpg-fixture"

out=$(pf shellw --file "$WORK/msg.txt" --no-enter --force-raw); rc=$?
assert_rc "L3: --force-raw pastes into the non-agent pane, rc 0" "$rc" 0
wait_for 3 eval 'grep -q cpg-fixture <<<"$(tx capture-pane -p -t t:shellw)"'
assert_contains "L3: ...the bytes arrived" "$(tx capture-pane -p -t t:shellw)" "cpg-fixture"

# Could-not-tell is NOT rc 5: a tmux that will not describe the pane makes the
# check INDETERMINATE, which is said on stderr and does not refuse (the #745
# guard after it fails closed on a tmux that cannot list panes).
mkdir -p "$WORK/failbin"
cat > "$WORK/failbin/tmux" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ "\$a" == *'#{pane_dead}|#{pane_current_command}'* ]] && exit 1; done
exec $(printf '%q' "$WORK/bin/tmux") "\$@"
EOF
chmod +x "$WORK/failbin/tmux"
out=$(PATH="$WORK/failbin:$PATH" pf shellw --file "$WORK/msg.txt" --no-enter); rc=$?
assert_rc "L3: undeterminable pane -> not refused as non-agent (rc 0, not 5)" "$rc" 0
assert_contains "L3: ...and says the check was INDETERMINATE, not passed" "$out" "INDETERMINATE, not passed"

tx kill-server 2>/dev/null
# Every case above runs unconditionally (the SKIP paths exit 77 before the
# first assertion), so the total is exact.
EXPECTED_ASSERTIONS=39
assert_eq "assertion TOTAL matches the EXPECTED total" "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS"
th_summary_and_exit
