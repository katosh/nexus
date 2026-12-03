#!/usr/bin/env bash
# test-probe-prefetch.sh — the compose-time prelude probes the windows the
# pane cache cannot serve BOUNDED-PARALLEL, before its per-window loop, and
# one compose_emit fire renders the prelude ONCE (your-org/nexus-code#1698).
#
# THE MEASURED DEFECT. A pane-state.sh fork costs 5–7 s wall but ~1 s CPU at
# load ~116 (2026-11-03): it waits, it does not compute. The prelude forked
# serially, so a handful of cache misses consumed the render's budget and the
# windows after them were counted `unprobed`. On the live 16-window board all
# probes took 79.5 s serially and 26.0 s four at a time, for the same CPU.
#
# WHAT IS PINNED.
#   C   concurrency: 8 uncached windows, 2 s per probe, cap 4 → every window
#       forked EXACTLY once, the render well under the serial 16 s, at most 4
#       probes in flight at any instant, and none of them classified unprobed.
#   S   cap 1 is the serial path, exactly: no prefetch, same counts as cap 4.
#   H   a window the cache can serve is not forked by the prefetch.
#   D   the deadline holds: probes that cannot finish are cut by the render's
#       probe deadline, counted unprobed (never idle), the render returns
#       inside its budget, and no probe process outlives it.
#   A   asynchronous: the loop serves cached windows while an uncached
#       window's probe is still in flight (it does not wait for the dispatcher).
#   F   a FAILED prefetch (empty line, rc≠0) is served as `probe=failed` and
#       NOT re-forked by the loop.
#   G   the window-index reuse guard: a prefetched line naming another window
#       is not served.
#   O   render once: `_compose_report_body` given a completed render of this
#       fire does not render again, and advances the awaiting-input stamp;
#       without one it still renders (positive control).
#   X   the cache explainer (pane-cache-explain.sh) agrees with
#       `_pane_cache_read` on every fixture verdict.
#   T   (skeptic F1 on #1987) a window the cache served at DISPATCH is judged
#       at USE: a recording that passed its TTL, or whose worker's heartbeat
#       flipped class, in between is re-probed, not counted.
#   K   (skeptic F2) an outer kill of the render: the dispatcher starts no new
#       probe, no probe survives, and its directory is gone.
#   P   (skeptic F3) the renders of one fire share one pool, capped (default
#       80 s, pinned by P7); a failed
#       inline render is handed to compose_report, never rendered twice.
#
# Run: bash monitor/watcher/test-probe-prefetch.sh   Expected: exit 0, ~40 s.

set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK/tmp"; mkdir -p "$TMPDIR"
export NEXUS_ROOT="$WORK/nexus"
export STATE_DIR="$WORK/state"
export NEXUS_STATE_DIR="$STATE_DIR"
mkdir -p "$NEXUS_ROOT/monitor" "$NEXUS_ROOT/config" "$STATE_DIR"
STUB_BIN="$WORK/bin"; mkdir -p "$STUB_BIN"
FORKS="$WORK/forks"; SPANS="$WORK/spans"; PIDS="$WORK/pids"; SCEN="$WORK/scen"
export FORKS SPANS PIDS SCEN
# In-flight detector that does NOT read a clock (nexus-code#2070): /proc/uptime has
# 10 ms resolution, so an instantaneous probe often has start == end, and the
# span sort then ranks its end before its start (max_overlap 0 instead of 1).
# Each probe takes an atomic mkdir lock for its whole run; a probe that finds the
# lock held records itself in $OVERLAPS. Set INFLIGHT_DIR to enable.
OVERLAPS="$WORK/overlaps"; export OVERLAPS

# pane-state.sh stub: logs each fork, its pid and its [start,end] span;
# sleeps $STUB_SLEEP; prints $SCEN/<idx> (default busy line naming w<idx>);
# exits $SCEN/<idx>.rc.
cat > "$NEXUS_ROOT/monitor/pane-state.sh" <<'STUB'
#!/usr/bin/env bash
idx="${@: -1}"
printf '%s\n' "$idx" >> "$FORKS"
read -ra _st < /proc/$$/stat; printf '%s %s\n' "$$" "${_st[21]}" >> "$PIDS"
held=0
if [[ -n "${INFLIGHT_DIR:-}" ]]; then
    if mkdir "$INFLIGHT_DIR" 2>/dev/null; then held=1; else printf '%s\n' "$idx" >> "$OVERLAPS"; fi
fi
read -r a _ < /proc/uptime
if [[ -n "${STUB_GATE:-}" ]]; then
    # block until the test releases the gate (load-independent "long probe")
    while [[ ! -e "$STUB_GATE" ]]; do sleep 0.1; done
elif [[ -n "${STUB_SLEEP:-}" ]]; then sleep "$STUB_SLEEP"; fi
read -r b _ < /proc/uptime
(( held )) && rmdir "$INFLIGHT_DIR"
printf '%s %s\n' "$a" "$b" >> "$SPANS"
if [[ -f "$SCEN/$idx" ]]; then cat "$SCEN/$idx"; else printf 'state=busy active=1 window=%s name=w%s\n' "$idx" "$idx"; fi
[[ -f "$SCEN/$idx.rc" ]] && exit "$(cat "$SCEN/$idx.rc")"
exit 0
STUB
chmod +x "$NEXUS_ROOT/monitor/pane-state.sh"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${2:-}"\n' > "$NEXUS_ROOT/config/load.sh"
chmod +x "$NEXUS_ROOT/config/load.sh"
cat > "$STUB_BIN/tmux" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    list-windows)
        if [[ "${2:-}" == -F && "${3:-}" == '#{window_name}' ]]; then
            printf '%s\n' "${MOCK_TMUX_WINDOWS:-}" | cut -d'|' -f1
        else
            printf '%s\n' "${MOCK_TMUX_WINDOWS:-}"
        fi ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/tmux"
export PATH="$STUB_BIN:$PATH"

export MONITOR_PANE_CACHE_TTL_SECONDS=90 MONITOR_PRELUDE_DRY_RUN=1
unset MONITOR_PANE_CACHE_MODE MONITOR_PANE_CACHE_DIR MONITOR_PANE_CACHE_SWEEP_REUSE \
      MONITOR_RENDER_BUDGET_SECONDS MONITOR_RENDER_PROBE_DEADLINE MONITOR_RENDER_LOOP_DEADLINE \
      MONITOR_RENDER_DEFERRED_FILE MONITOR_IDLE_PROBE_READONLY MONITOR_PROBE_PARALLEL \
      MONITOR_PROBE_PREFETCH_ALL MONITOR_PROBE_PREFETCH_DIR STUB_SLEEP 2>/dev/null || true

source "$_test_dir/_pane_cache.sh"
source "$_test_dir/_idle_probe.sh" 2>/dev/null

_pluck_fn() {  # <fn-name> <file>
    awk -v fn="$1" '
        $0 ~ "^"fn"\\(\\) \\{" { capture=1 }
        capture { print }
        capture && /^\}/ { exit }
    ' "$2"
}
field() { printf '%s\n' "$1" | awk -v l="$2" -F' [|] ' '{ for (i=1;i<=NF;i++) { split($i,a," "); if (a[2]==l) print a[1] } }'; }
nforks() { wc -l < "$FORKS" | tr -d ' '; }
# max number of overlapping [start,end] spans
max_overlap() { awk '{ print $1, 1; print $2, -1 }' "$SPANS" | sort -k1,1g -k2,2n | awk '{ c+=$2; if (c>m) m=c } END { print m+0 }'; }

# plant <n>: windows w1..wn at index 1..n, no cache recordings, busy panes.
plant() {
    local n="$1" i rows="" now
    rm -rf "$STATE_DIR" "$SCEN"; mkdir -p "$STATE_DIR/pane-cache" "$STATE_DIR/heartbeat" "$SCEN"
    now=$(date +%s); : > "$STATE_DIR/engagement-log.tsv"
    for (( i=1; i<=n; i++ )); do
        rows+="w${i}|$(( now - 5000 ))|${i}"$'\n'
        printf 'w%s\t%s\n' "$i" "$(( now - 5000 ))" >> "$STATE_DIR/engagement-log.tsv"
    done
    export MOCK_TMUX_WINDOWS="${rows%$'\n'}"
    : > "$FORKS"; : > "$SPANS"; : > "$PIDS"
}

# render <budget> [cap] — the production pairing (`timeout` stands in for
# `_run_bounded`). Sets R_OUT R_RC R_SECS.
render() {
    local b="$1" cap="${2:-}" t0 t1
    t0=$(date +%s)
    R_OUT=$(env MONITOR_RENDER_BUDGET_SECONDS="$b" ${cap:+MONITOR_PROBE_PARALLEL=$cap} timeout "$b" bash -c '
        source "$1/_pane_cache.sh"; source "$1/_idle_probe.sh" 2>/dev/null
        render_idle_prelude' _ "$_test_dir" 2>/dev/null)
    R_RC=$?
    t1=$(date +%s); R_SECS=$(( t1 - t0 ))
}

echo "=== C. 8 uncached windows, 2 s probes, cap 4 ==="
plant 8; export STUB_SLEEP=2 INFLIGHT_DIR="$WORK/inflightC"; : > "$OVERLAPS"
render 60 4
unset INFLIGHT_DIR
assert_eq "C1 render exits 0" "$R_RC" "0"
assert_eq "C2 every window forked exactly once (8)" "$(nforks)" "8"
assert_eq "C3 no window repeated" "$(sort "$FORKS" | uniq -d | wc -l | tr -d ' ')" "0"
assert_eq "C4 at most 4 probes in flight" "$(( $(max_overlap) <= 4 ))" "1"
assert_eq "C5 parallelism happened (≥2 in flight)" "$(( $(max_overlap) >= 2 ))" "1"
# C6 (nexus-code#2070): was "render wall time < 12 s", which fails on a correct
# build when the runner is starved; a probe-time/wall-time ratio fails the same
# way (the render's own scheduling delay inflates the wall time). Parallelism is
# asserted without any clock: the in-flight lock detector (section header) saw
# at least one probe start while another held the lock.
assert_eq "C6 probes overlapped (lock detector saw >= 1 concurrent probe)" "$(( $(wc -l < "$OVERLAPS") >= 1 ))" "1"
assert_eq "C7 nothing unprobed" "$(field "$R_OUT" unprobed)" ""
assert_eq "C8 all 8 counted busy" "$(field "$R_OUT" busy)" "8"
assert_eq "C9 the prefetch dir is removed" "$(find "$TMPDIR" -maxdepth 1 -name 'probe-prefetch.*' | wc -l | tr -d ' ')" "0"

C_OUT="$R_OUT"   # section C's render output, compared in S3 below
echo "=== S. cap 1 is the serial path ==="
plant 8; export STUB_SLEEP=0.2 INFLIGHT_DIR="$WORK/inflight"; : > "$OVERLAPS"
render 60 1
assert_eq "S1 serial: forked exactly once each" "$(nforks)" "8"
assert_eq "S2 serial: never two in flight (lock detector, no clock)" "$(wc -l < "$OVERLAPS" | tr -d ' ')" "0"
# CONTROL: the same detector sees overlap when the cap allows parallel probes.
plant 8; export STUB_SLEEP=0.2; : > "$OVERLAPS"
render 60 4
assert_eq "S2c control: with cap 4 the detector DOES see overlapping probes" "$(( $(wc -l < "$OVERLAPS") >= 1 ))" "1"
unset INFLIGHT_DIR
plant 8; export STUB_SLEEP=0
render 60 1
assert_eq "S3 serial and parallel agree on the counts" "$(field "$R_OUT" busy)/$(field "$C_OUT" busy)" "8/8"

echo "=== H. cached windows are not prefetched ==="
plant 8; export STUB_SLEEP=0
for i in 1 2 3 4 5; do
    printf 'state=busy active=1 window=%s name=w%s\n' "$i" "$i" > "$STATE_DIR/pane-cache/$i.line"
    printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w$i.json"
    touch -d '-30 seconds' "$STATE_DIR/heartbeat/w$i.json"
done
render 60 4
assert_eq "H1 only the 3 uncached windows forked" "$(sort -n "$FORKS" | tr '\n' ' ')" "6 7 8 "

echo "=== D. the probe deadline cuts prefetch probes; nothing outlives ==="
plant 6; export STUB_SLEEP=40
render 30 4
assert_eq "D1 render returns inside its budget (rc 0, not 124)" "$R_RC" "0"
assert_eq "D2 render under 30 s" "$(( R_SECS < 30 ))" "1"
assert_eq "D3 every window unprobed (6)" "$(field "$R_OUT" unprobed)" "6"
assert_eq "D4 none counted idle" "$(field "$R_OUT" idle)" "0"
alive=0; while read -r p _; do [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null && alive=$((alive+1)); done < "$PIDS"
assert_eq "D5 no probe process survives the render" "$alive" "0"

echo "=== A. asynchronous: the loop does not wait for the dispatcher ==="
# Windows 1–7 cached, window 8 uncached with a 6 s probe. The loop must serve
# window 1 while window 8's probe is still running (a prefetch that finished
# before the loop started would serve it only after that probe ended).
plant 8; export STUB_SLEEP=6
for i in 1 2 3 4 5 6 7; do
    printf 'state=busy active=1 window=%s name=w%s\n' "$i" "$i" > "$STATE_DIR/pane-cache/$i.line"
    printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w$i.json"
    touch -d '-30 seconds' "$STATE_DIR/heartbeat/w$i.json"
done
SERVED="$WORK/served"; : > "$SERVED"; export SERVED
A_OUT=$(env MONITOR_RENDER_BUDGET_SECONDS=60 MONITOR_PROBE_PARALLEL=4 timeout 60 bash -c '
    source "$1/_pane_cache.sh"; source "$1/_idle_probe.sh" 2>/dev/null
    eval "$(declare -f _idle_pane_state_line | sed "1s/_idle_pane_state_line/_a_orig/")"
    _idle_pane_state_line() { local o; o=$(_a_orig "$@"); read -r t _ < /proc/uptime; printf "%s %s\n" "$1" "$t" >> "$SERVED"; printf "%s\n" "$o"; }
    render_idle_prelude' _ "$_test_dir" 2>/dev/null)
w1_at=$(awk '$1==1 {print $2}' "$SERVED")
p8_end=$(awk '{print $2}' "$SPANS" | tail -1)
assert_eq "A1 only window 8 was forked" "$(tr '\n' ' ' < "$FORKS")" "8 "
assert_eq "A2 window 1 served ≥3 s before window 8's probe ended" \
    "$(awk -v a="$w1_at" -v b="$p8_end" 'BEGIN{print (a!="" && b!="" && b-a>=3) ? 1 : 0}')" "1"
assert_eq "A3 all 8 counted busy" "$(field "$A_OUT" busy)" "8"

echo "=== F. a failed prefetch is served, not re-forked ==="
plant 3; export STUB_SLEEP=0
: > "$SCEN/2"; echo 3 > "$SCEN/2.rc"
render 60 4
assert_eq "F1 three forks, not four" "$(nforks)" "3"
assert_eq "F2 window 2 forked once" "$(grep -cx 2 "$FORKS")" "1"

echo "=== G. index-reuse guard on prefetched lines ==="
G=$(mktemp -d "$WORK/g.XXXXXX"); gnow=$(date +%s)
printf '%s\nstate=idle active=0 window=4 name=other\n' "$gnow" > "$G/4.out"
printf '%s\nstate=idle active=0 window=5 name=w5\n' "$gnow" > "$G/5.out"
printf '%s\nprobe=failed probe_rc=3 probe_stderr=none\n' "$gnow" > "$G/6.out"
MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 4 w4 >/dev/null; assert_eq "G1 another window's line is refused" "$?" "1"
assert_eq "G2 the right window's line is served" "$(MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 5 w5)" "state=idle active=0 window=5 name=w5"
assert_eq "G3 a diagnostic line is served" "$(MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 6 w6)" "probe=failed probe_rc=3 probe_stderr=none"
MONITOR_PROBE_PREFETCH_DIR="" _idle_prefetch_take 5 w5 >/dev/null; assert_eq "G4 no prefetch dir → not served" "$?" "1"
# USE-TIME validation of a probe line (skeptic F1): the cache's own rules.
printf '%s\nstate=busy active=1 window=7 name=w7\n' "$(( gnow - 120 ))" > "$G/7.out"
MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 7 w7 >/dev/null; assert_eq "G5 a probe line past the TTL is refused at use" "$?" "1"
mkdir -p "$STATE_DIR/heartbeat"
printf '%s\nstate=busy active=1 window=8 name=w8\n' "$gnow" > "$G/8.out"; touch -d '-20 seconds' "$G/8.out"
printf '{"state":"idle_prompt"}\n' > "$STATE_DIR/heartbeat/w8.json"
MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 8 w8 >/dev/null; assert_eq "G6 a heartbeat that flipped class after the probe refuses it" "$?" "1"
printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w8.json"
assert_eq "G7 control: same class after the probe → served" "$(MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 8 w8)" "state=busy active=1 window=8 name=w8"
: > "$G/9.claim"; : > "$G/9.cached"
t0=$(date +%s); MONITOR_PROBE_PREFETCH_DIR="$G" _idle_prefetch_take 9 w9 >/dev/null; rc=$?
assert_eq "G8 a cache-served window is NOT handed over, and not waited on" "$rc/$(( $(date +%s) - t0 < 2 ))" "1/1"

echo "=== T. a dispatch-time cache decision is re-judged at use (skeptic F1) ==="
# w1–w4 uncached, 5 s probes, cap 4: the loop reaches w5 only once w1's probe
# returns (~5 s). w5 has a busy recording; a fresh probe of w5 says idle.
t_plant() {
    plant 5; export STUB_SLEEP=5
    for i in 1 2 3 4; do printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w$i.json"; done
    printf 'state=busy active=1 window=5 name=w5\n' > "$STATE_DIR/pane-cache/5.line"
    printf 'state=idle active=0 window=5 name=w5\n' > "$SCEN/5"
    printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w5.json"; touch -d '-60 seconds' "$STATE_DIR/heartbeat/w5.json"
}
# T1: TTL 6 s, the recording is 3 s old at dispatch and ≥8 s old at use.
t_plant; touch -d '-3 seconds' "$STATE_DIR/pane-cache/5.line"
MONITOR_PANE_CACHE_TTL_SECONDS=6 render 60 4
assert_eq "T1 a recording that expired between dispatch and use is re-probed" "$(grep -cx 5 "$FORKS")" "1"
assert_eq "T2 …and the fresh reading is what is counted (4 busy, 1 idle)" "$(field "$R_OUT" busy)/$(field "$R_OUT" idle)" "4/1"
# T3: TTL 90, fresh recording; the heartbeat flips to idle_prompt 2 s in.
t_plant; touch -d '-2 seconds' "$STATE_DIR/pane-cache/5.line"
( sleep 2; printf '{"state":"idle_prompt"}\n' > "$STATE_DIR/heartbeat/w5.json" ) &
render 60 4; wait
assert_eq "T3 a heartbeat flip between dispatch and use re-probes the window" "$(grep -cx 5 "$FORKS")" "1"
assert_eq "T4 …and counts the post-flip reading (4 busy, 1 idle)" "$(field "$R_OUT" busy)/$(field "$R_OUT" idle)" "4/1"
# T5 control: nothing changes between dispatch and use → served from cache.
t_plant; touch -d '-2 seconds' "$STATE_DIR/pane-cache/5.line"
render 60 4
assert_eq "T5 control: an unchanged fresh recording is still served (not forked)" "$(grep -cx 5 "$FORKS")/$(field "$R_OUT" busy)" "0/5"

echo "=== K. an outer kill: no new probe, no survivor, no directory (skeptic F2) ==="
# The production killer (`_run_bounded`, which kills the payload's process tree) with a 3 s budget
# around a render whose OWN budget is 120 s: 8 uncached windows, 6 s probes,
# cap 4. Before the fix the orphaned dispatcher forked the other 4.
_close_inherited_locks() { :; }
eval "$(_pluck_fn _run_bounded "$_test_dir/main.sh")"
# GATED probes (nexus-code#2070): the probes block on $STUB_GATE until the test
# releases it, so "the kill lands before the first probes finish" holds however
# starved the runner is (it used to rest on 6 s sleeps against a 3 s kill; under
# 4x CPU oversubscription the poll-driven killer ran late, the 6 s probes ended
# first, and the dispatcher legitimately forked the next four).
plant 8; export STUB_GATE="$WORK/gateK"; rm -f "$STUB_GATE"; unset STUB_SLEEP
MONITOR_RENDER_BUDGET_SECONDS=120 MONITOR_PROBE_PARALLEL=4 _run_bounded 5 "$WORK/k.out" render_idle_prelude; k_rc=$?
# Settle: fork count stable for three consecutive 0.5 s polls (max 5 s), so a
# stub forked just before the kill that a starved runner is slow to log counts.
k_at_kill=$(nforks); k_stable=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.5; k_now=$(nforks)
    if [[ "$k_now" == "$k_at_kill" ]]; then k_stable=$(( k_stable + 1 )); else k_at_kill="$k_now"; k_stable=0; fi
    (( k_stable >= 3 )) && break
done
# Release the gate: any probe still alive finishes now; an orphaned dispatcher
# (the bug under test) would fork the other four as slots free. Wait for the
# count to stay unchanged for six consecutive 0.5 s polls (max 10 s).
# Release only once the killed owner (the sweep shell, pid recorded in the
# prefetch dir's .owner) is really gone: a starved node can take seconds to
# deliver a fatal signal, and releasing earlier lets a still-living owner's
# dispatcher legitimately fork the next probes (the failure this replaces).
k_owner=""; for _ in $(seq 1 20); do
    for _kf in "$TMPDIR"/probe-prefetch.*/.owner; do
        [[ -f "$_kf" ]] && IFS= read -r k_owner < "$_kf" && break
    done
    [[ -n "$k_owner" ]] && break; sleep 0.25
done
if [[ -n "$k_owner" ]]; then
    for _ in $(seq 1 80); do
        [[ -d /proc/$k_owner ]] || break
        _kst=$(awk '{print $3}' /proc/$k_owner/stat 2>/dev/null); [[ "$_kst" == Z || -z "$_kst" ]] && break
        sleep 0.25
    done
fi
: > "$STUB_GATE"; k_last=$(nforks); k_stable=0
for _ in $(seq 1 20); do
    sleep 0.5; k_now=$(nforks)
    if [[ "$k_now" == "$k_last" ]]; then k_stable=$(( k_stable + 1 )); else k_last="$k_now"; k_stable=0; fi
    (( k_stable >= 6 )) && break
done
unset STUB_GATE
assert_eq "K1 the outer bound fired (rc 124)" "$k_rc" "124"
assert_eq "K2 no probe started after the kill (forks then = forks now)" "$(nforks)" "$k_at_kill"
assert_eq "K3 the kill came mid-sweep (≤4 forks, so K2 can fail)" "$(( k_at_kill >= 1 && k_at_kill <= 4 ))" "1"
k_alive=0
while read -r p st; do
    [[ -n "$p" ]] || continue
    "$_test_dir/../proc-exists-authorized" --pid "$p" --start-time "$st" --quiet; [[ $? -eq 1 ]] || k_alive=$((k_alive+1))
done < "$PIDS"
assert_eq "K4 no probe process survives (proc-exists-authorized, by pid + start time)" "$k_alive" "0"
assert_eq "K5 no prefetch directory is left behind" "$(find "$TMPDIR" -maxdepth 1 -name 'probe-prefetch.*' | wc -l | tr -d ' ')" "0"
# K6: a directory whose dispatcher died outright is collected by the next sweep.
orph=$(mktemp -d "$TMPDIR/probe-prefetch.XXXXXX"); ( : ) & dead=$!; wait "$dead"
printf '%s\n' "$dead" > "$orph/.owner"
live=$(mktemp -d "$TMPDIR/probe-prefetch.XXXXXX"); printf '%s\n' "$$" > "$live/.owner"
_idle_prefetch_gc
assert_eq "K6 GC removes a dead owner's directory, keeps a live one's" "$([[ -d "$orph" ]] && echo kept || echo gone)/$([[ -d "$live" ]] && echo kept || echo gone)" "gone/kept"
rm -rf "$live"

echo "=== O. one compose_emit fire renders the prelude once ==="
tmp_dir=$(mktemp -d "$WORK/td.XXXXXX")
_ensure_watcher_tmp_dir() { :; }
_close_inherited_locks() { :; }
_cfg="$NEXUS_ROOT/config/load.sh"; EMIT_SIG_NONCE=""
log() { :; }
_cap_emit_sections() { cat; }
eval "$(_pluck_fn _bounded_failure_log "$_test_dir/main.sh")"
eval "$(_pluck_fn _render_budget_seconds "$_test_dir/main.sh")"
eval "$(_pluck_fn _prelude_cache_path "$_test_dir/main.sh")"
eval "$(_pluck_fn _emit_dashboard_section "$_test_dir/main.sh")"
eval "$(_pluck_fn _run_bounded "$_test_dir/main.sh")"
eval "$(_pluck_fn _compose_report_body "$_test_dir/main.sh")"
RENDERS="$WORK/renders"; : > "$RENDERS"
render_idle_prelude() { echo r >> "$RENDERS"; printf '1 busy | 0 idle\n'; }
rm -f "$(_notifications_stamp_path)"
body=$(_COMPOSE_PRELUDE_REUSE='7 busy | 2 idle' _COMPOSE_PRELUDE_REUSE_T0=1793740000.5 \
       _compose_report_body test "" "" "" "" "" "" "" "" "" "" "" "" "" "" "")
assert_eq "O1 reused: the render was not run" "$(wc -l < "$RENDERS" | tr -d ' ')" "0"
assert_eq "O2 reused: the body carries the fire's render" "$(printf '%s\n' "$body" | grep -c '^workspace: 7 busy | 2 idle$')" "1"
assert_eq "O3 reused: the awaiting-input stamp advanced to the render start" "$(cat "$(_notifications_stamp_path)" 2>/dev/null)" "1793740000.5"
: > "$RENDERS"   # O4 counts THIS call only, independent of O1's outcome
body=$(_compose_report_body test "" "" "" "" "" "" "" "" "" "" "" "" "" "" "")
assert_eq "O4 control: without a reusable render it renders" "$(wc -l < "$RENDERS" | tr -d ' ')" "1"
assert_eq "O5 control: …and shows that render" "$(printf '%s\n' "$body" | grep -c '^workspace: 1 busy | 0 idle$')" "1"
# O6–O8 (skeptic F3): the inline render FAILED → compose_report renders nothing.
: > "$RENDERS"
body=$(_COMPOSE_PRELUDE_FAILED_RC=124 _COMPOSE_PRELUDE_PARTIAL='3 busy | 1 idle | 9 unprobed' \
       _compose_report_body test "" "" "" "" "" "" "" "" "" "" "" "" "" "" "")
assert_eq "O6 a timed-out inline render is not rendered again" "$(wc -l < "$RENDERS" | tr -d ' ')" "0"
assert_eq "O7 …its partial line is shown, marked PARTIAL (TIMED OUT)" \
    "$(printf '%s\n' "$body" | grep -c '^workspace: 3 busy | 1 idle | 9 unprobed$')/$(printf '%s\n' "$body" | grep -c 'PARTIAL (TIMED OUT)')" "1/1"
: > "$RENDERS"
body=$(_COMPOSE_PRELUDE_FAILED_RC=7 _COMPOSE_PRELUDE_PARTIAL='' \
       _compose_report_body test "" "" "" "" "" "" "" "" "" "" "" "" "" "" "")
assert_eq "O8 a FAILED (rc 7) inline render: no second render, the previous one shown STALE (RENDER FAILED)" \
    "$(wc -l < "$RENDERS" | tr -d ' ')/$(printf '%s\n' "$body" | grep -c 'STALE (RENDER FAILED)')" "0/1"

echo "=== P. one render pool per fire, capped (skeptic F3) ==="
_idle_list_worker_windows() { local i; for (( i=1; i<=17; i++ )); do printf 'w%s\t0\t%s\n' "$i" "$i"; done; }
MONITOR_STARTUP_RENDER_TIMEOUT_SECONDS=20 MONITOR_RENDER_SECONDS_PER_WINDOW=5
assert_eq "P1 17 windows × 5 s + 20 s = 105 s is capped at the 90 s ceiling" "$(MONITOR_RENDER_BUDGET_MAX_SECONDS=90 _render_budget_seconds)" "90"
assert_eq "P2 ceiling 0 = uncapped (105 s)" "$(MONITOR_RENDER_BUDGET_MAX_SECONDS=0 _render_budget_seconds)" "105"
assert_eq "P7 the SHIPPED default ceiling (knob unset) is 80 s, the value the worst-case derivation uses" "$(unset MONITOR_RENDER_BUDGET_MAX_SECONDS; _render_budget_seconds)" "80"
printf -v pnow '%(%s)T' -1
p3=$(_RENDER_FIRE_DEADLINE=$(( pnow + 30 )) MONITOR_RENDER_BUDGET_MAX_SECONDS=90 _render_budget_seconds)
assert_eq "P3 inside a fire, a render gets only what is LEFT of the pool (30 s, ±1 s clock tick)" "$(( p3 >= 29 && p3 <= 30 ))" "1"
assert_eq "P4 a spent pool gives the 1 s floor, never a negative or unbounded budget" "$(_RENDER_FIRE_DEADLINE=$(( pnow - 50 )) MONITOR_RENDER_BUDGET_MAX_SECONDS=90 _render_budget_seconds)" "1"
# COVERAGE BOUNDARY: the two assignments in `_v2_task_compose_emit` that arm
# `_RENDER_FIRE_DEADLINE` and set `_COMPOSE_PRELUDE_FAILED_RC` are NOT pinned
# here. A census of the source text could pin only that the lines exist, never
# where they sit in the control flow (textguard-lint R1), and the task needs a
# full emit fixture to run. What IS pinned: the pool arithmetic (P1–P4, P7)
# and compose_report's handling of a handed-over failure (O6–O8). The wiring is
# checked live: `render budget: … limited to the fire's remaining` and
# `compose_report: prelude NOT re-rendered` in watcher.log.
unset -f _idle_list_worker_windows

echo "=== X. pane-cache-explain.sh agrees with _pane_cache_read ==="
plant 6
now=$(date +%s)
mk() { printf 'state=%s active=0 window=%s name=%s\n' "$2" "$1" "$3" > "$STATE_DIR/pane-cache/$1.line"; touch -d "@$4" "$STATE_DIR/pane-cache/$1.line"; }
mk 1 busy w1 $(( now - 10 ));   printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w1.json"; touch -d "@$(( now - 60 ))" "$STATE_DIR/heartbeat/w1.json"
mk 2 busy w2 $(( now - 10 ));   printf '{"state":"idle_prompt"}\n' > "$STATE_DIR/heartbeat/w2.json"   # newer, other class
mk 3 busy other $(( now - 10 )); printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w3.json"; touch -d "@$(( now - 60 ))" "$STATE_DIR/heartbeat/w3.json"
mk 4 busy w4 $(( now - 10 ))    # no heartbeat
mk 5 busy w5 $(( now - 200 ));  printf '{"state":"busy"}\n' > "$STATE_DIR/heartbeat/w5.json"; touch -d "@$(( now - 400 ))" "$STATE_DIR/heartbeat/w5.json"
printf '%s\t%s\n' $(( now - 250 )) $(( now - 20 )) > "$STATE_DIR/pane-cache/.sweep"
EXPL=$(STATE_DIR="$STATE_DIR" bash -c '
    _idle_list_worker_windows() { printf "%s\n" "$MOCK_TMUX_WINDOWS" | tr "|" "\t"; }
    d="$1"; set --; source "$d/pane-cache-explain.sh"' _ "$_test_dir" 2>/dev/null)
agree=0 total=0
for i in 1 2 3 4 5 6; do
    total=$((total+1))
    v=$(printf '%s\n' "$EXPL" | awk -F'\t' -v n="w$i" '$1==n {print $3}')
    if MONITOR_PANE_CACHE_SWEEP_REUSE=1 _pane_cache_read "$i" "w$i" >/dev/null 2>&1; then want=hit; else want=miss; fi
    [[ "$v" == "$want" ]] && agree=$((agree+1)) || echo "    disagree on w$i: explain=$v read=$want"
done
assert_eq "X1 explain == _pane_cache_read on all 6 fixtures" "$agree/$total" "6/6"
assert_eq "X2 reasons named" "$(printf '%s\n' "$EXPL" | awk -F'\t' '$1 ~ /^w/ {print $1"="$4}' | sort | tr '\n' ' ')" \
    "w1=hit-ttl w2=hb-class-changed w3=name-mismatch w4=hb-missing w5=hit-sweep w6=no-entry "

# count=exact: an arm that stops running (an early exit, a subshell-lost
# assertion) must not leave a shorter green.
EXPECTED_ASSERTIONS=58
TOTAL=$(( PASS + FAIL ))
assert_eq "assertion TOTAL matches the expected total" "$TOTAL" "$EXPECTED_ASSERTIONS"

th_summary_and_exit
