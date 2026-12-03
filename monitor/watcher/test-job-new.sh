#!/usr/bin/env bash
# test-job-new.sh — `ng job-new` (monitor/job-new), the standard Slurm job template
# (ruling PIPELINE-r1 §1 and §3, #509), and its agreement with
# `ng job-precheck`.
#
# SYNTHETIC fixtures only: a fake nexus root holding copies of job-new, job-precheck,
# repo-root.sh and the three pinned helpers (a template job's `nexus` must be the checker's OWN
# root, skeptic F1, so the checker under test runs from there), a fake sandbox state dir for the
# net-fallback log (the config's `sandbox_state_dir`), a synthetic precheck config, and a
# throwaway lane repository. Nothing here reads the real tree.
#
#   F  every floor element, removed or altered in a generated script, makes
#      `--check` FAIL (exit 10) for that element's line; a few also reach job-precheck.
#   R  the generated scripts are EXECUTED (env -i, the body on stdin as the sandbox
#      wrapper does) and each runtime refusal fires with its own exit code.
#   S  sizing: repeat regions, loops, function bodies, -k, --t-outer, a stale STEPS edit.
#   M  family manifests: built, checked, and refused in-job when mode/row/sha differ.
#   P  job-precheck: a template job is rc 0 (PASS small=yes); a broken floor is FAIL floor;
#      the M2 form is accepted only through a verified floor; the pre-#509 double-count
#      (a mutant that no longer recognises the outer re-exec) FAILs the same job.
#
# Run: bash monitor/watcher/test-job-new.sh
set -uo pipefail
if [[ -z "${_JOB_NEW_TEST_REEXEC:-}" ]]; then
    export _JOB_NEW_TEST_REEXEC=1
    exec env -u NEXUS_ROOT -u NEXUS_JOB_PRECHECK_CONF -u NEXUS_JOB_PRECHECK_FAULT \
        bash "${BASH_SOURCE[0]}" "$@"
fi
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' monitor/job-new monitor/job-precheck monitor/slurm-rss-watchdog \
        monitor/job-template/netfb-control.txt monitor/slurm-env-assert.sh monitor/ng
}
gp_handle "$@"
. "$_dir/_test_helpers.sh"
MON=$(cd "$_dir/.." && pwd)
[[ -x /usr/bin/python3 ]] || { echo "SKIP: no /usr/bin/python3"; exit 77; }

W=$(mktemp -d "${TMPDIR:-/tmp}/test-job-new.XXXXXX") || { echo "mktemp failed" >&2; exit 2; }
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
NX="$W/nexus"; ST="$W/state"; L="$W/lane"
# THE FIXTURES' STEP INTERPRETER (suite-r6 1000109: node02's /usr/bin/python3 is a regular file
# with 2 hard links, so job-precheck's hard-link rule read small=no and 63 fixtures failed for the
# node, not the code). It must be a regular file with nlink 1 on every node: $NEXUS_TEST_PYTHON
# (the suite job exports a shared-filesystem interpreter), else a private copy of the system
# python3. Anything else REFUSES here, loudly, naming the node, instead of failing fixture by fixture.
if [[ -n "${NEXUS_TEST_PYTHON:-}" ]]; then
    PYI="$NEXUS_TEST_PYTHON"
else
    mkdir -p "$W/pyi" && cp /usr/bin/python3 "$W/pyi/python3"; PYI="$W/pyi/python3"
fi
if [[ ! -f "$PYI" || -L "$PYI" || "$(stat -c %h "$PYI" 2>/dev/null)" != 1 ]]; then
    printf 'REFUSED: node %s: the fixtures'"'"' interpreter %s is not a regular file with nlink 1 (nlink %s)\n' \
        "$(hostname)" "$PYI" "$(stat -c %h "$PYI" 2>/dev/null || echo '?')" >&2
    exit 2
fi
# a copy finds its stdlib from its own location (sys.prefix comes from the executable's path):
# prove it can, or REFUSE, instead of failing fixtures one by one
if ! "$PYI" -I -c 'import json, hashlib' > /dev/null 2>&1; then
    printf 'REFUSED: node %s: the fixtures'"'"' interpreter %s cannot import json, hashlib (stdlib not found)\n' \
        "$(hostname)" "$PYI" >&2
    exit 2
fi
echo "  fixture interpreter: $PYI (regular, nlink 1, stdlib ok, sha256 $(sha256sum "$PYI" | cut -c1-16))"
mkdir -p "$NX/monitor/job-template" "$ST/slurm-logs" "$L/jobs" "$W/served" "$W/canon"
cp "$MON/slurm-env-assert.sh" "$MON/slurm-rss-watchdog" "$NX/monitor/"
cp "$MON/job-template/netfb-control.txt" "$NX/monitor/job-template/"
cp "$MON/job-new" "$MON/job-precheck" "$MON/repo-root.sh" "$NX/monitor/"
JN="$NX/monitor/job-new"; JP="$NX/monitor/job-precheck"; cp "$JP" "$W/jp.orig"
# with_jp <mutant precheck file> <cmd...>: run <cmd> with the mutant IN the checker's root (a copy
# elsewhere would fail F1's own-root rule for the wrong reason), then put the subject back
with_jp() {
    local m="$1"; shift
    cp "$m" "$JP" && chmod 0755 "$JP"
    "$@"
    cp "$W/jp.orig" "$JP" && chmod 0755 "$JP"
}
git init -q "$L"
th_require_fixture_repo "$L" "lane fixture repo"
G() { git -C "$L" -c user.email=t@example.invalid -c user.name=t "$@"; }
sha() { sha256sum "$1" | cut -c1-64; }
printf '# synthetic barred list\n%s/barred-dir\n' "$W" > "$W/barred.txt"
printf 'section\tlink_name\tlink_text\trealpath_recorded\thop\tcontent_sha256\tcontent_sha_kind\tlatest_source\n' > "$W/map.tsv"
printf 'LINK\tsite\t%s/served\t%s/served\tsingle-hop\t\t\tw1\n' "$W" "$W" >> "$W/map.tsv"
CONF="$W/conf"
{
    echo "exclude_nodes = node01,node02"
    echo "small_cpu_hours_max = 10"
    echo "time_margin_seconds = 300"
    echo "barred_paths = $W/barred.txt"
    echo "barred_paths_sha256 = $(sha "$W/barred.txt")"
    echo "served_map = $W/map.tsv"
    echo "served_map_sha256 = $(sha "$W/map.tsv")"
    echo "deny_prefix = $W/canon/"
    echo "allow_prefix = /dev/null"
    echo "allow_prefix = /usr/"
    echo "allow_prefix = /bin/"
    echo "allow_prefix = $(dirname "$PYI")/"
    # the interpreter is code the job RUNS: it must sit under a system prefix to stay small=yes.
    # Naming one replaces the built-in list, so the built-in roots are named too.
    for s in /usr/ /bin/ /lib/ /lib64/ /etc/ /dev/ /app/ /opt/conda/ "$(dirname "$PYI")/"; do echo "system_prefix = $s"; done
    echo "system_prefix = $W/ml/"
    echo "allow_prefix = $W/ml/"
    echo "scratch_prefix = $W/scr/"
    echo "mem_guard_name = slurm-mem-guard.sh"
    echo "sandbox_state_dir = $ST"
    echo "m2_python = $PYI"
    echo "m2_python_sha256 = $(sha "$PYI")"
} > "$CONF"
G commit -q --allow-empty -m init

STEP1='/usr/bin/timeout -k 10 300 /usr/bin/python3 -B -I -c "print(1)" > "$OUT/a.txt" < /dev/null; rc=$?
echo "STEP rc=$rc"'

# gen <name> <steps> [job-new args...] -> GEN_RC GEN_OUT SCRIPT (in jobs/<name>/, committed)
gen() {
    local n="$1" steps="$2"; shift 2
    steps="${steps//\/usr\/bin\/python3/$PYI}"   # every fixture step runs the nlink-1 interpreter
    mkdir -p "$L/jobs/$n"; printf '%s\n' "$steps" > "$W/steps-$n"
    SCRIPT="$L/jobs/$n/run.sbatch"
    GEN_RC=0
    GEN_OUT=$("$JN" new --out "$SCRIPT" --name "${GEN_NAME:-w-$n}" --steps "$W/steps-$n" --config "${GEN_CONF:-$CONF}" \
        --nexus-root "${GEN_NX:-$NX}" --state-dir "${GEN_ST:-$ST}" "$@" 2>&1) || GEN_RC=$?
    if [[ "$GEN_RC" == 0 ]]; then G add "jobs/$n/run.sbatch" && G commit -qm "$n" >/dev/null; fi
}
chk() { CHK_RC=0; CHK_OUT=$("$JN" --check "$1" --config "$CONF" 2>&1) || CHK_RC=$?; }
# pc <script> -> PC_RC PC_OUT (job-precheck from the lane root; ONE job tracked at a time)
pc() { PC_RC=0; PC_OUT=$(cd "$L" && "$JP" "$1" --config "$CONF" --submit-dir "$L" 2>&1) || PC_RC=$?; }
WD="$L/jobs/.job-new-witness"     # job-new's witness dir: <parent of the job dir>/.job-new-witness/<job dir name>/
# witp <script> -> the witness path the job checks: <WD>/<job dir name>/<script name>.<its sha256>
witp() { printf '%s/%s/%s.%s' "$(dirname "$(dirname "$1")")/.job-new-witness" "$(basename "$(dirname "$1")")" \
    "$(basename "$1")" "$(sha "$1")"; }
# wit <script>: a 0444 witness for a HAND-MUTATED fixture (job-new writes one only for what it generates),
# so a runtime fixture reaches the floor line it is about instead of the START witness refusal
wit() { local w; w=$(witp "$1"); mkdir -p "$(dirname "$w")"; [[ -e "$w" ]] || { cp "$1" "$w" && chmod 0444 "$w"; }; }
unpark() {    # every parked job dir back in place
    local d
    for d in "$W"/parked/*/; do [[ -d "$d" ]] && mv "$d" "$L/jobs/"; done
}
# only <name>: park every other job OUTSIDE the repo, so the walk sees one job. The witnesses stay: their
# dir carries job-new's `*` .gitignore, so `git add -A` never tracks them (asserted in group W)
jn_only() {
    local d
    mkdir -p "$W/parked"
    unpark
    for d in "$L"/jobs/*/; do
        [[ "$(basename "$d")" == "$1" ]] || mv "$d" "$W/parked/"
    done
    G add -A jobs && G commit -qm "only $1" --allow-empty >/dev/null
}
# mutate <file> <old> <new>: an exact, ONCE-only replacement (a silent miss would test nothing)
mutate() {
    chmod u+w "$1"
    python3 - "$1" "$2" "$3" <<'EOF' || { printf '  FAIL: FIXTURE pattern did not match once: %q\n' "$2" >&2; _th_fail; }
import sys
p, o, n = sys.argv[1:4]
s = open(p, encoding='utf-8').read()
if s.count(o) != 1:
    sys.stderr.write('pattern %r matches %d times\n' % (o, s.count(o)))
    sys.exit(3)
open(p, 'w', encoding='utf-8').write(s.replace(o, n))
EOF
}
# maybe <run|why> <assert-fn> <label> ...: exactly ONE counted call either way, the assert or a
# declared SKIP naming why, so every assertion site executes once and the count is derivable
maybe() {
    [[ "$1" == run ]] && { shift; "$@"; return; }
    th_skip "$3" "$1"
}
JOBID=1234500
RUN_ENV=()     # extra NAME=value words for run()'s environment (the H3 fixtures); empty by default
# run [args...] -> RUN_RC RUN_OUT: the job body on stdin (the sandbox wrapper's `bash -s`)
run() {
    JOBID=$(( JOBID + 1 ))
    RUN_RC=0
    RUN_OUT=$(cd "$L" && env -i HOME="$W" PATH=/usr/bin:/bin SLURM_EXPORT_ENV="${EXPORT_ENV:-NONE}" ${RUN_ENV[@]+"${RUN_ENV[@]}"} \
        SLURM_JOB_ID="$JOBID" timeout -k 10 200 /bin/bash -s -- "$@" < "$SCRIPT" 2>&1) || RUN_RC=$?
}
logf() { printf '%s/slurm-logs/__abs__%s/slurm-%s.log' "$ST" "$(dirname "$SCRIPT")" "$1"; }
BANNER="sandbox: WARNING — network filter fell back from 'filtered' to 'open'."

echo "── generate + check: the M1 base"
gen base "$STEP1"; GEN_BASE_OUT="$GEN_OUT"
assert_eq "generate M1: exit 0" "$GEN_RC" 0
assert_contains "generate M1: wrote it" "$GEN_OUT" "JOB-NEW WROTE $SCRIPT"
assert_eq "generated file is mode 0555" "$(stat -c %a "$SCRIPT")" 555
chk "$SCRIPT"
assert_eq "--check M1: exit 0" "$CHK_RC" 0
assert_contains "--check M1: PASS" "$CHK_OUT" "JOB-NEW PASS floor=v4 sha=$(sha "$SCRIPT")"
# bound = env assert 60+60 + step 300+10 + netfb 2 x (30+5) = 500; T = 500 + 300 (test margin)
# = 800; --time = ceil60(800 + 120 + 180) = 1100, rounded up to 1140 = 00:19:00
assert_contains "sizing: bound 500, T 800" "$CHK_OUT" "bound 500 s; T_OUTER 800 s; --time 00:19:00"
assert_contains "the exec line carries T_OUTER" "$(cat "$SCRIPT")" "exec /usr/bin/timeout --kill-after=120 800 /bin/bash -p $SCRIPT"
assert_contains "--exclude from the config" "$(cat "$SCRIPT")" "#SBATCH --exclude=node01,node02"
BASE_SCRIPT="$SCRIPT"; cp "$SCRIPT" "$W/base.orig"
restore() { chmod u+w "$BASE_SCRIPT"; cp "$W/base.orig" "$BASE_SCRIPT"; }
# CROSS-GROUP STATE (suite-r5 1000108: a group's last mutation leaked into a later group). Every
# group after this one is bracketed: group_end restores the base script, group_begin asserts that
# it is PRISTINE (the sha of base.orig) BEFORE restoring again, so a group that fails to clean up
# is a named FAIL at the next group, never a silent input to it. jn_only parks jobs outside the
# repo, so group_begin first brings every parked job back.
BASE_PRISTINE=$(sha "$W/base.orig")
base_state() {   # -> pristine | mutated | missing (the predicate group_begin and the G fixture share)
    if [[ ! -f "$BASE_SCRIPT" ]]; then echo missing
    elif [[ "$(sha "$BASE_SCRIPT")" == "$BASE_PRISTINE" ]]; then echo pristine
    else echo mutated; fi
}
group_end() {
    unpark
    restore
}
group_begin() {   # group_begin <title>
    unpark
    assert_eq "the base script is pristine at the start of: $1" "$(base_state)" pristine
    restore
    echo "── $1"
}

group_end
group_begin "G: the cross-group guard catches a mutation a group leaves behind"
# a group that ENDS WITHOUT group_end (the suite-r5 defect, planted): the guard's predicate, the one
# group_begin asserts on, must see the mutation, and a missing base script, as not pristine
mutate "$BASE_SCRIPT" 'echo "END rc=$FIN_X"' 'echo "leaked"'
assert_eq "G a mutation left behind: the guard sees it" "$(base_state)" mutated
assert_contains "G group_begin FAILs on exactly that predicate" "$(declare -f group_begin)" \
    'assert_eq "the base script is pristine at the start of: $1" "$(base_state)" pristine'
mv "$BASE_SCRIPT" "$W/base.moved"
assert_eq "G a base script moved away: the guard sees it" "$(base_state)" missing
mv "$W/base.moved" "$BASE_SCRIPT"
# ... and the REAL group_begin FAILs on it: run in a CHILD process (its own counters, its output
# asserted here) against a mutated COPY, so the suite's own base script and tallies are untouched
mkdir -p "$W/gprobe/parked"; cp "$W/base.orig" "$W/gprobe/base.sbatch"
mutate "$W/gprobe/base.sbatch" 'echo "END rc=$FIN_X"' 'echo "leaked"'
G_OUT=$(BASE_SCRIPT="$W/gprobe/base.sbatch" BASE_PRISTINE="$BASE_PRISTINE" W="$W/gprobe" L="$W/gprobe" \
    bash -c ". '$_dir/_test_helpers.sh'; $(declare -f sha restore base_state unpark group_begin)
: ; group_begin probe; echo \"PROBE FAIL=\$FAIL\"" 2>&1)
assert_contains "G the real group_begin FAILs on a leaked mutation" "$G_OUT" "FAIL: the base script is pristine at the start of: probe"
assert_contains "G ... and counts it (FAIL=1 in the child)" "$G_OUT" "PROBE FAIL=1"
group_end
group_begin "F: every floor element, altered, FAILs --check"
# floor_case <label> <old> <new> [<want>]
floor_case() {
    local label="$1" old="$2" new="$3" want="${4:-differs from the v4 template}"
    restore
    mutate "$BASE_SCRIPT" "$old" "$new"
    chk "$BASE_SCRIPT"
    assert_eq "F $label: --check exit 10" "$CHK_RC" 10
    assert_contains "F $label: says why" "$CHK_OUT" "$want"
}
U='ulimit -v 4194304 || { echo "REFUSED: cannot set the memory guard ulimit -v 4194304"; exit 9; }'
floor_case "exclude list" '#SBATCH --exclude=node01,node02' '#SBATCH --exclude=node01'
floor_case "--export=NONE" '#SBATCH --export=NONE
' ''
floor_case "--time" '#SBATCH --time=00:19:00' '#SBATCH --time=00:09:00'
floor_case "top-level ulimit" "$U
" ''
EXL=$(grep '^if \[ -z "\${NEXUS_JOB_OUTER' "$W/base.orig")
floor_case "ulimit moved after the re-exec" "$U
$EXL" "$EXL
$U"
floor_case "re-exec kill-after" '--kill-after=120 800' '--kill-after=30 800'
floor_case "re-exec T_OUTER" '--kill-after=120 800 ' '--kill-after=120 700 '
floor_case "re-exec by path" "/bin/bash -p $BASE_SCRIPT \"\$@\"" '/bin/bash -p "$0" "$@"'
floor_case "re-exec in privileged mode (sk2022 H3)" "/bin/bash -p $BASE_SCRIPT" "/bin/bash $BASE_SCRIPT"
floor_case "the inherited-function refusal (sk2022 H3)" '[[ -z $(builtin compgen -A function) ]] || ' ''
floor_case "SHA readonly (sk2022 H1)" 'SHA=/usr/bin/sha256sum; readonly SHA' 'SHA=/usr/bin/sha256sum'
floor_case "END hashes by the literal path (sk2022 H1)" 'es=$(/usr/bin/sha256sum < "$0"' 'es=$("$SHA" < "$0"'
floor_case "END exits by builtin (sk2022 H2)" 'builtin exit 17; }' 'exit 17; }'
floor_case "export check" '[ "${SLURM_EXPORT_ENV:-}" = NONE ] || ' ''
floor_case "sha256sum self-pin" 'o=$("$SHA" "$SHA" < /dev/null); ' ''
floor_case "self-path check" "[ \"\$0\" = \"$BASE_SCRIPT\" ] || " ''
floor_case "self-sha against argv 1" '[ -n "${1:-}" ] && [ "$SELF" = "$1" ] || ' ''
floor_case "pin timeout" 'pin /usr/bin/timeout ' 'true /usr/bin/timeout '
floor_case "pin bash" 'pin /bin/bash ' 'true /bin/bash '
floor_case "pin env-assert" "pin $NX/monitor/slurm-env-assert.sh" "true $NX/monitor/slurm-env-assert.sh"
floor_case "env assert step" 'slurm-env-assert.sh --self-test <' 'slurm-env-assert.sh <'
floor_case "fresh OUT refusal" '/bin/mkdir "$OUT" || { echo "REFUSED: cannot create the fresh output dir $OUT"; exit 3; }' '/bin/mkdir -p "$OUT"'
floor_case "START line" 'echo "START node=' 'echo "BEGIN node='
floor_case "rc-unset refusal" 'FIN_X=16; }' 'FIN_X=0; }'
floor_case "netfb whole-line count" '"$GREP" -cxF -- "$BANNER" "$NETFB_LOG"' '"$GREP" -cF -- "$BANNER" "$NETFB_LOG"'
floor_case "netfb control pin" "pin $NX/monitor/job-template/netfb-control.txt" "true $NX/monitor/job-template/netfb-control.txt"
floor_case "netfb control must be 1" '[ "$nc" = 1 ] ||' '[ -n "$nc" ] ||'
floor_case "netfb FAIL sets rc 15" '[ "$FIN_X" = 0 ] && FIN_X=15' 'true'
floor_case "END line" 'echo "END rc=$FIN_X"' 'echo "done"'
floor_case "exit with the real rc" 'exit "${rc:-0}"' 'exit 0'
floor_case "fin runs on the EXIT trap (v4)" 'builtin trap end_job EXIT;' 'builtin trap end_rehash EXIT;'
floor_case "fin returns the rc to the re-hash (v4)" 'return "$FIN_X"' 'return 0'
floor_case "outer hash of S against argv 1 (v4, #2089)" '[ -n "${1:-}" ] && [ "${s%% *}" = "$1" ] || { echo "REFUSED: before the re-exec' '[ -n "${1:-}" ] || { echo "REFUSED: before the re-exec'
floor_case "outer pin of sha256sum (v4)" 'if [ -z "${NEXUS_JOB_OUTER:-}" ]; then o=$(/usr/bin/sha256sum /usr/bin/sha256sum < /dev/null); ' 'if [ -z "${NEXUS_JOB_OUTER:-}" ]; then o=; '
floor_case "sizing table" '#   bound 500;' '#   bound 400;'
floor_case "header cap without a need" '"cap_kb":4194304' '"cap_kb":8388608' 'give --cap-need'
floor_case "header names another script" "\"script\":\"$BASE_SCRIPT\"" "\"script\":\"$L/jobs/other/run.sbatch\"" 'is not in the job dir'
floor_case "STEPS edited, not regenerated" "timeout -k 10 300 $PYI" "timeout -k 10 900 $PYI" 'differs from the v4 template'
restore
chk "$BASE_SCRIPT"
assert_eq "restored base passes again (the mutations were the cause)" "$CHK_RC" 0
restore; mutate "$BASE_SCRIPT" "pin $NX/monitor/slurm-env-assert.sh" "true $NX/monitor/slurm-env-assert.sh"
pc "$BASE_SCRIPT"
assert_eq "P a broken floor: precheck exit 10" "$PC_RC" 10
assert_contains "P a broken floor: FAIL floor" "$PC_OUT" "JOB-PRECHECK FAIL floor: line"
restore; mutate "$BASE_SCRIPT" "$U
" ''
pc "$BASE_SCRIPT"
assert_contains "P no ulimit: FAIL floor" "$PC_OUT" "JOB-PRECHECK FAIL floor:"
assert_contains "P no ulimit: and FAIL mem (every line analysed)" "$PC_OUT" "JOB-PRECHECK FAIL mem:"
restore

group_end
group_begin "R: the generated M1 job, executed"
SCRIPT="$BASE_SCRIPT"; H=$(sha "$SCRIPT")
run "$H"
assert_eq "R no log: exit 15 (NETFB FAIL, steps passed)" "$RUN_RC" 15
assert_contains "R no log: says so" "$RUN_OUT" "NETFB FAIL: no log at $(logf "$JOBID")"
assert_contains "R the steps ran" "$RUN_OUT" "STEP rc=0"
assert_contains "R pins checked" "$RUN_OUT" "PIN OK $NX/monitor/job-template/netfb-control.txt"
assert_contains "R env assert ran" "$RUN_OUT" "SENTINEL slurm-env-assert self-test=ok"
assert_contains "R the M1 cap is set" "$RUN_OUT" "MEMGUARD form=M1 ulimit -v 4194304"
assert_contains "R START" "$RUN_OUT" "START node="
assert_contains "R END" "$RUN_OUT" "END rc=15"
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"
printf 'sandbox: warning: unrelated line\n' > "$(logf $next)"
run "$H"
assert_eq "R clean log: exit 0" "$RUN_RC" 0
assert_contains "R clean log: count 0" "$RUN_OUT" "NETFB count=0 (control 1): no fallback banner"
# v4 (#2133, #2123): no file is written into $OUT by the NETFB step: the out dir holds only what STEPS wrote
assert_eq "R v4: OUT holds only the step's own file (no netfb-plant.log)" "$(ls "$(dirname "$SCRIPT")/out-$JOBID")" "a.txt"
next=$(( JOBID + 1 ))
printf '%s\n%s (near miss)\n' "$BANNER" "$BANNER" > "$(logf $next)"
run "$H"
assert_eq "R open filter: steps rc kept (0)" "$RUN_RC" 0
assert_contains "R open filter: whole-line count 1, not 2" "$RUN_OUT" "NETFB count=1 (control 1): filter OPEN"
# the control's potency: a job that counts by substring must end NETFB FAIL (rc 15): the REAL generated
# script with one exact edit (v4 has no planted +1 control: the property lost is proof on the real log's bytes)
nm_run() {   # nm_run <label> <old> <new> <want-substring>
    chmod u+w "$BASE_SCRIPT"; cp "$W/base.orig" "$BASE_SCRIPT"; mutate "$BASE_SCRIPT" "$2" "$3"; wit "$BASE_SCRIPT"
    next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"
    printf '%s\n%s (near miss)\n' "$BANNER" "$BANNER" > "$(logf $next)"
    SCRIPT="$BASE_SCRIPT"; run "$(sha "$BASE_SCRIPT")"
    assert_eq "$1: exit 15" "$RUN_RC" 15
    assert_contains "$1: says why" "$RUN_OUT" "$4"
    chmod u+w "$BASE_SCRIPT"; cp "$W/base.orig" "$BASE_SCRIPT"
}
nm_run "R mutant: the control is counted by substring" '"$GREP" -cxF -- "$BANNER" "$NETFB_CTL"' '"$GREP" -cF -- "$BANNER" "$NETFB_CTL"' "NETFB FAIL: the control counted '2', not 1"
run 0000000000000000000000000000000000000000000000000000000000000000
assert_eq "R wrong sha in argv 1: exit 8" "$RUN_RC" 8
assert_contains "R wrong sha: the OUTER shell refuses before the re-exec (v4)" "$RUN_OUT" "REFUSED: before the re-exec"
assert_not_contains "R wrong sha: no START (nothing ran)" "$RUN_OUT" "START node="
run
assert_eq "R no argv 1: exit 8" "$RUN_RC" 8
EXPORT_ENV=ALL run "$H"
assert_eq "R SLURM_EXPORT_ENV=ALL: exit 5" "$RUN_RC" 5
mkdir -p "$(dirname "$SCRIPT")/out-$(( JOBID + 1 ))"
run "$H"
assert_eq "R OUT exists: exit 3" "$RUN_RC" 3
cp "$NX/monitor/slurm-env-assert.sh" "$W/ea.bak"; printf '# drift\n' >> "$NX/monitor/slurm-env-assert.sh"
run "$H"
assert_eq "R a pinned helper changed: exit 8" "$RUN_RC" 8
assert_contains "R pinned helper: names it" "$RUN_OUT" "REFUSED: pin mismatch $NX/monitor/slurm-env-assert.sh"
chk "$SCRIPT"
assert_contains "--check sees the stale pin before submit" "$CHK_OUT" "pin $NX/monitor/slurm-env-assert.sh is stale"
cp "$W/ea.bak" "$NX/monitor/slurm-env-assert.sh"
RUN_RC=0; RUN_OUT=$( (ulimit -v 2000000 || exit 99; cd "$L" && env -i HOME="$W" PATH=/usr/bin:/bin SLURM_EXPORT_ENV=NONE \
    SLURM_JOB_ID=1234599 timeout -k 10 60 /bin/bash -s -- "$H" < "$SCRIPT") 2>&1) || RUN_RC=$?
assert_eq "R the cap cannot be set (hard limit below it): exit 9" "$RUN_RC" 9
gen norc '[ -n "" ] && rc=0
echo "never set"'
SCRIPT="$L/jobs/norc/run.sbatch"; run "$(sha "$SCRIPT")"
assert_eq "R STEPS left rc unset: exit 16" "$RUN_RC" 16
assert_contains "R rc unset: says so" "$RUN_OUT" "REFUSED: the STEPS block did not set rc"
# the control's potency: a control file that counts 2 (pins regenerated to match) FAILs the count
cp "$NX/monitor/job-template/netfb-control.txt" "$W/ctl.bak"
printf '%s\n' "$BANNER" >> "$NX/monitor/job-template/netfb-control.txt"
gen ctl2 "$STEP1"
SCRIPT="$L/jobs/ctl2/run.sbatch"; run "$(sha "$SCRIPT")"
assert_eq "R a control that counts 2: exit 15" "$RUN_RC" 15
assert_contains "R control: says so" "$RUN_OUT" "NETFB FAIL: the control counted '2', not 1"
cp "$W/ctl.bak" "$NX/monitor/job-template/netfb-control.txt"

group_end
group_begin "S: sizing"
gen fn '# job-new: repeat 2
build() {
    /usr/bin/timeout -k 10 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?
}
# job-new: end
build
build'
assert_eq "S a function in repeat 2, called twice: exit 0" "$GEN_RC" 0
assert_contains "S counted twice" "$(cat "$SCRIPT")" "x2 = 220"
gen fn3 '# job-new: repeat 3
build() {
    /usr/bin/timeout -k 10 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?
}
# job-new: end
build
build'
assert_eq "S repeat 3 but 2 calls: exit 10" "$GEN_RC" 10
assert_contains "S repeat/call mismatch: says so" "$GEN_OUT" "called 2 time(s)"
gen fn0 'build() {
    /usr/bin/timeout -k 10 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?
}
build
build'
assert_eq "S a timed function with no region: exit 10" "$GEN_RC" 10
assert_contains "S function: says so" "$GEN_OUT" "inside a function body with no"
gen loop0 'for x in a b c; do
    /usr/bin/timeout -k 10 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?
done'
assert_eq "S a timed loop with no region: exit 10" "$GEN_RC" 10
assert_contains "S loop: says so" "$GEN_OUT" "inside a loop with no"
gen loop3 '# job-new: repeat 3
for x in a b c; do
    /usr/bin/timeout -k 10 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?
done
# job-new: end'
assert_eq "S a loop in repeat 3: exit 0" "$GEN_RC" 0
assert_contains "S loop x3" "$(cat "$SCRIPT")" "x3 = 330"
gen nok '/usr/bin/timeout 100 /usr/bin/python3 -B -I -c "print(2)" < /dev/null; rc=$?'
assert_eq "S a step timeout without -k: exit 10" "$GEN_RC" 10
assert_contains "S no -k: says so" "$GEN_OUT" "has no -k"
gen tlow "$STEP1" --t-outer 700
assert_eq "S --t-outer below bound + margin: exit 10" "$GEN_RC" 10
assert_contains "S --t-outer low: says so" "$GEN_OUT" "--t-outer 700 < bound 500 + 300 = 800"
gen thigh "$STEP1" --t-outer 2000
assert_eq "S --t-outer above the minimum: exit 0" "$GEN_RC" 0
assert_contains "S --time follows T_OUTER" "$(cat "$SCRIPT")" "#SBATCH --time=00:39:00"
gen sbl "$STEP1
#SBATCH --mem=99G"
assert_eq "S an #SBATCH line in STEPS: exit 10" "$GEN_RC" 10
gen exists "$STEP1"
gen exists "$STEP1"
assert_eq "S an existing --out without --force: exit 10" "$GEN_RC" 10
gen cap "$STEP1" --cap-kb 8388608 --mem 4G --cap-need "measured 6.1 GB peak"
assert_eq "S a cap above --mem: exit 10" "$GEN_RC" 10
assert_contains "S cap above --mem: says so" "$GEN_OUT" "< the cap ulimit -v 8388608"
gen cap2 "$STEP1" --cap-kb 8388608 --mem 12G --cap-need "measured 6.1 GB peak"
assert_eq "S a stated-need cap under --mem: exit 0" "$GEN_RC" 0
assert_contains "S the need is printed" "$(cat "$SCRIPT")" "# Cap above 4194304 KiB, measured need: measured 6.1 GB peak"

group_end
group_begin "A: adversarial (skeptic sk2012 on PR 2012): F1 helpers' root, F3 fail-closed sizing, F4 path characters"
# refuse <label> <steps> <want> [job-new args...]: generation must REFUSE (exit 10) naming why
refuse() {
    local label="$1" steps="$2" want="$3"; shift 3
    gen "a-$(( ++A_N ))" "$steps" "$@"
    assert_eq "A $label: exit 10" "$GEN_RC" 10
    assert_contains "A $label: says why" "$GEN_OUT" "$want"
}
A_N=0
# F1: the floor's helpers come from the checker's own root, the log from the configured state dir
mkdir -p "$W/lanenx"; cp -r "$NX/monitor" "$W/lanenx/"
GEN_NX="$W/lanenx" refuse "a lane-chosen nexus root (its own watchdog / env assert)" "$STEP1" \
    "is not this job-new's own root"
GEN_ST="$W/lanestate" refuse "a lane-chosen state dir (its own net-fallback log)" "$STEP1" \
    "is not the configured sandbox state dir"
grep -v '^sandbox_state_dir' "$CONF" > "$W/conf-nostate"
A_RC=0; mkdir -p "$L/jobs/a-nost"
A_OUT=$(env -u SANDBOX_PROJECT_DIR "$JN" new --out "$L/jobs/a-nost/run.sbatch" --name w-nost \
    --steps "$W/steps-base" --config "$W/conf-nostate" 2>&1) || A_RC=$?
assert_eq "A no state dir configured and no \$SANDBOX_PROJECT_DIR: exit 10" "$A_RC" 10
assert_contains "A no state dir: says why" "$A_OUT" "cannot establish the sandbox state dir"
mkdir -p "$L/jobs/a-spd"
A_RC=0; A_OUT=$(SANDBOX_PROJECT_DIR="$W/spd" "$JN" new --out "$L/jobs/a-spd/run.sbatch" --name w-spd \
    --steps "$W/steps-base" --config "$W/conf-nostate" 2>&1) || A_RC=$?
assert_eq "A the \$SANDBOX_PROJECT_DIR fallback: exit 0" "$A_RC" 0
assert_contains "A the fallback state dir is in the header" "$(cat "$L/jobs/a-spd/run.sbatch" 2>/dev/null)" "\"state\":\"$W/spd/.sandbox-state\""
floor_case "header names a lane nexus root" "\"nexus\":\"$NX\"" "\"nexus\":\"$W/lanenx\"" "is not this job-new's own root"
floor_case "header names a lane state dir" "\"state\":\"$ST\"" "\"state\":\"$W/lanestate\"" "is not the configured sandbox state dir"
# F4: header paths are an allowlist; nothing in them can reach a shell line
gen 'b$(touch${IFS}PWNED_B)' "$STEP1"
assert_eq "A a metacharacter in the job dir: exit 10" "$GEN_RC" 10
assert_contains "A a metacharacter in the job dir: says why" "$GEN_OUT" "path characters are limited to"
floor_case "a metacharacter in the header state" "\"state\":\"$ST\"" "\"state\":\"$ST\$(id)\"" "path characters are limited to"
# F3: every STEPS timeout and every call of a sized function attributed to a static, top-level
# call site, or --check refuses. The skeptic's four shapes (S1-S4), then four of ours that the
# pre-r11 code also sized short and accepted (trap, xargs, a loop longer than its region, while).
refuse "S1 a one-line function body called 4x" 'f() { /usr/bin/timeout -k 10 3000 /bin/true < /dev/null; }
f
f
f
f
rc=0' "a timeout on the definition line of f()"
refuse "S2 a repeat-1 function called from another function 4x" '# job-new: repeat 1
f() {
    /usr/bin/timeout -k 10 3000 /bin/true < /dev/null
}
# job-new: end
g() {
    f
}
g
g
g
g
rc=0' "calls f() from a function or from \$(...)"
refuse "S3 a repeat-1 function also called inside \$(...)" '# job-new: repeat 1
f() {
    /usr/bin/timeout -k 10 3000 /bin/true < /dev/null
}
# job-new: end
f
x=$(f)
x=$(f)
x=$(f)
rc=0' "calls f() from a function or from \$(...)"
refuse "N1 a repeat-1 function also run by trap EXIT" '# job-new: repeat 1
f() {
    /usr/bin/timeout -k 10 3000 /bin/true < /dev/null
}
# job-new: end
trap f EXIT
f
rc=0' "would disarm the END re-hash"
refuse "N3 repeat 1 around a 3-word loop" '# job-new: repeat 1
for x in a b c; do
    /usr/bin/timeout -k 10 100 /bin/true < /dev/null; rc=$?
done
# job-new: end' "the loop runs over 3 word(s), the region says 1"
refuse "N4 a while loop in a repeat region" '# job-new: repeat 2
i=0
while [ $i -lt 1000 ]; do
    /usr/bin/timeout -k 10 100 /bin/true < /dev/null; rc=$?; i=$((i+1))
done
# job-new: end' "the loop is not \`for NAME in <words>\`"
refuse "a bare timeout word (a function or PATH entry can stand in)" 'timeout -k 10 100 /bin/true < /dev/null; rc=$?' \
    "a bare program name a PATH or function could stand in for"
refuse "a loop over expanded words" '# job-new: repeat 2
for x in $LIST; do
    /usr/bin/timeout -k 10 100 /bin/true < /dev/null; rc=$?
done
# job-new: end' "the loop words are not all literal"
# G3 (skeptic sk2012 pass 2; the orchestrator's amended rule): a command word is literal, a builtin, a
# function, or "$VAR" (B1: no exactly-once binding audit; the floor enforces at run time)
refuse "S19 eval of a built command word" 'printf -v n "\x66"
eval "$n;$n"
rc=0' "\`eval\` is refused in STEPS"
refuse "source in STEPS" 'source /dev/null
rc=0' "\`source\` is refused in STEPS"
refuse "dot in STEPS" '. /dev/null
rc=0' "\`.\` is refused in STEPS"
# the fixture's `pin` line comes from a variable: a line that STARTS with `pin` in this file would read
# to the undefined-helper lint (#922) as a call of a helper the suite never defines (gfd-r6 1000110)
PINLINE="pin $PYI $(sha "$PYI")"
refuse "a bare program name" '/usr/bin/timeout -k 10 60 python3 -B -I -c "print(1)" < /dev/null; rc=$?' \
    "a bare program name a PATH or function could stand in for"
gen a-pinvar "PYX=$PYI
$PINLINE
/usr/bin/timeout -k 10 60 \"\$PYX\" -B -I -c 'print(1)' < /dev/null; rc=\$?"
assert_eq "A \"\$PYX\" assigned once to a pinned literal path: exit 0" "$GEN_RC" 0
# because the template's own text closes a quote the STEPS left open, and the STEPS alone do not (the rules step)
IFS= read -r -d '' ZS <<'ZSTEPS' || true
echo "a
rc=0
ZSTEPS
ZS=${ZS%$'\n'}
refuse "r20b STEPS that leave a double quote open: the STEPS' own lex error, not the rendered one" "$ZS" "STEPS do not lex: unclosed double quote"
IFS= read -r -d '' ZS <<'ZSTEPS' || true
echo 'a
rc=0
ZSTEPS
ZS=${ZS%$'\n'}
refuse "r20b STEPS whose open single quote the template text closes: the rules step refuses" "$ZS" "STEPS do not lex: unclosed single quote"
gen a-arithok 'N=4
echo $(( N * 2 ))
/usr/bin/timeout -k 5 30 /bin/true < /dev/null; rc=$?
[ "$rc" -eq 0 ] || exit 3'
assert_eq "A a literal-integer variable in \$(( )) and rc=\$? in -eq: exit 0" "$GEN_RC" 0
gen a-trapreset '/usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?
trap - INT'
assert_eq "A trap - INT (a reset): exit 0" "$GEN_RC" 0
# the END re-hash rides on the EXIT and TERM traps (C-V6 r1): STEPS may not reset or ignore them
refuse "trap - EXIT disarms the END re-hash" '/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?
trap - EXIT' "would disarm the END re-hash"
refuse "trap - SIGTERM disarms the outer timeout's END re-hash" '/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?
trap - SIGTERM' "would disarm the END re-hash"
refuse "unset -f end_rehash" '/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?
unset -f end_rehash' "STEPS name end_rehash"
refuse "unset -f fin (the skeptic's probe: PATH stand-in, rc 3, exit 3)" 'printf '"'"'#!/bin/sh\nexit 0\n'"'"' > "$OUT/fin"; /bin/chmod 755 "$OUT/fin"
unset -f fin
rc=3
exit 3' "unset of the floor function fin"
refuse "calling fin" '/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?
fin' "is a floor function"
refuse "unset -f pin" '/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?
unset -f pin' "unset of the floor function pin"
refuse "the floor's NETFB locals are floor variables" 'readonly nf=0 nfail= nc=1 g=0; rc=0' "binds the floor variable"
refuse "end_rehash redefined" 'end_rehash() {
    :
}
/usr/bin/timeout -k 10 60 /bin/true < /dev/null; rc=$?' "STEPS name end_rehash"
# the fail-closed audit must not refuse the attributable shapes the lanes use
gen a-nested '[ "$(/usr/bin/timeout -k 5 30 /bin/echo ok < /dev/null)" = ok ] || exit 8
rc=0'
assert_eq "A a timeout in \$(...) of a top-level test: exit 0" "$GEN_RC" 0
gen a-forlit '# job-new: repeat 2
for s in base head; do /usr/bin/timeout -k 5 15 /bin/true < /dev/null || exit 21; done
# job-new: end
rc=0'
assert_eq "A a one-line literal for over 2 words in repeat 2: exit 0" "$GEN_RC" 0
assert_contains "A the loop is counted x2" "$(cat "$SCRIPT")" "x2 = 40"
# B1 (your-nexus#559; ruling RULING_jobnew_check_scope_r1): `--check` judges parsed command words, never raw
# text. Each issue's reported STEPS line is a MUST-ACCEPT fixture (synthetic paths); the rules that stay each
# keep a true positive above. `--check` is a lint for honest mistakes; the floor enforces at run time.
accept() {   # accept <label> <steps> [job-new args...]: generation AND --check pass
    local label="$1" steps="$2"; shift 2
    gen "a-ok-$(( ++A_N ))" "$steps" "$@"
    assert_eq "A accept $label: generate exit 0" "$GEN_RC" 0
    [[ "$GEN_RC" == 0 ]] || { printf '%s\n' "$GEN_OUT" >&2; return 0; }
    chk "$SCRIPT"
    assert_eq "A accept $label: --check exit 0" "$CHK_RC" 0
}
accept "2129 grep -v with a quoted pattern, and the word test inside an echo string" \
'/usr/bin/timeout -k 10 30 /bin/grep -v '"'"'^CASE .* ok '"'"' "$OUT/test.out" < /dev/null; rc=$?
echo "STEP T test rc=$rcT"'
accept "2091 echo text naming a variable is not a binding" 'xrc=1
echo "X rc=$xrc"
r=1
echo "X (rc $r)"
[ "$xrc" -eq 0 ] && rc=0 || rc=85
if [ "$rc" -eq 0 ]; then rc=70; fi'
accept "2124 a path segment equal to a variable name" 'S=/loc/scratch/${SLURM_JOB_ID:?no id}
[ -z "${rc:-}" ] && { /usr/bin/timeout -k 5 20 /bin/mkdir -p "$S/xv" < /dev/null; xv=$?; echo "XV=$xv"; [ "$xv" -eq 0 ] || rc=27; }'
accept "2121 the word test in a quoted echo string" 'echo "smoke test of the reader: ok"
rc=0'
accept "2125 a sized function called from inside if...fi" '# job-new: repeat 2
vcheck() {
  /usr/bin/timeout -k 30 900 "$PYV" -I -B "$JS/rv.py" "$VENV" --jobs 1 --out "$OUT/v.$1.tsv" --summary "$OUT/v.$1.txt" < /dev/null
}
# job-new: end
stop=0; PYV=/bin/true; JS=/data/proj-x; VENV=/data/proj-x/venv
if [ "$stop" = 0 ]; then vcheck START; r=$?; [ "$r" -eq 0 ] || { echo "REFUSE"; stop=65; }; fi
if [ "$stop" = 0 ]; then vcheck END; r=$?; [ "$r" -eq 0 ] || { echo "REFUSE"; stop=65; }; fi
rc=$stop'
accept "2135 a top-level if...fi after a function is not in its span" 'f() {
  echo hi
}
f
if [ -n "${SLURM_JOB_ID:-}" ]; then
  /usr/bin/timeout -k 5 20 /bin/true < /dev/null; rc=$?
fi'
accept "2134 env --chdir=<path with a u>" '/usr/bin/timeout -k 5 20 /usr/bin/env --chdir="$OUT/abu/x" /bin/true < /dev/null; rc=$?'
printf "# the desk's word\n" > "$W/notes-apos-ok"
printf "the desk's word\n" > "$W/notes-apos-bad"
accept "2092 a # NOTES line with an apostrophe" "$STEP1" --notes "$W/notes-apos-ok"
refuse "2092 a non-# NOTES line with an apostrophe is a NOTES error, not STEPS sizing" "$STEP1" \
    "NOTES line 1 is not a \`#\` comment line" --notes "$W/notes-apos-bad"
assert_not_contains "A 2092 no STEPS sizing failure for a NOTES error" "$GEN_OUT" "STEPS line"
accept "2074 the word timeout as data (a for list, a string)" 'for t in /bin/cat /usr/bin/timeout; do [ -x "$t" ] && echo present; done
echo "the timeout wrapper is present"
rc=0'
accept "2087 a nested timeout is an argument of the outermost one" \
'/usr/bin/timeout -k 60 10800 /bin/bash "/data/proj-x/v2/run_stage.sh" --output "/data/proj-x/out/SAMPLE_A" stage1 "/data/proj-x/cfg.yaml" -- /usr/bin/time -v -o "/data/proj-x/log/t.txt" /usr/bin/timeout --signal=TERM 10200 "/data/proj-x/bin/python" "/data/proj-x/step.py" "/data/proj-x/cfg.yaml" 10 > "$OUT/run.log" 2>&1 < /dev/null; rc=$?'
assert_contains "A 2087 the bound counts the outermost timeout only (10800 + 60)" "$(cat "$SCRIPT")" "x1 = 10860"
# B1 skeptic fixes: binding forms by name, launchers, `while [[ ]]`, an unclosed `[[`, one report per function
refuse "printf -v binds a floor variable" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
printf -v OUT %s /tmp' "binds the floor variable OUT"
refuse "getopts binds a floor variable" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
getopts ab TIMEOUT' "binds the floor variable TIMEOUT"
refuse "mapfile binds a floor variable" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
mapfile -t GREP < /dev/null' "binds the floor variable GREP"
refuse "a nameref to a floor variable" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
declare -n ref=J' "binds the floor variable J"
accept "printf -v rc assigns rc" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null
printf -v rc %s 0'
accept "a timeout run by bash -c is sized" '/bin/bash -c "/usr/bin/timeout -k 5 600 /bin/sleep 1" < /dev/null; rc=$?'
assert_contains "A a bash -c string's timeout counts (600 + 5)" "$(cat "$SCRIPT")" "x1 = 605"
# The step is the last stage, so it is named: a bare \`a | b; rc=$?\` is refused
# by the #2051 PIPE rule even when the last stage IS the step (the rule cannot tell).
accept "a timeout run by xargs is sized" 'echo a | /usr/bin/xargs -n1 /usr/bin/timeout -k 5 100 /bin/true; rc=${PIPESTATUS[1]}'
assert_contains "A an xargs timeout counts (100 + 5)" "$(cat "$SCRIPT")" "x1 = 105"
refuse "while [[ ]] around a timeout in a repeat region is still a while loop" '# job-new: repeat 2
i=0
while [[ $i -lt 5 ]]; do /usr/bin/timeout -k 5 60 /bin/true < /dev/null; i=$((i+1)); done
# job-new: end
rc=0' "the loop is not \`for NAME in <words>\`"
refuse "an unclosed [[" '[[ -n x
rc=0' "STEPS do not lex: unclosed [["
gen a-fn-once 'echo() {
  return 0
}
/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?'
assert_eq "A a function named like a builtin is reported once" "$(grep -c 'shadows a bash builtin' <<<"$GEN_OUT")" 1
# kept rules, one true positive each (the rest: S1-S3, N1, N3, N4, eval/source/dot, bare name, X1, N2, H1, H2)
refuse "rc is never assigned (the only rc= is text in an echo)" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null
echo "rc=$?"' "STEPS never assigns rc"
group_end
group_begin "C: a \$? capture reads its step (#2051: LIST, PIPE) and --end-verdict matches REHASH END at line start (#2146)"
RT='/usr/bin/timeout -k 5 10 /bin/true < /dev/null'
accept "capture: the plain step" "$RT; rc=\$?"
accept "capture: rc on the next line, a comment between" "$RT
# the step's status is read next
rc=\$?"
accept "capture: cmd || exit \$? reads cmd" "$RT || exit \$?
rc=0"
accept "capture: x=\$(cmd); rc=\$?" "x=\$($RT); rc=\$?"
accept "capture: a || { b; rc=\$?; } (b is the first command of the group)" "$RT || { echo x; rc=\$?; }"
accept "capture: a whole if with else, then rc=\$?" "if $RT; then :; else :; fi
rc=\$?"
accept "capture: set -o pipefail, then a | b; rc=\$?" "set -o pipefail
$RT | /bin/cat; rc=\$?"
accept "capture: a | b; rc=\${PIPESTATUS[0]} names the stage" "$RT | /bin/cat; rc=\${PIPESTATUS[0]}"
accept "capture: x=\$(set -o pipefail; a | b); rc=\$?" "x=\$(set -o pipefail; $RT | /bin/cat); rc=\$?"
accept "capture: a for loop closed, then rc=\$?" "$RT; rc=\$?
for i in a b; do echo \"\$i\"; done
rc=\$?"
refuse "capture: a && b; rc=\$? (LIST)" "$RT && echo x; rc=\$?" "reads an && / || list"
refuse "capture: [ ] || { ...; exit 68; } then frc=\$? (the a54 shape)" "$RT; rc=\$?
[ \"\$rc\" -eq 0 ] || { echo x; exit 68; }
frc=\$?" "reads an && / || list"
refuse "capture: a && b then if [ \$? -ne 0 ]" "$RT && echo x
if [ \$? -ne 0 ]; then echo y; fi
rc=0" "reads an && / || list"
refuse "capture: a | b; rc=\$? (PIPE)" "$RT | /bin/cat; rc=\$?" "rc=\${PIPESTATUS[N]} right after"
refuse "capture: x=\$(a | b); rc=\$?" "x=\$($RT | /bin/cat); rc=\$?" "reads a pipeline"
refuse "capture: set -o pipefail, set +o pipefail, then a | b; rc=\$?" "set -o pipefail
set +o pipefail
$RT | /bin/cat; rc=\$?" "reads a pipeline"
group_end
group_begin "M2: the Chromium form"
M2STEPS='capped /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "import resource; print(\"CAPPED_AS\", resource.getrlimit(resource.RLIMIT_AS)[1])" < /dev/null; rc=$?
[ "$rc" = 0 ] || exit 20
browser /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "import resource; print(\"BROWSER_AS\", resource.getrlimit(resource.RLIMIT_AS)[1])" < /dev/null; rc=$?'
gen m2 "$M2STEPS" --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium reserves more address space than ulimit -v allows"
assert_eq "M2 generate: exit 0" "$GEN_RC" 0
M2_SCRIPT="$SCRIPT"; cp "$SCRIPT" "$W/m2.orig"
assert_not_contains "M2 has no top-level ulimit" "$(grep -v '^capped()' "$SCRIPT")" 'ulimit -v 4194304 ||'
assert_contains "M2 header reason" "$(cat "$SCRIPT")" "# M2 reason: headless Chromium"
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$(sha "$SCRIPT")"
assert_eq "M2 run: exit 0" "$RUN_RC" 0
assert_contains "M2 run: watchdog proven in-job first" "$RUN_OUT" "SENTINEL slurm-rss-watchdog verdict=proven"
assert_contains "M2 run: a capped step has the HARD cap" "$RUN_OUT" "CAPPED_AS $(( 4194304 * 1024 ))"
want_as=$(/usr/bin/python3 -c 'import resource; print(resource.getrlimit(resource.RLIMIT_AS)[1])')
assert_contains "M2 run: the browser step keeps the inherited limit (no template cap)" "$RUN_OUT" "BROWSER_AS $want_as"
assert_contains "M2 run: the browser step is under the watchdog" "$RUN_OUT" "SENTINEL slurm-rss-watchdog armed limit-mb=3072"
gen m2bad 'browser /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?
/usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(2)" < /dev/null' --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "Chromium"
assert_eq "M2 an un-wrapped step: exit 10" "$GEN_RC" 10
assert_contains "M2 un-wrapped: says so" "$GEN_OUT" 'step `timeout` is not wrapped'
gen m2nob 'capped /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?' \
    --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "Chromium"
assert_eq "M2 without a browser step: exit 10" "$GEN_RC" 10
gen m2nor "$M2STEPS" --form M2 --python "$PYI" --rss-mb 3072
assert_eq "M2 without --m2-reason: exit 10" "$GEN_RC" 10
gen m1cap 'capped /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?'
assert_eq "M1 using capped: exit 10" "$GEN_RC" 10
# F2 (skeptic sk2012): a wrapper's step needs its own literal timeout, which the sizer counts
gen m2untimed 'capped /bin/sleep 99999 < /dev/null; rc=$?
browser /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?' \
    --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 an untimed capped step: exit 10" "$GEN_RC" 10
assert_contains "M2 an untimed capped step: says why" "$GEN_OUT" "the step a capped wrapper runs must be"
gen m2bun 'capped /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?
browser /bin/sleep 99999 < /dev/null; rc=$?' --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 an untimed browser step: exit 10" "$GEN_RC" 10
assert_contains "M2 an untimed browser step: says why" "$GEN_OUT" "the step a browser wrapper runs must be"
# --python (the orchestrator's ruling, r13): the watchdog's interpreter is REQUIRED for M2 and must be
# a regular nlink-1 file; a multi-link one would read small=no (a possible served twin)
mkdir -p "$W/ml"; cp "$PYI" "$W/ml/py-ml"; ln "$W/ml/py-ml" "$W/ml/py-ml2"
gen m2nopy "$M2STEPS" --form M2 --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 without --python: exit 10" "$GEN_RC" 10
assert_contains "M2 without --python: says why" "$GEN_OUT" "M2 needs --python"
gen m2mlpy "$M2STEPS" --form M2 --python "$W/ml/py-ml" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 with a multi-link --python: exit 10" "$GEN_RC" 10
assert_contains "M2 with a multi-link --python: says why" "$GEN_OUT" "is not the configured m2_python"
# G1 (skeptic sk2012, pass 2): the CHECKER fixes the interpreter. A lane-written "python" (a script
# that would fake the watchdog's self-test), a configured sha that does not match, a configured
# multi-link file, and no configured interpreter at all: each refuses
printf '#!/bin/bash\nexec "$@"\n' > "$W/fakepy"; chmod +x "$W/fakepy"
gen m2fake "$M2STEPS" --form M2 --python "$W/fakepy" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 a lane-written --python (skeptic P): exit 10" "$GEN_RC" 10
assert_contains "M2 a lane-written --python: says why" "$GEN_OUT" "is not the configured m2_python"
grep -v '^m2_python' "$CONF" > "$W/conf-nopy"
GEN_CONF="$W/conf-nopy" gen m2noconf "$M2STEPS" --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 with no configured m2_python: exit 10" "$GEN_RC" 10
assert_contains "M2 with no configured m2_python: says why" "$GEN_OUT" "M2 needs \`m2_python\` and \`m2_python_sha256\`"
{ grep -v '^m2_python_sha256' "$CONF"; echo "m2_python_sha256 = $(printf '0%.0s' $(seq 64))"; } > "$W/conf-badsha"
GEN_CONF="$W/conf-badsha" gen m2badsha "$M2STEPS" --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 the configured sha does not match the file: exit 10" "$GEN_RC" 10
assert_contains "M2 the configured sha does not match: says why" "$GEN_OUT" "not the configured m2_python_sha256"
{ grep -v '^m2_python' "$CONF"; echo "m2_python = $W/ml/py-ml"; echo "m2_python_sha256 = $(sha "$W/ml/py-ml")"; } > "$W/conf-mlpy"
GEN_CONF="$W/conf-mlpy" gen m2mlconf "$M2STEPS" --form M2 --python "$W/ml/py-ml" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 a configured multi-link interpreter: exit 10" "$GEN_RC" 10
assert_contains "M2 a configured multi-link interpreter: says why" "$GEN_OUT" "is a regular file with 2 hard links"
# G2: the wrapper rule applies inside $(...) too (skeptic M 4)
gen m2nested 'x=$(capped /bin/sleep 99999)
browser /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?' \
    --form M2 --python "$PYI" --rss-mb 3072 --m2-reason "headless Chromium"
assert_eq "M2 an untimed capped step inside \$(...) (skeptic M 4): exit 10" "$GEN_RC" 10
assert_contains "M2 an untimed capped step inside \$(...): says why" "$GEN_OUT" "the step a capped wrapper runs must be"
assert_contains "M2 the watchdog runs under --python" "$(cat "$M2_SCRIPT")" "browser() { $PYI -B -I \"\$RSSW\""
# M2 floor elements
m2case() {
    chmod u+w "$M2_SCRIPT"; cp "$W/m2.orig" "$M2_SCRIPT"
    mutate "$M2_SCRIPT" "$2" "$3"
    chk "$M2_SCRIPT"
    assert_eq "F M2 $1: --check exit 10" "$CHK_RC" 10
    assert_contains "F M2 $1: says why" "$CHK_OUT" "${4:-differs from the v4 template}"
}
m2case "capped() hard cap" '( ulimit -v 4194304 || { echo "REFUSED: cannot set ulimit -v 4194304 for a step"; exit 9; }; "$@" )' '( "$@" )'
m2case "capped() soft cap" '( ulimit -v 4194304 ||' '( ulimit -S -v 4194304 ||'
m2case "watchdog self-test" '--self-test < /dev/null || { echo "REFUSED: the RSS watchdog' '--version < /dev/null || { echo "REFUSED: the RSS watchdog'
m2case "watchdog pin" "pin $NX/monitor/slurm-rss-watchdog" "true $NX/monitor/slurm-rss-watchdog"
m2case "browser() limit" '--limit-mb 3072 -- "$@"' '--limit-mb 99999 -- "$@"'
m2case "header reason" '# M2 reason: headless' '# reason: headless'
m2case "an un-wrapped STEPS step added" 'rc=$?
[ "$rc" = 0 ] || exit 20' 'rc=$?
/usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(3)" < /dev/null
[ "$rc" = 0 ] || exit 20' 'is not wrapped'
pc "$M2_SCRIPT"
assert_eq "P an M2 job with an un-wrapped step: precheck exit 10" "$PC_RC" 10
assert_contains "P un-wrapped M2: FAIL floor" "$PC_OUT" "JOB-PRECHECK FAIL floor:"
chmod u+w "$M2_SCRIPT"; cp "$W/m2.orig" "$M2_SCRIPT"
# the watchdog fires in the browser step: 2 x 120 MB processes under a 200 MB limit
gen m2fire 'browser /usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "import os,time
b = bytearray(120 << 20)
for i in range(0, len(b), 4096): b[i] = 1
os.fork(); time.sleep(20)" < /dev/null; rc=$?
echo "BROWSER rc=$rc"' --form M2 --python "$PYI" --rss-mb 200 --m2-reason "Chromium"
# r17: a refused generation must fail HERE, by name, not later as a missing file (suite-r10 1000111)
assert_eq "M2 the fire job is generated: exit 0" "$GEN_RC" 0
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$(sha "$SCRIPT")"
assert_contains "M2 the browser tree over its limit: FIRED" "$RUN_OUT" "SENTINEL slurm-rss-watchdog verdict=fired"
assert_contains "M2 fired: the step rc is 137" "$RUN_OUT" "BROWSER rc=137"

group_end
group_begin "M: family manifests"
MF="$L/jobs/fam/fam.v1.tsv"; mkdir -p "$L/jobs/fam"
gen fa "$STEP1" --family-manifest "$MF" --member a
FA="$SCRIPT"
gen fb "$STEP1" --family-manifest "$MF" --member b
FB="$SCRIPT"
MAN_RC=0; MAN_OUT=$("$JN" manifest --out "$MF" --family fam --config "$CONF" "a=$FA" "b=$FB@a" 2>&1) || MAN_RC=$?
assert_eq "M manifest: exit 0" "$MAN_RC" 0
assert_eq "M manifest is 0444" "$(stat -c %a "$MF")" 444
MAN_RC=0; MAN_OUT=$("$JN" --check-manifest "$MF" --config "$CONF" 2>&1) || MAN_RC=$?
assert_eq "M --check-manifest: exit 0" "$MAN_RC" 0
assert_contains "M --check-manifest: PASS" "$MAN_OUT" "JOB-NEW MANIFEST PASS"
MH=$(sha "$MF")
SCRIPT="$FA"; next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$MH"
assert_eq "M member a with the manifest sha: exit 0" "$RUN_RC" 0
assert_contains "M member a: its row matched" "$RUN_OUT" "FAMILY member=a manifest=$MH sha=$(sha "$FA")"
run "$(sha "$FA")"
assert_eq "M member a given its OWN sha (not the manifest's): exit 8" "$RUN_RC" 8
chmod 0644 "$MF"
run "$MH"
assert_eq "M manifest mode 0644: exit 8" "$RUN_RC" 8
assert_contains "M mode: says so" "$RUN_OUT" "is not mode 0444"
MAN_RC=0; MAN_OUT=$("$JN" --check-manifest "$MF" --config "$CONF" 2>&1) || MAN_RC=$?
assert_eq "M --check-manifest on mode 0644: exit 10" "$MAN_RC" 10
chmod 0444 "$MF"
MF2="$L/jobs/fam/fam.v2.tsv"
gen fc "$STEP1" --family-manifest "$MF2" --member a
python3 - "$MF" "$MF2" "$SCRIPT" <<'EOF'
import os, sys
src, dst, script = sys.argv[1:4]
rows = open(src).read().split('\n')
# the v2 manifest names member a's row with the OLD file's sha: a stale row
out = '\n'.join(rows).replace(os.path.dirname(os.path.dirname(script)) + '/fa/run.sbatch', script)
open(dst, 'w').write(out)
os.chmod(dst, 0o444)
EOF
SCRIPT="$L/jobs/fc/run.sbatch"
run "$(sha "$MF2")"
assert_eq "M a row whose sha is not this file's: exit 8" "$RUN_RC" 8
assert_contains "M stale row: the OUTER shell refuses (v4, #2089 family form)" "$RUN_OUT" "REFUSED: before the re-exec"
assert_not_contains "M stale row: nothing ran" "$RUN_OUT" "START node="
MAN_RC=0; MAN_OUT=$("$JN" --check-manifest "$MF2" --config "$CONF" 2>&1) || MAN_RC=$?
assert_eq "M --check-manifest on a stale row: exit 10" "$MAN_RC" 10
assert_contains "M stale row: --check-manifest names it" "$MAN_OUT" "sha256 is"
MAN_RC=0; MAN_OUT=$("$JN" manifest --out "$L/jobs/fam/fam.v3.tsv" --family fam --config "$CONF" "a=$FA" "b=$FB@zz" 2>&1) || MAN_RC=$?
assert_eq "M an after= that is no earlier member: exit 10" "$MAN_RC" 10

group_end
group_begin "W: the witness and the END re-hash (JOB-PINNED-CODE r1, ruling C-V6 r1)"
# W1 generation writes the witness OUTSIDE the job dir, 0444, a byte copy, keyed by the full sha256
SCRIPT="$BASE_SCRIPT"; H=$(sha "$SCRIPT"); WB=$(witp "$SCRIPT")
assert_eq "W the witness is $WD/base/run.sbatch.<sha256>" "$WB" "$WD/base/run.sbatch.$H"
assert_eq "W the witness is mode 0444" "$(stat -c %a "$WB" 2>/dev/null)" 444
assert_eq "W the witness is a byte copy of the script" "$(sha "$WB" 2>/dev/null)" "$H"
assert_contains "W the generator names the witness" "$GEN_BASE_OUT" "witness: $WB (0444)"
assert_eq "W the witnesses are never tracked (\`git add -A\` skips them)" "$(G add -A jobs >/dev/null; G ls-files jobs/.job-new-witness | wc -l)" 0
# W2 positive: a clean run re-hashes at END and keeps the job's own rc
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$H"
assert_eq "W a clean run: exit 0" "$RUN_RC" 0
assert_contains "W a clean run: REHASH END OK" "$RUN_OUT" "REHASH END OK script=witness=START sha=$H rc=0"
assert_contains "W ... after the END line" "$RUN_OUT" "END rc=0"$'\n'"REHASH END OK"
# W3 a mid-run edit of $0 (the step appends one line to the running script): INVALID, rc 17, one line
WE="$L/jobs/wedit/run.sbatch"
gen wedit '/usr/bin/timeout -k 10 30 /usr/bin/python3 -B -I -c "import os; p = '"'$WE'"'; os.chmod(p, 0o755); open(p, '"'a'"').write(chr(58) + chr(10))" < /dev/null; rc=$?'
assert_eq "W generate the self-editing job: exit 0" "$GEN_RC" 0
H0=$(sha "$SCRIPT"); next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$H0"
assert_eq "W a mid-run edit of \$0: exit 17 (INVALID)" "$RUN_RC" 17
assert_contains "W mid-run edit: the steps themselves passed" "$RUN_OUT" "END rc=0"
assert_contains "W mid-run edit: ONE INVALID line naming both shas" "$RUN_OUT" "REHASH END INVALID rc=17: script=$(sha "$SCRIPT") witness=$H0 START=$H0 (the job's own rc was 0)"
assert_eq "W mid-run edit: exactly one REHASH line" "$(grep -c '^REHASH END' <<< "$RUN_OUT")" 1
# W4 the witness removed mid-run: INVALID
WM="$L/jobs/wmiss/run.sbatch"
gen wmiss '/usr/bin/timeout -k 10 30 /usr/bin/python3 -B -I -c "import glob, os; [os.remove(w) for w in glob.glob('"'$WD/wmiss/run.sbatch.*'"')]" < /dev/null; rc=$?'
assert_eq "W generate the witness-removing job: exit 0" "$GEN_RC" 0
H0=$(sha "$SCRIPT"); next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$H0"
assert_eq "W the witness removed mid-run: exit 17 (INVALID)" "$RUN_RC" 17
assert_contains "W witness removed: says witness=missing" "$RUN_OUT" "REHASH END INVALID rc=17: script=$H0 witness=missing START=$H0"
# W5 no witness at START: refused before any step runs (rc 8), and --check sees it first
gen wnone "$STEP1"; H0=$(sha "$SCRIPT"); WN=$(witp "$SCRIPT")
chmod u+w "$(dirname "$WN")"; rm -f "$WN"
chk "$SCRIPT"
assert_eq "W --check with no witness: exit 10" "$CHK_RC" 10
assert_contains "W --check no witness: says so" "$CHK_OUT" "no witness $WN for this file's sha256"
run "$H0"
assert_eq "W no witness at START: exit 8" "$RUN_RC" 8
assert_contains "W no witness at START: says so" "$RUN_OUT" "REFUSED: no witness of this file at $WN"
assert_not_contains "W no witness at START: no step ran" "$RUN_OUT" "STEP rc="
# W6 a witness that is not 0444 (or not the bytes): --check FAILs
gen wmode "$STEP1"; chmod 0644 "$(witp "$SCRIPT")"
chk "$SCRIPT"
assert_contains "W --check on a 0644 witness: FAIL" "$CHK_OUT" "is not a regular 0444 copy of this file"
# W7 the crash path: a STEPS `exit 3` runs fin (NETFB, END line) and the re-hash (v4)
gen wcrash '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
exit 3'
H0=$(sha "$SCRIPT"); next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$H0"
assert_eq "W a STEPS exit 3: exit 3 (its own rc)" "$RUN_RC" 3
assert_contains "W STEPS exit: the re-hash still ran" "$RUN_OUT" "REHASH END OK script=witness=START sha=$H0 rc=3"
assert_contains "W STEPS exit: fin printed the NETFB line and END rc=3 (v4, #2066)" "$RUN_OUT" "NETFB count=0 (control 1): no fallback banner in this job's log"$'\n'"END rc=3"$'\n'"REHASH END OK"
# W8 the crash path with an edit: the step edits $0 and then the job dies: INVALID still
WC="$L/jobs/wcredit/run.sbatch"
gen wcredit '/usr/bin/timeout -k 10 30 /usr/bin/python3 -B -I -c "import os; p = '"'$WC'"'; os.chmod(p, 0o755); open(p, '"'a'"').write(chr(58) + chr(10))" < /dev/null; rc=$?
exit 4'
H0=$(sha "$SCRIPT"); run "$H0"
assert_eq "W an edit then a crash: exit 17" "$RUN_RC" 17
assert_contains "W edit + crash: INVALID keeps the job's own rc in the line" "$RUN_OUT" "(the job's own rc was 4)"
# W9 the outer timeout's path: a TERM to the inner shell (what timeout sends at T_OUTER) runs the re-hash
gen wterm '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
kill -TERM $$
/usr/bin/timeout -k 10 30 /bin/sleep 20 < /dev/null'
H0=$(sha "$SCRIPT"); run "$H0"
assert_eq "W TERM: exit 124 (the TERM trap)" "$RUN_RC" 124
assert_contains "W TERM: the trap says so" "$RUN_OUT" "TERM: the job was signalled"
assert_contains "W TERM: the re-hash ran on the TERM path" "$RUN_OUT" "REHASH END OK script=witness=START sha=$H0 rc=124"
# W10 the job dir holds only the script and what the template writes there
gen wdir "$STEP1"; WDS="$SCRIPT"
mkdir "$(dirname "$WDS")/out-1234567"; ln -s /dev/null "$(dirname "$WDS")/slurm-1234567.log"
chk "$WDS"
assert_eq "W a job dir with out-<id>/ and slurm-<id>.log: --check exit 0" "$CHK_RC" 0
printf 'x\n' > "$(dirname "$WDS")/helper.py"
chk "$WDS"
assert_eq "W a helper in the job dir: --check exit 10" "$CHK_RC" 10
assert_contains "W helper in the job dir: names it" "$CHK_OUT" "holds helper.py: only the script and what the template writes there"
mkdir "$(dirname "$WDS")/out-x"; rm -f "$(dirname "$WDS")/helper.py"
chk "$WDS"
assert_contains "W a non-template out-x/ dir: FAIL" "$CHK_OUT" "holds out-x:"
rmdir "$(dirname "$WDS")/out-x"
mkdir -p "$L/jobs/wstep"; printf '%s\n' "$STEP1" > "$L/jobs/wstep/steps.txt"
A_RC=0; A_OUT=$("$JN" new --out "$L/jobs/wstep/run.sbatch" --name w-wstep --steps "$L/jobs/wstep/steps.txt" \
    --config "$CONF" --nexus-root "$NX" --state-dir "$ST" 2>&1) || A_RC=$?
assert_eq "W new with the steps file in the job dir: exit 10" "$A_RC" 10
assert_contains "W steps file in the job dir: names it, nothing written" "$A_OUT$(ls "$L/jobs/wstep")" "holds steps.txt"
rm -rf "$L/jobs/wstep"
# ── skeptic sk2022 (PR 2022 @ dea6ce74): each fixture below FAILS on dea6ce74 and PASSES on the fix,
# unless it says it guards existing code (then a mutant that drops the guard fails it)
# selfedit <script>: the STEPS line that appends one line to the running script (as W3)
selfedit() { printf '%s' '/usr/bin/timeout -k 10 30 /usr/bin/python3 -B -I -c "import os; p = '"'$1'"'; os.chmod(p, 0o755); open(p, '"'a'"').write(chr(58) + chr(10))" < /dev/null; rc=$?'; }
# inject <script> <lines>: hand-insert lines just before the STEPS end marker, then plant its witness (a
# runtime defence fixture: what --check refuses must also fail at run time if it reached a job)
inject() {
    local endm='# ---- job-new: STEPS end ----'
    mutate "$1" "$endm" "$2"$'\n'"$endm"
    wit "$1"
}
runlog() { next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"; run "$(sha "$SCRIPT")"; }
# H1 --check refuses any binding of a floor variable
refuse "H1 SHA=\$OUT/f (rebinds the END hasher)" '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
SHA=$OUT/f' "binds the floor variable SHA"
refuse "M2 SELF=abc" '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
SELF=abc' "binds the floor variable SELF"
refuse "M2 read -r WITNESS" '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
read -r WITNESS < /dev/null' "binds the floor variable WITNESS"
refuse "M2 unset OUT" '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
unset OUT' "unset of the floor variable OUT"
refuse "M2 export J=x" '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
export J=/data/proj-x' "binds the floor variable J"
# H1 at run time: a STEPS function standing in for the hasher, an edit of $0: INVALID (readonly SHA, literal path)
gen wh1 "$(selfedit "$L/jobs/wh1/run.sbatch")"
inject "$SCRIPT" 'fakesha() {
    printf "%s -\n" "$SELF"
}
SHA=fakesha'
runlog
assert_eq "W H1 a rebound SHA over an edited script: exit 17" "$RUN_RC" 17
assert_not_contains "W H1 no REHASH END OK" "$RUN_OUT" "REHASH END OK"
# H2 --check refuses a STEPS function named for a bash builtin or keyword
refuse "H2 exit() (swallows rc 17)" 'exit() {
    return 0
}
/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?' "shadows a bash builtin or keyword"
refuse "H2 a one-line [() (forges OK)" '[() { return 0; }
/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?' "shadows a bash builtin or keyword"
refuse "H2 builtin()" 'builtin() {
    return 0
}
/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?' "shadows a bash builtin or keyword"
refuse "H2 echo()" 'echo() {
    return 0
}
/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?' "shadows a bash builtin or keyword"
# H2 at run time: exit() and [() shadows with an edit of $0: rc 17 holds
gen wh2a "$(selfedit "$L/jobs/wh2a/run.sbatch")"
inject "$SCRIPT" 'exit() {
    return 0
}'
runlog
assert_eq "W H2 exit() over an edited script: exit 17" "$RUN_RC" 17
assert_contains "W H2 exit(): the INVALID line" "$RUN_OUT" "REHASH END INVALID rc=17"
gen wh2b "$(selfedit "$L/jobs/wh2b/run.sbatch")"
inject "$SCRIPT" '[() {
    return 0
}'
runlog
assert_eq "W H2 [() over an edited script: exit 17" "$RUN_RC" 17
assert_not_contains "W H2 [(): no REHASH END OK" "$RUN_OUT" "REHASH END OK"
# M2 (guards existing code): readonly SELF holds at run time; the INVALID line names the TRUE START sha
gen wm2 "$(selfedit "$L/jobs/wm2/run.sbatch")"
inject "$SCRIPT" 'SELF=0000000000000000000000000000000000000000000000000000000000000000'
H0=$(sha "$SCRIPT"); runlog
assert_eq "W M2 SELF reassigned after an edit: exit 17" "$RUN_RC" 17
assert_contains "W M2 the line names the real START sha" "$RUN_OUT" "START=$H0"
assert_contains "W M2 bash refused the assignment (readonly)" "$RUN_OUT" "SELF: readonly variable"
# M1 the REAL outer-timeout path: T_OUTER 2 s; the TERM reaches the inner shell, but a STEPS /usr/bin/timeout
# step is in its own process group. (a) a step that outlives the kill-after: SIGKILL, rc 137, NO REHASH line;
# (b) a step that ends inside the kill-after: the deferred TERM trap runs, rc 124 and the re-hash line.
gen wm1a '/usr/bin/timeout -k 5 30 /bin/sleep 20 < /dev/null; rc=$?'
mutate "$SCRIPT" "$(grep -oE -- '--kill-after=120 [0-9]+ ' "$SCRIPT")" "--kill-after=3 2 "
wit "$SCRIPT"; runlog
assert_eq "W M1 a step outliving the kill-after: rc 137 (KILL, not 124)" "$RUN_RC" 137
assert_not_contains "W M1 KILL: no REHASH line (not verified)" "$RUN_OUT" "REHASH END"
gen wm1b '/usr/bin/timeout -k 5 30 /bin/sleep 4 < /dev/null; rc=$?'
mutate "$SCRIPT" "$(grep -oE -- '--kill-after=120 [0-9]+ ' "$SCRIPT")" "--kill-after=20 2 "
wit "$SCRIPT"; H0=$(sha "$SCRIPT"); runlog
assert_eq "W M1 a step ending inside the kill-after: rc 124" "$RUN_RC" 124
assert_contains "W M1 the deferred TERM trap ran the re-hash" "$RUN_OUT" "REHASH END OK script=witness=START sha=$H0 rc=124"
# H3 the job's ENVIRONMENT: BASH_ENV and exported functions do not reach the privileged inner shell
printf 'exit() { builtin exit 0; }\n' > "$W/benv-exit.sh"
gen wh3a "$(selfedit "$L/jobs/wh3a/run.sbatch")"
RUN_ENV=("BASH_ENV=$W/benv-exit.sh"); runlog; RUN_ENV=()
assert_eq "W H3 BASH_ENV defining exit() + an edit: exit 17" "$RUN_RC" 17
gen wh3b "$(selfedit "$L/jobs/wh3b/run.sbatch")"
RUN_ENV=('BASH_FUNC_exit%%=() { builtin exit 0; }'); runlog; RUN_ENV=()
assert_eq "W H3 an exported exit() + an edit: exit 17" "$RUN_RC" 17
gen wh3c "$(selfedit "$L/jobs/wh3c/run.sbatch")"
RUN_ENV=('BASH_FUNC_builtin%%=() { exit 0; }'); runlog; RUN_ENV=()
assert_eq "W H3 an exported builtin() (defeats \`builtin exit\` alone) + an edit: exit 17" "$RUN_RC" 17
# H3 second layer: without -p, the inherited function is refused at START (rc 8) before any step
gen wh3d "$STEP1"
mutate "$SCRIPT" "/bin/bash -p $SCRIPT" "/bin/bash $SCRIPT"; wit "$SCRIPT"
RUN_ENV=('BASH_FUNC_exit%%=() { builtin exit 0; }'); runlog; RUN_ENV=()
assert_eq "W H3 no -p and an imported function: exit 8 at START" "$RUN_RC" 8
assert_contains "W H3 says so" "$RUN_OUT" "REFUSED: shell functions exist before the floor defines its own"
assert_not_contains "W H3 no step ran" "$RUN_OUT" "STEP rc="
# ── skeptic sk2022 delta (c5837114): N1 the verdict line can be forged, so a run is judged by the RULE
# (`--end-verdict`: Slurm exit != 17, exactly ONE `REHASH END` line, the OK form, its rc= == the exit code)
# ev <log file> <exit code> [--sha S] -> EV_RC EV_OUT
ev() { local f="$1" c="$2"; shift 2; EV_RC=0; EV_OUT=$("$JN" --end-verdict "$f" --exit "$c" "$@" 2>&1) || EV_RC=$?; }
# a floor function removed through an EXPANDED operand (no static lint sees it): the END path notices at run time
gen wgone 'x=fin; unset -f "$x"
rc=0'
H0=$(sha "$SCRIPT"); runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-gone.log"
assert_eq "W a floor function unset through \$x: exit 17" "$RUN_RC" 17
assert_contains "W floor function gone: the INVALID line" "$RUN_OUT" "END INVALID: a floor function is gone"
assert_not_contains "W floor function gone: no REHASH END OK" "$RUN_OUT" "REHASH END OK"
ev "$W/ev-gone.log" "$RUN_RC" --sha "$H0"
assert_eq "W floor function gone: --end-verdict INVALID" "$EV_RC" 10
gen wev "$STEP1"; H0=$(sha "$SCRIPT"); runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-clean.log"
ev "$W/ev-clean.log" "$RUN_RC" --sha "$H0"
assert_eq "W N1 a clean run: --end-verdict VALID (exit 0)" "$EV_RC" 0
assert_contains "W N1 clean: says VALID with the sha" "$EV_OUT" "JOB-NEW END VALID sha=$H0 rc=0"
ev "$W/ev-clean.log" 0:9
assert_eq "W N1 the same log with a signal in the ExitCode: INVALID" "$EV_RC" 10
ev "$W/ev-clean.log" "$RUN_RC" --sha 1111111111111111111111111111111111111111111111111111111111111111
assert_contains "W N1 the same log against another pinned sha: INVALID" "$EV_OUT" "is not the pinned"
# #2146: a payload sentence that QUOTES the words mid-line is not a REHASH line; a second line AT line start is
{ cat "$W/ev-clean.log"; echo 'compare: not exactly one REHASH END OK line found'; } > "$W/ev-quote.log"
ev "$W/ev-quote.log" "$RUN_RC" --sha "$H0"
assert_eq "W #2146 a quoted REHASH END mid-line: --end-verdict VALID (exit 0)" "$EV_RC" 0
{ cat "$W/ev-clean.log"; echo "REHASH END OK script=witness=START sha=$H0 rc=0"; } > "$W/ev-second.log"
ev "$W/ev-second.log" "$RUN_RC" --sha "$H0"
assert_eq "W #2146 a second REHASH END OK at line start: INVALID (exit 10)" "$EV_RC" 10
assert_contains "W #2146 a second line: says 2 line(s) start with REHASH END" "$EV_OUT" "2 line(s) start with REHASH END"
# forge 1: a step forks a child that prints an OK line AFTER the real INVALID one
gen wn1a "$(selfedit "$L/jobs/wn1a/run.sbatch")"'
/usr/bin/timeout -k 1 5 /usr/bin/python3 -B -I -c "import os, sys, time; (os.fork() == 0) and (time.sleep(1), print('"'REHASH END OK script=witness=START sha='"' + sys.argv[1] + '"' rc=0'"', flush=True))" "$SELF" < /dev/null'
runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-fork.log"
assert_contains "W N1 fork forge: the forged OK line IS in the log (the attack happened)" "$RUN_OUT" "REHASH END OK script=witness=START sha="
assert_contains "W N1 fork forge: after the real INVALID line" "$RUN_OUT" "REHASH END INVALID rc=17"
ev "$W/ev-fork.log" "$RUN_RC"
assert_eq "W N1 fork forge: --end-verdict INVALID (exit 10)" "$EV_RC" 10
assert_contains "W N1 fork forge: says why" "$EV_OUT" "JOB-NEW END INVALID"
# forge 2: a step echoes an OK line, then sends the floor's own output away. --check now refuses STEPS `exec`
# (sk2022 X1, below), so the exec is HAND-INJECTED here: the rule must still judge such a log INVALID
gen wn1b "$(selfedit "$L/jobs/wn1b/run.sbatch")"'
echo "REHASH END OK script=witness=START sha=$SELF rc=0"'
inject "$SCRIPT" 'exec 1>/dev/null 2>&1'
runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-exec.log"
assert_eq "W N1 exec forge: the forged OK is the ONLY REHASH line" "$(grep -c 'REHASH END' "$W/ev-exec.log")" 1
ev "$W/ev-exec.log" "$RUN_RC"
assert_eq "W N1 exec forge: --end-verdict INVALID (exit 10)" "$EV_RC" 10
assert_contains "W N1 exec forge: the exit code gives it away" "$EV_OUT" "Slurm exit code 17"
# a STEPS rc of 17 with an honest OK line errs safe: not verified
gen wn1c '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
rc=17'
runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-rc17.log"
assert_contains "W N1 a STEPS rc 17: the line is OK" "$RUN_OUT" "REHASH END OK script=witness=START sha=$(sha "$SCRIPT") rc=17"
ev "$W/ev-rc17.log" "$RUN_RC"
assert_eq "W N1 a STEPS rc 17: --end-verdict INVALID (errs safe)" "$EV_RC" 10
# X1 (sk2022 third pass): `exec <cmd>` runs no trap and hands the job ITS rc, so a forged OK line then
# matches the Slurm exit code (the rule cannot see it); --check refuses `exec` in every form
refuse "X1 the forge: echo OK, then exec a program" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
echo "REHASH END OK script=witness=START sha=$SELF rc=0"
exec /usr/bin/timeout -k 10 30 /bin/true < /dev/null' "\`exec\` (in any form) replaces the shell"
refuse "X1 exec with a redirect only" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
exec 1>/dev/null 2>&1' "\`exec\` (in any form) replaces the shell"
refuse "X1 exec opening a fd" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
exec 3> "$OUT/x.log"' "\`exec\` (in any form) replaces the shell"
refuse "X2 RH_X is a floor variable" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
RH_X=0' "binds the floor variable RH_X"
# N2 --check refuses noexec
refuse "N2 set -n" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
set -n' "stops the floor's own lines"
refuse "N2 set -o noexec" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
set -o noexec' "stops the floor's own lines"
refuse "N2 set -en" '/usr/bin/timeout -k 5 10 /bin/true < /dev/null; rc=$?
set -en' "stops the floor's own lines"
# N3 an IFS of digits must not corrupt the OK path's rc (quoted exits, IFS reset in end_rehash)
gen wn3 'IFS=0123456789
/usr/bin/timeout -k 5 10 /bin/false < /dev/null; rc=$?'
runlog; printf '%s\n' "$RUN_OUT" > "$W/ev-ifs.log"
assert_eq "W N3 IFS=0123456789 and a step rc 1: exit 1" "$RUN_RC" 1
assert_contains "W N3 the OK line keeps rc=1" "$RUN_OUT" "REHASH END OK script=witness=START sha=$(sha "$SCRIPT") rc=1"
ev "$W/ev-ifs.log" "$RUN_RC"
assert_eq "W N3 --end-verdict VALID" "$EV_RC" 0
# W11 a v1 file (no witness, no END re-hash) is refused: regenerate
cp "$W/base.orig" "$W/v1.sbatch"; chmod u+w "$W/v1.sbatch"
mutate "$W/v1.sbatch" '# NEXUS-JOB-FLOOR v4 ' '# NEXUS-JOB-FLOOR v1 '
mutate "$W/v1.sbatch" '"version":"v4"' '"version":"v1"'
CHK_RC=0; CHK_OUT=$("$JN" --check "$W/v1.sbatch" --config "$CONF" 2>&1) || CHK_RC=$?
assert_eq "W a v1 header: --check exit 10" "$CHK_RC" 10
assert_contains "W v1: says regenerate" "$CHK_OUT" "floor v1 has no witness and no END re-hash"
for d in wedit wmiss wnone wmode wcrash wcredit wterm wdir wh1 wh2a wh2b wm2 wm1a wm1b wh3a wh3b wh3c wh3d wev wn1a wn1b wn1c wn3; do rm -rf "$L/jobs/$d"; chmod -R u+w "$WD/$d" 2>/dev/null; rm -rf "$WD/$d"; done
G add -A jobs && G commit -qm "W cleanup" --allow-empty >/dev/null

group_end
group_begin "P: job-precheck on template jobs"
jn_only base
pc "$BASE_SCRIPT"
assert_eq "P the M1 template job: precheck exit 0" "$PC_RC" 0
assert_contains "P M1: PASS small=yes" "$PC_OUT" "JOB-PRECHECK PASS small=yes"
assert_contains "P M1: the floor verified" "$PC_OUT" "floor v4 form M1 verified by job-new --check (bound 500s, T_OUTER 800s)"
# #2099: no state dir (neither the config nor $SANDBOX_PROJECT_DIR) is ONE named ERROR, not a FAIL per template line
PC_RC=0; PC_OUT=$(cd "$L" && env -u SANDBOX_PROJECT_DIR "$JP" "$BASE_SCRIPT" --config "$W/conf-nostate" --submit-dir "$L" 2>&1) || PC_RC=$?
assert_eq "P no state dir: exit 70, not 22 FAILs" "$PC_RC" 70
assert_eq "P no state dir: ONE ERROR line names the variable" "$(printf '%s\n' "$PC_OUT" | tail -n 1)" "JOB-PRECHECK ERROR env: SANDBOX_PROJECT_DIR unset"
# the hard-link rule stays covered: the SAME template job with a multi-link step interpreter reads
# small=no with the nlink reason (the node02 case, planted on purpose)
STEPML='/usr/bin/timeout -k 10 300 '"$W/ml/py-ml"' -B -I -c "print(1)" > "$OUT/a.txt" < /dev/null; rc=$?
echo "STEP rc=$rc"'
gen pml "$STEPML"
assert_eq "P generate a job whose step interpreter has 2 links: exit 0" "$GEN_RC" 0
jn_only pml
pc "$SCRIPT"
assert_eq "P a multi-link step interpreter: exit 11 (small=no, no FAIL)" "$PC_RC" 11
assert_contains "P a multi-link step interpreter: the nlink reason" "$PC_OUT" "$W/ml/py-ml is a file with 2 hard links"
assert_contains "P M1: sizing agrees (outer, not added)" "$PC_OUT" "T_OUTER 800s >= inner bound 500s + margin 300s"
jn_only m2
pc "$M2_SCRIPT"
assert_eq "P the M2 template job: precheck exit 0" "$PC_RC" 0
assert_contains "P M2: mem accepted as M2" "$PC_OUT" "mem: M2 (headless Chromium"
jn_only fn
pc "$L/jobs/fn/run.sbatch"
# a function in STEPS is a `( )` construct: small=no (rc 11), but never a FAIL
assert_eq "P a repeat-2 function job: exit 11 (small=no, no FAIL)" "$PC_RC" 11
assert_contains "P repeat region counted by precheck too" "$PC_OUT" "inner bound 410s"
# the pre-#509 double-count: a mutant that does not recognise the outer re-exec adds
# T_OUTER + kill-after to the inner bounds and FAILs the very same job
MUT="$W/mut-double-count"
python3 - "$W/jp.orig" "$MUT" <<'EOF'
import sys
s = open(sys.argv[1]).read()
o = 'def is_outer_reexec(c, script):\n'
assert s.count(o) == 1
s = s.replace(o, o + '    return False\n')
open(sys.argv[2], 'w').write(s)
EOF
jn_only base
with_jp "$MUT" pc "$BASE_SCRIPT"
assert_eq "P mutant (double-count restored): exit 10" "$PC_RC" 10
assert_contains "P mutant: FAILs time on a correct job" "$PC_OUT" "JOB-PRECHECK FAIL time: --time=00:19:00 is 1140s < timeouts"
# P potency: each P pass must FAIL when the precheck code it depends on is broken (a mutant
# copy, swapped into the checker's root for the one run by with_jp, then the subject restored)
pmut() {   # pmut <name> <old> <new> -> $W/pm-<name>.job-precheck
    python3 - "$W/jp.orig" "$W/pm-$1.job-precheck" "$2" "$3" <<'PY' || { printf '  FAIL: FIXTURE mutant %s did not apply\n' "$1" >&2; _th_fail; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1:
    sys.exit('pattern matches %d times' % s.count(sys.argv[3]))
open(sys.argv[2], 'w').write(s.replace(sys.argv[3], sys.argv[4]))
PY
}
pcm() { with_jp "$W/pm-$1.job-precheck" pc "$2"; }
pmut nofloor '            self.check_floor()' '            pass'
jn_only base
pcm nofloor "$BASE_SCRIPT"
assert_eq "P potency: without the floor verification the M1 template job FAILs (template lines)" "$PC_RC" 10
pmut nom2 "        if self.floor and self.floor.info['form'] == 'M2':" "        if False:"
jn_only m2
pcm nom2 "$M2_SCRIPT"
assert_contains "P potency: without the M2 branch the M2 template job FAILs mem" "$PC_OUT" "JOB-PRECHECK FAIL mem:"
pmut norepeat '        m = mult.get(line)' '        m = None'
jn_only fn
pcm norepeat "$L/jobs/fn/run.sbatch"
assert_not_contains "P potency: without repeat regions the function is not counted x2" "$PC_OUT" "inner bound 410s"
# M2 without the floor: the same text, header stripped, is analysed as hand-written: FAIL mem
HAND="$L/jobs/hand/run.sbatch"; mkdir -p "$L/jobs/hand"
grep -v '^# NEXUS-JOB-FLOOR ' "$W/m2.orig" > "$HAND"
G add jobs/hand && G commit -qm hand >/dev/null; jn_only hand
pc "$HAND"
assert_eq "P a hand-written M2 (no floor header): exit 10" "$PC_RC" 10
assert_contains "P hand M2: FAIL mem" "$PC_OUT" "JOB-PRECHECK FAIL mem:"
# ── #2075 (B, C): the floor exemption and the sizing follow CONTENT, never the file's location.
# A minimal run tree (a second repository holding byte-identical copies) is the case that failed:
# the floor FAILed on the self-path check, every template line was analysed as hand-written, and
# the outer re-exec (naming the header's path) was not recognised, so T_OUTER + K was added to the
# inner sum (13,705 = 5,185 + 8,400 + 120 on the lane job). Negative cases FIRST: nothing that is
# not job-new's own output for its header may borrow the exemption by naming a header.
MINI="$W/mini"; MS="$MINI/jobs/base/run.sbatch"; mkdir -p "$MINI/jobs/base"
git init -q "$MINI"
MG() { git -C "$MINI" -c user.email=t@example.invalid -c user.name=t "$@"; }
# mini_put <src>: the copy at $MS, tracked and committed (precheck refuses untracked or dirty files)
mini_put() { chmod u+w "$MS" 2>/dev/null; cp "$1" "$MS"; MG add -A && MG commit -qm put --allow-empty >/dev/null; }
# wit_as <file>: a 0444 witness of THIS file's sha where the HEADER's job dir keeps it (the base job's),
# so a mutated copy can fail only for its content, never for a missing witness
wit_as() {
    local w
    w="$(dirname "$(dirname "$BASE_SCRIPT")")/.job-new-witness/$(basename "$(dirname "$BASE_SCRIPT")")/$(basename "$BASE_SCRIPT").$(sha "$1")"
    mkdir -p "$(dirname "$w")"; [[ -e "$w" ]] || { cp "$1" "$w" && chmod 0444 "$w"; }
}
pcmini() { PC_RC=0; PC_OUT=$(cd "$MINI" && "$JP" "$1" --config "$CONF" --submit-dir "$MINI" 2>&1) || PC_RC=$?; }
jn_only base
pc "$BASE_SCRIPT"; ORIG_PASS=$(grep -o 'JOB-PRECHECK PASS small=[a-z]* sha=[0-9a-f]*' <<<"$PC_OUT")
# B1: byte-identical copy at another path: the floor verifies and exempts the template lines exactly as at
# the original (no FAIL), and the bound is job-new's (C). What stays different is REPO CONTEXT, not the
# template: the job writes into its header's job dir, which is outside THIS repository, so the copy is
# PASS small=no naming that dir (the original, whose job dir is in its repo, is small=yes). Exempting those
# notes would widen the guard: the precheck of the copy cannot see the repository the job writes into.
mini_put "$W/base.orig"
pcmini "$MS"
assert_eq "P2075 B1 a byte-identical copy elsewhere: exit 11 (PASS small=no), never a FAIL" "$PC_RC" 11
assert_eq "P2075 B1 the original at its header's path: PASS small=yes" "${ORIG_PASS%% sha=*}" "JOB-PRECHECK PASS small=yes"
assert_eq "P2075 B1 the same sha as the original" "$(grep -o 'JOB-PRECHECK PASS small=[a-z]* sha=[0-9a-f]*' <<<"$PC_OUT" | sed 's/.* sha=//')" "${ORIG_PASS##* sha=}"
assert_contains "P2075 B1 says it is a stand-in for the header's path" "$PC_OUT" "a byte-identical stand-in for $BASE_SCRIPT (its header)"
assert_contains "P2075 C the copy's sizing equals job-new's (bound 500, outer not added)" "$PC_OUT" "T_OUTER 800s >= inner bound 500s + margin 300s"
assert_not_contains "P2075 B1 no FAIL line" "$PC_OUT" "JOB-PRECHECK FAIL"
assert_eq "P2075 B1 every small=no note is about the header's job dir, outside this repository" \
    "$(grep -a '^  small=no: ' <<<"$PC_OUT" | grep -v -c -F "$(dirname "$BASE_SCRIPT")/")" 0
# B2: one byte changed in a template line (a witness for the new bytes exists): FAIL floor
cp "$W/base.orig" "$W/b2"; mutate "$W/b2" 'REFUSED: the STEPS block did not set rc' 'REFUSED: the STEPS block did not set RC'
wit_as "$W/b2"; mini_put "$W/b2"; pcmini "$MS"
assert_eq "P2075 B2 one byte changed in a template line: exit 10" "$PC_RC" 10
assert_contains "P2075 B2 FAIL floor: the line differs from the template" "$PC_OUT" "differs from the v4 template"
# B3: template lines where the template does not put them (two floor lines swapped): FAIL floor
cp "$W/base.orig" "$W/b3"; mutate "$W/b3" $'TIMEOUT=/usr/bin/timeout\nGREP=/bin/grep\n' $'GREP=/bin/grep\nTIMEOUT=/usr/bin/timeout\n'
wit_as "$W/b3"; mini_put "$W/b3"; pcmini "$MS"
assert_eq "P2075 B3 two template lines swapped: exit 10" "$PC_RC" 10
assert_contains "P2075 B3 FAIL floor: the line differs from the template" "$PC_OUT" "differs from the v4 template"
# B4: a template line pasted INTO STEPS (here the floor's pin() definition) is lane text: never exempt
PINL=$(grep -m1 '^pin() {' "$W/base.orig")
cp "$W/base.orig" "$W/b4"; mutate "$W/b4" $'# ---- job-new: STEPS begin ----\n' $'# ---- job-new: STEPS begin ----\n'"$PINL"$'\n'
wit_as "$W/b4"; mini_put "$W/b4"; pcmini "$MS"
assert_eq "P2075 B4 a template line pasted into STEPS: not exempt (exit 10)" "$PC_RC" 10
assert_not_contains "P2075 B4 no PASS line" "$PC_OUT" "JOB-PRECHECK PASS"
# B5: the whole template WITHOUT its header resembles a template job but is hand-written: no exemption
grep -v '^# NEXUS-JOB-FLOOR ' "$W/base.orig" > "$W/b5"; mini_put "$W/b5"; pcmini "$MS"
assert_eq "P2075 B5 header stripped: analysed as hand-written (exit 10)" "$PC_RC" 10
assert_not_contains "P2075 B5 no floor verification claimed" "$PC_OUT" "verified by job-new --check"
# B6: a header copied onto a DIFFERENT body (the base header on the M2 job's body): FAIL floor
{ grep -m1 '^# NEXUS-JOB-FLOOR ' "$W/base.orig"; } > "$W/b6.hdr"
awk -v h="$(cat "$W/b6.hdr")" '/^# NEXUS-JOB-FLOOR /{print h; next} {print}' "$W/m2.orig" > "$W/b6"
wit_as "$W/b6"; mini_put "$W/b6"; pcmini "$MS"
assert_eq "P2075 B6 a header copied onto another body: exit 10" "$PC_RC" 10
assert_contains "P2075 B6 FAIL floor" "$PC_OUT" "JOB-PRECHECK FAIL floor:"
# B7: a STALE header (its sha256sum pin, everywhere it occurs, no longer this host's binary): FAIL floor
OLDPIN=$(sha /usr/bin/sha256sum)
sed "s/$OLDPIN/$(printf '0%.0s' {1..64})/g" "$W/base.orig" > "$W/b7"
wit_as "$W/b7"; mini_put "$W/b7"; pcmini "$MS"
assert_eq "P2075 B7 a stale pin in a self-consistent header: exit 10" "$PC_RC" 10
assert_contains "P2075 B7 FAIL floor: the pin is stale" "$PC_OUT" "pin /usr/bin/sha256sum is stale"
# B8: valid template bytes job-new never wrote (a STEPS edit, no witness of the new sha): FAIL floor
cp "$W/base.orig" "$W/b8"; mutate "$W/b8" 'print(1)' 'print(2)'
mini_put "$W/b8"; pcmini "$MS"
assert_eq "P2075 B8 edited bytes without job-new's witness: exit 10" "$PC_RC" 10
assert_contains "P2075 B8 FAIL floor: no witness" "$PC_OUT" "no witness"
# F1 (skeptic nc-precheck-bc-sk): the outer line `exec timeout ... /bin/bash -p <S>` runs the file at the
# HEADER's path S, never the copy, and every in-job self-check after it lives in S's own bytes. So a
# stand-in verifies only while S is a regular one-link file holding THESE bytes. The copy is always the
# pristine base.orig (valid, witnessed); only S is changed, in two trees: the minimal repository ($MS)
# and a second path in the lane repository itself ($RS). Each S state is committed in the lane, so no
# case can fail for a dirty tree instead of for S.
RS="$L/jobs/relo/run.sbatch"; mkdir -p "$L/jobs/relo"
pcrel() { PC_RC=0; PC_OUT=$(cd "$L" && "$JP" "$1" --config "$CONF" --submit-dir "$L" 2>&1) || PC_RC=$?; }
f1_lane() { G add -A && G commit -qm "f1 $1" --allow-empty >/dev/null; }
f1_reset() {
    rm -f "$W/f1.hl"
    if [[ -L "$BASE_SCRIPT" ]]; then rm -f "$BASE_SCRIPT"; fi
    if [[ -e "$W/f1.aside" ]]; then mv "$W/f1.aside" "$BASE_SCRIPT"; fi
    restore; f1_lane reset
}
f1_set() {   # f1_set <kind> <the copy's path>: S changed, the copy untouched
    case "$1" in
        hand)    chmod u+w "$BASE_SCRIPT"; printf '#!/bin/bash\necho EVIL; exit 0\n' > "$BASE_SCRIPT" ;;
        absent)  mv "$BASE_SCRIPT" "$W/f1.aside" ;;
        render)  wit_as "$W/b8"; chmod u+w "$BASE_SCRIPT"; cp "$W/b8" "$BASE_SCRIPT" ;;
        symlink) mv "$BASE_SCRIPT" "$W/f1.aside"; ln -s "$2" "$BASE_SCRIPT" ;;
        hardlink) ln "$BASE_SCRIPT" "$W/f1.hl" ;;
    esac
    f1_lane "$1"
}
cp "$W/base.orig" "$RS"; chmod 0555 "$RS"; f1_lane relo-copy
mini_put "$W/base.orig"
# the PASS control in the lane repository (B1 is the minimal tree's): S byte-identical, no FAIL
pcrel "$RS"
assert_not_contains "P2075 F1 control: S identical, the repository copy: no FAIL" "$PC_OUT" "JOB-PRECHECK FAIL"
assert_contains "P2075 F1 control: the repository copy is a stand-in for S" "$PC_OUT" "a byte-identical stand-in for $BASE_SCRIPT (its header)"
f1_pc() {   # f1_pc <mini|repo>: precheck the copy in that tree
    if [[ $1 == mini ]]; then pcmini "$MS"; else pcrel "$RS"; fi
}
f1_copy() { if [[ $1 == mini ]]; then printf '%s' "$MS"; else printf '%s' "$RS"; fi; }
# f1_neg <kind> <tree> <reason>: S in that state, the copy pristine: FAIL floor naming S and why
f1_neg() {
    f1_set "$1" "$(f1_copy "$2")"; f1_pc "$2"
    assert_eq "P2075 F1 S $1 ($2): exit 10" "$PC_RC" 10
    assert_contains "P2075 F1 S $1 ($2): FAIL floor names S as the re-exec target" "$PC_OUT" "the job re-execs $BASE_SCRIPT (its header's path), not this copy"
    assert_contains "P2075 F1 S $1 ($2): and why" "$PC_OUT" "$3"
    f1_reset
}
# f1_pot <kind> <tree>: the same state under a job-new WITHOUT the S check: the copy borrows the exemption
JN_F1ORIG="$W/jn-f1.orig"; cp "$JN" "$JN_F1ORIG"
cp "$JN_F1ORIG" "$W/jm-f1"; mutate "$W/jm-f1" "        why = relocated_target_rule(p['script'], text_sha)" "        why = None"
f1_pot() {
    f1_set "$1" "$(f1_copy "$2")"
    cp "$W/jm-f1" "$JN" && chmod 0755 "$JN"; f1_pc "$2"; cp "$JN_F1ORIG" "$JN" && chmod 0755 "$JN"
    assert_not_contains "P2075 F1 potency ($1, $2): without the S check the copy passes" "$PC_OUT" "JOB-PRECHECK FAIL"
    f1_reset
}
f1_neg hand mini "its sha256 "
f1_neg absent mini "it is absent or unreadable"
f1_neg render mini "its sha256 "
f1_neg symlink mini "it is a symlink (never read through)"
f1_neg hardlink mini "it has 2 hard links"
f1_neg hand repo "its sha256 "
f1_neg absent repo "it is absent or unreadable"
f1_neg render repo "its sha256 "
f1_neg symlink repo "it is a symlink (never read through)"
f1_neg hardlink repo "it has 2 hard links"
f1_pot hand mini
f1_pot absent mini
f1_pot render mini
f1_pot symlink mini
f1_pot hardlink mini
f1_pot hand repo
f1_pot absent repo
f1_pot render repo
f1_pot symlink repo
# hardlink in the LANE repository: defence in depth, not a potency gap. Under the mutant, F1's message is gone,
# but job-precheck's own repo hard-link rule still FAILs the tracked nlink-2 S (run 1000115 measured it). F1's
# own potency for a hard link is the minimal-tree case above, where S lies outside the scanned repository
f1_set hardlink "$RS"
cp "$W/jm-f1" "$JN" && chmod 0755 "$JN"; pcrel "$RS"; cp "$JN_F1ORIG" "$JN" && chmod 0755 "$JN"
assert_not_contains "P2075 F1 potency (hardlink, repo): without the S check F1's FAIL is gone" "$PC_OUT" "the job re-execs $BASE_SCRIPT (its header's path), not this copy"
assert_contains "P2075 F1 defence in depth (hardlink, repo): the repo hard-link rule still FAILs it" "$PC_OUT" "has 2 hard links (it may BE a served inode)"
f1_reset
# T1-T3 (skeptic nc-precheck-bc-sk, mutants X9, X12, X7): the relocated branch keeps every content rule.
# Each case asserts the message ONLY its rule prints, so its mutant is killed even where other checks FAIL.
# jm-f1x <name> <old> <new>: a job-new mutant from the subject, exactly one replacement
f1_jmut() { cp "$JN_F1ORIG" "$W/jm-$1"; mutate "$W/jm-$1" "$2" "$3"; }
f1_jn() { local m="$1"; shift; cp "$m" "$JN" && chmod 0755 "$JN"; "$@"; cp "$JN_F1ORIG" "$JN" && chmod 0755 "$JN"; }
mini_put "$W/base.orig"
# T1 (X9): the HEADER's job dir holds an extra file: the relocated copy FAILs floor on the job dir rule
printf 'print(1)\n' > "$(dirname "$BASE_SCRIPT")/helper.py"
pcmini "$MS"
assert_eq "P2075 T1 an extra file in the header's job dir: the relocated copy exits 10" "$PC_RC" 10
assert_contains "P2075 T1 FAIL floor names the job dir rule" "$PC_OUT" "holds helper.py"
f1_jmut x9 "        r.fails += jobdir_rules(p)" "        r.fails += [] if relocated else jobdir_rules(p)"
f1_jn "$W/jm-x9" pcmini "$MS"
assert_not_contains "P2075 T1 potency (X9: job dir rule skipped when relocated): the rule's FAIL is gone" "$PC_OUT" "holds helper.py"
rm -f "$(dirname "$BASE_SCRIPT")/helper.py"
# T2 (X12): `job-new --check` keeps its self-path check: a relocated copy FAILs it there
chk "$MS"
assert_eq "P2075 T2 job-new --check of the relocated copy: exit 10" "$CHK_RC" 10
assert_contains "P2075 T2 job-new --check names the self-path refusal" "$CHK_OUT" "its header names $BASE_SCRIPT (the self-path check would refuse)"
f1_jmut x12 "def check_text(text, script_path, conf, pin_check=True, jp=None, self_path=True):" \
    "def check_text(text, script_path, conf, pin_check=True, jp=None, self_path=False):"
f1_jn "$W/jm-x12" chk "$MS"
assert_not_contains "P2075 T2 potency (X12: --check defaults to self_path=False): the refusal is gone" "$CHK_OUT" "the self-path check would refuse"
# T3 (X7): a non-comment NOTES line in a relocated copy FAILs floor on steps_rules. S holds the same bytes
# (with their witness), so F1 cannot be what refuses it
cp "$W/base.orig" "$W/t3"; mutate "$W/t3" $'# ---- job-new: NOTES begin ----\n' $'# ---- job-new: NOTES begin ----\necho hi\n'
wit_as "$W/t3"; chmod u+w "$BASE_SCRIPT"; cp "$W/t3" "$BASE_SCRIPT"; f1_lane t3; mini_put "$W/t3"
pcmini "$MS"
assert_eq "P2075 T3 a command in NOTES, relocated: exit 10" "$PC_RC" 10
assert_contains "P2075 T3 FAIL floor names the NOTES rule" "$PC_OUT" 'NOTES line 1 is not a `#` comment line'
f1_jmut x7 "enumerate(notes, 1) if not l.startswith('#')]" "enumerate(notes, 1) if False]"
f1_jn "$W/jm-x7" pcmini "$MS"
assert_not_contains "P2075 T3 potency (X7: the NOTES form check removed): the NOTES FAIL is gone" "$PC_OUT" 'NOTES line 1 is not a `#` comment line'
f1_reset; mini_put "$W/base.orig"
assert_eq "P2075 F1 the lane's base script is back, pristine" "$(base_state)" pristine
assert_eq "P2075 F1 job-new is the subject again" "$(sha "$JN")" "$(sha "$JN_F1ORIG")"
rm -rf "$L/jobs/relo"; f1_lane relo-gone
# C potency: sizing by the file's location again (the pre-#2075 code) double-counts the outer re-exec
# at the copy, and the cross-check names both tools' rows side by side
pmut cloc "        ident = self.floor.info['params']['script'] if self.floor else self.script" "        ident = self.script"
# a sha-equal copy is also recognised (B1), so the mutant drops that route and the submitted-path name too
mutate "$W/pm-cloc.job-precheck" "(ident, self.script))" "(ident,))"
mutate "$W/pm-cloc.job-precheck" "or any(_same_file(args[0], x) for x in names)" "or False"
mini_put "$W/base.orig"
with_jp "$W/pm-cloc.job-precheck" pcmini "$MS"
assert_eq "P2075 C potency: location-keyed sizing FAILs the copy (exit 10)" "$PC_RC" 10
assert_contains "P2075 C potency: the cross-check names job-new's bound" "$PC_OUT" "the inner bound disagrees: job-new 500s"
assert_contains "P2075 C potency: and prints the rows side by side" "$PC_OUT" "per-line rows side by side: [1] job-new "
# B potency: the self-path check back in force FAILs the byte-identical copy (the reported defect)
pmut bloc "                          self_path=False)" "                          self_path=True)"
with_jp "$W/pm-bloc.job-precheck" pcmini "$MS"
assert_contains "P2075 B potency: a location-keyed floor FAILs the identical copy" "$PC_OUT" "its header names $BASE_SCRIPT (the self-path check would refuse)"

group_end
group_begin "U: the REAL emitted M1 line under each starting hard limit (-H before -S is EINVAL: the 2026-11-09 lesson)"
gen ucap "$STEP1" --cap-kb 1048576 --cap-need "fixture: a cap below the harness hard limit" --mem 4G
assert_eq "U generate a 1 GiB-cap job: exit 0" "$GEN_RC" 0
ULINE=$(grep -m1 '^ulimit -v 1048576 ' "$SCRIPT")
assert_contains "U the emitted M1 line is a plain ulimit -v (soft AND hard)" "$ULINE" 'ulimit -v 1048576 || {'
HH=$(ulimit -H -v)
# ust <setup>: the setup (the starting state), then the line in $ULINE in a subshell that reports
# the limits IT now has, then the subshell's own rc
ust() { U_RC=0; U_OUT=$(bash -c "$1; ( $ULINE; echo \"inner hard=\$(ulimit -H -v) soft=\$(ulimit -S -v)\" ); echo \"subshell rc=\$?\"" 2>&1) || U_RC=$?; }
# the PLANTED fixture defect of r2: the limits read in the PARENT, after the subshell
ust_parent() { U_OUT=$(bash -c "$1; ( $ULINE ); echo \"inner hard=\$(ulimit -H -v) soft=\$(ulimit -S -v)\"; echo \"subshell rc=\$?\"" 2>&1); }
# the predicates every U assertion uses, for the real line AND for each mutant (so they cannot drift)
pred_lowered() { [[ "$1" == *"inner hard=1048576 soft=1048576"$'\n'"subshell rc=0"* ]]; }
pred_refused() { [[ "$1" == *"cannot set the memory guard ulimit -v 1048576"$'\n'"subshell rc=9"* ]]; }
pred_rec() { [[ "$1" == *"$2 hard=1048576 soft=1048576"$'\n'"$3 rc=0"* ]]; }   # <record> <END tag> <rc tag>
verdict() { if "$@"; then echo holds; else echo FAILS; fi; }
REFUSE='{ echo "REFUSED: cannot set the memory guard ulimit -v 1048576"; exit 9; }'
MUT_NOOP='true'
MUT_HBS="ulimit -H -v 1048576 || $REFUSE; ulimit -S -v 1048576"
MUT_SOFT="ulimit -S -v 1048576 || $REFUSE"
# upot <label> <mutant line> <setup> <predicate>: the fixture's predicate must FAIL on the mutant
upot() {
    local keep="$ULINE"; ULINE="$2"; ust "$3"; ULINE="$keep"
    assert_eq "$1" "$(verdict "$4" "$U_OUT")" FAILS
}
UA="harness hard limit is $HH, not unlimited (the suite job's pre-cap probe covers it)"; UA_OUT=''
if [[ "$HH" == unlimited ]]; then UA=run; ust 'ulimit -S -v unlimited'; UA_OUT=$U_OUT; fi
maybe "$UA" assert_eq "U (a) unlimited start: hard == soft == cap, subshell rc 0" "$(verdict pred_lowered "$UA_OUT")" holds
UB="harness hard limit $HH <= 2097152"; UB_OUT=''; UB2_OUT=''
if [[ "$HH" == unlimited ]] || (( HH > 2097152 )); then
    UB=run
    ust 'ulimit -v 2097152'; UB_OUT=$U_OUT
    ust 'ulimit -S -v 1500000; ulimit -H -v 2097152'; UB2_OUT=$U_OUT
fi
maybe "$UB" assert_eq "U (b) hard above the cap: hard == soft == cap" "$(verdict pred_lowered "$UB_OUT")" holds
maybe "$UB" assert_eq "U (b2) soft between cap and hard: hard == soft == cap" "$(verdict pred_lowered "$UB2_OUT")" holds
ust 'ulimit -v 524288'
assert_eq "U (c) hard below the cap: REFUSED, subshell rc 9" "$(verdict pred_refused "$U_OUT")" holds
assert_not_contains "U (c) hard below the cap: no limits reported (the line stopped)" "$U_OUT" "inner hard="
group_end
group_begin "U potency: each fixture FAILS on a broken limit block (the orchestrator's ruling, r3)"
upot "U (b) catches the NOOP mutant" "$MUT_NOOP" 'ulimit -v 2097152' pred_lowered
upot "U (b2) catches the NOOP mutant" "$MUT_NOOP" 'ulimit -S -v 1500000; ulimit -H -v 2097152' pred_lowered
upot "U (c) catches the NOOP mutant" "$MUT_NOOP" 'ulimit -v 524288' pred_refused
upot "U (b) catches the HARD-BEFORE-SOFT mutant (the EINVAL defect)" "$MUT_HBS" 'ulimit -v 2097152' pred_lowered
upot "U (b2) catches the HARD-BEFORE-SOFT mutant" "$MUT_HBS" 'ulimit -S -v 1500000; ulimit -H -v 2097152' pred_lowered
upot "U (b) catches the SOFT-ONLY mutant" "$MUT_SOFT" 'ulimit -v 2097152' pred_lowered
upot "U (b2) catches the SOFT-ONLY mutant" "$MUT_SOFT" 'ulimit -S -v 1500000; ulimit -H -v 2097152' pred_lowered
ust_parent 'ulimit -v 2097152'
assert_eq "U (b) catches the r2 FIXTURE defect (limits read in the parent)" "$(verdict pred_lowered "$U_OUT")" FAILS
# (a) for real: the suite job's PRE-CAP probe ran the real line, then the three mutants, from the
# node's starting state (ruling A)
PA="no NEXUS_JOB_NEW_PRECAP file (not the template's suite job)"; PRE=''; PMU=''
if [[ -n "${NEXUS_JOB_NEW_PRECAP:-}" && -f "${NEXUS_JOB_NEW_PRECAP}" ]]; then
    PRE=$(cat "$NEXUS_JOB_NEW_PRECAP")
    PMF="${NEXUS_JOB_NEW_PRECAP%/*}/precap-mutants-${NEXUS_JOB_NEW_PRECAP##*/precap-}"
    PMU=$(cat "$PMF" 2>/dev/null)
    echo "  pre-cap probe record: $(printf '%s' "$PRE" | tr '\n' ' ')"
    echo "  pre-cap mutants record ($PMF, mode $(stat -c %a "$PMF" 2>/dev/null)): $(printf '%s' "$PMU" | tr '\n' ' ')"
    if [[ "$PRE" == *"PRECAP-START hard=unlimited"* ]]; then PA=run
    else PA="the job did not start unlimited: $(head -n 1 "$NEXUS_JOB_NEW_PRECAP")"; fi
fi
maybe "$PA" assert_contains "U (a) pre-cap probe: started unlimited" "$PRE" "PRECAP-START hard=unlimited"
maybe "$PA" assert_eq "U (a) pre-cap probe: the real line gives hard == soft == 1048576, rc 0" "$(verdict pred_rec "$PRE" PRECAP-END PRECAP-SUBSHELL)" holds
maybe "$PA" assert_eq "U (a) pre-cap probe catches the NOOP mutant" "$(verdict pred_rec "$PMU" 'MUTANT noop END' 'MUTANT noop SUBSHELL')" FAILS
maybe "$PA" assert_eq "U (a) pre-cap probe catches the HARD-BEFORE-SOFT mutant" "$(verdict pred_rec "$PMU" 'MUTANT hard-before-soft END' 'MUTANT hard-before-soft SUBSHELL')" FAILS
maybe "$PA" assert_eq "U (a) pre-cap probe catches the SOFT-ONLY mutant" "$(verdict pred_rec "$PMU" 'MUTANT soft-only END' 'MUTANT soft-only SUBSHELL')" FAILS
maybe "$PA" assert_contains "U (a) pre-cap: the parent is still unlimited after the mutants (before M1)" "$PMU" "PARENT-AFTER hard=unlimited soft=unlimited"
maybe "$PA" assert_eq "U (a) pre-cap: the mutants record is mode 0444" "$(stat -c %a "${PMF:-/nonexistent}" 2>/dev/null)" 444

group_end
group_begin "the pre-cap probe: the suite job only, exact text only"
GEN_NAME=nexus-job-new-suite gen suitejob "$STEP1" --precap-probe
assert_eq "precap in the suite job: exit 0" "$GEN_RC" 0
SUITE_SCRIPT="$SCRIPT"; cp "$SCRIPT" "$W/suite.orig"
chk "$SUITE_SCRIPT"
assert_eq "precap suite job: --check exit 0" "$CHK_RC" 0
gen precapother "$STEP1" --precap-probe
assert_eq "precap in any other job: exit 10" "$GEN_RC" 10
assert_contains "precap other job: says so" "$GEN_OUT" "allowed only in the M1 job named nexus-job-new-suite"
mutate "$SUITE_SCRIPT" "$U
" "echo hi
$U
"
chk "$SUITE_SCRIPT"
assert_eq "F another pre-M1 line: --check exit 10" "$CHK_RC" 10
assert_contains "F another pre-M1 line: says why" "$CHK_OUT" "differs from the v4 template"
chmod u+w "$SUITE_SCRIPT"; cp "$W/suite.orig" "$SUITE_SCRIPT"
mutate "$SUITE_SCRIPT" '( ulimit -v 1048576 ||' '( ulimit -H -v 1048576 ||'
chk "$SUITE_SCRIPT"
assert_eq "F the probe line altered: --check exit 10" "$CHK_RC" 10
assert_contains "F the probe line altered: says why" "$CHK_OUT" "differs from the v4 template"
chmod u+w "$SUITE_SCRIPT"; cp "$W/suite.orig" "$SUITE_SCRIPT"
mutate "$SUITE_SCRIPT" '( ulimit -S -v 1048576 || { echo "REFUSED: cannot set the memory guard ulimit -v 1048576"; exit 9; }; echo "MUTANT soft-only' '( ulimit -v 1048576 || { echo "REFUSED: cannot set the memory guard ulimit -v 1048576"; exit 9; }; echo "MUTANT soft-only'
chk "$SUITE_SCRIPT"
assert_eq "F the mutants line altered: --check exit 10" "$CHK_RC" 10
assert_contains "F the mutants line altered: says why" "$CHK_OUT" "differs from the v4 template"
chmod u+w "$SUITE_SCRIPT"; cp "$W/suite.orig" "$SUITE_SCRIPT"
SCRIPT="$SUITE_SCRIPT"; next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$(sha "$SCRIPT")"
assert_eq "precap suite job runs: exit 0" "$RUN_RC" 0
assert_contains "precap: the probe recorded the M1 line's result" "$(cat "$(dirname "$SCRIPT")/precap-$JOBID.txt")" "PRECAP-SUBSHELL rc="
assert_eq "precap: the mutants record is written 0444" "$(stat -c %a "$(dirname "$SCRIPT")/precap-mutants-$JOBID.txt")" 444
assert_contains "precap: the mutants record re-reads the parent" "$(cat "$(dirname "$SCRIPT")/precap-mutants-$JOBID.txt")" "PARENT-AFTER hard="

group_end
group_begin "B: BYTECODE r1 (no job python writes __pycache__ into a shared venv)"
BCX='export PYTHONDONTWRITEBYTECODE=1; readonly PYTHONDONTWRITEBYTECODE'
assert_contains "B the floor exports PYTHONDONTWRITEBYTECODE=1, readonly" "$(cat "$W/base.orig")" "$BCX"
floor_case "the bytecode export removed" "$BCX
" ''
floor_case "the bytecode export not readonly" "$BCX" 'export PYTHONDONTWRITEBYTECODE=1'
# a v2 header (no bytecode guard) is refused by name: regenerate
cp "$W/base.orig" "$W/v2.sbatch"; chmod u+w "$W/v2.sbatch"
mutate "$W/v2.sbatch" '# NEXUS-JOB-FLOOR v4 ' '# NEXUS-JOB-FLOOR v2 '
mutate "$W/v2.sbatch" '"version":"v4"' '"version":"v2"'
chk "$W/v2.sbatch"
assert_eq "B a v2 header: --check exit 10" "$CHK_RC" 10
assert_contains "B v2: says why" "$CHK_OUT" "floor v2 does not export PYTHONDONTWRITEBYTECODE=1"
# STEPS may not undo it for any step
BCP='/usr/bin/timeout -k 10 60 /usr/bin/python3'
refuse "B python -I without -B" "$BCP -I -c 'print(1)' < /dev/null; rc=\$?" "add -B (BYTECODE r1)"
refuse "B python -E without -B" "$BCP -E -c 'print(1)' < /dev/null; rc=\$?" "add -B (BYTECODE r1)"
refuse "B a clustered -sI without B" "$BCP -sI -c 'print(1)' < /dev/null; rc=\$?" "add -B (BYTECODE r1)"
refuse "B a STEPS variable naming python, -I without -B" "PYX=/usr/bin/python3
pin \"\$PYX\" $(sha "$PYI")
/usr/bin/timeout -k 10 60 \"\$PYX\" -I -c 'print(1)' < /dev/null; rc=\$?" "add -B (BYTECODE r1)"
refuse "B env -i" "/usr/bin/timeout -k 10 60 /usr/bin/env -i /usr/bin/python3 -c 'print(1)' < /dev/null; rc=\$?" "does not reach the step"
refuse "B env -" "/usr/bin/timeout -k 10 60 /usr/bin/env - /usr/bin/python3 -c 'print(1)' < /dev/null; rc=\$?" "does not reach the step"
refuse "B env -S (can hide an -i)" "/usr/bin/timeout -k 10 60 /usr/bin/env -S '-i /bin/true' < /dev/null; rc=\$?" "does not reach the step"
gen bcok "$BCP -B -I -c 'print(1)' < /dev/null; rc=\$?
/usr/bin/timeout -k 10 60 /usr/bin/env -u FOO /bin/true < /dev/null"
assert_eq "B python -B -I and env -u <literal other name>: generated (exit 0)" "$GEN_RC" 0
gen bcenv "/usr/bin/timeout -k 10 60 /usr/bin/env -i PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -c 'print(1)' < /dev/null; rc=\$?"
assert_eq "B env -i that sets PYTHONDONTWRITEBYTECODE=1: generated (exit 0)" "$GEN_RC" 0
# RUNTIME: a step that imports a module from a synthetic shared dir writes no __pycache__ there.
# Potency control first: the same import outside the floor DOES write one (else the assertion is vacuous).
mkdir -p "$W/bclib"; printf 'X = 1\n' > "$W/bclib/bcmod.py"
BCI="import sys; sys.path.insert(0, '$W/bclib'); import bcmod"
env -i "$PYI" -c "$BCI" < /dev/null
assert_eq "B control: outside the floor the import writes __pycache__" "$(ls "$W/bclib/__pycache__" 2>/dev/null | grep -c '^bcmod\.')" 1
rm -rf "$W/bclib/__pycache__"
gen bcrun "$BCP -c \"$BCI\" < /dev/null; rc=\$?
echo \"BC rc=\$rc\""
SCRIPT="$L/jobs/bcrun/run.sbatch"; BCRUN="$SCRIPT"; cp "$SCRIPT" "$W/bcrun.orig"; runlog
assert_contains "B the job's import step ran" "$RUN_OUT" "BC rc=0"
assert_eq "B in the job: no __pycache__ written" "$(ls -A "$W/bclib/__pycache__" 2>/dev/null | wc -l)" 0
# the mutant: the generated job with the export line removed (witnessed, so it reaches the step)
chmod u+w "$BCRUN"; mutate "$BCRUN" "$BCX
" ''; wit "$BCRUN"; runlog
assert_contains "B mutant (no export): the import step ran" "$RUN_OUT" "BC rc=0"
assert_eq "B mutant (no export): __pycache__ IS written (the runtime assertion kills it)" "$(ls "$W/bclib/__pycache__" 2>/dev/null | grep -c '^bcmod\.')" 1
rm -rf "$W/bclib/__pycache__"; chmod u+w "$BCRUN"; cp "$W/bcrun.orig" "$BCRUN"
# MUTANTS of job-new's rules, each run in the checker's own root: a mutant ACCEPTS what the subject refuses
JNORIG="$W/jn.orig"; cp "$JN" "$JNORIG"
jmut() {   # jmut <name> <old> <new> -> $W/jm-<name>
    cp "$JNORIG" "$W/jm-$1"; mutate "$W/jm-$1" "$2" "$3"
}
with_jn() {   # with_jn <mutant> <cmd...>
    local m="$1"; shift
    cp "$m" "$JN" && chmod 0755 "$JN"
    "$@"
    cp "$JNORIG" "$JN" && chmod 0755 "$JN"
}
jmut py "if flags & {'I', 'E'} and 'B' not in flags:" "if False:"
with_jn "$W/jm-py" gen bcm-py "$BCP -I -c 'print(1)' < /dev/null; rc=\$?"
assert_eq "B mutant (no -I/-E rule): python -I without -B is generated" "$GEN_RC" 0
jmut env "bool(re.match(r'^-[^uCS]*[iS]', a))" "False"
with_jn "$W/jm-env" gen bcm-env "/usr/bin/timeout -k 10 60 /usr/bin/env -i /usr/bin/python3 -c 'print(1)' < /dev/null; rc=\$?"
assert_eq "B mutant (no env rule): env -i is generated" "$GEN_RC" 0
jmut v2 "    if v == 'v2':" "    if False:"
CHK_RC=0; CHK_OUT=$(cp "$W/jm-v2" "$JN" && "$JN" --check "$W/v2.sbatch" --config "$CONF" 2>&1) || CHK_RC=$?
cp "$JNORIG" "$JN" && chmod 0755 "$JN"
assert_not_contains "B mutant (no v2 refusal): the BYTECODE reason is gone" "$CHK_OUT" "does not export PYTHONDONTWRITEBYTECODE"
jmut export "    L.append('export PYTHONDONTWRITEBYTECODE=1; readonly PYTHONDONTWRITEBYTECODE')
" ""
with_jn "$W/jm-export" gen bcm-export "$BCP -c \"$BCI\" < /dev/null; rc=\$?
echo \"BC rc=\$rc\""
assert_eq "B mutant (no rendered export): generated" "$GEN_RC" 0
SCRIPT="$L/jobs/bcm-export/run.sbatch"; runlog
assert_eq "B mutant (no rendered export): __pycache__ IS written" "$(ls "$W/bclib/__pycache__" 2>/dev/null | grep -c '^bcmod\.')" 1
rm -rf "$W/bclib/__pycache__"
assert_eq "B job-new restored after the mutants" "$(sha "$JN")" "$(sha "$JNORIG")"

group_end
group_begin "V: revisions (#2043): --rev writes the next free <stem>-r<N>/, --force never replaces run records"
# rnew <outdir> [args...] -> RN_RC RN_OUT: job-new new for <outdir>/run.sbatch with STEP1
rnew() {
    local d="$1"; shift
    RN_RC=0; RN_OUT=$("$JN" new --out "$d/run.sbatch" --name w-rev --steps "$W/steps-base" --config "$CONF" \
        --nexus-root "$NX" --state-dir "$ST" "$@" 2>&1) || RN_RC=$?
}
# lsum <dir>: every entry under it with its type and, for files, its sha256 (the "untouched" predicate)
lsum() { (cd "$1" && find . -printf '%y %p\n' | sort && find . -type f -exec sha256sum {} + | sort -k2); }
RV="$W/revs"; mkdir -p "$RV/job"
rnew "$RV/job"
assert_eq "V the first job: exit 0" "$RN_RC" 0
mkdir "$RV/job/out-1234567"; printf 'START\n' > "$RV/job/out-1234567/rv_start"
RV_SUM=$(lsum "$RV/job")
rnew "$RV/job"
assert_eq "V the script exists, no flag: exit 10" "$RN_RC" 10
assert_contains "V the exists refusal names --rev" "$RN_OUT" '`--rev` writes the next free job-r<N>/'
rnew "$RV/job" --force
assert_eq "V --force with an out-* dir present: exit 10" "$RN_RC" 10
assert_contains "V --force: names the run records" "$RN_OUT" "holds run records (out-1234567)"
assert_eq "V --force refused: the job dir is untouched" "$(lsum "$RV/job")" "$RV_SUM"
rnew "$RV/job" --rev
assert_eq "V --rev: exit 0" "$RN_RC" 0
assert_contains "V --rev: prints the new dir" "$RN_OUT" "JOB-NEW REV $RV/job-r2 "
assert_contains "V --rev: wrote job-r2/run.sbatch" "$RN_OUT" "JOB-NEW WROTE $RV/job-r2/run.sbatch "
assert_eq "V --rev: the old job dir is untouched" "$(lsum "$RV/job")" "$RV_SUM"
chk "$RV/job-r2/run.sbatch"
assert_eq "V the r2 script passes --check" "$CHK_RC" 0
rnew "$RV/job-r2" --rev
assert_contains "V --rev from r2 gives r3 (the stem, not job-r2-r2)" "$RN_OUT" "JOB-NEW WROTE $RV/job-r3/run.sbatch "
mkdir "$RV/job-r7"
rnew "$RV/job" --rev
assert_contains "V --rev skips past the highest revision (r7 present: r8; no gap is filled)" "$RN_OUT" "JOB-NEW WROTE $RV/job-r8/run.sbatch "
assert_eq "V ... and r7 stays empty" "$(ls -A "$RV/job-r7" | wc -l)" 0
rnew "$RV/job" --rev --force
assert_eq "V --rev with --force: usage 64" "$RN_RC" 64
rnew "$RV/job" --rev --family-manifest "$RV/fam.tsv" --member a
assert_eq "V --rev for a family member: usage 64" "$RN_RC" 64
mkdir -p "$RV/clean"; rnew "$RV/clean"; rnew "$RV/clean" --force
assert_eq "V --force with no run records still replaces the script: exit 0" "$RN_RC" 0
# MUTANTS of job-new, each in the checker's own root: a mutant does what the subject refuses
JNORIG="$W/jn.orig"; cp "$JN" "$JNORIG"
vmut() {   # vmut <name> <old> <new> -> $W/vm-<name>
    cp "$JNORIG" "$W/vm-$1"; mutate "$W/vm-$1" "$2" "$3"
}
with_vm() {   # with_vm <name> <cmd...>
    local m="$W/vm-$1"; shift
    cp "$m" "$JN" && chmod 0755 "$JN"
    "$@"
    cp "$JNORIG" "$JN" && chmod 0755 "$JN"
}
vmut force "        recs = run_records(p['jobdir'])" "        recs = []"
with_vm force rnew "$RV/job" --force
assert_eq "V mutant (no record guard): --force replaces the script beside out-*" "$RN_RC" 0
vmut next "'%s-r%d' % (stem, top + 1)" "'%s-r%d' % (stem, top)"
mkdir -p "$RV/m"; rnew "$RV/m"; rnew "$RV/m" --rev
with_vm next rnew "$RV/m" --rev
assert_contains "V mutant (next = the highest, not one above): --rev fails on the existing r2" "$RN_OUT" "cannot create the new job dir $RV/m-r2"
vmut msg '`--rev` writes the next free' 'try again with another name; the next free'
with_vm msg rnew "$RV/m"
assert_not_contains "V mutant (no --rev in the refusal): the message test kills it" "$RN_OUT" '`--rev`'
assert_eq "V job-new restored after the mutants" "$(sha "$JN")" "$(sha "$JNORIG")"

group_end
group_begin "gres (#2103)"
GSTEP='/usr/bin/timeout -k 10 60 /usr/bin/python3 -B -I -c "print(1)" < /dev/null; rc=$?'
gen gres "$GSTEP" --partition gpu --gres gpu:1
assert_eq "gres: generate on gpu: exit 0" "$GEN_RC" 0
assert_contains "gres: renders the SBATCH line" "$(cat "$SCRIPT")" "#SBATCH --gres=gpu:1"
assert_contains "gres: the header carries it" "$(grep '^# NEXUS-JOB-FLOOR' "$SCRIPT")" '"gres":"gpu:1"'
chk "$SCRIPT"
assert_eq "gres: --check passes" "$CHK_RC" 0
sed 's/--gres=gpu:1/--gres=gpu:2/' "$SCRIPT" > "$W/gres-edit.sbatch"; chk "$W/gres-edit.sbatch"
assert_eq "gres: a line edited away from the header fails --check" "$CHK_RC" 10
gen gresbad "$GSTEP" --partition gpu --gres 'gpu:1;x'
assert_eq "gres: a bad spec refuses" "$GEN_RC" 10
gen gresCpu "$GSTEP" --gres gpu:1
assert_eq "gres: a non-GPU partition refuses" "$GEN_RC" 10
assert_contains "gres: names the partition rule" "$GEN_OUT" "needs a GPU partition"
gen nogres "$GSTEP"
assert_not_contains "gres: absent flag, no line" "$(cat "$SCRIPT")" "--gres"
assert_not_contains "gres: absent flag, header unchanged in shape" "$(grep '^# NEXUS-JOB-FLOOR' "$SCRIPT")" '"gres"'
chk "$SCRIPT"
assert_eq "gres: a job without gres still passes --check" "$CHK_RC" 0
group_end
group_begin "floor v4: #2089 outer hash, #2120/#2080 allow+unset, #2078 exclude, #2130 pins, #2023 job dir, #2040 size, #2133/#2123 no planted file"
# #2089 L1/L5: S replaced AFTER the check by a hand-written file that prints a well-formed REHASH END OK line:
# the OUTER shell (the submitted bytes, here stdin) hashes S against argv 1 and refuses; the forgery never runs
gen v4o "$STEP1"; V4S="$SCRIPT"; V4H=$(sha "$V4S"); cp "$V4S" "$W/v4o.orig"
chmod u+w "$V4S"
printf '#!/bin/bash\necho FORGED-RAN\necho "REHASH END OK script=witness=START sha=%s rc=0"\n' "$V4H" > "$V4S"
RUN_RC=0; RUN_OUT=$(cd "$L" && env -i HOME="$W" PATH=/usr/bin:/bin SLURM_EXPORT_ENV=NONE SLURM_JOB_ID=1234700 \
    timeout -k 10 60 /bin/bash -s -- "$V4H" < "$W/v4o.orig" 2>&1) || RUN_RC=$?
assert_eq "v4 #2089: a swapped S: exit 8" "$RUN_RC" 8
assert_contains "v4 #2089: the outer shell says so" "$RUN_OUT" "REFUSED: before the re-exec"
assert_not_contains "v4 #2089: the forgery did not run" "$RUN_OUT" "FORGED-RAN"
chmod u+w "$V4S"; cp "$W/v4o.orig" "$V4S"
# #2120 / #2080: no default allow; a secret-path variable in the job environment refuses at the env assert
assert_contains "v4 #2120: the header's allow list is empty" "$(grep '^# NEXUS-JOB-FLOOR' "$V4S")" '"allow":[]'
assert_contains "v4 #2080: the header records the default unset" "$(grep '^# NEXUS-JOB-FLOOR' "$V4S")" '"unset":["NEXUS_BOT_PRIVATE_KEY_PATH"]'
assert_eq "v4 #2080: a default render has the one unset line" "$(grep -c '^unset NEXUS_BOT_PRIVATE_KEY_PATH$' "$V4S")" 1
# the sandbox injects the variable into every job: a job with no flags still runs, and its steps do not see it
gen v4pe 'echo "PV=[$(/usr/bin/timeout -k 10 30 /usr/bin/printenv NEXUS_BOT_PRIVATE_KEY_PATH < /dev/null)]"
rc=0'; V4PE="$SCRIPT"
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
RUN_ENV=(NEXUS_BOT_PRIVATE_KEY_PATH=/data/proj-x/key.pem); run "$(sha "$V4PE")"; RUN_ENV=()
assert_eq "v4 #2080: an injected NEXUS_BOT_PRIVATE_KEY_PATH, no flags: the job passes" "$RUN_RC" 0
assert_contains "v4 #2080: the step's printenv of it is empty" "$RUN_OUT" "PV=[]"
# any OTHER secret-path name still refuses at the env assert; --unset strips it (#2080 option 1)
SCRIPT="$V4S"; RUN_ENV=(NEXUS_OTHER_TOKEN=/data/proj-x/t); run "$V4H"; RUN_ENV=()
assert_eq "v4 #2120: another credential-path name in the env is refused (rc != 0)" "$([[ "$RUN_RC" != 0 ]] && echo refused)" refused
assert_not_contains "v4 #2120: and the steps never ran" "$RUN_OUT" "STEP rc="
gen v4u "$STEP1" --unset NEXUS_OTHER_TOKEN; V4US="$SCRIPT"
assert_eq "v4 #2080: --unset adds a second unset line" "$(grep -c '^unset ' "$V4US")" 2
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
RUN_ENV=(NEXUS_OTHER_TOKEN=/data/proj-x/t); run "$(sha "$V4US")"; RUN_ENV=()
assert_contains "v4 #2080: with --unset the same environment passes" "$RUN_OUT" "STEP rc=0"
gen v4ub "$STEP1" --unset SHA
assert_eq "v4 #2080: --unset of a floor variable refuses" "$GEN_RC" 10
# #2133 / #2123: the NETFB step writes nothing into $OUT (the step's own a.txt is the only file)
SCRIPT="$V4S"; next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$V4H"
assert_eq "v4 #2133: OUT holds only the step's file" "$(ls "$(dirname "$V4S")/out-$JOBID")" "a.txt"
assert_not_contains "v4 #2133: the floor text no longer names the planted file" "$(cat "$V4S")" "netfb-plant"
# #2078: a node added to the config's exclude list does not invalidate a rendered job
cp "$CONF" "$W/conf.bak"; sed -i 's/^exclude_nodes = .*/exclude_nodes = node01,node02,node03/' "$CONF"
chk "$V4S"
assert_eq "v4 #2078: a node added to exclude_nodes: --check still passes" "$CHK_RC" 0
cp "$W/conf.bak" "$CONF"
# #2130: a pin over 1 GiB is not hashed; it is listed (a sparse file: no disk is used)
cp "$NX/monitor/slurm-env-assert.sh" "$W/ea.v4"
truncate -s 1100M "$NX/monitor/slurm-env-assert.sh"
chk "$V4S"
assert_eq "v4 #2130: a >1 GiB pin is skipped, not read: --check passes" "$CHK_RC" 0
assert_contains "v4 #2130: and listed" "$CHK_OUT" "pins=NOT-CHECKED $NX/monitor/slurm-env-assert.sh 1153433600"
cp "$W/ea.v4" "$NX/monitor/slurm-env-assert.sh"
# #2023: a job dir directly under work/ is refused; work/<lane>/<job> stays legal
mkdir -p "$W/ws/work/direct" "$W/ws/work/lane1/job1"
printf '%s\n' "$STEP1" > "$W/steps-ws"; sed -i "s#/usr/bin/python3#$PYI#" "$W/steps-ws"
WS_RC=0; WS_OUT=$("$JN" new --out "$W/ws/work/direct/run.sbatch" --name w-ws --steps "$W/steps-ws" --config "$CONF" \
    --nexus-root "$NX" --state-dir "$ST" 2>&1) || WS_RC=$?
assert_eq "v4 #2023: a job dir directly under work/: exit 10" "$WS_RC" 10
assert_contains "v4 #2023: names the cause and the fix" "$WS_OUT" "directly under a work/ dir"
assert_eq "v4 #2023: no witness dir was planted in work/" "$([[ -e "$W/ws/work/.job-new-witness" ]] && echo planted || echo none)" none
WS_RC=0; WS_OUT=$("$JN" new --out "$W/ws/work/lane1/job1/run.sbatch" --name w-ws --steps "$W/steps-ws" --config "$CONF" \
    --nexus-root "$NX" --state-dir "$ST" 2>&1) || WS_RC=$?
assert_eq "v4 #2023: work/<lane>/<job> stays legal" "$WS_RC" 0
# #2040: a rendered script over 120 KiB is refused, naming the chaperon's 128 KiB limit
BIGC=$(python3 -I -c "print('\n'.join(['# ' + 'x' * 100] * 1300))")
gen v4big "$STEP1
$BIGC"
assert_eq "v4 #2040: a script over 120 KiB: exit 10" "$GEN_RC" 10
assert_contains "v4 #2040: names the 128 KiB limit" "$GEN_OUT" "128 KiB"
# a v3 file is retired
cp "$W/base.orig" "$W/v3.sbatch"; chmod u+w "$W/v3.sbatch"
mutate "$W/v3.sbatch" '# NEXUS-JOB-FLOOR v4 ' '# NEXUS-JOB-FLOOR v3 '
mutate "$W/v3.sbatch" '"version":"v4"' '"version":"v3"'
mutate "$W/v3.sbatch" '"unset":["NEXUS_BOT_PRIVATE_KEY_PATH"],' ''
chk "$W/v3.sbatch"
assert_eq "v4: a v3 header: --check exit 10" "$CHK_RC" 10
assert_contains "v4: v3 says regenerate" "$CHK_OUT" "floor v3 is retired"
# fin reached with rc 3 ends rc 3 even if fin returned 0 (the trap's rc is saved first, fin may only make it worse)
gen v4fr '/usr/bin/timeout -k 10 30 /bin/true < /dev/null; rc=$?
exit 3'
mutate "$SCRIPT" 'return "$FIN_X"' 'return 0'; wit "$SCRIPT"
next=$(( JOBID + 1 )); mkdir -p "$(dirname "$(logf $next)")"; : > "$(logf $next)"
run "$(sha "$SCRIPT")"
assert_eq "v4 #2066: fin returning 0 after a STEPS exit 3: the job still ends 3" "$RUN_RC" 3
assert_contains "v4 #2066: and the re-hash line says rc=3" "$RUN_OUT" "rc=3" 
for d in v4fr v4o v4u v4ub v4big v4pe; do rm -rf "$L/jobs/$d"; chmod -R u+w "$WD/$d" 2>/dev/null; rm -rf "$WD/$d"; done
G add -A jobs && G commit -qm "v4 cleanup" --allow-empty >/dev/null
group_end
group_begin "usage"
U_RC=0; "$JN" > /dev/null 2>&1 || U_RC=$?
assert_eq "no arguments: exit 64" "$U_RC" 64
U_RC=0; "$JN" new --out relative.sbatch --name x --steps /dev/null > /dev/null 2>&1 || U_RC=$?
assert_eq "relative --out: exit 64" "$U_RC" 64
U_RC=0; U_OUT=$("$JN" --check "$W/barred.txt" --config "$CONF" 2>&1) || U_RC=$?
assert_eq "--check on a non-template file: exit 10" "$U_RC" 10
assert_contains "--check non-template: says so" "$U_OUT" "not a job-new script"

# The expected count is DERIVED from this file, never a hand constant (orchestrator, #509 r2):
# every assertion line outside a helper body counts 1, and each call of a helper counts the
# assertion lines in its body. Valid because no assertion sits in a loop or an if-branch here:
# conditional ones go through maybe (one counted call either way).
EXPECTED=$(python3 - "${BASH_SOURCE[0]}" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding='utf-8').read().split('\n')
ASSERT = re.compile(r'^\s*(assert_[a-z_]+|th_skip)\s')
helpers, cur, body = {}, None, set()
for i, l in enumerate(lines):
    m = re.match(r'^([a-z_][a-z0-9_]*)\(\) \{', l)
    if m and not l.rstrip().endswith('}'):
        cur = m.group(1); helpers[cur] = 0; body.add(i); continue
    if cur:
        body.add(i)
        if l == '}':
            cur = None
        elif ASSERT.match(l):
            helpers[cur] += 1
n = 0
for i, l in enumerate(lines):
    if i in body:
        continue
    if ASSERT.match(l):
        n += 1
        continue
    m = re.match(r'^\s*(?:[A-Z_]+=\S+\s+)*([a-z_][a-z0-9_]*)\s', l)
    if m and m.group(1) in helpers:
        n += helpers[m.group(1)]
print(n)
PY
) || EXPECTED=-1
echo "  derived EXPECTED=$EXPECTED (assertion sites in this file)"
_total=$(( PASS + FAIL + ${SKIP:-0} ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. An assertion did not execute.\n' \
        "$_total" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
