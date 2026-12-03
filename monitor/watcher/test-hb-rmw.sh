#!/usr/bin/env bash
# Tests for monitor/_hb_rmw.sh — the ONE locked read-modify-rename every
# writer of a worker heartbeat goes through (your-org/nexus-code#1935).
#
# PART A drives the four REAL writers concurrently (the async-launch hook,
# `worker-heartbeat.sh busy`, declare-wait.sh, declare-no-wait.sh) in the
# shapes measured losing rows at 0ef9b7af, 10 trials each:
#   A1 six concurrent launch-hook fires         kept 6/6 in 0/10 trials
#   A2 one launch beside three `busy` ticks     LOST the wait in 3/10
#   A3 launch-hook + declare-wait               10/10 (declare-wait starts slowly)
#   A4 a dismissal racing a launch              RESURRECTED the dismissed row 1/10
# Every case here must keep every row in every trial.
#
# PART B unit-tests the helper: where the lock lives, re-entrancy, a dead
# holder, and the compare-and-swap fallback on a lock timeout (verified,
# retried after a concurrent change, and UNVERIFIED -> rc 75), which must
# never be silent.
#
# Run: bash monitor/watcher/test-hb-rmw.sh

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_repo_root=$(cd "$_test_dir/../.." && pwd)
# shellcheck source=/dev/null
. "$_test_dir/_test_helpers.sh"

HOOK="$_repo_root/monitor/hooks/async-launch-detect.sh"
WHB="$_repo_root/monitor/worker-heartbeat.sh"
DW="$_repo_root/monitor/declare-wait.sh"
DNW="$_repo_root/monitor/declare-no-wait.sh"
HELPER="$_repo_root/monitor/_hb_rmw.sh"

PASS=0; FAIL=0; SKIP=0
ok()  { printf '  PASS: %s\n' "$1"; _th_pass; }
bad() { printf '  FAIL: %s — %s\n' "$1" "$2" >&2; _th_fail; }

command -v jq >/dev/null 2>&1 || { th_skip "all" "jq missing"; th_summary_and_exit; }
command -v flock >/dev/null 2>&1 || { th_skip "all" "flock missing"; th_summary_and_exit; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-hb-rmw.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Hermetic: the lock directory is the suite's own, so nothing lands in
# /dev/shm and no lock is shared with a live worker.
export NEXUS_HB_LOCK_DIR="$WORK/locks"
export MONITOR_LONGJOB_AUTO_WATCH=false
export NEXUS_ASYNC_PATTERNS="$_repo_root/monitor/async-launch-patterns.conf"
export NEXUS_WORKER_WINDOW=w1
unset NEXUS_ROOT

TRIALS="${TEST_HB_RMW_TRIALS:-5}"

payload() {
    printf '{"tool_name":"Bash","tool_use_id":"toolu_%s","tool_input":{"command":"sbatch job%s.sh"},"tool_response":{"stdout":"Submitted batch job %s\\n"}}' "$1" "$1" "$1"
}
fire_hook() { payload "$1" | bash "$HOOK" >/dev/null 2>&1; }
fire_busy() {
    printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s1"}' \
        | bash "$WHB" busy >/dev/null 2>&1
}
hbf() { printf '%s/heartbeat/w1.json' "$NEXUS_STATE_DIR"; }
ids_of() {   # <kind> → sorted comma-joined ids in external_waits
    jq -r --arg k "$1" '[.external_waits[]? | select(.kind==$k) | .id] | sort | join(",")' "$(hbf)" 2>/dev/null
}
fresh_state() { export NEXUS_STATE_DIR="$WORK/$1"; mkdir -p "$NEXUS_STATE_DIR/heartbeat"; }

echo "=== PART A: the real writers, concurrently ($TRIALS trials each) ==="
# TEST_HB_RMW_TRIALS=0 skips these timing-dependent cases (for a mutation run
# that needs an exact flip set); the forced interleavings below always run.
if (( TRIALS > 0 )); then

good=0; seen=""
for (( t = 1; t <= TRIALS; t++ )); do
    fresh_state "a1.$t"
    for i in 1 2 3 4 5 6; do fire_hook "123456$i" & done; wait
    n=$(jq '[.external_waits[]? | select(.kind=="slurm")] | length' "$(hbf)" 2>/dev/null)
    seen+="${n:-0} "; [[ "$n" == 6 ]] && good=$(( good + 1 ))
done
L="A1 six concurrent launch-hook fires keep 6/6 rows in every trial"
(( good == TRIALS )) && ok "$L ($seen)" || bad "$L" "kept per trial: $seen (want 6 each)"

good=0; seen=""
for (( t = 1; t <= TRIALS; t++ )); do
    fresh_state "a2.$t"
    fire_busy
    fire_hook 1234561 & fire_busy & fire_busy & fire_busy & wait
    r=$(ids_of slurm); seen+="${r:-none} "; [[ "$r" == 1234561 ]] && good=$(( good + 1 ))
    # and the tick's own fields survived the hook's rewrite
    [[ "$(jq -r '.state // empty' "$(hbf)" 2>/dev/null)" == busy ]] || seen+="(no-state) "
done
L="A2 a launch beside three concurrent busy ticks keeps its wait"
(( good == TRIALS )) && ok "$L ($seen)" || bad "$L" "per trial: $seen (want 1234561 each)"

good=0; seen=""
for (( t = 1; t <= TRIALS; t++ )); do
    fresh_state "a3.$t"
    fire_busy
    fire_hook 1234561 &
    bash "$DW" asyncrun ar-0123456789ab "test wait" >/dev/null 2>&1 &
    fire_busy &
    wait
    a=$(ids_of slurm); b=$(ids_of asyncrun); seen+="${a:-_}/${b:-_} "
    [[ "$a" == 1234561 && "$b" == ar-0123456789ab ]] && good=$(( good + 1 ))
done
L="A3 launch hook + declare-wait + a busy tick keep both waits"
(( good == TRIALS )) && ok "$L ($seen)" || bad "$L" "per trial: $seen"

good=0; seen=""
for (( t = 1; t <= TRIALS; t++ )); do
    fresh_state "a4.$t"
    fire_busy; fire_hook 1234561
    bash "$DNW" slurm 1234561 >/dev/null 2>&1 & fire_hook 1234562 & fire_busy & wait
    a=$(ids_of slurm)
    d=$(jq -r '[.dismissed_waits[]? | .id] | join(",")' "$(hbf)" 2>/dev/null)
    seen+="${a:-none}|${d:-none} "
    [[ "$a" == 1234562 && "$d" == 1234561 ]] && good=$(( good + 1 ))
done
L="A4 a dismissal racing a launch: dismissed row stays dismissed, new row kept"
(( good == TRIALS )) && ok "$L ($seen)" || bad "$L" "per trial waits|dismissed: $seen (want 1234562|1234561)"
else
    th_skip "A1-A4 concurrent trials" "TEST_HB_RMW_TRIALS=0"
fi

echo "=== PART A-det: forced interleavings (one writer parked after its read) ==="
# The concurrent cases above are real detectors, but their power depends on
# timing: under a mutant that drops the lock, A3 and A4 lost rows in a quarter
# of trials and A2 in none of 20. These cases force the interleaving instead.
# A `jq` shim, on PATH for ONE writer only, parks that writer at the first jq
# call whose arguments contain $HB_GATE_PAT — a call made AFTER the writer has
# read the heartbeat — until the suite releases it. The second writer runs
# while the first is parked. Unlocked, the parked writer then renames content
# computed from the old read over the second writer's row; locked, the second
# writer waits for the lock and reads the first writer's result.
REAL_JQ=$(command -v jq)
GATE_BIN="$WORK/gate-bin"; mkdir -p "$GATE_BIN"
cat > "$GATE_BIN/jq" <<SHIM
#!/usr/bin/env bash
if [[ -n "\${HB_GATE_DIR:-}" && -n "\${HB_GATE_PAT:-}" && "\$*" == *"\$HB_GATE_PAT"* && ! -e "\$HB_GATE_DIR/reached" ]]; then
    : > "\$HB_GATE_DIR/reached"
    for _ in \$(seq 1 300); do [[ -e "\$HB_GATE_DIR/go" ]] && break; sleep 0.1; done
fi
exec "$REAL_JQ" "\$@"
SHIM
chmod +x "$GATE_BIN/jq"

# _parked <pattern> <first-writer-fn> <second-writer-fn>: run the first with the
# gate, wait until it is parked, run the second in the background, give it time
# to finish if nothing holds it, release the first, wait for both.
_parked() {
    local g="$WORK/gate.$RANDOM$RANDOM" first second t
    mkdir -p "$g"
    ( export HB_GATE_DIR="$g" HB_GATE_PAT="$1"; PATH="$GATE_BIN:$PATH"; "$2" ) & first=$!
    for t in $(seq 1 300); do [[ -e "$g/reached" ]] && break; sleep 0.1; done
    if [[ ! -e "$g/reached" ]]; then : > "$g/go"; wait "$first"; return 2; fi
    "$3" & second=$!
    sleep 1.5
    : > "$g/go"
    wait "$first" "$second"
    return 0
}
_w_hook1()  { fire_hook 1234561; }
_w_hook2()  { fire_hook 1234562; }
_w_busy()   { fire_busy; }
_w_dwait()  { bash "$DW" asyncrun ar-0123456789ab "test wait" >/dev/null 2>&1; }

# A1d a launch hook parked after its read; a second launch lands meanwhile.
fresh_state a1d; fire_busy
L="A1d a launch landing while another launch is mid-update keeps both rows"
if _parked 'as $fresh' _w_hook1 _w_hook2; then
    r=$(ids_of slurm)
    [[ "$r" == 1234561,1234562 ]] && ok "$L ($r)" || bad "$L" "slurm ids: '${r:-none}' (want 1234561,1234562)"
else
    bad "$L" "the first writer never reached the gate (shim pattern no longer matches)"
fi

# A2d the busy tick parked after its read; a launch lands meanwhile. This is the
# shape that runs on every Bash call: the tick and the hook fire together.
fresh_state a2d; fire_busy
L="A2d a launch landing while the busy tick is mid-update keeps its wait"
if _parked '.external_waits // []' _w_busy _w_hook1; then
    r=$(ids_of slurm)
    [[ "$r" == 1234561 ]] && ok "$L ($r)" || bad "$L" "slurm ids: '${r:-none}' (want 1234561)"
else
    bad "$L" "the busy tick never reached the gate (shim pattern no longer matches)"
fi

# A3d the busy tick parked after its read; declare-wait lands meanwhile.
fresh_state a3d; fire_busy
L="A3d a declare-wait landing while the busy tick is mid-update keeps its wait"
if _parked '.external_waits // []' _w_busy _w_dwait; then
    r=$(ids_of asyncrun)
    [[ "$r" == ar-0123456789ab ]] && ok "$L ($r)" || bad "$L" "asyncrun ids: '${r:-none}'"
else
    bad "$L" "the busy tick never reached the gate (shim pattern no longer matches)"
fi

echo "=== PART B: the helper ==="
# shellcheck source=/dev/null
. "$HELPER"
# B1 the default lock directory is host-local tmpfs, never the state dir.
fresh_state b1
lp=$( unset NEXUS_HB_LOCK_DIR; _hb_rmw_lock_path "$(hbf)" )
case "$lp" in
    /dev/shm/nexus-hb-locks-"$EUID"/*|/tmp/nexus-hb-locks-"$EUID"/*)
        ok "B1 default lock path is host-local ($lp)" ;;
    *)  bad "B1 default lock path is host-local" "got '$lp'" ;;
esac
[[ "$lp" != "$NEXUS_STATE_DIR"* ]] || bad "B1b lock beside the heartbeat" "$lp"

# B2 two spellings of one heartbeat take ONE lock.
ln -s "$WORK/b1" "$WORK/b1-link"
l1=$(_hb_rmw_lock_path "$WORK/b1/heartbeat/w1.json")
l2=$(_hb_rmw_lock_path "$WORK/b1-link/heartbeat/w1.json")
l3=$(_hb_rmw_lock_path "$WORK/b1/heartbeat/../heartbeat/w1.json")
[[ -n "$l1" && "$l1" == "$l2" && "$l1" == "$l3" ]] \
    && ok "B2 symlinked and dotted spellings share one lock" \
    || bad "B2 symlinked and dotted spellings share one lock" "'$l1' '$l2' '$l3'"
l4=$(_hb_rmw_lock_path "$WORK/b1/heartbeat/w2.json")
[[ "$l4" != "$l1" ]] && ok "B2b another window takes another lock" || bad "B2b another window takes another lock" "$l4"

# A test update: append <tag> to .log, idempotently.
_t_add() {   # <out> <tag>
    local cur; cur=$(cat "$T_FILE" 2>/dev/null); [[ -n "$cur" ]] || cur='{}'
    printf '%s' "$cur" | jq -c --arg t "$2" '.log = (((.log // []) - [$t]) + [$t])' > "$1"
}
T_FILE="$WORK/b/heartbeat/w1.json"; mkdir -p "$WORK/b/heartbeat"

# B3 re-entrancy: a writer nested inside a locked section does not wait on itself.
_t_nested() {   # <out>
    hb_rmw "$T_FILE" nested _t_add inner || return 9
    _t_add "$1" outer
}
start=$SECONDS
NEXUS_HB_LOCK_WAIT=3 hb_rmw "$T_FILE" outer _t_nested 2>"$WORK/b3.err"; rc=$?
el=$(( SECONDS - start ))
if (( rc == 0 && el < 3 )) && [[ "$(jq -c .log "$T_FILE")" == '["inner","outer"]' ]] \
   && [[ ! -s "$WORK/b3.err" ]]; then
    ok "B3 nested writer completes without waiting on itself (${el}s, no fallback)"
else
    bad "B3 nested writer completes without waiting on itself" "rc=$rc elapsed=${el}s log=$(jq -c .log "$T_FILE" 2>&1) err=$(head -c 300 "$WORK/b3.err")"
fi

# B4 a holder that DIES releases the lock: the next writer takes it, no fallback.
lock=$(_hb_rmw_lock_path "$T_FILE")
# The holder is a subshell that takes the lock on its own fd and then EXECS
# sleep, so the one process holding the lock is the one we kill. (`flock F cmd`
# would hand the fd to cmd, and killing flock would release nothing.)
hold_lock() {
    ( exec 9>>"$lock" && flock 9 && exec sleep 60 ) & holder=$!
    for _ in $(seq 1 50); do flock -n "$lock" true 2>/dev/null || return 0; sleep 0.1; done
    return 1
}
drop_lock() { kill -KILL "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; }
hold_lock || bad "B4 setup" "could not take the lock for the holder"
drop_lock
NEXUS_HB_LOCK_WAIT=5 hb_rmw "$T_FILE" b4 _t_add after-kill 2>"$WORK/b4.err"; rc=$?
(( rc == 0 )) && [[ ! -s "$WORK/b4.err" ]] && jq -e '.log | index("after-kill")' "$T_FILE" >/dev/null \
    && ok "B4 a SIGKILLed holder's lock is released by the kernel" \
    || bad "B4 a SIGKILLed holder's lock is released by the kernel" "rc=$rc err=$(head -c 300 "$WORK/b4.err")"

# B5–B7 hold the lock with the same holder to force a timeout.
tsv="$WORK/b/hb-lock-fallback.tsv"

# B5 lock timeout → compare-and-swap, verified, and LOUD (stderr + tsv row).
: > "$tsv"
if hold_lock; then
    NEXUS_HB_LOCK_WAIT=1 hb_rmw "$T_FILE" b5-writer _t_add during-timeout 2>"$WORK/b5.err"; rc=$?
    drop_lock
    if (( rc == 0 )) && jq -e '.log | index("during-timeout")' "$T_FILE" >/dev/null \
       && command grep -qF 'WITHOUT the lock' "$WORK/b5.err" \
       && [[ "$(awk -F'\t' '$2=="b5-writer"{print $5}' "$tsv")" == "present on read-back (attempt 1)" ]]; then
        ok "B5 timeout falls back to CAS, lands the update, says so on stderr and in the tsv"
    else
        bad "B5 timeout falls back to CAS, lands the update, says so on stderr and in the tsv" "rc=$rc err=$(head -c 300 "$WORK/b5.err") tsv=$(cat "$tsv")"
    fi
else
    drop_lock; bad "B5 setup" "could not take the lock for the holder"
fi

# B6 a concurrent change between read and rename is refused, then retried.
_t_racy() {   # <out> <tag>: on the FIRST call another writer lands a write mid-update
    if [[ ! -e "$WORK/b6.once" ]]; then
        : > "$WORK/b6.once"
        jq -c '.log = ((.log // []) + ["interloper"])' "$T_FILE" > "$T_FILE.i" && mv -f "$T_FILE.i" "$T_FILE"
        sleep 0.05   # sub-second mtime, but make the identity change unmistakable
    fi
    _t_add "$1" "$2"
}
: > "$tsv"; rm -f "$WORK/b6.once"
if hold_lock; then
    NEXUS_HB_LOCK_WAIT=1 hb_rmw "$T_FILE" b6-writer _t_racy mine 2>"$WORK/b6.err"; rc=$?
    drop_lock
    lg=$(jq -c .log "$T_FILE")
    if (( rc == 0 )) && jq -e '(.log | index("interloper")) and (.log | index("mine"))' "$T_FILE" >/dev/null \
       && [[ "$(awk -F'\t' '$2=="b6-writer"{print $5}' "$tsv")" == "present on read-back (attempt 2)" ]]; then
        ok "B6 a write that lands mid-update is not overwritten: retried, both kept ($lg)"
    else
        bad "B6 a write that lands mid-update is not overwritten" "rc=$rc log=$lg tsv=$(cat "$tsv")"
    fi
else
    drop_lock; bad "B6 setup" "could not take the lock"
fi

# B7 an update that never reaches a fixpoint is UNVERIFIED, rc 75, never silent.
_t_counter() {   # <out>: not idempotent, so the read-back can never confirm it
    jq -c '.n = ((.n // 0) + 1)' "$T_FILE" > "$1"
}
: > "$tsv"
if hold_lock; then
    NEXUS_HB_LOCK_WAIT=1 NEXUS_HB_CAS_TRIES=2 hb_rmw "$T_FILE" b7-writer _t_counter 2>"$WORK/b7.err"; rc=$?
    drop_lock
    if (( rc == 75 )) && command grep -qF 'UNVERIFIED after 2 attempts' "$WORK/b7.err" \
       && [[ "$(awk -F'\t' '$2=="b7-writer"{print $5}' "$tsv")" == "UNVERIFIED after 2 attempts" ]]; then
        ok "B7 an unconfirmable fallback update is rc 75 with a stderr line and a tsv row"
    else
        bad "B7 an unconfirmable fallback update is rc 75 with a stderr line and a tsv row" "rc=$rc err=$(head -c 300 "$WORK/b7.err") tsv=$(cat "$tsv")"
    fi
else
    drop_lock; bad "B7 setup" "could not take the lock"
fi

# B8 a lock directory that is not ours is refused → fallback, never a shared lock.
mkdir -p "$WORK/ro-locks"; chmod 500 "$WORK/ro-locks"
: > "$tsv"
NEXUS_HB_LOCK_DIR="$WORK/ro-locks/sub" hb_rmw "$T_FILE" b8-writer _t_add b8 2>"$WORK/b8.err"; rc=$?
chmod 700 "$WORK/ro-locks"
(( rc == 0 )) && [[ "$(awk -F'\t' '$2=="b8-writer"{print $4}' "$tsv")" == "no usable host-local lock directory" ]] \
    && ok "B8 an unusable lock directory falls back loudly" \
    || bad "B8 an unusable lock directory falls back loudly" "rc=$rc tsv=$(cat "$tsv") err=$(head -c 200 "$WORK/b8.err")"

# B9 an update that declines (rc != 0) writes nothing and its rc comes back.
before=$(cat "$T_FILE")
_t_decline() { printf 'garbage' > "$1"; return 4; }
hb_rmw "$T_FILE" b9 _t_decline 2>/dev/null; rc=$?
(( rc == 4 )) && [[ "$(cat "$T_FILE")" == "$before" ]] && ! ls "$T_FILE".*.tmp >/dev/null 2>&1 \
    && ok "B9 a declined update writes nothing, leaves no tmp, returns its rc" \
    || bad "B9 a declined update writes nothing, leaves no tmp, returns its rc" "rc=$rc"

# B10 the uncontended single-writer path takes the lock and leaves no fallback trace.
: > "$tsv"
hb_rmw "$T_FILE" b10 _t_add b10 2>"$WORK/b10.err"; rc=$?
(( rc == 0 )) && [[ ! -s "$tsv" && ! -s "$WORK/b10.err" ]] && jq -e '.log | index("b10")' "$T_FILE" >/dev/null \
    && ok "B10 an uncontended write is locked, silent, and lands" \
    || bad "B10 an uncontended write is locked, silent, and lands" "rc=$rc tsv=$(cat "$tsv")"

# B11 a copy of the hook WITHOUT its helper (a fixture, a partial install)
# still writes the heartbeat, unlocked and LOUDLY: it used to write nothing at
# rc 0 (found by the bundle gate, test-codex-worker).
L="B11 a hook copied without _hb_rmw.sh still writes the heartbeat, and warns"
mkdir -p "$WORK/lone/monitor" "$WORK/lone/state/heartbeat"
cp "$WHB" "$WORK/lone/monitor/worker-heartbeat.sh"
printf '{"hook_event_name":"PostToolUse","tool_name":"Bash","session_id":"s1"}' \
    | NEXUS_STATE_DIR="$WORK/lone/state" bash "$WORK/lone/monitor/worker-heartbeat.sh" busy 2>"$WORK/b11.err"; rc=$?
st=$(jq -r '.state // empty' "$WORK/lone/state/heartbeat/w1.json" 2>/dev/null)
(( rc == 0 )) && [[ "$st" == busy ]] && command grep -qF 'WITHOUT the lock' "$WORK/b11.err" \
    && ok "$L" || bad "$L" "rc=$rc state='$st' err=$(head -c 200 "$WORK/b11.err")"

# B12 a heartbeat write that FAILS must not cost the launch its WAKE
# (ncbundle43-sk F1). The hook used to `exit 0` on any hb_rmw failure, before the
# Slurm auto-arm and the #1727 notice: under a stalled filer a launch got no
# watch and the agent no word. A stub longjob-watch.sh under a fake NEXUS_ROOT
# records the `add` the auto-arm makes.
FR="$WORK/fakeroot"; mkdir -p "$FR/monitor"
cat > "$FR/monitor/longjob-watch.sh" <<'LJSTUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LJ_CALLS"
exit 0
LJSTUB
chmod +x "$FR/monitor/longjob-watch.sh"
fire_armed() {   # <state-dir> <jobid> → the hook's additionalContext on stdout
    printf '{"tool_name":"Bash","tool_use_id":"toolu_%s","session_id":"s1","tool_input":{"command":"sbatch job.sh"},"tool_response":{"stdout":"Submitted batch job %s\\n"}}' "$2" "$2" \
        | NEXUS_STATE_DIR="$1" NEXUS_ROOT="$FR" MONITOR_LONGJOB_AUTO_WATCH=true bash "$HOOK" 2>/dev/null \
        | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null
}
# B12a the heartbeat directory refuses the write (rc 73).
L="B12a a FAILED heartbeat write still auto-arms the launch and tells the agent"
export LJ_CALLS="$WORK/b12a.calls"; : > "$LJ_CALLS"
mkdir -p "$WORK/b12a/heartbeat"; chmod 555 "$WORK/b12a/heartbeat"
ctx=$(fire_armed "$WORK/b12a" 7654321)
chmod 755 "$WORK/b12a/heartbeat"
if command grep -qF 'add slurm:7654321' "$LJ_CALLS" && [[ "$ctx" == *"heartbeat write for this launch FAILED"* ]]; then
    ok "$L"
else
    bad "$L" "add calls: '$(cat "$LJ_CALLS")' context: '${ctx:0:200}'"
fi
# B12b the lock is held past its wait: the launch is still armed.
L="B12b a launch under a held lock (timeout, fallback path) is still auto-armed"
export LJ_CALLS="$WORK/b12b.calls"; : > "$LJ_CALLS"
mkdir -p "$WORK/b12b/heartbeat"
lock=$(_hb_rmw_lock_path "$WORK/b12b/heartbeat/w1.json")
if hold_lock; then
    NEXUS_HB_LOCK_WAIT=1 fire_armed "$WORK/b12b" 7654322 >/dev/null
    drop_lock
    command grep -qF 'add slurm:7654322' "$LJ_CALLS" && ok "$L" || bad "$L" "add calls: '$(cat "$LJ_CALLS")'"
else
    drop_lock; bad "$L" "could not take the lock for the holder"
fi
# B12c THE `73|75` ARM, DRIVEN AT rc 75 (your-org/nexus-code#1946 N2). B12b
# above cannot reach rc 75: with one writer and the lock held the fallback
# SUCCEEDS (rc 0), so a mutant narrowing the arm to `73)` kept this suite green.
# The hook's update function is internal, so no interloper can be injected
# into it; instead a COPY of the hook runs beside a stand-in `_hb_rmw.sh` whose
# hb_rmw returns a fixed rc (the hook loads `../_hb_rmw.sh` relative to
# itself). B14 below proves the real helper does return 75 when every attempt
# is raced; this case proves what the hook does with it.
mk_stub_hook() {   # <dir> <rc>: a hook copy whose hb_rmw returns <rc>
    mkdir -p "$1/monitor/hooks" "$1/monitor/longjob-probes.d"
    cp "$HOOK" "$1/monitor/hooks/async-launch-detect.sh"
    cp "$_repo_root/monitor/longjob-probes.d/slurm.sh" "$1/monitor/longjob-probes.d/slurm.sh"
    # Faithful to the real helper up to the write: it RUNS the update in this
    # shell (the hook reads the variables the update sets), then reports <rc>
    # without renaming anything into place.
    printf 'hb_rmw() { local t="$1.stub.$$"; "$3" "$t" "${@:4}"; rm -f -- "$t"; return %s; }\n' "$2" > "$1/monitor/_hb_rmw.sh"
}
fire_stub() {   # <stub-root> <state-dir> <jobid> → additionalContext
    printf '{"tool_name":"Bash","tool_use_id":"toolu_%s","session_id":"s1","tool_input":{"command":"sbatch job.sh"},"tool_response":{"stdout":"Submitted batch job %s\\n"}}' "$3" "$3" \
        | NEXUS_STATE_DIR="$2" NEXUS_ROOT="$FR" MONITOR_LONGJOB_AUTO_WATCH=true bash "$1/monitor/hooks/async-launch-detect.sh" 2>/dev/null \
        | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null
}
L="B12c heartbeat rc 75 (unconfirmed): the launch is still armed AND the agent is told"
export LJ_CALLS="$WORK/b12c.calls"; : > "$LJ_CALLS"
mk_stub_hook "$WORK/stub75" 75; mkdir -p "$WORK/b12c/heartbeat"
ctx=$(fire_stub "$WORK/stub75" "$WORK/b12c" 7654323)
if command grep -qF 'add slurm:7654323' "$LJ_CALLS" && [[ "$ctx" == *"could not be confirmed"* && "$ctx" == *"rc 75"* ]]; then
    ok "$L"
else
    bad "$L" "add calls: '$(cat "$LJ_CALLS")' context: '${ctx:0:200}'"
fi
# B12d CONTROL: the same stand-in at rc 0 arms the launch and says NOTHING about
# the heartbeat, so B12c's notice is keyed on the rc, not on the fixture.
L="B12d CONTROL heartbeat rc 0 through the same stand-in: armed, no heartbeat notice"
export LJ_CALLS="$WORK/b12d.calls"; : > "$LJ_CALLS"
mk_stub_hook "$WORK/stub0" 0; mkdir -p "$WORK/b12d/heartbeat"
ctx=$(fire_stub "$WORK/stub0" "$WORK/b12d" 7654324)
if command grep -qF 'add slurm:7654324' "$LJ_CALLS" && [[ "$ctx" != *"heartbeat write for this launch"* ]]; then
    ok "$L"
else
    bad "$L" "add calls: '$(cat "$LJ_CALLS")' context: '${ctx:0:200}'"
fi
unset LJ_CALLS

# B14 the real helper RETURNS 75 when every compare-and-swap attempt is raced
# (#1946 N2's other half): a B6-style interloper that lands a write on EVERY
# call, not just the first, so no attempt can be confirmed.
_t_always_racy() {   # <out> <tag>
    jq -c '.log = ((.log // []) + ["interloper"])' "$T_FILE" > "$T_FILE.i" && mv -f "$T_FILE.i" "$T_FILE"
    sleep 0.05
    _t_add "$1" "$2"
}
L="B14 a compare-and-swap raced on every attempt returns 75 and records UNVERIFIED"
: > "$tsv"
lock=$(_hb_rmw_lock_path "$T_FILE")   # hold_lock reads $lock; B12b re-pointed it
if hold_lock; then
    NEXUS_HB_LOCK_WAIT=1 NEXUS_HB_CAS_TRIES=3 hb_rmw "$T_FILE" b14-writer _t_always_racy b14 2>"$WORK/b14.err"; rc=$?
    drop_lock
    oc=$(awk -F'\t' '$2=="b14-writer"{print $5}' "$tsv")
    (( rc == 75 )) && [[ "$oc" == "UNVERIFIED after 3 attempts" ]] \
        && ok "$L" || bad "$L" "rc=$rc outcome='$oc' err=$(head -c 200 "$WORK/b14.err")"
else
    drop_lock; bad "$L" "could not take the lock for the holder"
fi

# B15 NEXUS_HB_CAS_TRIES that is 0 or not a positive integer is read as 3
# (#1946 N1): at 0 the holder loop never ran, `rc` stayed unset, and the update
# ABORTED under `set -u`; a non-numeric value was evaluated as ARITHMETIC (a
# value like `a[$(cmd)]` would run cmd). Run in a `set -u` child, as the hook is.
L="B15 CAS_TRIES 0 / non-numeric / an arithmetic payload: the write lands, nothing runs, no abort"
b15_ok=1; b15_why=''
for v in 0 x 'a[$(touch '"$WORK"'/b15.pwned)]'; do
    : > "$WORK/b15.out"
    # positional: $1 the helper, $2 the tag, $3 the file; hb_rmw calls the
    # update as `fn <tmp> <tag> <file>`.
    NEXUS_HB_CAS_TRIES="$v" bash -uc '. "$1"; _u() { jq -c --arg t "$2" ".log = ((.log // []) + [\$t])" "$3" > "$1"; }; hb_rmw "$3" b15 _u "$2" "$3"; echo "rc=$?"' _ \
        "$_repo_root/monitor/_hb_rmw.sh" "b15-$RANDOM" "$T_FILE" > "$WORK/b15.out" 2>&1
    command grep -qx 'rc=0' "$WORK/b15.out" || { b15_ok=0; b15_why+=" [$v: $(head -c 120 "$WORK/b15.out")]"; }
done
[[ -e "$WORK/b15.pwned" ]] && { b15_ok=0; b15_why+=" [the arithmetic payload RAN]"; }
(( b15_ok )) && ok "$L" || bad "$L" "$b15_why"

# B13 a STALLED lock holder must not rename over a row a fallback writer landed
# meanwhile (ncbundle43-sk F1b). The holder reads, signals it has read, then
# stalls 3 s; declare-wait times out on the lock (1 s), lands its row by
# compare-and-swap and reads it back. The holder now re-checks the file's
# identity before its rename and recomputes, so the row survives.
L="B13 a stalled holder recomputes instead of renaming over a fallback writer's row"
mkdir -p "$WORK/b13/heartbeat"; T13="$WORK/b13/heartbeat/w1.json"
printf '{"window":"w1","external_waits":[],"dismissed_waits":[]}\n' > "$T13"
_t_slowcopy() {   # <out>: copy the file as read, after a stall (first call only)
    local cur; cur=$(cat "$T13" 2>/dev/null)
    if [[ ! -e "$WORK/b13.read" ]]; then : > "$WORK/b13.read"; sleep 3; fi
    printf '%s\n' "$cur" > "$1"
}
( hb_rmw "$T13" b13-holder _t_slowcopy ) & hp=$!
for _ in $(seq 1 50); do [[ -e "$WORK/b13.read" ]] && break; sleep 0.1; done
NEXUS_STATE_DIR="$WORK/b13" NEXUS_HB_LOCK_WAIT=1 bash "$DW" asyncrun ar-0123456789ab "b13" >/dev/null 2>&1; dwrc=$?
wait "$hp"
r=$(jq -r '[.external_waits[]?|.id]|join(",")' "$T13" 2>/dev/null)
(( dwrc == 0 )) && [[ "$r" == ar-0123456789ab ]] && ok "$L" || bad "$L" "declare-wait rc=$dwrc waits after the holder's rename: '${r:-none}'"

# ASSERTION-COUNT PIN (count=exact): a case that silently stops running must
# be a failure, not a smaller green. Part A is 4 cases, or ONE skip under
# TEST_HB_RMW_TRIALS=0; A-det is 3; Part B is 19 (B1 B2 B2b B3-B11 B12a B12b
# B12c B12d B13 B14 B15). `+ 1` counts this assertion itself.
_EXPECTED_ASSERTIONS=$(( (TRIALS > 0 ? 4 : 1) + 3 + 19 + 1 ))
_ran=$(( PASS + FAIL + SKIP + 1 ))
if (( _ran == _EXPECTED_ASSERTIONS )); then
    ok "every declared assertion executed ($_EXPECTED_ASSERTIONS)"
else
    bad "every declared assertion executed" "ran $_ran, expected $_EXPECTED_ASSERTIONS"
fi

th_summary_and_exit
