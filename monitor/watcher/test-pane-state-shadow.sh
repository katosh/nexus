#!/usr/bin/env bash
# test-pane-state-shadow.sh — the side-by-side log of pane-state.sh: the hook
# view (`monitor/_hook_view.sh`) recorded next to the screen view, and the
# report that counts their agreement (your-nexus#559, weak point 5).
#
# Three groups:
#   V   `hook_view` on hand-built hook records: the newest event decides.
#   L   pane-state.sh with the log ON writes one row per verdict, with the
#       right route, hook view, screen view and agreement; OFF writes none;
#       it never creates a missing state dir.
#   I   INVARIANCE: for every capture in pane-state-fixtures.manifest the
#       stdout, stderr and exit status are byte-identical with the log on and
#       off. The log must never change a verdict.
#   R   pane-state-shadow-report.sh counts what the rows say.
#
# Fixtures only, no tmux. Run: bash monitor/watcher/test-pane-state-shadow.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_repo_root=$(cd "$_test_dir/../.." && pwd)
_M_HELPER_REL=monitor/pane-state.sh
HELPER="$_repo_root/$_M_HELPER_REL"
HOOKVIEW="$_repo_root/monitor/_hook_view.sh"
REPORT="$_repo_root/monitor/pane-state-shadow-report.sh"
MANIFEST="$_test_dir/pane-state-fixtures.manifest"
FIXDIR="$_test_dir/fixtures"

. "$_test_dir/../_guard_population.sh"
gp_population() { printf '%s\n' "$_M_HELPER_REL" monitor/_hook_view.sh monitor/pane-state-shadow-report.sh monitor/watcher/pane-state-fixtures.manifest; }
gp_handle "$@"

. "$_test_dir/_test_helpers.sh"
# 32 checks: 14 V + 5 L + 2 I + 4 R + 7 O (hook override; measured in Slurm job 1000117). The count check below is the 33rd.
EXPECTED_ASSERTIONS=36
PASS=0
FAIL=0
ck() { if [[ "$2" == "$3" ]]; then printf '  PASS: %s (%s)\n' "$1" "$2"; _th_pass; else printf '  FAIL: %s — got [%s] want [%s]\n' "$1" "$2" "$3" >&2; _th_fail; fi; }

command -v jq >/dev/null 2>&1 || th_abort "jq required"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ps-shadow-test.XXXXXX") || th_abort "mktemp failed"
trap 'rm -rf "${WORK:?}"' EXIT
NOW=1800000000

# ---- V: hook_view ----------------------------------------------------------
. "$HOOKVIEW"
mk() {   # <case> -> a fresh state dir path
    local d="$WORK/v-$1"; mkdir -p "$d/heartbeat" "$d/pending-tool" "$d/turn-failure" "$d/over-limit"; printf '%s' "$d"
}
hb() { printf '{"state":"%s","last_activity":%s,"event":"%s","window":"w1"}\n' "$2" "$3" "$4" > "$1/heartbeat/w1.json"; }
pt() { printf '{"tool":"Bash","input_summary":"x","ts":%s.25}\n' "$2" > "$1/pending-tool/w1.json"; }
tf() { printf '{"ts":%s,"error":"server_error","window":"w1","hook_event_name":"StopFailure"}\n' "$2" > "$1/turn-failure/w1.json"; }
ol() { printf '{"ts":%s,"error_type":"rate_limit","window":"w1","hook_event_name":"StopFailure"}\n' "$2" > "$1/over-limit/w1.json"; }
hv() { hook_view "$1" w1 "$NOW"; printf '%s %s %s %s' "$HV_STATE" "$HV_EVENT" "$HV_AGE" "$HV_TOOL"; }

echo "=== V: hook_view ==="
d=$(mk none);   ck "V1 no records" "$(hv "$d")" "none - - 0"
d=$(mk busy);   hb "$d" busy $((NOW-5)) PostToolUse;      ck "V2 PostToolUse is busy" "$(hv "$d")" "busy PostToolUse 5 0"
d=$(mk stop);   hb "$d" idle_prompt $((NOW-9)) Stop;      ck "V3 Stop is idle" "$(hv "$d")" "idle Stop 9 0"
d=$(mk perm);   hb "$d" permission_prompt $((NOW-2)) Notification; ck "V4 permission prompt is blocked" "$(hv "$d")" "blocked Notification 2 0"
d=$(mk tool);   hb "$d" idle_prompt $((NOW-100)) Stop; pt "$d" $((NOW-40))
ck "V5 a tool started after the last heartbeat is busy" "$(hv "$d")" "busy PreToolUse 40 1"
d=$(mk left);   pt "$d" $((NOW-100)); hb "$d" idle_prompt $((NOW-30)) Notification
ck "V6 a tool record older than the idle Notification (Esc interrupt) is ignored" "$(hv "$d")" "idle Notification 30 0"
d=$(mk tieb);   hb "$d" busy $((NOW-7)) PostToolUse; pt "$d" $((NOW-7))
ck "V7 same second as a busy heartbeat: the next tool is running" "$(hv "$d")" "busy PreToolUse 7 1"
d=$(mk tiep);   pt "$d" $((NOW-7)); hb "$d" permission_prompt $((NOW-7)) PermissionRequest
ck "V8 same second as a permission prompt: blocked" "$(hv "$d")" "blocked PermissionRequest 7 1"
d=$(mk fail);   hb "$d" busy $((NOW-60)) PostToolUse; tf "$d" $((NOW-50))
ck "V9 StopFailure after the turn is failed" "$(hv "$d")" "failed StopFailure 50 0"
d=$(mk olim);   hb "$d" busy $((NOW-60)) PostToolUse; ol "$d" $((NOW-50))
ck "V10 rate-limit StopFailure is over-limit" "$(hv "$d")" "over-limit StopFailure-limit 50 0"
d=$(mk oldf);   tf "$d" $((NOW-500)); hb "$d" busy $((NOW-5)) UserPromptSubmit
ck "V11 an old failure stamp loses to a newer prompt" "$(hv "$d")" "busy UserPromptSubmit 5 0"
d=$(mk bad);    printf '{"state":\n' > "$d/heartbeat/w1.json"; tf "$d" $((NOW-20))
ck "V12 a malformed heartbeat costs only its own row" "$(hv "$d")" "failed StopFailure 20 0"
d=$(mk odd);    hb "$d" notify $((NOW-3)) Notification
ck "V13 an unmapped heartbeat state is unknown, not a guess" "$(hv "$d")" "unknown Notification 3 0"
hook_view "" w1 "$NOW"; ck "V14 no state dir is unknown" "$HV_STATE" "unknown"

# ---- L: the log ------------------------------------------------------------
# Rows are written by a detached child; wait for the expected count.
rows_wait() {   # <file> <n>
    local i
    for (( i = 0; i < 100; i++ )); do
        [[ -f "$1" ]] && (( $(wc -l < "$1") >= $2 )) && return 0
        sleep 0.1
    done
    return 1
}
SD="$WORK/state"; mkdir -p "$SD/heartbeat"
DAY=$(date -d "@$NOW" +%F); LOG="$SD/pane-state-shadow/$DAY.tsv"
run_ps() {   # <shadow-env> <fixture> [extra args] -> stdout
    NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW="$1" bash "$HELPER" --fixture "$FIXDIR/$2" \
        --window 9 --name w1 --active 0 --now "$NOW" "${@:3}" 2>/dev/null
}
grep -q -- '--now)' "$HELPER" || th_abort "pane-state.sh has no --now flag"

echo "=== L: the log ==="
hb "$SD" busy $((NOW-5)) PostToolUse
out=$(run_ps 1 busy-orchestrator-win1.ansi --heartbeat-file /nonexistent)
rows_wait "$LOG" 1 || true
ck "L1 a busy capture read off the screen, hook busy: agree" \
    "$(tail -1 "$LOG" 2>/dev/null | cut -f1,3-6,10,13)" "$(printf 'v1\tw1\tbusy\tscreen\tbusy\tbusy\t1')"
run_ps 1 idle-empty-synthetic.ansi --heartbeat-file "$SD/heartbeat/w1.json" >/dev/null
rows_wait "$LOG" 2 || true
ck "L2 hook route prints busy over an idle screen: route=hook, disagreement logged" \
    "$(tail -1 "$LOG" 2>/dev/null | cut -f4-6,10,11,13)" "$(printf 'busy\thook\tbusy\tidle\tblank\t0')"
run_ps 0 idle-empty-synthetic.ansi >/dev/null; run_ps "" idle-empty-synthetic.ansi >/dev/null
sleep 1
ck "L3 NEXUS_PS_SHADOW=0, and fixture mode without =1, write no row" "$(wc -l < "$LOG")" "2"
rm -rf "$SD"
NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=1 bash "$HELPER" --fixture "$FIXDIR/idle-empty-synthetic.ansi" \
    --window 9 --name w1 --active 0 --now "$NOW" >/dev/null 2>&1
sleep 1
ck "L4 a missing state dir is never created" "$([[ -e "$SD" ]] && echo created || echo absent)" "absent"
mkdir -p "$SD/pane-state-shadow"; chmod 555 "$SD/pane-state-shadow"
a=$(NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=1 bash "$HELPER" --fixture "$FIXDIR/idle-empty-synthetic.ansi" --window 9 --name w1 --active 0 --now "$NOW" 2>&1; echo "rc=$?")
b=$(NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=0 bash "$HELPER" --fixture "$FIXDIR/idle-empty-synthetic.ansi" --window 9 --name w1 --active 0 --now "$NOW" 2>&1; echo "rc=$?")
chmod 755 "$SD/pane-state-shadow"
ck "L5 an unwritable log dir changes nothing on stdout, stderr or rc" "$a" "$b"

# L6-L8 (your-org/nexus-code#2150): the writer's path FOLLOWS THE CONFIGURED
# ROOT and nothing else. A run whose NEXUS_STATE_DIR names a private dir writes
# there and never under the NEXUS_ROOT it inherited (the decoy gate's, or the
# real one); with only NEXUS_ROOT set it writes under <root>/monitor/.state.
SDX="$WORK/cfg-state"; RTY="$WORK/inherited-root"
mkdir -p "$SDX" "$RTY/monitor/.state"
NEXUS_ROOT="$RTY" NEXUS_STATE_DIR="$SDX" NEXUS_PS_SHADOW=1 bash "$HELPER" --fixture "$FIXDIR/idle-empty-synthetic.ansi" \
    --window 9 --name w1 --active 0 --now "$NOW" >/dev/null 2>&1
rows_wait "$SDX/pane-state-shadow/$DAY.tsv" 1 || true
sleep 1
ck "L6 NEXUS_STATE_DIR wins: the row lands in the configured dir" "$(wc -l < "$SDX/pane-state-shadow/$DAY.tsv" 2>/dev/null)" "1"
ck "L7 ...and nothing is written under the inherited NEXUS_ROOT" \
    "$(find "$RTY" -name '*.tsv' 2>/dev/null | wc -l)" "0"
NEXUS_ROOT="$RTY" NEXUS_PS_SHADOW=1 bash "$HELPER" --fixture "$FIXDIR/idle-empty-synthetic.ansi" \
    --window 9 --name w1 --active 0 --now "$NOW" >/dev/null 2>&1
rows_wait "$RTY/monitor/.state/pane-state-shadow/$DAY.tsv" 1 || true
ck "L8 with only NEXUS_ROOT set the row lands under <root>/monitor/.state" \
    "$(wc -l < "$RTY/monitor/.state/pane-state-shadow/$DAY.tsv" 2>/dev/null)" "1"

# ---- O: the hook view overrides the screen in the safe direction only ------
echo "=== O: hook busy over an idle screen (#2067, #2063) ==="
SD="$WORK/ovr"; mkdir -p "$SD/heartbeat"
cp "$(command -v sleep)" "$WORK/claude"
# The pane pid is a SHELL (as under claude-loop.sh); claude is its child and starts 2 s later.
bash -c 'sleep 2; "$0" 60 & wait' "$WORK/claude" & PANE=$!
trap 'kill "$PANE" ${CL:-} 2>/dev/null; rm -rf "${WORK:?}"' EXIT
sleep 4
CL=$(pgrep -x claude -P "$PANE")
st_of() { awk -v hz="$(getconf CLK_TCK)" -v b="$(awk '$1=="btime"{print $2}' /proc/stat)" \
    '{ sub(/^.*\) /, ""); print b + int($20 / hz) }' "/proc/$1/stat"; }
ST=$(st_of "$CL"); SHST=$(st_of "$PANE")
NOWR=$(date +%s)
ov() {   # <fixture> [now] -> state and src fields; the pane is a live process of known start
    NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=0 bash "$HELPER" --fixture "$FIXDIR/$1" --pane-pid "$PANE" \
        --window 9 --name w1 --active 0 --now "${2:-$NOWR}" --heartbeat-file /nonexistent 2>/dev/null \
        | tr ' ' '\n' | grep -E '^(state|src)=' | paste -sd' '
}
hb "$SD" busy $((NOWR-1)) PostToolUse
ck "O1 hook busy after the pane started + idle screen: busy src=hook" "$(ov idle-empty-synthetic.ansi)" "state=busy src=hook"
hb "$SD" busy $((ST-30)) PostToolUse
hb "$SD" busy $((ST-1)) PostToolUse
ck "O1e shell started long before, claude after the busy record (a restarted claude): no override" "$(ov idle-empty-synthetic.ansi)" "state=idle"
hb "$SD" busy $((SHST-30)) PostToolUse
ck "O1b a busy record from BEFORE the pane's process started (earlier session) does not override" "$(ov idle-empty-synthetic.ansi)" "state=idle"
hb "$SD" busy $((NOWR-1)) PostToolUse
ck "O1c a busy record older than the 1800 s bound does not override" "$(ov idle-empty-synthetic.ansi $((NOWR+1801)))" "state=idle"
ck "O1d the same record inside the bound still overrides" "$(ov idle-empty-synthetic.ansi $((NOWR+1790)))" "state=busy src=hook"
hb "$SD" idle_prompt $((NOWR-1)) Stop
ck "O2 hook idle + idle screen: idle (no override)" "$(ov idle-empty-synthetic.ansi)" "state=idle"
ck "O3 hook idle + busy screen: busy from the screen (hook-idle never overrides)" "$(ov busy-orchestrator-win1.ansi)" "state=busy"
rm -f "$SD/heartbeat/w1.json"
ck "O4 no hook record + idle screen: idle" "$(ov idle-empty-synthetic.ansi)" "state=idle"

# ---- I: invariance over the whole fixture manifest -------------------------
echo "=== I: the log never changes a verdict ==="
SD="$WORK/inv"; mkdir -p "$SD/heartbeat"; hb "$SD" busy $((NOW-5)) PostToolUse
n=0 diff_n=0 diff_list=""
while IFS=$'\t' read -r f _rest; do
    [[ -z "$f" || "$f" == \#* ]] && continue
    [[ -f "$FIXDIR/$f" ]] || continue
    n=$(( n + 1 ))
    on=$(NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=1 bash "$HELPER" --fixture "$FIXDIR/$f" --window 9 --name w1 --active 0 --now "$NOW" 2>&1; echo "rc=$?")
    off=$(NEXUS_STATE_DIR="$SD" NEXUS_PS_SHADOW=0 bash "$HELPER" --fixture "$FIXDIR/$f" --window 9 --name w1 --active 0 --now "$NOW" 2>&1; echo "rc=$?")
    [[ "$on" == "$off" ]] || { diff_n=$(( diff_n + 1 )); diff_list+=" $f"; }
done < "$MANIFEST"
(( n > 100 )) || th_abort "the manifest yielded only $n fixtures"
ck "I1 identical output with the log on and off, $n captures${diff_list:+ (differ:$diff_list)}" "$diff_n" "0"
rows_wait "$SD/pane-state-shadow/$DAY.tsv" "$n" || true
ck "I2 one row per captured verdict" "$(wc -l < "$SD/pane-state-shadow/$DAY.tsv" 2>/dev/null)" "$n"

# ---- R: the report ---------------------------------------------------------
echo "=== R: the report ==="
RD="$WORK/rep"; mkdir -p "$RD"
{
    printf 'v1\t1\twa\tbusy\thook\tbusy\tPostToolUse\t3\t0\tbusy\tblank\t0\t1\n'
    printf 'v1\t2\twa\tbusy\thook\tbusy\tPostToolUse\t3\t0\tbusy\tblank\t0\t1\n'
    printf 'v1\t3\twb\tbusy\thook\tbusy\tPostToolUse\t90\t0\tidle\tblank\t0\t0\n'
    printf 'v1\t4\twb\tidle\tscreen\tidle\tStop\t9\t0\tidle\tblank\t0\t1\n'
    printf 'v1\t5\twc\tempty\tscreen\tnone\t-\t-\t0\tnoinput\t-\t0\t-\n'
    printf 'v0\tjunk\n'
} > "$RD/2026-01-01.tsv"
rep=$(bash "$REPORT" --dir "$RD")
ck "R1 busy: 3 rows, 3 comparable, 66.7% agree, 2 windows" \
    "$(awk '/^$/ && seen {done=1} /^hook state/{seen=1} seen && !done && $1=="busy"{print $2,$3,$4,$5}' <<<"$rep")" "3 3 66.7 2"
ck "R2 the disagreement is named with its age bucket" \
    "$(grep -c 'busy (PostToolUse) vs screen idle *1 *1 *0 *1 *0' <<<"$rep")" "1"
ck "R3 --window filters" "$(bash "$REPORT" --dir "$RD" --window wa | awk '/^$/ && seen {done=1} /^hook state/{seen=1} seen && !done && $1=="busy"{print $2}')" "2"
bash "$REPORT" --dir "$WORK/nowhere" >/dev/null 2>&1; ck "R4 no log is exit 3" "$?" "3"

echo
_ran=$(( PASS + FAIL ))
if (( _ran == EXPECTED_ASSERTIONS )); then
    printf '  PASS: every declared assertion executed (%d)\n' "$EXPECTED_ASSERTIONS"; _th_pass
else
    printf '  FAIL: assertion count drifted — ran %d, expected %d\n' "$_ran" "$EXPECTED_ASSERTIONS" >&2; _th_fail
fi
th_summary_and_exit
