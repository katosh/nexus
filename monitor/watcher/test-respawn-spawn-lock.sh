#!/usr/bin/env bash
# test-respawn-spawn-lock.sh — ONE orchestrator spawn at a time, across every
# spawner (your-org/nexus-code#1937 F4).
#
# WHY THIS EXISTS. `_respawn_spawn_window` (monitor/watcher/_respawn.sh) is the
# primitive every orchestrator spawn reaches: the watcher's absent-target
# respawn (scheduler or startup target guard) and spawn-fresh-orchestrator.sh
# (bootstrap-recover step 1b with --if-absent, and the liveness path). Before
# #1937 they shared no exclusion, so two spawners could both pass the verify
# and both `new-window`, or the second could kill the first's still-booting
# window as an "impostor". The fix is a flock held across the whole section
# plus a bounded spawn record. These arms pin both, in both orders, under real
# concurrency (a barrier), and pin each failure direction: a dead holder, a
# busy lock, an unavailable lock, an expired or dead record.
#
# A SUITE OF ITS OWN, deliberately: its arms are mutation-proven
# (monitor/mutation-gate.sh --subject monitor/watcher/_respawn.sh), and
# test-respawn.sh carries timing-sensitive typed-retry arms that flake at load
# ~90, which leaves the gate no green baseline to mutate against.
#
# Run: bash monitor/watcher/test-respawn-spawn-lock.sh
# Hermetic: a stateful tmux STUB on PATH (no tmux server is touched); each
# fake pane is a `sleep` this suite starts and kills by recorded pid.

set -uo pipefail

# shellcheck source=monitor/watcher/_test_helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"

PASS=0; FAIL=0; SKIP=0

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ -r "$_test_dir/_respawn.sh" ]] || th_abort "_respawn.sh not readable at $_test_dir/_respawn.sh"
command -v flock >/dev/null 2>&1 || th_abort "flock(1) is required: the lock under test is a flock"

WORK=$(mktemp -d -t nexus-spawn-lock-XXXXXX)
trap '_ft_reset 2>/dev/null; rm -rf "$WORK"' EXIT
FAKE_NEXUS="$WORK/nexus"
mkdir -p "$FAKE_NEXUS/monitor/.state"

# --- your-org/nexus-code#1937 F4: ONE spawn at a time, across spawners -----
#
# Every orchestrator spawn reaches `_respawn_spawn_window`: the watcher's
# absent-target respawn (scheduler or startup target guard) and
# spawn-fresh-orchestrator.sh (bootstrap-recover step 1b, now `--if-absent`,
# and the liveness path). They shared no exclusion: the verify and the
# `new-window` were a check-then-act, and a window spawned moments ago reads
# as an impostor (its launcher has not exec'd claude yet, so no marker in
# /proc environ) and is killed and replaced. These arms drive the REAL
# function against a STATEFUL tmux stub: it models windows with a fake pane
# PROCESS each (so the verify's /proc reads see a real pid), kills them on
# kill-window, and can hold `new-window` at a barrier until N spawners have
# arrived — which turns "two spawners both passed the verify" from a timing
# accident into a deterministic arm.
echo '=== #1937 F4: the orchestrator spawn lock and the spawn record ==='
# Bounded below the production default (120 s) so a defect that leaves the
# lock held costs this suite seconds, not minutes; still far above the
# concurrent arm's 6 s barrier.
export MONITOR_RESPAWN_SPAWN_LOCK_WAIT=30
FT="$WORK/f4"
FT_BIN="$FT/bin"
mkdir -p "$FT_BIN" "$FT/state"
cat > "$FT_BIN/tmux" <<'FTSTUB'
#!/bin/bash
# Stateful tmux stub for #1937 F4. State: $FT_DIR/windows, one row per window:
#   <@id>|<name>|<pane_pid>|<dead>
d="$FT_DIR"
printf '%s\n' "$*" >> "$d/calls"
case "$1" in
    list-windows)
        while IFS='|' read -r id name pid dead; do printf '%s\n' "$name"; done < "$d/windows"
        ;;
    list-panes)
        fmt="${*: -1}"
        while IFS='|' read -r id name pid dead; do
            case "$fmt" in
                '#{window_id}|#{window_name}|#{pane_dead}')       printf '%s|%s|%s\n' "$id" "$name" "$dead" ;;
                '#{pane_pid}|#{window_id}|#{window_name}|#{pane_dead}') printf '%s|%s|%s|%s\n' "$pid" "$id" "$name" "$dead" ;;
            esac
        done < "$d/windows"
        ;;
    new-window)
        name=""; prev=""
        for a in "$@"; do [[ "$prev" == "-n" ]] && name="$a"; prev="$a"; done
        if [[ -f "$d/barrier" ]]; then
            echo x >> "$d/arrivals"
            for (( i = 0; i < 60; i++ )); do
                (( $(wc -l < "$d/arrivals") >= $(cat "$d/barrier") )) && break
                sleep 0.1
            done
        fi
        # The fake pane: a booting launcher (no orchestrator marker). It
        # inherits whatever fds THIS client was given, which is the point of
        # the lock-fd arm: a leaked lock fd would pin the lock here.
        sleep 600 </dev/null >/dev/null 2>&1 &
        pid=$!
        echo "$pid" >> "$d/pane-pids"
        n=$(( $(cat "$d/next-id" 2>/dev/null || echo 1) ))
        echo $(( n + 1 )) > "$d/next-id"
        printf '@%s|%s|%s|0\n' "$n" "$name" "$pid" >> "$d/windows"
        echo "spawn $name @$n" >> "$d/events"
        printf '@%s\n' "$n"
        ;;
    kill-window)
        t="${3:-}"
        # Builtins only (no awk): tmux-shim-gate3-safety proves a planted stub is
        # a mock by its command words, and default-denies an external it cannot
        # name as non-executing.
        hit="" keep=""
        while IFS='|' read -r id name pid dead; do
            if [[ -z "$hit" && ( "$id" == "$t" || "$name" == "$t" ) ]]; then
                hit="$id|$name|$pid"
            else
                printf -v keep '%s%s|%s|%s|%s\n' "$keep" "$id" "$name" "$pid" "$dead"
            fi
        done < "$d/windows"
        if [[ -n "$hit" ]]; then
            IFS='|' read -r id name pid <<<"$hit"
            kill "$pid" 2>/dev/null
            printf '%s' "$keep" > "$d/windows.tmp" && mv "$d/windows.tmp" "$d/windows"
            echo "kill $name $id" >> "$d/events"
        fi
        ;;
    *) : ;;
esac
exit 0
FTSTUB
chmod +x "$FT_BIN/tmux"

# _ft_reset: an empty board. _ft_spawn <force>: one call of the REAL
# _respawn_spawn_window in a child shell, rc on stdout, stderr appended to
# $FT/stderr.
_ft_reset() {
    if [[ -f "$FT/pane-pids" ]]; then
        while IFS= read -r p; do kill "$p" 2>/dev/null; done < "$FT/pane-pids"
        # Bounded: a dying pane must be gone before the next arm (or the
        # suite's own rm -rf) runs, or NFS leaves a busy .nfs file behind.
        while IFS= read -r p; do
            for (( _i = 0; _i < 20; _i++ )); do kill -0 "$p" 2>/dev/null || break; sleep 0.1; done
        done < "$FT/pane-pids"
    fi
    rm -f "$FT"/windows "$FT"/calls "$FT"/events "$FT"/arrivals "$FT"/barrier \
          "$FT"/next-id "$FT"/pane-pids "$FT"/stderr "$FT"/state/orchestrator-spawn.*
    : > "$FT/windows"
}
_ft_spawn() {
    local force="$1" rc=0
    (
        FT_DIR="$FT" PATH="$FT_BIN:$PATH" NEXUS_ROOT="$FAKE_NEXUS" \
        NEXUS_STATE_DIR="$FT/state" MONITOR_VERIFY_REPROBE_SECONDS=0
        export FT_DIR PATH NEXUS_ROOT NEXUS_STATE_DIR MONITOR_VERIFY_REPROBE_SECONDS
        # shellcheck source=_respawn.sh
        . "$_test_dir/_respawn.sh"
        _respawn_spawn_window orchestrator "$FAKE_NEXUS" /bin/true "$force" 0
    ) 2>>"$FT/stderr" || rc=$?
    printf '%s\n' "$rc"
}
_ft_count() { if [[ -f "$FT/events" ]]; then grep -c "^$1 " "$FT/events" || true; else echo 0; fi; }
_ft_windows() { grep -c '|orchestrator|' "$FT/windows" || true; }

# Order A: the watcher's absent-target respawn spawns first, then a second
# absence-premised spawner (spawn-fresh --if-absent from bootstrap-recover)
# arrives while the first window is still booting.
_ft_reset
rc1=$(_ft_spawn 0); rc2=$(_ft_spawn 0)
assert_eq "order A: the first absence-premised spawn creates the window" "$rc1" "0"
assert_eq "order A: the second one aborts (rc 5) instead of replacing it" "$rc2" "5"
assert_eq "order A: …so exactly ONE window was created" "$(_ft_count spawn)" "1"
assert_eq "order A: …and NOTHING was killed" "$(_ft_count kill)" "0"
assert_contains "order A: the abort names the spawn record" "$(cat "$FT/stderr")" "window-just-spawned"

# Order B: the same pair the other way round is the same primitive under the
# lock, so the outcome must not depend on who came first. Here the first is
# the spawn-fresh --if-absent caller and the second the watcher; then the
# window DIES (the launcher refused) and the record must no longer veto.
_ft_reset
rc1=$(_ft_spawn 0); rc2=$(_ft_spawn 0)
assert_eq "order B: first spawn rc 0, second rc 5" "$rc1/$rc2" "0/5"
assert_eq "order B: …exactly ONE window" "$(_ft_windows)" "1"
sed -i 's/|0$/|1/' "$FT/windows"
rc3=$(_ft_spawn 0)
assert_eq "bounded veto: a DEAD recorded pane no longer vetoes (rc 0)" "$rc3" "0"
assert_eq "bounded veto: …the corpse was replaced, not stacked (1 kill, 2 spawns)" \
    "$(_ft_count kill)/$(_ft_count spawn)" "1/2"

# The TTL bound: an expired record does not veto (the verify then decides, and
# with this marker-less pane it reads an impostor, as before #1937).
_ft_reset
rc1=$(_ft_spawn 0)
printf '%s %s\n' "@1" "$(( $(date +%s) - 500 ))" > "$FT/state/orchestrator-spawn.last"
rc2=$(_ft_spawn 0)
assert_eq "bounded veto: an EXPIRED record does not veto (rc 0, pre-#1937 verify decides)" "$rc1/$rc2" "0/0"

# Concurrent: both spawners pass every check before either window exists. The
# barrier holds `new-window` until TWO spawners reach it or 6 s pass. Without
# the lock both arrive and both create; with it the second waits on the lock,
# the first gives up on the barrier, and the second's checks then see the
# first window.
_ft_reset
echo 2 > "$FT/barrier"
( _ft_spawn 0 > "$FT/rc-a" ) & pa=$!
( _ft_spawn 0 > "$FT/rc-b" ) & pb=$!
wait "$pa" "$pb"
assert_eq "concurrent: exactly ONE window after two simultaneous spawns" "$(_ft_windows)" "1"
assert_eq "concurrent: …one created it (rc 0) and one aborted (rc 5)" \
    "$(sort "$FT/rc-a" "$FT/rc-b" | tr '\n' '/')" "0/5/"
assert_eq "concurrent: …nothing was killed" "$(_ft_count kill)" "0"

# The lock fd must not leak into what tmux starts: the fake pane above is a
# child of the stub CLIENT and would pin a leaked lock for 600 s, and the
# second spawn would then time out BUSY rather than see the record.
_ft_reset
rc1=$(_ft_spawn 0)
rc2=$(MONITOR_RESPAWN_SPAWN_LOCK_WAIT=2 _ft_spawn 0)
assert_eq "the lock fd is not inherited by tmux's children (second spawn sees the record: rc 5, not BUSY 3)" "$rc2" "5"

# BUSY: a live holder outlasts the wait. Nothing is killed or spawned, rc 3.
_ft_reset
( flock -x 9; sleep 4 ) 9>>"$FT/state/orchestrator-spawn.lock" & holder=$!
sleep 1
rc1=$(MONITOR_RESPAWN_SPAWN_LOCK_WAIT=1 _ft_spawn 1)
wait "$holder"
assert_eq "BUSY lock: rc 3, nothing spawned, nothing killed" \
    "$rc1/$(_ft_count spawn)/$(_ft_count kill)" "3/0/0"
assert_contains "BUSY lock: …and it says so" "$(cat "$FT/stderr")" "spawn lock BUSY"

# UNAVAILABLE: the lock cannot be taken at all (here: no state dir). The spawn
# proceeds WITHOUT exclusion, loudly — refusing would leave no orchestrator.
_ft_reset
rc1=$(
    FT_DIR="$FT" PATH="$FT_BIN:$PATH" NEXUS_ROOT="$FAKE_NEXUS" \
    NEXUS_STATE_DIR="$FT/no-such-dir" MONITOR_VERIFY_REPROBE_SECONDS=0
    export FT_DIR PATH NEXUS_ROOT NEXUS_STATE_DIR MONITOR_VERIFY_REPROBE_SECONDS
    . "$_test_dir/_respawn.sh"
    _respawn_spawn_window orchestrator "$FAKE_NEXUS" /bin/true 0 0 2>>"$FT/stderr"
    echo "$?"
)
assert_eq "UNAVAILABLE lock: the spawn still happens (fail OPEN: rc 0, one window)" \
    "$rc1/$(_ft_windows)" "0/1"
assert_contains "UNAVAILABLE lock: …loudly" "$(cat "$FT/stderr")" "spawn lock UNAVAILABLE"

# The FORCED path (the liveness state machine: a live-but-wedged orchestrator)
# keeps its premise: it replaces the window even right after a spawn, and the
# lock still leaves exactly one.
_ft_reset
rc1=$(_ft_spawn 0); rc2=$(_ft_spawn 1)
assert_eq "forced replace is unchanged: rc 0 then rc 0, ONE window (1 kill, 2 spawns)" \
    "$rc1/$rc2/$(_ft_windows)/$(_ft_count kill)/$(_ft_count spawn)" "0/0/1/1/2"
_ft_reset
unset MONITOR_RESPAWN_SPAWN_LOCK_WAIT


# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
EXPECTED=19
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi

th_summary_and_exit
