#!/usr/bin/env bash
# test-job-precheck.sh — `ng job-precheck` (monitor/job-precheck), the mechanical
# notice-desk checklist for SMALL Slurm jobs (ruling DESK-TRIM r1).
#
# Every case runs against a SYNTHETIC fixture (a throwaway lane repository, a
# synthetic barred list, served map and config), never the real tree. One
# passing small script is the base; each case plants ONE defect into it and
# must FAIL for its own item with its own reason, so a check that fires for the
# wrong reason still goes red. Also: a passing-but-large job (exit 11), served /
# barred / ancestor / symlinked-into-served paths, unclassifiable paths, config
# integrity (sha pin), crash injection in every stage (exit 70, never a PASS
# line), and usage (64). Exit 1 is never a verdict, so no case may produce it.
#
# Run: bash monitor/watcher/test-job-precheck.sh

set -uo pipefail
if [[ -z "${_JOB_PRECHECK_TEST_REEXEC:-}" ]]; then
    export _JOB_PRECHECK_TEST_REEXEC=1
    exec env -u NEXUS_ROOT -u NEXUS_JOB_PRECHECK_CONF -u NEXUS_JOB_PRECHECK_FAULT \
        bash "${BASH_SOURCE[0]}" "$@"
fi
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# the `--population` protocol (#803): the files whose change this suite judges
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' monitor/job-precheck monitor/job-precheck.conf.example \
        monitor/repo-root.sh monitor/ng
}
gp_handle "$@"
. "$_dir/_test_helpers.sh"
JP="$(cd "$_dir/.." && pwd)/job-precheck"

W=$(mktemp -d "${TMPDIR:-/tmp}/test-job-precheck.XXXXXX") || { echo "mktemp failed" >&2; exit 2; }
trap 'rm -rf "$W"' EXIT
R="$W/lane"
# THE FIXTURES' STEP INTERPRETER (suite-r6 1000109, #509: node02's /usr/bin/python3 is a regular
# file with 2 hard links, and the hard-link rule read every small=yes case as small=no). Every
# fixture's /usr/bin/python3 is replaced, at each writer (BASE, V, put, fresh_repo), by an
# interpreter that is a regular nlink-1 file on every node: $NEXUS_TEST_PYTHON (the suite job
# exports a shared-filesystem one), else a private copy of the system python3. Anything else
# REFUSES here, loudly, naming the node. The nlink-2 rule itself stays covered by group (b).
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
if ! "$PYI" -I -c 'import json, hashlib' > /dev/null 2>&1; then
    printf 'REFUSED: node %s: the fixtures'"'"' interpreter %s cannot import json, hashlib (stdlib not found)\n' \
        "$(hostname)" "$PYI" >&2
    exit 2
fi
PYN=$(basename "$PYI")
pyfix() { PYFIX="${1//\/usr\/bin\/python3/$PYI}"; }
echo "  fixture interpreter: $PYI (regular, nlink 1, stdlib ok)"
mkdir -p "$R/jobs" "$R/out" "$W/scr" "$W/served/site" "$W/canon" "$W/ro" "$W/barred-dir"
git init -q "$R"
th_require_fixture_repo "$R" "lane fixture repo"
REPO="$R"   # the lane repo the next case runs in (fresh_repo switches it)
G() { git -C "$REPO" -c user.email=t@example.invalid -c user.name=t "$@"; }

printf '# synthetic barred list\n%s/barred-dir\n' "$W" > "$W/barred.txt"
printf 'section\tlink_name\tlink_text\trealpath_recorded\thop\tcontent_sha256\tcontent_sha_kind\tlatest_source\n' > "$W/map.tsv"
printf 'LINK\tsite\t%s/served/site\t%s/served/site\tsingle-hop\t\t\tw1\n' "$W" "$W" >> "$W/map.tsv"
printf 'EVIDENCE\tsite\tlink file %s/served/link\t\t\t\t\tw1\n' "$W" >> "$W/map.tsv"
# a served root INSIDE the lane repository (the showcase `share/` shape): with the
# deny check off it would classify as own-repo and read small=yes
printf 'LINK\tshare\t%s/share\t%s/share\tsingle-hop\t\t\tw1\n' "$R" "$R" >> "$W/map.tsv"
sha() { sha256sum "$1" | cut -c1-64; }
mkconf() {   # mkconf <out> [extra line…]
    local out="$1"; shift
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
        echo "allow_prefix = $(dirname "$PYI")/"
        # the interpreter is code the job RUNS: it must sit under a system prefix to stay small=yes.
        # Naming one replaces the built-in list, so the built-in roots are named too.
        for s in /usr/ /bin/ /lib/ /lib64/ /etc/ /dev/ /app/ /opt/conda/ "$(dirname "$PYI")/"; do echo "system_prefix = $s"; done
        echo "allow_prefix = $W/scr/"
        echo "allow_prefix = $W/ro/"
        echo "scratch_prefix = $W/scr/"
        echo "mem_guard_name = slurm-mem-guard.sh"
        for l in "$@"; do echo "$l"; done
    } > "$out"
}
CONF="$W/conf"; mkconf "$CONF"

printf 'print("w1")\n' > "$R/jobs/run.py"
touch "$R/out/.keep"
G add -A && G commit -qm init

BASE='#!/bin/bash
#SBATCH --job-name=w1 --export=NONE
#SBATCH --time=0:30:00
#SBATCH --cpus-per-task=2
#SBATCH --mem=4G
#SBATCH --exclude=node01,node02
set -euo pipefail
ulimit -v 4194304
OUT=out/run_$SLURM_JOB_ID
mkdir "$OUT" || exit 3
timeout -k 60 600 /usr/bin/python3 jobs/run.py > "$OUT/log.txt" 2>&1 < /dev/null
rc=$?
echo "END_MARKER rc=$rc"
exit $rc'
pyfix "$BASE"; BASE="$PYFIX"

N=0
PUT=''
put() {   # put <content> -> commits jobs/cN.sbatch, sets PUT to its path. NOT in $(…):
    N=$(( N + 1 ))   # a subshell would lose N and every case would rewrite c1
    # ONE case script tracked at a time: the repo scan reads every tracked file, so a
    # previous case's planted served path would make every later case small=no
    G rm -q --ignore-unmatch -- 'jobs/c*.sbatch' >/dev/null
    PUT="$REPO/jobs/c$N.sbatch"
    pyfix "$1"; printf '%s\n' "$PYFIX" > "$PUT"
    G add "jobs/c$N.sbatch" && G commit -qm "c$N" >/dev/null
}
OUTPUT=''
RC=''
jp() { RC=0; OUTPUT=$("$JP" "$@" 2>&1) || RC=$?; }
LAST() { printf '%s\n' "$OUTPUT" | tail -n 1; }

# case <label> <want-rc> <want-substring> <script-content> [precheck args…]
case_() {
    local label="$1" want_rc="$2" want="$3" content="$4"; shift 4
 put "$content"
    jp "$PUT" --config "$CONF" --submit-dir "$REPO" "$@"
    assert_eq "$label: exit $want_rc" "$RC" "$want_rc"
    assert_contains "$label: says why" "$OUTPUT" "$want"
    if [[ "$want_rc" == 10 ]]; then
        assert_not_contains "$label: no PASS line on a FAIL" "$OUTPUT" "JOB-PRECHECK PASS"
    fi
}

# V <old> <new> [<old> <new>…] — BASE with exact replacements, each of which
# must match EXACTLY ONCE. A variant whose pattern silently missed would run
# the unmodified base and "pass" for the wrong reason, so a miss is a FAIL.
V() {
    local _va=() x
    for x in "$@"; do pyfix "$x"; _va+=("$PYFIX"); done
    VAR=$(python3 -c '
import sys
s = sys.argv[1]
a = sys.argv[2:]
for o, n in zip(a[0::2], a[1::2]):
    if s.count(o) != 1:
        sys.stderr.write("pattern %r matches %d times\n" % (o, s.count(o)))
        sys.exit(3)
    s = s.replace(o, n)
sys.stdout.write(s)
' "$BASE" "${_va[@]}") || { printf '  FAIL: FIXTURE variant pattern did not match once: %q\n' "$1" >&2; _th_fail; VAR=''; }
}

echo "── the passing small base"
case_ "base small job" 0 "JOB-PRECHECK PASS small=yes" "$BASE"
assert_contains "base: verdict is the LAST line" "$(LAST)" "JOB-PRECHECK PASS small=yes sha="
f="$R/jobs/c$N.sbatch"
assert_contains "base: prints the script sha256" "$OUTPUT" "file sha256=$(sha "$f") tracked=yes path=jobs/c$N.sbatch"
assert_contains "base: prints the sha256 of a named repo file" "$OUTPUT" "file sha256=$(sha "$R/jobs/run.py") tracked=yes path=jobs/run.py"
assert_contains "base: prints HEAD" "$OUTPUT" "head=$(G rev-parse HEAD)"

echo "── (1) repo"
put "$BASE"; f="$PUT"; printf '# edit\n' >> "$R/jobs/run.py"
jp "$f" --config "$CONF" --submit-dir "$R"
assert_eq "dirty tracked file: exit 10" "$RC" "10"
assert_contains "dirty tracked file: says why" "$OUTPUT" "FAIL repo: 1 tracked file(s) modified"
G checkout -q -- jobs/run.py
printf '%s\n' "$BASE" > "$R/jobs/untracked.sbatch"
jp "$R/jobs/untracked.sbatch" --config "$CONF" --submit-dir "$R"
assert_eq "untracked script: exit 10" "$RC" "10"
assert_contains "untracked script: says why" "$OUTPUT" "FAIL repo: the script jobs/untracked.sbatch is not tracked"
rm -f "$R/jobs/untracked.sbatch"
case_ "wrong --expect-head" 10 "FAIL repo: HEAD is" "$BASE" --expect-head 0000000
put "$BASE"; f="$PUT"
jp "$f" --config "$CONF" --submit-dir "$R" --expect-head "$(G rev-parse --short=10 HEAD)"
assert_eq "right --expect-head: exit 0" "$RC" "0"
# walk-up: a non-repository dir inside an ENCLOSING repository is not "its repo"
O="$W/outer"; mkdir -p "$O/work/lane-x"; git init -q "$O"
th_require_fixture_repo "$O" "outer fixture repo"
printf 'work/\n' > "$O/.gitignore"
git -C "$O" -c user.email=t@example.invalid -c user.name=t add .gitignore
git -C "$O" -c user.email=t@example.invalid -c user.name=t commit -qm o
printf '%s\n' "$BASE" > "$O/work/lane-x/w.sbatch"
jp "$O/work/lane-x/w.sbatch" --config "$CONF" --submit-dir "$O/work/lane-x"
assert_eq "walk-up to an enclosing repo: exit 10" "$RC" "10"
assert_contains "walk-up: says the script is not tracked there" "$OUTPUT" "is not tracked in $O"
# a linked worktree IS a valid home for a job (read-only HEAD/status)
G worktree add "$W/wt" >/dev/null 2>&1   # no -q: git 2.17.1 (/usr/bin under --export=NONE) lacks it
jp "$W/wt/jobs/c$N.sbatch" --config "$CONF" --submit-dir "$W/wt"
assert_eq "linked worktree: exit 0" "$RC" "0"
assert_contains "linked worktree: repo is the worktree" "$OUTPUT" "repo=$W/wt head="

echo "── (2) exclude"
V '--exclude=node01,node02' '--exclude=node01'
case_ "one required node missing" 10 "FAIL exclude: 1 required node(s) not excluded: node02" "$VAR"
V '#SBATCH --exclude=node01,node02' ''
NOX="$VAR"
case_ "no --exclude at all" 10 "FAIL exclude: no --exclude" "$NOX"
case_ "exclude given on --sbatch-args" 0 "JOB-PRECHECK PASS small=yes" "$NOX" \
    --sbatch-args "--exclude=node01,node02 --parsable"
V '--exclude=node01,node02' '--exclude=node[01-02]'
case_ "hostlist form node[01-02]" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
case_ "command line overrides the script, as in sbatch" 10 "not excluded: node01" \
    "$BASE" --sbatch-args "-x node02"

echo "── (3) time"
V '--time=0:30:00' '--time=1:00'
case_ "bare 1:00 is one minute" 10 'FAIL time: --time=1:00 is not H:MM:SS' "$VAR"
V '--time=0:30:00' '--time=0:10:00'
case_ "time below timeouts + margin" 10 "FAIL time: --time=0:10:00 is 600s < timeouts 660s + margin 300s = 960s" "$VAR"
V '#SBATCH --time=0:30:00' ''
case_ "no --time" 10 "FAIL time: no --time" "$VAR"
case_ "--time on the command line" 0 "JOB-PRECHECK PASS small=yes" "$VAR" --sbatch-args "-t 0:30:00"
V 'timeout -k 60 600 ' ''
case_ "step not under timeout" 10 "FAIL time: line 11: step \`$PYN\` is not under timeout" "$VAR"
assert_contains "no timeout anywhere: says so" "$OUTPUT" 'FAIL time: no `timeout` in the script'
V 'timeout -k 60 600' 'timeout 600'
case_ "timeout with no -k" 10 'FAIL time: line 11: `timeout 600` has no -k' "$VAR"
V 'timeout -k 60 600' 'timeout -k 60 $LIMIT'
case_ "unresolvable timeout duration" 10 "FAIL time: line 11: cannot resolve the timeout duration" "$VAR"
V 'timeout -k 60 600' 'timeout -k 60 $LIMIT' 'OUT=out' 'LIMIT=10m
OUT=out'
case_ "a timeout duration from a literal variable" 0 "time 1800s >= timeouts 660s" "$VAR"

echo "── (3b) an outer re-exec: the inner bounds are INSIDE T_OUTER (#509 PIPELINE-r1 §1)"
# Before #509 check_time added T_OUTER + kill-after to the inner bounds: O1 summed
# 960 + 120 + 660 + 300 = 2040 > 1260 and FAILed a correctly sized job.
NEXT="$REPO/jobs/c$(( N + 1 )).sbatch"
OL='if [ -z "${OUTER:-}" ]; then export OUTER=1; exec timeout --kill-after=120 TT /bin/bash '"$NEXT"' < /dev/null; fi'
V 'ulimit -v 4194304' "ulimit -v 4194304
${OL/TT/960}" '--time=0:30:00' '--time=0:21:00'
case_ "O1 an outer re-exec sized by the #509 rule" 0 "T_OUTER 960s >= inner bound 660s + margin 300s" "$VAR"
NEXT="$REPO/jobs/c$(( N + 1 )).sbatch"
OL='if [ -z "${OUTER:-}" ]; then export OUTER=1; exec timeout --kill-after=120 TT /bin/bash '"$NEXT"' < /dev/null; fi'
V 'ulimit -v 4194304' "ulimit -v 4194304
${OL/TT/900}" '--time=0:30:00' '--time=0:21:00'
case_ "O2 T_OUTER below inner bound + margin" 10 "T_OUTER 900s < inner bound 660s + margin 300s = 960s" "$VAR"
NEXT="$REPO/jobs/c$(( N + 1 )).sbatch"
OL='if [ -z "${OUTER:-}" ]; then export OUTER=1; exec timeout --kill-after=120 TT /bin/bash '"$NEXT"' < /dev/null; fi'
V 'ulimit -v 4194304' "ulimit -v 4194304
${OL/TT/960}" '--time=0:30:00' '--time=0:20:00'
case_ "O3 --time below T_OUTER + kill-after + 180" 10 "--time=0:20:00 is 1200s < T_OUTER 960s + kill-after 120s + 180s = 1260s" "$VAR"
STEPLINE='timeout -k 60 600 /usr/bin/python3 jobs/run.py > "$OUT/log.txt" 2>&1 < /dev/null'
V "$STEPLINE" "# job-new: repeat 2
step() {
    $STEPLINE
}
# job-new: end
step
step" '--time=0:30:00' '--time=0:40:00'
case_ "R1 a repeat-2 region around a function called twice counts it twice" 11 "time 2400s >= timeouts 1320s" "$VAR"
V "$STEPLINE" "step() {
    $STEPLINE
}
step
step" '--time=0:30:00' '--time=0:40:00'
case_ "R2 a timed function with no repeat region: bound unknown" 11 "inside a function body with no" "$VAR"
V "$STEPLINE" "# job-new: repeat 3
step() {
    $STEPLINE
}
# job-new: end
step
step" '--time=0:30:00' '--time=0:50:00'
case_ "R3 a repeat count that is not the call count" 11 "called 2 time(s)" "$VAR"
echo "── (4) mem"
V '#SBATCH --mem=4G' ''
case_ "no --mem" 10 "FAIL mem: no --mem" "$VAR"
V 'ulimit -v 4194304' ''
case_ "no in-job guard" 10 "FAIL mem: no in-job memory guard" "$VAR"
V 'ulimit -v 4194304' 'ulimit -v 8388608'
case_ "ulimit above --mem" 10 "FAIL mem: line 8: ulimit -v 8388608 KiB is above --mem 4194304 KiB" "$VAR"
V 'ulimit -v 4194304' '' 'timeout -k 60 600' '/usr/local/bin/slurm-mem-guard.sh --mem-kb 4194304 -- timeout -k 60 600'
case_ "a named guard wrapping the step" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
V 'ulimit -v 4194304' '' 'timeout -k 60 600' '/usr/local/bin/slurm-mem-guard.sh --mem-kb 9000000 -- timeout -k 60 600'
case_ "a named guard above --mem" 10 "FAIL mem: line 11: slurm-mem-guard.sh 9000000 KiB is above --mem" "$VAR"

echo "── (5) stdin"
V 'ulimit -v 4194304' 'ulimit -v 4194304; exec </dev/null'
case_ "exec </dev/null on the body" 10 'FAIL stdin: line 8: `exec` redirects the job BODY' "$VAR"
V 'ulimit -v 4194304' 'ulimit -v 4194304; exec >"$OUT.log" 2>&1'
case_ "exec of stdout only is fine" 11 "JOB-PRECHECK PASS small=no" "$VAR"
V ' < /dev/null' ''
case_ "step without a stdin redirect" 10 "FAIL stdin: line 11: step \`$PYN\` has no stdin redirect" "$VAR"
V 'rc=$?' 'rc=$?; v=$(timeout -k 5 5 /usr/bin/python3 -V)'
case_ "a step inside \$(...) without a redirect" 10 "FAIL stdin: line 12: step \`$PYN\` has no stdin redirect" "$VAR"
V 'OUT=out/run_$SLURM_JOB_ID' 'read -r OUT'
case_ "body-level read" 10 'FAIL stdin: line 9: `read` reads the job BODY' "$VAR"
V 'echo "END_MARKER rc=$rc"' 'echo done'
case_ "no END marker" 10 "FAIL stdin: no END marker" "$VAR"
V 'echo "END_MARKER rc=$rc"' '' 'rc=$?' 'rc=$?
echo "END_MARKER early"
timeout -k 5 5 /usr/bin/python3 jobs/run.py </dev/null'
case_ "END marker BEFORE the last step" 10 "FAIL stdin: no END marker" "$VAR"
V 'exit $rc' ''
case_ "trailing echo instead of exit" 10 'FAIL stdin: the script does not end with `exit <rc>`' "$VAR"
V ' < /dev/null' " <<'PY'
print(1)
PY"
case_ "a heredoc-fed step is redirected" 0 "JOB-PRECHECK PASS small=yes" "$VAR"

echo "── (6) outdir"
mkdir -p "$R/out/exists"
V 'OUT=out/run_$SLURM_JOB_ID' 'OUT=out/exists'
case_ "output dir already exists" 10 "FAIL outdir: line 10: output dir $R/out/exists already exists" "$VAR"
V 'mkdir "$OUT" || exit 3' 'mkdir -p "$OUT"'
case_ "mkdir -p and no set -C" 10 "FAIL outdir: nothing refuses to overwrite" "$VAR"
V 'mkdir "$OUT" || exit 3' 'set -C; mkdir -p "$OUT"'
case_ "mkdir -p with set -C" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
V 'mkdir "$OUT" || exit 3' ''
case_ "no mkdir at all" 10 'FAIL outdir: no `mkdir` of an output dir' "$VAR"
V 'set -euo pipefail' 'set -uo pipefail' 'mkdir "$OUT" || exit 3' 'mkdir "$OUT"'
case_ "mkdir whose failure does not stop the job" 10 "FAIL outdir: nothing refuses to overwrite" "$VAR"
V 'mkdir "$OUT" || exit 3' "mkdir \"\$OUT\" || exit 3; mkdir $W/barred-dir/o"
case_ "mkdir into a barred dir" 10 "FAIL outdir: line 10: mkdir target $W/barred-dir/o is under barred prefix" "$VAR"

echo "── (7) small: size"
V '--cpus-per-task=2' '--cpus-per-task=32'
case_ "32 cpus x 0.5 h is large" 11 "small=no: requests 16.00 cpu-h >= 10" "$VAR"
assert_contains "large: the verdict is still a PASS line" "$(LAST)" "JOB-PRECHECK PASS small=no sha="
V '#SBATCH --job-name=w1' '#SBATCH --array=0-99%10'
case_ "an array of 100 is large" 11 "small=no: requests 100.00 cpu-h >= 10" "$VAR"
case_ "--exclusive is never small" 11 "small=no: --exclusive" "$BASE" --sbatch-args "--exclusive"
V '--cpus-per-task=2' '--cpus-per-task=19'
case_ "9.5 cpu-h is under the ceiling" 0 "= 9.50 cpu-h" "$VAR"
V '--cpus-per-task=2' '--cpus-per-task=20'
case_ "10.0 cpu-h is AT the ceiling, so not small" 11 "requests 10.00 cpu-h >= 10" "$VAR"

echo "── (7) small: paths"
V 'rc=$?' "rc=\$?; timeout -k 5 5 cat $W/served/site/index.html > \"\$OUT/x\" < /dev/null"
case_ "reads a served path" 11 "small=no: line 12: $W/served/site/index.html is under served prefix $W/served/site" "$VAR"
V 'rc=$?' "rc=\$?; timeout -k 5 5 ls -l $W/served/link > \"\$OUT/x\" < /dev/null"
case_ "names a served LINK FILE from an EVIDENCE row" 11 "is under served prefix $W/served/link" "$VAR"
V 'rc=$?' "rc=\$?; timeout -k 5 5 ls $W/barred-dir/a > \"\$OUT/x\" < /dev/null"
case_ "names a barred path" 11 "is under barred prefix $W/barred-dir" "$VAR"
V 'rc=$?' "rc=\$?; timeout -k 5 5 du -s $W/served > \"\$OUT/x\" < /dev/null"
case_ "names an ANCESTOR of a served prefix" 11 "$W/served is an ancestor of served prefix $W/served/site" "$VAR"
V 'rc=$?' "rc=\$?; timeout -k 5 5 ls $W/canon/v1 > \"\$OUT/x\" < /dev/null"
case_ "names a deny_prefix path" 11 "is under deny prefix $W/canon/" "$VAR"
# the repo scan (#1997 round 2) makes a tracked served symlink small=no for EVERY job in
# that repo, so cases that plant served references in tracked files get their own repo
fresh_repo() {   # fresh_repo <name> [<rel-path> <content>]… -> a clean lane; REPO points at it
    REPO="$W/$1"; shift
    mkdir -p "$REPO/jobs" "$REPO/out"; git init -q "$REPO"
    th_require_fixture_repo "$REPO" "fresh fixture repo"
    printf 'print("w1")\n' > "$REPO/jobs/run.py"; touch "$REPO/out/.keep"
    while (( $# >= 2 )); do mkdir -p "$(dirname "$REPO/$1")"; pyfix "$2"; printf '%s' "$PYFIX" > "$REPO/$1"; shift 2; done
    G add -A && G commit -qm fresh
}
fresh_repo lane-link
ln -s "$W/served/site" "$REPO/data"; G add data; G commit -qm link
V 'jobs/run.py' 'jobs/run.py data/x.zarr'
case_ "a repo symlink into a served tree" 11 "a repo symlink resolving under served prefix $W/served/site" "$VAR"
REPO="$R"
V '/usr/bin/python3 jobs/run.py' "/usr/bin/python3 -c 'open(\"$W/served/site/a\")'"
case_ "a served path inside python code" 11 "is under served prefix $W/served/site" "$VAR"
V ' < /dev/null' " <<'PY'
open('$W/served/site/a')
PY"
case_ "a served path inside a heredoc body" 11 "is under served prefix $W/served/site" "$VAR"
V 'rc=$?' 'rc=$?; timeout -k 5 5 ls share/x > "$OUT/x" < /dev/null'
case_ "a served root inside the own repository" 11 "small=no: line 12: $R/share/x is under served prefix $R/share" "$VAR"
V 'jobs/run.py' 'jobs/run.py /opt/w1/x'
case_ "an unclassifiable absolute path" 11 "small=no: line 11: unclassifiable path /opt/w1/x (under no allowed prefix)" "$VAR"
V 'jobs/run.py' 'jobs/run.py $(date +%F)/x'
case_ "a path built at run time" 11 "unclassifiable path '\$(date +%F)/x'" "$VAR"
V 'jobs/run.py' 'jobs/run.py $HOME/x'
case_ "an unknown variable in a path" 11 "unclassifiable path '\$HOME/x'" "$VAR"
V '> "$OUT/log.txt"' '> results.tsv'
case_ "writes outside the fresh dir" 11 "small=no: line 11: redirect > writes $R/results.tsv, outside every fresh mkdir dir" "$VAR"
V 'OUT=out/run_$SLURM_JOB_ID' "OUT=$W/ro/run_\$SLURM_JOB_ID"
case_ "a fresh dir outside the lane" 11 "fresh dir $W/ro/run_{SLURM_JOB_ID} is outside the own repository" "$VAR"
V 'OUT=out/run_$SLURM_JOB_ID' "OUT=$W/scr/run_\$SLURM_JOB_ID"
case_ "a scratch prefix is a valid fresh dir" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
printf 'x = 1\n' > "$R/jobs/extra.py"
V 'jobs/run.py' 'jobs/run.py jobs/extra.py'
case_ "names an untracked repo file" 11 "small=no: jobs/extra.py is untracked" "$VAR"
assert_contains "untracked file: its sha is still printed" "$OUTPUT" "file sha256=$(sha "$R/jobs/extra.py") tracked=no path=jobs/extra.py"
rm -f "$R/jobs/extra.py"

echo "── adversarial: the #1997 skeptic's cases (harness ea42c0cd) and the subset's edges"
# Round 1 of the skeptic found 26 of 27 variants of this base reading PASS small=yes.
# The fix is fail-closed: small=yes only on positive proof over a narrow shell subset.
# Every case below must NOT exit 0, and must say its own reason.
SV="$W/served/site"
printf 'servedbytes\n' > "$SV/x.h5ad"
fresh_repo lane2 jobs/readserved.py "print(open(\"$SV/x.h5ad\").read())
" jobs/lib.sh "exec </dev/null
cat $SV/x.h5ad
"
R2="$REPO"
ln -s "$SV" "$R2/data"
G add data && G commit -qm adversarial
T='timeout -k 60 60 /usr/bin/python3 jobs/run.py'
V 'rc=$?' "$T \${DATA:-$SV/x.h5ad} < /dev/null
rc=\$?"
case_ "A1 a served path inside \${V:-default}" 11 "the script names served prefix $SV textually" "$VAR"
V 'rc=$?' "$T /$SV/x.h5ad < /dev/null
rc=\$?"
case_ "A2 a served path written with //" 11 "is under served prefix $SV" "$VAR"
V 'rc=$?' "$T data < /dev/null
rc=\$?"
case_ "A3 a BARE repo symlink word into served" 11 "a repo symlink resolving under served prefix $SV" "$VAR"
V 'rc=$?' 'cd ..
rc=$?'
case_ "A4 cd out of the repository" 11 'small=no: line 12: `cd ..` leaves the repository' "$VAR"
V 'jobs/run.py' 'jobs/readserved.py'
case_ "A5 a tracked child script that opens a served path" 11 "small=no: tracked jobs/readserved.py names served prefix $SV textually" "$VAR"
V 'rc=$?' '/usr/local/bin/samtools sort -o "$OUT/s.bam" jobs/run.py
rc=$?'
case_ "A6 an untimed binary outside the old step list" 10 'FAIL time: line 12: step `samtools` is not under timeout' "$VAR"
V 'timeout -k 60 600' 'for i in 1 2 3; do timeout -k 60 600' 'rc=$?' 'done
rc=$?'
case_ "A7 a timeout inside a for loop" 11 "a timeout inside a loop" "$VAR"
V 'timeout -k 60 600' 'while true; do timeout -k 60 600' 'rc=$?' 'done
rc=$?'
case_ "A7b while true" 11 "the script uses loop (while)" "$VAR"
V 'ulimit -v 4194304' '' 'rc=$?' 'ulimit -v 4194304
rc=$?'
case_ "A8 ulimit AFTER the steps" 10 "FAIL mem: no in-job memory guard that is REACHED before the steps" "$VAR"
assert_contains "A8: names where the unreached guard is" "$OUTPUT" "present but not reached at line 12"
V 'ulimit -v 4194304' 'true || ulimit -v 4194304'
case_ "A8b an ulimit that never runs (after ||)" 10 "present but not reached at line 8" "$VAR"
V 'ulimit -v 4194304' '( ulimit -v 4194304 )'
case_ "A8c an ulimit in a subshell" 10 "present but not reached at line 8" "$VAR"
V 'ulimit -v 4194304' 'echo see slurm-mem-guard.sh --mem-kb 1000'
case_ "A9 a guard NAME inside an echo is not a guard" 10 "FAIL mem: no in-job memory guard that is REACHED" "$VAR"
V 'rc=$?' "$T >& $W/scr/other.log < /dev/null
rc=\$?"
case_ "A10 a >& redirect is a write" 11 "redirect >& writes $W/scr/other.log, outside every fresh mkdir dir" "$VAR"
V 'rc=$?' "timeout -k 5 5 sed -i s/a/b/ $W/ro/file < /dev/null
rc=\$?"
case_ "A11 sed -i is a writer, also under timeout" 11 "sed writes $W/ro/file, outside every fresh mkdir dir" "$VAR"
V 'rc=$?' "timeout -k 5 5 cp jobs/run.py $W/ro/ < /dev/null
rc=\$?"
case_ "A11b a writer is judged past its timeout wrapper" 11 "cp writes $W/ro, outside every fresh mkdir dir" "$VAR"
V 'rc=$?' '. ./jobs/lib.sh
rc=$?'
case_ "A12 sourcing a library" 11 'small=no: line 12: `.` is outside the analysed shell subset' "$VAR"
V 'rc=$?' 'source jobs/lib.sh
rc=$?'
case_ "A12b source" 11 '`source` is outside the analysed shell subset' "$VAR"
V 'rc=$?' 'if [ -n "${USE:-}" ]; then SUB=served/site; else SUB=scr; fi
timeout -k 60 60 /usr/bin/python3 jobs/run.py ../$SUB/x.h5ad < /dev/null
rc=$?'
case_ "A18 a variable assigned in a branch has no single value" 11 "unclassifiable path '../\$SUB/x.h5ad'" "$VAR"
V 'rc=$?' "$T {$SV/x.h5ad,} < /dev/null
rc=\$?"
case_ "A24 brace expansion" 11 "brace expansion" "$VAR"
V 'rc=$?' "$T -i$SV/x.h5ad < /dev/null
rc=\$?"
case_ "A24b a served path glued to a short option" 11 "the script names served prefix $SV textually" "$VAR"
V 'rc=$?' "$T @$SV/x.h5ad < /dev/null
rc=\$?"
case_ "A24c an @file argument" 11 "the script names served prefix $SV textually" "$VAR"
V 'rc=$?' "timeout -k 5 5 /usr/bin/diff <(timeout -k 5 5 cat $SV/x.h5ad < /dev/null) jobs/run.py < /dev/null
rc=\$?"
# outside the subset the parse is not trusted: it fails CLOSED (FAIL, to the desk), never 0
case_ "A24d process substitution" 10 "the script uses ( ) subshell/function/array/process substitution" "$VAR"
V 'rc=$?' "$T file://$SV/x.h5ad < /dev/null
rc=\$?"
case_ "A25 a file:// URL" 11 "names a URL" "$VAR"
assert_contains "A25: and the path inside it is classified" "$OUTPUT" "is under served prefix $SV"
V '#SBATCH --job-name=w1' '#SBATCH --job-name=w1
#SBATCH --chdir=..'
case_ "A26 --chdir out of the repository" 11 "the job runs in $W, outside its repository" "$VAR"
V '#SBATCH --job-name=w1' '#SBATCH --job-name=w1
#SBATCH --gres=gpu:8'
case_ "A27 GPUs are never small" 11 "small=no: --gres=gpu:8 requests GPUs" "$VAR"
V 'rc=$?' 'xargs -n1 echo
rc=$?'
case_ "A28 xargs drains the job body" 10 'step `xargs` has no stdin redirect' "$VAR"
put "$BASE"; RC=0; OUTPUT=$("$JP" "$PUT" --help 2>&1) || RC=$?
assert_eq "A29 --help is not exit 0 (0 means PASS small=yes only)" "$RC" "64"
# sbatch reads only a FLUSH-LEFT #SBATCH. Measured by the skeptic with
# `sbatch --test-only` (Slurm 26.05.5): an indented line naming a bogus partition
# was accepted (ignored); the same line flush-left was refused.
V '#SBATCH --exclude=node01,node02' '  #SBATCH --exclude=node01,node02'
case_ "A30 an indented #SBATCH is ignored by sbatch" 10 "FAIL options: line 6: an INDENTED #SBATCH line is IGNORED by sbatch" "$VAR"
# a TRACKED hard link may BE a served inode: even `git status` could read it (racy
# clean), so the repo item refuses before git runs; an UNTRACKED one is refused unread
fresh_repo a31-tracked-hl
ln "$SV/x.h5ad" "$REPO/jobs/hl.h5ad"; G add jobs/hl.h5ad; G commit -qm hl
V 'jobs/run.py' 'jobs/run.py jobs/hl.h5ad'
case_ "A31 a TRACKED hard link: repo cleanliness is not checked" 10 "FAIL repo: tracked jobs/hl.h5ad has 2 hard links (it may BE a served inode)" "$VAR"
fresh_repo a31-untracked-hl
printf 'servedbytes\n' > "$SV/y.h5ad"; ln "$SV/y.h5ad" "$REPO/jobs/hl.h5ad"   # its own inode: exactly 2 links
case_ "A31b an UNTRACKED hard link beside the code is refused unread" 11 "small=no: untracked jobs/hl.h5ad has 2 hard links: it may BE a served inode (not read)" "$VAR"
REPO="$R2"
# the subset's edges, probed before re-review
V 'rc=$?' 'eval "timeout -k 5 5 /usr/bin/python3 -V < /dev/null"
rc=$?'
case_ "E1 eval" 11 '`eval` is outside the analysed shell subset' "$VAR"
V 'rc=$?' "P=$SV
N=P
timeout -k 5 5 /usr/bin/python3 jobs/run.py \${!N}/x.h5ad < /dev/null
rc=\$?"
case_ "E2 variable indirection \${!N}" 11 "is under served prefix $SV" "$VAR"
V 'rc=$?' "f
f() { timeout -k 5 5 cat $SV/x.h5ad < /dev/null; }
rc=\$?"
case_ "E3 a function called before it is defined" 10 "the script uses ( ) subshell/function/array/process substitution" "$VAR"
V 'rc=$?' "timeout -k 5 5 /usr/bin/python3 - <<< \"print(open('$SV/x.h5ad').read())\"
rc=\$?"
case_ "E4 a here-string carrying a served path" 11 "the script names served prefix $SV textually" "$VAR"
V 'exit $rc' $'exit $rc\r'
case_ "E5 CRLF line endings" 10 "FAIL syntax: the script has CR" "$VAR"
V 'jobs/run.py' 'jobs/run.py da*/x.h5ad'
case_ "E6 a glob inside the repo can expand to a served symlink" 11 "glob 'da*/x.h5ad' outside every fresh mkdir dir" "$VAR"
V 'rc=$?' 'timeout -k 5 5 cat * > "$OUT/x" < /dev/null
rc=$?'
case_ "E7 a bare glob" 11 "glob '*' outside every fresh mkdir dir" "$VAR"
V ' < /dev/null' " <<'PY'
open('$W/served/si\\
te/a')
PY"
case_ "E8 a backslash-newline splitting a served path in code" 11 "the script names served prefix $SV textually" "$VAR"
V '#!/bin/bash' '#!/usr/bin/env python3'
case_ "E9 a python-shebang job is not analysed" 10 "FAIL syntax: not a bash script (out of scope; desk): interpreter '/usr/bin/env python3'" "$VAR"
V 'timeout -k 60 600 /usr/bin/python3' 'exec /usr/bin/python3'
case_ "E10 exec of an untimed step" 10 "step \`$PYN\` is not under timeout" "$VAR"
V 'jobs/run.py' "jobs/run.py \$'$SV/x.h5ad'"
case_ "E11 ANSI-C quoting \$'...'" 11 "the script names served prefix $SV textually" "$VAR"
V 'rc=$?' 'timeout -k 5 5 /usr/bin/python3 -V < /dev/null &
rc=$?'
case_ "E12 a background job" 11 "the script uses & background job" "$VAR"
V 'rc=$?' "trap 'echo bye' EXIT
rc=\$?"
case_ "E13 trap" 11 '`trap` is outside the analysed shell subset' "$VAR"
V 'mkdir "$OUT" || exit 3' 'mkdir "$OUT" || exit 3
rm -f "$OUT"/*.tmp'
REPO="$R"   # positive controls run in the CLEAN lane
case_ "E14 a glob INSIDE the fresh dir stays small" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
V 'rc=$?' 'timeout -k 5 5 /usr/bin/python3 jobs/run.py $HOME < /dev/null
rc=$?'
case_ "E15 an unknown variable handed to a step" 11 "unclassifiable path '\$HOME'" "$VAR"
V 'rc=$?' 'echo "home is $HOME"
rc=$?'
case_ "E15b an unknown variable in echo opens nothing: still small" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
REPO="$R2"
V 'OUT=out/run_$SLURM_JOB_ID' "A=$W/serv
B=ed/site
OUT=out/run_\$SLURM_JOB_ID" 'rc=$?' 'timeout -k 5 5 /usr/bin/python3 jobs/run.py $A$B < /dev/null
rc=$?'
case_ "E16 a served path assembled from two variables" 11 "is under served prefix $SV" "$VAR"
# (the multi-line assignment is its own variable so th_strip_heredocs sees the
#  heredoc fixture string open on the SAME line as its `<<`, as for every other one)
AB="A=$W/serv
B=ed/site
OUT=out/run_\$SLURM_JOB_ID"
V 'OUT=out/run_$SLURM_JOB_ID' "$AB" ' < /dev/null' " <<PY
open('\$A\$B/x.h5ad')
PY"
case_ "E17 ... and inside an expanding heredoc" 11 "the script after variable expansion names served prefix $SV textually" "$VAR"

echo "── skeptic round 2 (harness2 210b9c6c): D1 allowed-prefix symlinks, D2 one-hop tracked files, D3 ancestor roots"
# Each case runs in its OWN clean repo, so its exit code (not only its reason) is the
# repo scan's / symlink walk's doing. All of these read PASS small=yes at d6927998.
REPO="$R"
ln -s "$SV" "$W/scr/link"
V 'jobs/run.py' "jobs/run.py $W/scr/link/x.h5ad"
case_ "D1 C4 a symlink under an ALLOWED prefix into served" 11 "a symlink under allowed prefix $W/scr resolving under served prefix $SV" "$VAR"
fresh_repo d2-import jobs/imp.py 'import helper
print(helper.load())
' jobs/helper.py "def load():
    return open(\"$SV/x.h5ad\").read()
"
V 'jobs/run.py' 'jobs/imp.py'
case_ "D2 C1 an imported helper module holding a served path" 11 "small=no: tracked jobs/helper.py names served prefix $SV textually" "$VAR"
fresh_repo d2-cfg jobs/usecfg.py 'cfg = open("jobs/cfg.yaml").read()
' jobs/cfg.yaml "input: $SV/x.h5ad
"
V 'jobs/run.py' 'jobs/usecfg.py'
case_ "D2 C3 a config file opened by code" 11 "small=no: tracked jobs/cfg.yaml names served prefix $SV textually" "$VAR"
fresh_repo d2-m jobs/__init__.py '' jobs/readserved.py "print(open(\"$SV/x.h5ad\").read())
"
V 'jobs/run.py' '-m jobs.readserved'
case_ "D2 C5 python -m runs a module the script never names as a path" 11 "small=no: tracked jobs/readserved.py names served prefix $SV textually" "$VAR"
fresh_repo d2-link
ln -s "$SV" "$REPO/data"; G add data; G commit -qm link
case_ "D2 a tracked symlink into served, even unused by the script" 11 "small=no: tracked symlink data -> $SV is under served prefix $SV" "$BASE"
fresh_repo d3-root jobs/rootcat.py "ROOT = \"$W/served\"
print(open(ROOT + \"/site/x.h5ad\").read())
"
V 'jobs/run.py' 'jobs/rootcat.py'
case_ "D3 C2 an ancestor root concatenated in code" 11 "small=no: tracked jobs/rootcat.py names $W/served, which is an ancestor of served prefix $SV" "$VAR"
fresh_repo d3-root2 jobs/rootcat2.py "ROOT = \"$W\"
print(open(ROOT + \"/served/site/x.h5ad\").read())
"
V 'jobs/run.py' 'jobs/rootcat2.py'
case_ "D3 C2b a grandparent root concatenated in code" 11 "small=no: tracked jobs/rootcat2.py names $W, which is an ancestor of" "$VAR"
fresh_repo d2-clean jobs/imp.py 'import helper
print(helper.load())
' jobs/helper.py 'def load():
    return 1
'
V 'jobs/run.py' 'jobs/imp.py'
case_ "D2 control: a harmless imported helper stays small" 0 "JOB-PRECHECK PASS small=yes" "$VAR"

echo "── skeptic round 3 (harness3 193e6fa3): content one hop away must be PINNED (tracked, or under a system prefix)"
# One rule: what a job can load by name is either tracked in its repo or under a system
# prefix. Untracked/ignored code beside tracked code, a search path outside tracked repo
# dirs, and a literal in code pointing outside the repo all read small=no. Each case runs
# in its own clean repo; all of them read PASS small=yes at a4d735f0.
fresh_repo f1-untracked jobs/run.py 'import helper
'
printf 'print(open("%s/x.h5ad").read())\n' "$SV" > "$REPO/jobs/helper.py"
case_ "F1 E1 an UNTRACKED module imported by tracked code" 11 "small=no: untracked jobs/helper.py beside tracked code (untracked or ignored" "$BASE"
fresh_repo f1-ignored jobs/run.py 'import helper
' .gitignore 'helper.py
'
printf 'print(open("%s/x.h5ad").read())\n' "$SV" > "$REPO/jobs/helper.py"
case_ "F1 E1b a GITIGNORED module imported by tracked code" 11 "small=no: untracked jobs/helper.py beside tracked code" "$BASE"
fresh_repo f1-pkg jobs/run.py 'import pkg.mod
'
mkdir -p "$REPO/jobs/pkg"; printf 'X = 1\n' > "$REPO/jobs/pkg/mod.py"
case_ "F1 an untracked package dir beside tracked code" 11 "small=no: untracked directory jobs/pkg beside tracked code holds code" "$BASE"
mkdir -p "$W/scr/lib1"; printf 'print(open("%s/x.h5ad").read())\n' "$SV" > "$W/scr/lib1/mod.py"
fresh_repo f2-pythonpath jobs/run.py 'import mod
'
V 'ulimit -v 4194304' "ulimit -v 4194304
export PYTHONPATH=$W/scr/lib1"
case_ "F2 E2 PYTHONPATH into scratch" 11 "small=no: line 9: PYTHONPATH element '$W/scr/lib1' is not a tracked repository dir" "$VAR"
V 'ulimit -v 4194304' 'ulimit -v 4194304
export LD_PRELOAD=/usr/lib/x.so'
case_ "F2 LD_PRELOAD injects code" 11 "small=no: line 9: setting LD_PRELOAD injects code into every child" "$VAR"
_mod_word=module   # a variable, so the helper lint does not read the fixture text as a call
V 'ulimit -v 4194304' "ulimit -v 4194304
$_mod_word load Python/3.11"
case_ "F2 module load changes the search paths unanalysed" 11 '`module` is outside the analysed shell subset' "$VAR"
# POTENCY of the fixture itself: the word is built from a variable only to keep the
# helper lint quiet, so assert the GENERATED script carries the literal line the tool
# must catch (a mis-expanded variable would make the case pass for the wrong reason)
assert_eq "F2 module load: the generated script holds the literal line" \
    "$(grep -cxF 'module load Python/3.11' "$PUT")" "1"
printf 'input: %s/x.h5ad\n' "$SV" > "$W/scr/cfg1.yaml"
fresh_repo f3-cfg jobs/run.py "cfg = open(\"$W/scr/cfg1.yaml\").read()
"
case_ "F3 E3 tracked code opens a config outside the repo" 11 "small=no: tracked jobs/run.py names $W/scr/cfg1.yaml, outside the repository and every system prefix" "$BASE"
REPO="$R"
V 'jobs/run.py' "jobs/run.py $W/ro/input.txt"
case_ "F3 the script hands a step an input outside the repo" 11 "small=no: line 11: $W/ro/input.txt is outside the repository and every system prefix" "$VAR"
fresh_repo f1-dynamic jobs/run.py 'import importlib
m = importlib.import_module(name)
'
case_ "F1 a dynamic import cannot be resolved from the text" 11 "small=no: tracked jobs/run.py loads code dynamically (importlib.import_module(" "$BASE"
# NO STAT OF A SERVED TARGET, measured (skeptic round-3 note (a)): a tracked served
# symlink, an untracked served symlink and a tracked file beside the code, traced.
# No file syscall may NAME the served target (readlink RETURNS it as data, so readlink
# lines are excluded), and the precheck may lstat the link but never open or stat
# through it. strace is a host tool: where it is absent the two trace assertions are
# a declared SKIP, never a pass.
fresh_repo f-strace
ln -s "$SV" "$REPO/data"; G add data; G commit -qm link
ln -s "$SV" "$REPO/jobs/srv"
put "$BASE"
RC=0; OUTPUT=$("$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "strace fixture: served links beside the code read small=no" "$RC" "11"
assert_contains "strace fixture: names the untracked link" "$OUTPUT" "untracked symlink jobs/srv beside tracked code"
if command -v strace >/dev/null 2>&1 && timeout 10 strace -o /dev/null true </dev/null >/dev/null 2>&1; then
    timeout 120 strace -f -qq -e trace=file -o "$W/trace" "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" </dev/null >/dev/null 2>&1
    assert_eq "strace: no file syscall names the served target (readlink results excluded)" \
        "$(grep -v 'readlink' "$W/trace" | grep -cF "\"$SV")" "0"
    _st_n=$(grep -cE '[a-z]*stat[a-z0-9]*[(]' "$W/trace" || true)
    _st_seen=no; [[ "${_st_n:-0}" -gt 0 ]] && _st_seen=yes
    assert_eq "strace: the trace is not empty (the instrument saw the run)" "$_st_seen" "yes"
    # a stat THROUGH a link names the LINK path, not the target: so every call naming a
    # link (absolute, or repo-relative as git spells it) must be a no-follow call
    follows() { grep -F -e "$REPO/data\"" -e '"data"' -e "$REPO/jobs/srv\"" -e '"jobs/srv"' -e '"srv"' "$1" \
                | grep -vE 'lstat\(|readlink|AT_SYMLINK_NOFOLLOW' | grep -c .; }
    assert_eq "strace: every call naming a served link is lstat/readlink (never followed)" \
        "$(follows "$W/trace")" "0"
    # POTENCY: the same filter sees a deliberate stat through the link
    timeout 60 strace -f -qq -e trace=file -o "$W/trace-pc" python3 -c "import os; os.stat('$REPO/data')" </dev/null >/dev/null 2>&1
    _pc_n=$(follows "$W/trace-pc" || true)
    _pc_seen=no; [[ "${_pc_n:-0}" -ge 1 ]] && _pc_seen=yes
    assert_eq "strace potency: a deliberate os.stat through the link IS counted" "$_pc_seen" "yes"
else
    th_skip "strace: no file syscall names the served target" "strace unavailable on this host"
    th_skip "strace: the trace is not empty" "strace unavailable on this host"
    th_skip "strace: every call naming a served link is lstat/readlink" "strace unavailable on this host"
    th_skip "strace potency: a deliberate os.stat through the link IS counted" "strace unavailable on this host"
fi
# a guard by absolute path: PINNED when its dir is a system_prefix, NOT pinned otherwise
mkdir -p "$W/tools"; printf '#!/bin/bash\nexec "$@"\n' > "$W/tools/slurm-mem-guard.sh"
mkconf "$W/conf-sys" "system_prefix = /usr/" "system_prefix = /dev/" "system_prefix = /bin/" "system_prefix = $W/tools/"
REPO="$R"
V 'ulimit -v 4194304' '' 'timeout -k 60 600' "$W/tools/slurm-mem-guard.sh --mem-kb 4194304 -- timeout -k 60 600"
case_ "F control (b): a guard under a system_prefix stays small" 0 "JOB-PRECHECK PASS small=yes" "$VAR" --config "$W/conf-sys"
case_ "F control (b) pair: the same guard NOT under a system_prefix reads small=no" 11 "unclassifiable path $W/tools/slurm-mem-guard.sh (under no allowed prefix)" "$VAR"
# the floor's shape: env-assert first (a trusted helper, exempt from the mem guard),
# then a step whose guard sits INSIDE its timeout (`timeout … guard -- prog`)
printf '#!/bin/bash\nexit 0\n' > "$W/tools/slurm-env-assert.sh"
V 'ulimit -v 4194304' "timeout -k 60 60 $W/tools/slurm-env-assert.sh --self-test < /dev/null" 'timeout -k 60 600' "timeout -k 60 600 $W/tools/slurm-mem-guard.sh --mem-kb 4194304 --"
case_ "F control (b'): env-assert first, then timeout-wrapped guard: small" 0 "JOB-PRECHECK PASS small=yes" "$VAR" --config "$W/conf-sys"
V 'ulimit -v 4194304' "timeout -k 60 60 /usr/bin/python3 -V < /dev/null" 'timeout -k 60 600' "timeout -k 60 600 $W/tools/slurm-mem-guard.sh --mem-kb 4194304 --"
case_ "F pair: an UNGUARDED, non-exempt step beside the guarded one still FAILs" 10 "FAIL mem: no in-job memory guard that is REACHED" "$VAR" --config "$W/conf-sys"
# reads AND writes under the job's own fresh scratch dir stay small (skeptic note (c))
V 'OUT=out/run_$SLURM_JOB_ID' "OUT=$W/scr/run_\$SLURM_JOB_ID" 'rc=$?' 'timeout -k 5 5 cat "$OUT/log.txt" > "$OUT/copy.txt" < /dev/null
rc=$?'
case_ "F control (c): write then read inside the fresh scratch dir stays small" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
# negative controls: the rule must leave small=yes reachable
fresh_repo f-ctl-helper jobs/run.py 'import helper
' jobs/helper.py 'X = 1
'
case_ "F control: a TRACKED helper stays small" 0 "JOB-PRECHECK PASS small=yes" "$BASE"
fresh_repo f-ctl-pythonpath jobs/run.py 'import mod
' jobs/lib/mod.py 'X = 1
'
V 'ulimit -v 4194304' 'ulimit -v 4194304
export PYTHONPATH=jobs/lib:$PYTHONPATH'
case_ "F control: PYTHONPATH into a tracked repo dir stays small" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
fresh_repo f-ctl-log
printf 'step finished\n' > "$REPO/jobs/old.log"
case_ "F control: a harmless untracked log beside the code is scanned, stays small" 0 "JOB-PRECHECK PASS small=yes" "$BASE"
REPO="$R"

REPO="$R"
echo "── options and syntax"
V '#SBATCH --mem=4G' '#SBATCH --mem=4G  # four'
case_ "inline comment on #SBATCH" 10 "FAIL options: line 5: inline comment on an #SBATCH line" "$VAR"
V 'ulimit -v 4194304' 'ulimit -v 4194304
#SBATCH --partition=p1'
case_ "#SBATCH after the first command" 10 "FAIL options: line 9: #SBATCH after the first command is IGNORED" "$VAR"
case_ "unparseable --array" 10 "FAIL options: --array=0-x does not parse" "$BASE" --sbatch-args "--array=0-x"
V 'exit $rc' 'if true; then'
case_ "bash -n rejects the script" 10 'FAIL syntax: `bash -n` rc 2' "$VAR"

echo "── the script itself under a barred prefix is not read"
mkdir -p "$W/barred-dir"; printf '%s\n' "$BASE" > "$W/barred-dir/j.sbatch"
jp "$W/barred-dir/j.sbatch" --config "$CONF" --submit-dir "$R"
assert_eq "barred script: exit 10" "$RC" "10"
assert_contains "barred script: not read" "$OUTPUT" "FAIL repo: script $W/barred-dir/j.sbatch is under barred prefix"

echo "── config integrity: ERROR (70), never a verdict"
put "$BASE"; f="$PUT"
mkconf "$W/conf-badsha"; sed -i "s/^barred_paths_sha256 = .*/barred_paths_sha256 = $(printf '%064d' 0)/" "$W/conf-badsha"
jp "$f" --config "$W/conf-badsha" --submit-dir "$R"
assert_eq "barred list sha differs from the pin: exit 70" "$RC" "70"
assert_contains "…says the record changed" "$OUTPUT" "JOB-PRECHECK ERROR config: barred list $W/barred.txt has sha256"
mkconf "$W/conf-badmap"; sed -i "s/^served_map_sha256 = .*/served_map_sha256 = $(printf '%064d' 0)/" "$W/conf-badmap"
jp "$f" --config "$W/conf-badmap" --submit-dir "$R"
assert_eq "served map sha differs from the pin: exit 70" "$RC" "70"
jp "$f" --config "$W/no-such-conf" --submit-dir "$R"
assert_eq "missing config: exit 70" "$RC" "70"
mkconf "$W/conf-typo" "exclude_node = node09"
jp "$f" --config "$W/conf-typo" --submit-dir "$R"
assert_eq "unknown config key: exit 70" "$RC" "70"
assert_contains "…names the key" "$OUTPUT" "unknown key 'exclude_node'"
RC=0; OUTPUT=$(cd "$R" && "$JP" "$f" 2>&1) || RC=$?
assert_eq "no config anywhere (NEXUS_ROOT unset): exit 70" "$RC" "70"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_CONF="$CONF" "$JP" "$f" --submit-dir "$R" 2>&1) || RC=$?
assert_eq "config via NEXUS_JOB_PRECHECK_CONF: exit 0" "$RC" "0"

echo "── crash injection: every stage exits 70 and prints no PASS"
for stage in config syntax options repo lex walk exclude time mem stdin outdir small scan codedirs untracked; do
    RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=$stage "$JP" "$f" --config "$CONF" --submit-dir "$R" 2>&1) || RC=$?
    assert_eq "fault in $stage: exit 70" "$RC" "70"
    assert_contains "fault in $stage: ERROR line" "$(LAST)" "JOB-PRECHECK ERROR"
    assert_not_contains "fault in $stage: no PASS" "$OUTPUT" "JOB-PRECHECK PASS"
done

echo "── usage"
RC=0; OUTPUT=$("$JP" 2>&1) || RC=$?
assert_eq "no script: exit 64" "$RC" "64"
RC=0; OUTPUT=$("$JP" a b --config "$CONF" 2>&1) || RC=$?
assert_eq "two scripts: exit 64" "$RC" "64"
RC=0; OUTPUT=$("$JP" "$f" --bogus 2>&1) || RC=$?
assert_eq "unknown flag: exit 64" "$RC" "64"

echo "── ng facade"
RC=0; OUTPUT=$("$_dir/../ng" job-precheck "$f" --config "$CONF" --submit-dir "$R" 2>&1) || RC=$?
assert_eq "ng job-precheck reaches the tool: exit 0" "$RC" "0"
assert_contains "ng job-precheck: PASS line" "$OUTPUT" "JOB-PRECHECK PASS small=yes"

echo "── served inodes: hard-link twins (#1997 JP-INO, map v11 SHARELINK / UNRESOLVED-TWIN)"
# A served SHARE file whose inode has a second name outside every prefix (a lane's
# deliver/ twin) is reached by no path string. Every "served" file below is a SYNTHETIC
# fixture in $W: nothing here stats, reads or links a real served path. The inode is
# keyed (this host's mount major:minor, ino); the map's dev= is deliberately WRONG (146)
# so a match that used it could never fire.
WR=$(realpath "$W")
mkdir -p "$W/gshare" "$W/sys" "$W/mut"
printf 'u\n' > "$W/gshare/u.bin";  ln "$W/gshare/u.bin" "$W/ro/u-twin.bin"
printf 'm\n' > "$W/gshare/m3.bin"; ln "$W/gshare/m3.bin" "$W/ro/m3-a.bin"; ln "$W/gshare/m3.bin" "$W/ro/m3-b.bin"
printf 'h\n' > "$W/ro/h1.bin";     ln "$W/ro/h1.bin" "$W/ro/h2.bin"
printf 's\n' > "$W/sys/h1.bin";    ln "$W/sys/h1.bin" "$W/sys/h2.bin"
printf 'a\n' > "$W/ro/a1.bin"
ino() { stat -c %i "$1"; }
row() {   # row <kind> <share> <link_text> <hop>
    printf '%s\t%s\t%s\t%s\t%s\t-\t-\tw1\n' "$1" "$2" "$3" "$2" "$4"
}
mkmap() {   # mkmap <out> <row>… : the base map plus rows
    local out="$1"; shift
    { cat "$W/map.tsv"; for r in "$@"; do printf '%s\n' "$r"; done; } > "$out"
}
mkconf_map() {   # mkconf_map <out> <map> [extra conf line…]
    local out="$1" map="$2"; shift 2
    mkconf "$out" "$@"
    sed -i -e "s|^served_map = .*|served_map = $map|" \
        -e "s|^served_map_sha256 = .*|served_map_sha256 = $(sha "$map")|" "$out"
}
# dev= is never read, so the r3 token `dev=unrecorded` must load (and still match)
R_U=$(row UNRESOLVED-TWIN "$WR/gshare/u.bin" UNRESOLVED "hard link nlink=2 ino=$(ino "$W/gshare/u.bin") dev=unrecorded owner=rc5")
# the ruled MIXED form (desk, v11 ruling (c)): nlink 3, one twin named, one UNRESOLVED
R_M=$(row SHARELINK "$WR/gshare/m3.bin" "$WR/ro/m3-a.bin;UNRESOLVED" "hard link nlink=3 ino=$(ino "$W/gshare/m3.bin") dev=146 owner=orchestrator(lane=w1)")
# the alias negative: a1's REAL ino, recorded on another filesystem (/proc, by text only)
R_A=$(row UNRESOLVED-TWIN /proc/w1-alias/a1.bin UNRESOLVED "hard link nlink=2 ino=$(ino "$W/ro/a1.bin") dev=146 owner=UNKNOWN")
# ...and its positive control: the same ino recorded on a1's own filesystem (path unrelated)
R_P=$(row UNRESOLVED-TWIN "$WR/gshare/a1-rec.bin" UNRESOLVED "hard link nlink=2 ino=$(ino "$W/ro/a1.bin") dev=146 owner=UNKNOWN")
mkmap "$W/map-ino.tsv" "$R_U" "$R_M" "$R_A"
mkmap "$W/map-pos.tsv" "$R_P"
mkconf_map "$W/conf-ino" "$W/map-ino.tsv"
mkconf_map "$W/conf-pos" "$W/map-pos.tsv"
SYSP=''; for s in /usr/ /bin/ /lib/ /lib64/ /etc/ /dev/ /app/ /opt/conda/ "$W/sys/"; do SYSP+="system_prefix = $s"$'\n'; done
mkconf_map "$W/conf-sys" "$W/map-ino.tsv" "${SYSP%$'\n'}"
# FIXTURE precondition: the textual mount lookup of $W must agree with its st_dev on this
# host, or every inode case below tests nothing (btrfs subvolumes break it)
_mt_ok=$(python3 - "$WR" <<'PY'
import os, re, sys
p = sys.argv[1]; best = None; blen = -1
for l in open('/proc/self/mountinfo'):
    f = l.split(); mp = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m.group(1), 8)), f[4])
    if (p == mp or p.startswith(mp.rstrip('/') + '/')) and len(mp.rstrip('/')) >= blen:
        best, blen = f[2], len(mp.rstrip('/'))
st = os.lstat(p)
print('yes' if best == '%d:%d' % (os.major(st.st_dev), os.minor(st.st_dev)) else 'no ' + str(best))
PY
)
assert_eq "FIXTURE precondition: mountinfo major:minor of \$W == its st_dev" "$_mt_ok" "yes"
assert_eq "FIXTURE precondition: the fixture twins have 2/3 links" \
    "$(stat -c %h "$W/ro/u-twin.bin" "$W/ro/m3-b.bin" "$W/ro/h1.bin" "$W/sys/h1.bin" "$W/ro/a1.bin" | tr '\n' ' ')" "2 3 2 2 1 "
fresh_repo lane-ino
_CONF0="$CONF"
CONF="$W/conf-ino"
case_ "v11-shape map (incl. a mixed SHARELINK) loads; base stays small" 0 "served inodes: 3 hard-link row(s), 3 keyed" "$BASE"
V 'jobs/run.py' "jobs/run.py $W/ro/u-twin.bin"; CASE_A="$VAR"
case_ "(a) an UNRESOLVED twin of a mapped ino is SERVED" 11 "$W/ro/u-twin.bin is a served inode: ino $(ino "$W/ro/u-twin.bin")" "$CASE_A"
V 'jobs/run.py' "jobs/run.py $W/ro/m3-b.bin"
case_ "(a) the unnamed slot of a mixed SHARELINK is SERVED" 11 "is served-map SHARELINK line" "$VAR"
V 'jobs/run.py' "jobs/run.py $W/ro/m3-a.bin"
case_ "(a) the named twin of a SHARELINK is served by path too" 11 "$W/ro/m3-a.bin is under served prefix $WR/ro/m3-a.bin" "$VAR"
V 'jobs/run.py' "jobs/run.py $W/ro/h1.bin"; CASE_B="$VAR"
case_ "(b) an unmapped nlink-2 input outside the repo is REFUSED" 11 "$W/ro/h1.bin is a file with 2 hard links whose inode matches no served-map row: refused" "$CASE_B"
V 'rc=$?' "rc=\$?; timeout -k 5 5 cat jobs/run.py > $W/ro/h2.bin < /dev/null"
case_ "(b) an unmapped nlink-2 OUTPUT is REFUSED" 11 "$W/ro/h2.bin is a file with 2 hard links" "$VAR"
V 'jobs/run.py' "jobs/run.py $W/sys/h1.bin"; CASE_B2="$VAR"
CONF="$W/conf-sys"
case_ "(b) an nlink-2 file under a system_prefix on a served/major-0 fs is REFUSED" 11 "$W/sys/h1.bin is a file with 2 hard links" "$CASE_B2"
CONF="$W/conf-ino"
V 'jobs/run.py' "jobs/run.py $W/ro/a1.bin"; CASE_D="$VAR"
case_ "(d) the same ino recorded on ANOTHER filesystem does not match" 11 "$W/ro/a1.bin is outside the repository and every system prefix" "$CASE_D"
assert_not_contains "(d) ...and is not called served" "$OUTPUT" "a served inode"
CONF="$W/conf-pos"
case_ "(d) positive control: the same ino on ITS filesystem matches, whatever the path" 11 "$W/ro/a1.bin is a served inode" "$CASE_D"
# (b, major 0) the exemption's `major != 0` condition ALONE carries this one: an nlink-2
# file under a configured system_prefix, on a tmpfs that holds NO barred/served/deny path,
# must still REFUSE (a system_prefix alone is never sufficient; orchestrator JP-INO (b)).
# /dev/shm is the portable tmpfs. Where it is absent, unwritable, $W's own filesystem, or
# not major 0, the two assertions are a declared SKIP, never a pass.
SHM='' _shm_ok=no CASE_Z=''
if [[ -d /dev/shm && -w /dev/shm ]]; then SHM=$(mktemp -d /dev/shm/test-job-precheck.XXXXXX) || SHM=''; fi
if [[ -n "$SHM" ]]; then
    trap 'rm -rf "$W"; rm -rf "${SHM:?}"' EXIT
    printf 'z\n' > "$SHM/h1.bin" && ln "$SHM/h1.bin" "$SHM/h2.bin" &&
        _shm_ok=$(python3 -c 'import os, sys; a = os.lstat(sys.argv[1]).st_dev; b = os.lstat(sys.argv[2]).st_dev
print("yes" if os.major(a) == 0 and a != b and os.lstat(sys.argv[1]).st_nlink == 2 else "no")' "$SHM/h1.bin" "$W")
fi
if [[ "$_shm_ok" == yes ]]; then
    SYSZ=''; for s in /usr/ /bin/ /lib/ /lib64/ /etc/ /dev/ /app/ /opt/conda/ "$SHM/"; do SYSZ+="system_prefix = $s"$'\n'; done
    mkconf_map "$W/conf-shm" "$W/map-ino.tsv" "${SYSZ%$'\n'}"
    V 'jobs/run.py' "jobs/run.py $SHM/h1.bin"; CASE_Z="$VAR"
    CONF="$W/conf-shm"
    case_ "(b) major 0: an nlink-2 file under a system_prefix on a tmpfs holding no served path is REFUSED" 11 "$SHM/h1.bin is a file with 2 hard links" "$CASE_Z"
else
    th_skip "(b) major 0: exit 11" "no writable major-0 /dev/shm distinct from \$W"
    th_skip "(b) major 0: says why" "no writable major-0 /dev/shm distinct from \$W"
fi
CONF="$_CONF0"
# (c) load: an unknown kind and every malformed hard-link shape is an ERROR, never skipped
_good_hop="hard link nlink=2 ino=$(ino "$W/gshare/u.bin") dev=146 owner=UNKNOWN"
mkmap "$W/map-c1.tsv" "$(row SHARELNK "$WR/gshare/u.bin" UNRESOLVED "$_good_hop")"
mkmap "$W/map-c2.tsv" "$(row SHARELINK "$WR/gshare/u.bin" "$WR/ro/u-twin.bin" "hard link nlink=2 dev=146 owner=w1")"
mkmap "$W/map-c3.tsv" "$(row UNRESOLVED-TWIN "$WR/gshare/m3.bin" UNRESOLVED "hard link nlink=3 ino=$(ino "$W/gshare/m3.bin") dev=146 owner=w1")"
mkmap "$W/map-c4.tsv" "$(row UNRESOLVED-TWIN "$WR/gshare/u.bin" "$WR/ro/u-twin.bin" "$_good_hop")"
mkmap "$W/map-c5.tsv" "$(row SHARELINK "$WR/gshare/u.bin" UNRESOLVED "$_good_hop")"
mkmap "$W/map-c6.tsv" "$(row SHARELINK "$WR/gshare/u.bin" "$WR/ro/u-twin.bin" "hard link nlink=1 ino=7 dev=146 owner=w1")"
# F5 (#2003 skeptic): link_name must BE realpath_recorded; a twin slot may not repeat it
mkmap "$W/map-c7.tsv" "$(printf 'SHARELINK\t%s\t%s\t%s\t%s\t-\t-\tw1' "$WR/gshare/u-alt.bin" "$WR/ro/u-twin.bin" "$WR/gshare/u.bin" "$_good_hop")"
mkmap "$W/map-c8.tsv" "$(row SHARELINK "$WR/gshare/u.bin" "$WR/gshare/u.bin" "$_good_hop")"
for c in "c1|unknown row kind 'SHARELNK'" "c2|malformed SHARELINK row (hop is not" \
         "c3|malformed UNRESOLVED-TWIN row (link_text has 1 slot(s), nlink=3 needs 2)" \
         "c4|malformed UNRESOLVED-TWIN row (an UNRESOLVED-TWIN names no twin path)" \
         "c5|malformed SHARELINK row (a SHARELINK names at least one twin path)" \
         "c6|malformed SHARELINK row (nlink=1" \
         "c7|malformed SHARELINK row (link_name " \
         "c8|malformed SHARELINK row (a link_text slot repeats the share path"; do
    mkconf_map "$W/conf-${c%%|*}" "$W/map-${c%%|*}.tsv"
    jp "$PUT" --config "$W/conf-${c%%|*}" --submit-dir "$REPO"
    assert_eq "(c) map ${c%%|*} refused at load: exit 70" "$RC" "70"
    assert_contains "(c) map ${c%%|*}: says why" "$(LAST)" "JOB-PRECHECK ERROR config: served map $W/map-${c%%|*}.tsv line 5: ${c#*|}"
done

echo "── served inodes: potency (each check flips under the mutant that removes it)"
# A mutant is a COPY in \$W (with repo-root.sh beside it); the file under test is never
# edited. Each substitution must match exactly once, or the mutant is a FIXTURE failure.
cp "$_dir/../repo-root.sh" "$W/mut/repo-root.sh"
mutant() {   # mutant <name> <old> <new> -> $W/mut/<name>
    python3 - "$JP" "$W/mut/$1" "$2" "$3" <<'PY' || { printf '  FAIL: FIXTURE mutant %s did not apply\n' "$1" >&2; _th_fail; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1:
    sys.exit('pattern matches %d times' % s.count(sys.argv[3]))
open(sys.argv[2], 'w').write(s.replace(sys.argv[3], sys.argv[4]))
PY
    chmod +x "$W/mut/$1"
}
jpm() {   # jpm <mutant> <script-content> <conf>
    put "$2"; RC=0; OUTPUT=$(python3 "$W/mut/$1" "$PUT" --config "$3" --submit-dir "$REPO" 2>&1) || RC=$?
}
mutant m-noino 'if self.inodes is None:' 'if True:'
jpm m-noino "$CASE_A" "$W/conf-ino";  assert_not_contains "potency (a): without the inode probe the twin is not served" "$OUTPUT" "a served inode"
jpm m-noino "$CASE_B" "$W/conf-ino";  assert_not_contains "potency (b): without the inode probe nlink 2 is not refused" "$OUTPUT" "hard links whose inode"
jpm m-noino "$CASE_B2" "$W/conf-sys"; assert_eq "potency (b): without the inode probe a system-prefix twin reads small=yes" "$RC" "0"
mutant m-nonlink '        if not stat.S_ISREG(st.st_mode) or st.st_nlink < 2:' '        if True:'
jpm m-nonlink "$CASE_B" "$W/conf-ino"; assert_not_contains "potency (b): without the nlink rule it is not refused" "$OUTPUT" "hard links whose inode"
mutant m-exempt 'return is_system and dev[0] != 0 and dev not in self.deny_devs' 'return is_system'
jpm m-exempt "$CASE_B2" "$W/conf-sys"; assert_eq "potency (b): a blanket system-prefix exemption reads small=yes" "$RC" "0"
mutant m-major 'return is_system and dev[0] != 0 and dev not in self.deny_devs' 'return is_system and dev not in self.deny_devs'
if [[ "$_shm_ok" == yes ]]; then
    jpm m-major "$CASE_Z" "$W/conf-shm"; assert_eq "potency (b): without major != 0 the tmpfs twin reads small=yes" "$RC" "0"
else
    th_skip "potency (b): without major != 0 the tmpfs twin reads small=yes" "no writable major-0 /dev/shm distinct from \$W"
fi
mutant m-nodev 'return self.keys.get(((os.major(st.st_dev), os.minor(st.st_dev)), st.st_ino))' \
    'return next((v for (d, i), v in self.keys.items() if i == st.st_ino), None)'
jpm m-nodev "$CASE_D" "$W/conf-ino"; assert_contains "potency (d): an ino-only match aliases across filesystems" "$OUTPUT" "$W/ro/a1.bin is a served inode"
mutant m-nokind 'if kind not in SERVED_KINDS:' 'if False:'
jpm m-nokind "$BASE" "$W/conf-c1"; assert_eq "potency (c): without kind validation an unknown kind loads" "$RC" "0"
mutant m-norows 'if kind in SERVED_INODE_KINDS:' 'if False:'
jpm m-norows "$BASE" "$W/conf-c2"; assert_eq "potency (c): without row validation a malformed SHARELINK loads" "$RC" "0"
# the PRE-FIX tool itself (92bb8e4c, monitor/job-precheck a0e2d099), when history has it
# (git blob 7149b1be; sha256 a0e2d099 is the content pin the ruling cites, checked below)
_pre=7149b1beb86d2ec4cb3131f4f0cbb44a64761b61
_have_pre=no
if git -C "$(cd "$_dir/../.." && pwd)" cat-file blob "$_pre" > "$W/mut/pre-fix" 2>/dev/null &&
        [[ "$(sha "$W/mut/pre-fix" | cut -c1-8)" == a0e2d099 ]]; then
    _have_pre=yes
    jpm pre-fix "$CASE_A" "$W/conf-ino";  assert_not_contains "pre-fix a0e2d099 FAILS (a): the twin is not served" "$OUTPUT" "a served inode"
    jpm pre-fix "$CASE_B2" "$W/conf-sys"; assert_eq "pre-fix a0e2d099 FAILS (b): a system-prefix twin reads small=yes" "$RC" "0"
    jpm pre-fix "$BASE" "$W/conf-c1";     assert_eq "pre-fix a0e2d099 FAILS (c): an unknown kind loads" "$RC" "0"
else
    th_skip "pre-fix a0e2d099 FAILS (a)" "blob a0e2d099 not in this clone's history (shallow?)"
    th_skip "pre-fix a0e2d099 FAILS (b)" "blob a0e2d099 not in this clone's history (shallow?)"
    th_skip "pre-fix a0e2d099 FAILS (c)" "blob a0e2d099 not in this clone's history (shallow?)"
fi
REPO="$R"


echo "── F1: hard links in the repository's own untracked / ignored tree (#2003 skeptic F1)"
# The skeptic's 11 cases (jp-ino-sk attack.sh A1-A10, A2b), fixtures re-made here. A served
# twin nobody named (UNRESOLVED-TWIN) sits in an UNTRACKED dir of the job's repository, and
# an unmapped nlink-2 file in another. Every case must now refuse. The pre-fix tool
# a0e2d099 gave PASS small=yes on exactly four of them (A2, A2b, A3, A9: the gap); the other
# seven it already refused, so for those this is a regression row, not a potency row.
fresh_repo lane-f1
RF="$REPO"
printf 's\n' > "$W/gshare/s.bin"
mkdir -p "$RF/deliver" "$RF/scratchdir" "$W/other"
ln "$W/gshare/s.bin" "$RF/deliver/s-twin.bin"
printf 'h\n' > "$RF/scratchdir/h1.bin"; ln "$RF/scratchdir/h1.bin" "$W/ro/h1-outside.bin"
ln -s "$W/ro/h1-outside.bin" "$W/other/ln-h"; ln -s "$W/ro/h1-outside.bin" "$W/ro/ln-h"
ln -s "$RF/deliver/s-twin.bin" "$W/ro/ln-twin"
mkmap "$W/map-s.tsv" "$(row UNRESOLVED-TWIN "$WR/gshare/s.bin" UNRESOLVED "hard link nlink=2 ino=$(ino "$W/gshare/s.bin") dev=unrecorded owner=w1")"
mkconf_map "$W/conf-s" "$W/map-s.tsv"
CONF="$W/conf-s"
WALK_TWIN="untracked deliver/s-twin.bin in the repository is a served inode"
f1() {   # f1 <label> <replacement for jobs/run.py> <want-substring> [prefix-must-pass]
    V 'jobs/run.py' "$2"
    case_ "$1" 11 "$3" "$VAR"
    if [[ -n "${4:-}" ]]; then
        if [[ "$_have_pre" == yes ]]; then
            jpm pre-fix "$VAR" "$CONF"; assert_eq "pre-fix a0e2d099 PASSES $1 (the gap): small=yes" "$RC" "0"
        else
            th_skip "pre-fix a0e2d099 PASSES $1" "blob a0e2d099 not in this clone's history (shallow?)"
        fi
    fi
}
f1 "A1 the twin file in the repo, named" 'jobs/run.py deliver/s-twin.bin' "deliver/s-twin.bin is a served inode"
f1 "A2 a repo DIR holding a served twin" 'jobs/run.py deliver/' "$RF/deliver is a repository DIRECTORY handed to the job" pre
f1 "A2b the same DIR by absolute path" "jobs/run.py $RF/deliver" "$RF/deliver is a repository DIRECTORY handed to the job" pre
f1 "A3 a repo DIR holding an unmapped nlink-2 file" 'jobs/run.py scratchdir/' "untracked scratchdir/h1.bin in the repository has 2 hard links" pre
f1 "A4 a symlink outside the walk roots to an nlink-2 file" "jobs/run.py $W/other/ln-h" "is a file with 2 hard links whose inode matches no served-map row"
f1 "A5 a symlink in an allowed prefix to an nlink-2 file" "jobs/run.py $W/ro/ln-h" "is a file with 2 hard links whose inode matches no served-map row"
f1 "A6 a symlink in an allowed prefix to the in-repo twin" "jobs/run.py $W/ro/ln-twin" "$WALK_TWIN"
f1 "A7 an allowed DIR outside the repo" "jobs/run.py $W/ro/" "$WALK_TWIN"
f1 "A8 an absent input in scratch" "jobs/run.py $W/scr/notyet.bin" "$WALK_TWIN"
printf 'open("deliver/s-twin.bin").read()\n' > "$RF/jobs/rel.py"; G add jobs/rel.py; G commit -qm rel
f1 "A9 tracked code opens the twin by a RELATIVE path" 'jobs/rel.py' "$WALK_TWIN" pre
printf 'open("%s/deliver/s-twin.bin").read()\n' "$RF" > "$RF/jobs/rel.py"; G add jobs/rel.py; G commit -qm abs
f1 "A10 tracked code opens the twin by an ABSOLUTE path" 'jobs/rel.py' "$WALK_TWIN"
G rm -q jobs/rel.py; G commit -qm rm

# Each mechanism alone, in its own lane, with the mutant that removes it.
fresh_repo lane-walk '.gitignore' 'ignored/
'
mkdir -p "$REPO/deliver" "$REPO/ignored"
ln "$W/gshare/s.bin" "$REPO/deliver/s-twin2.bin"
case_ "walk: an untracked served twin no argument names" 11 "untracked deliver/s-twin2.bin in the repository is a served inode" "$BASE"
CASE_W="$BASE"; REPO_W="$REPO"
rm "$REPO/deliver/s-twin2.bin"
printf 'i\n' > "$REPO/ignored/i1.bin"; ln "$REPO/ignored/i1.bin" "$W/ro/i1-outside.bin"
case_ "walk: an IGNORED nlink-2 file" 11 "untracked ignored/i1.bin in the repository has 2 hard links" "$BASE"
rm "$REPO/ignored/i1.bin"
ln -s "$W/ro/h1-outside.bin" "$REPO/deliver/ln-out"
case_ "walk: an untracked symlink to an outside nlink-2 file" 11 "untracked symlink deliver/ln-out in the repository" "$BASE"
rm "$REPO/deliver/ln-out"
mkdir -p "$REPO/ignored/many"; ( cd "$REPO/ignored/many" && mkdir $(seq -f 'd%g' 1 2001) )
case_ "walk: over the directory budget is small=no, never a silent skip" 11 "the repository has more than 2000 directories" "$BASE"
rm -rf "${REPO:?}/ignored/many"
ln "$W/gshare/s.bin" "$REPO/deliver/s-twin2.bin"
mutant m-nowalk "        fault('untracked')" "        return"
jpm m-nowalk "$CASE_W" "$CONF"; assert_eq "potency (F1 i): without the walk the untracked twin reads small=yes" "$RC" "0"

fresh_repo lane-dir
mkdir -p "$REPO/plaindir"; printf 'p\n' > "$REPO/plaindir/p.txt"
V 'jobs/run.py' 'jobs/run.py plaindir/'; CASE_DIR="$VAR"
case_ "dir: a repo DIRECTORY argument (nothing hard-linked inside)" 11 "$REPO/plaindir is a repository DIRECTORY handed to the job" "$CASE_DIR"
if [[ "$_have_pre" == yes ]]; then
    jpm pre-fix "$CASE_DIR" "$CONF"; assert_eq "pre-fix a0e2d099 PASSES a repo DIRECTORY argument: small=yes" "$RC" "0"
else
    th_skip "pre-fix a0e2d099 PASSES a repo DIRECTORY argument" "blob a0e2d099 not in this clone's history (shallow?)"
fi
mutant m-nodirarg '                        rr not in self.search_dirs and \' '                        False and \'
jpm m-nodirarg "$CASE_DIR" "$CONF"; assert_eq "potency (F1 ii): without the directory rule it reads small=yes" "$RC" "0"
printf 'import os\nprint(os.listdir("plaindir"))\n' > "$REPO/jobs/lit.py"; G add jobs/lit.py; G commit -qm lit
case_ "dir: tracked code names a repo DIRECTORY by a relative literal" 11 "tracked jobs/lit.py names 'plaindir', the repository DIRECTORY plaindir" "$BASE"
mutant m-nolit '            self.scan_relative_literals(where, flat, path)' '            pass'
jpm m-nolit "$BASE" "$CONF"; assert_eq "potency (F1 ii): without the literal rule it reads small=yes" "$RC" "0"
CONF="$_CONF0"
REPO="$R"

echo "── F2: the exemption's mount condition, through a fake mount table (#2003 skeptic F2)"
# A deny path placed (by the fake table) on the SAME block device as a system file with
# nlink 2: the exemption must be False. With the deny path elsewhere it is True (control).
# jp-ino-sk's mutant M1b (deny_devs emptied) must be KILLED.
exempt_probe() {   # exempt_probe <job-precheck file> -> "<deny on same dev> <deny elsewhere>"
    python3 -B - "$1" <<'PY'
import importlib.machinery, importlib.util, os, stat, sys
ld = importlib.machinery.SourceFileLoader('jp', sys.argv[1])
jp = importlib.util.module_from_spec(importlib.util.spec_from_loader('jp', ld))
ld.exec_module(jp)
class Fake(object):
    def dev_of(self, p):
        return (259, 2) if p.startswith('/w1-deny/') else (0, 99)
class St(object):
    st_dev = os.makedev(259, 2); st_ino = 1234567; st_nlink = 2; st_mode = stat.S_IFREG | 0o755
same = jp.ServedInodes([], [('served', '/w1-deny/x')], Fake()).exempt(St, '/usr/bin/w1', True)
other = jp.ServedInodes([], [('served', '/w1-elsewhere/x')], Fake()).exempt(St, '/usr/bin/w1', True)
print('%s %s' % (same, other))
PY
}
assert_eq "F2: a deny path on the system file's device removes the exemption (control: elsewhere keeps it)" "$(exempt_probe "$JP")" "False True"
mutant m1b 'self.deny_devs = {mounts.dev_of(p) for _, p in deny} | {d for d, _ in self.keys}' 'self.deny_devs = set()'
assert_eq "potency (F2): M1b (deny_devs emptied) is KILLED" "$(exempt_probe "$W/mut/m1b")" "True True"

echo "── F4: a hung filesystem call is ERROR 70, never a PASS"
put "$BASE"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=lstat-hang NEXUS_JOB_PRECHECK_LSTAT_TIMEOUT=1 timeout 60 "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "F4: a hung lstat: exit 70" "$RC" "70"
assert_contains "F4: …names the timeout" "$(LAST)" "did not return within 1s (a hung or slow filesystem): no verdict"
assert_not_contains "F4: …and prints no PASS" "$OUTPUT" "JOB-PRECHECK PASS"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_LSTAT_TIMEOUT=0 "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "F4: a non-positive timeout override is ERROR 70" "$RC" "70"

echo "── F5: link_name must BE the share path; a twin slot may not repeat it"
# (c7, c8 are in the load-error loop above; here, the mutants that remove each check)
mutant m-nolnrp '    if f[1] != f[3]:' '    if False:'
jpm m-nolnrp "$BASE" "$W/conf-c7"; assert_eq "potency (F5): without the link_name check c7 loads" "$RC" "0"
mutant m-noself '    if f[3] in absolute:' '    if False:'
jpm m-noself "$BASE" "$W/conf-c8"; assert_eq "potency (F5): without the self-slot check c8 loads" "$RC" "0"
REPO="$R"


echo "── second-pass skeptic (jp-ino-sk2) F1-F3: nested .git, outside relative literals, untested hunks"
# F1: only the repository's OWN .git is skipped by the walk. A served twin in an untracked
# sub/.git/ directory, or hard-linked as a FILE named .git, is walked and refused. Before
# this round both read PASS small=yes (attack2.sh S2a, S2d).
CONF="$W/conf-s"
fresh_repo lane-git
mkdir -p "$REPO/sub/.git" "$REPO/sub3"
ln "$W/gshare/s.bin" "$REPO/sub/.git/t.bin"
case_ "sk2 F1: a served twin in an untracked sub/.git/ dir" 11 "untracked sub/.git/t.bin in the repository is a served inode" "$BASE"
CASE_G="$BASE"
mutant m-gitany "                if rel == '.git':" "                if e.name == '.git':"
jpm m-gitany "$CASE_G" "$CONF"; assert_eq "potency (sk2 F1): skipping every .git reads small=yes" "$RC" "0"
rm "$REPO/sub/.git/t.bin"
ln "$W/gshare/s.bin" "$REPO/sub3/.git"
case_ "sk2 F1: a served twin hard-linked as a FILE named .git" 11 "untracked sub3/.git in the repository is a served inode" "$BASE"
jpm m-gitany "$BASE" "$CONF"; assert_eq "potency (sk2 F1): …the .git-named file reads small=yes when skipped" "$RC" "0"
rm "$REPO/sub3/.git"
# the repository's OWN .git/ is still not walked; a literal naming a hard-linked file in it
# is caught by the literal scan's nlink check instead
ln "$W/gshare/s.bin" "$REPO/.git/w1-t.bin"
printf 'open(".git/w1-t.bin").read()\n' > "$REPO/jobs/rel.py"; G add jobs/rel.py; G commit -qm rel
V 'jobs/run.py' 'jobs/rel.py'; CASE_GL="$VAR"
case_ "sk2 F1: tracked code opens a hard-linked file in the repo's own .git/" 11 "names '.git/w1-t.bin', which resolves to .git/w1-t.bin, a file with " "$CASE_GL"
mutant m-litnlink "                if stat.S_ISREG(st.st_mode) and st.st_nlink > 1:
                    # the walk covers" "                if False:
                    # the walk covers"
jpm m-litnlink "$CASE_GL" "$CONF"; assert_eq "potency (sk2 F1): without the literal nlink check it reads small=yes" "$RC" "0"
rm "$REPO/.git/w1-t.bin"
# F2: a relative literal that resolves OUTSIDE the repository into a served prefix is refused
# by text (attack2.sh S3a; a175e128 and 41af9fb7 both read small=yes). M7 removes the check.
printf 'open("../served/site/x.h5").read()\n' > "$REPO/jobs/rel.py"; G add jobs/rel.py; G commit -qm out
case_ "sk2 F2: tracked code opens ../served/site/x.h5 (relative, outside the repo)" 11 "names '../served/site/x.h5', which resolves to $W/served/site/x.h5" "$CASE_GL"
mutant m-norellit "                hit = self.cls.deny_hit(c)         # textual" "                hit = None         # textual"
jpm m-norellit "$CASE_GL" "$CONF"; assert_eq "potency (sk2 F2/M7): without the literal deny check it reads small=yes" "$RC" "0"
# F3/M1: an ABSOLUTE literal in tracked code naming a repo DIRECTORY (attack3.sh P6)
mkdir -p "$REPO/plain"; printf 'p\n' > "$REPO/plain/p.txt"
printf 'import os\nprint(os.listdir("%s/plain"))\n' "$REPO" > "$REPO/jobs/rel.py"; G add jobs/rel.py; G commit -qm absdir
case_ "sk2 F3/M1: tracked code names a repo DIRECTORY by an absolute literal" 11 "tracked jobs/rel.py names plain, a repository DIRECTORY" "$CASE_GL"
mutant m-noabsdir "                if stat.S_ISDIR(st.st_mode) and not any(under(rr, f) for f in self.fresh):" "                if False:"
jpm m-noabsdir "$CASE_GL" "$CONF"; assert_eq "potency (sk2 M1): without the absolute-literal directory rule it reads small=yes" "$RC" "0"
G rm -q jobs/rel.py; G commit -qm rm; rm -rf "${REPO:?}/plain"
# F3/M2: over the walk's ENTRY budget is small=no (attack3.sh P4: 20,001 ignored files)
printf 'ignored/\n' > "$REPO/.gitignore"; G add .gitignore; G commit -qm ign
mkdir -p "$REPO/ignored/many"
python3 -I -c 'import os,sys
for i in range(20001): open(os.path.join(sys.argv[1], "f%d" % i), "w").close()' "$REPO/ignored/many"
case_ "sk2 F3/M2: over the entry budget is small=no, never a silent skip" 11 "the repository has more than 20000 entries" "$BASE"
mutant m-nofilebudget "                if nents > SCAN_FILES_MAX:" "                if False:"
jpm m-nofilebudget "$BASE" "$CONF"; assert_eq "potency (sk2 M2): without the entry budget it reads small=yes" "$RC" "0"
rm -rf "${REPO:?}/ignored/many"
# F3/M4: the probe's own lstats are timed. lstat-hang:probe hangs ONLY the probe's calls;
# lstat-hang:walk only the walk's (control: each site is reached and timed).
put "$BASE"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=lstat-hang:probe NEXUS_JOB_PRECHECK_LSTAT_TIMEOUT=1 timeout 60 "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "sk2 F3/M4: a hung PROBE lstat alone: exit 70" "$RC" "70"
assert_contains "sk2 F3/M4: …names the probe's lstat" "$(LAST)" "lstat('/') did not return within 1s"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=lstat-hang:walk NEXUS_JOB_PRECHECK_LSTAT_TIMEOUT=1 timeout 60 "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "sk2 F3/M4: a hung WALK call alone: exit 70" "$RC" "70"
mutant m-probebare "                st = timed(os.lstat, '/', site='probe')
                for k, comp in enumerate(parts):
                    nxt = os.path.join(cur, comp)
                    st = timed(os.lstat, nxt, site='probe')" "                st = os.lstat('/')
                for k, comp in enumerate(parts):
                    nxt = os.path.join(cur, comp)
                    st = os.lstat(nxt)"
put "$BASE"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=lstat-hang:probe NEXUS_JOB_PRECHECK_LSTAT_TIMEOUT=1 timeout 60 python3 "$W/mut/m-probebare" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "potency (sk2 M4): with a bare os.lstat in the probe the hang is never seen (small=yes)" "$RC" "0"
CONF="$_CONF0"
REPO="$R"

echo "── a KNOWN twin / served dir inside the repository is refused by NAME, never stat-ed (JP-INO r2 point 2)"
fresh_repo lane-known
RK="$REPO"
mkdir -p "$RK/srvdir" "$RK/deliver3"; printf 'x\n' > "$RK/srvdir/x.bin"
printf 'k\n' > "$W/gshare/k.bin"; ln "$W/gshare/k.bin" "$RK/deliver3/t.bin"
mkmap "$W/map-k.tsv" "$(printf 'LINK\tsrv\t%s\t%s\tsingle-hop\t\t\tw1' "$RK/srvdir" "$RK/srvdir")" \
    "$(row SHARELINK "$WR/gshare/k.bin" "$RK/deliver3/t.bin" "hard link nlink=2 ino=$(ino "$W/gshare/k.bin") dev=unrecorded owner=w1")"
mkconf_map "$W/conf-k" "$W/map-k.tsv"
CONF="$W/conf-k"
case_ "known: a served dir inside the repo is refused by name" 11 "repository entry srvdir is under served prefix $RK/srvdir: refused by name, not touched" "$BASE"
assert_contains "known: …and so is a named SHARELINK twin" "$OUTPUT" "repository entry deliver3/t.bin is under served prefix $RK/deliver3/t.bin: refused by name, not touched"
assert_contains "known: the walk's counts are a detail line" "$OUTPUT" "2 refused by name (not touched)"
mutant m-nonamerefuse '                hit = self.cls.deny_hit(ep, ancestors=False)' '                hit = None'
named() {   # named <trace>: file syscalls naming the served dir or the twin (any spelling)
    grep -F -e "\"$RK/srvdir" -e "\"$RK/deliver3/t.bin" -e '"srvdir' -e '"deliver3/t.bin' "$1" | grep -c .
}
if command -v strace >/dev/null 2>&1 && timeout 10 strace -o /dev/null true </dev/null >/dev/null 2>&1; then
    timeout 120 strace -f -qq -e trace=file -o "$W/trace-k" "$JP" "$PUT" --config "$CONF" --submit-dir "$RK" </dev/null >/dev/null 2>&1
    assert_eq "known strace: 0 file syscalls name the served dir or the twin" "$(named "$W/trace-k" || true)" "0"
    timeout 60 strace -f -qq -e trace=file -o "$W/trace-k-pc" python3 -c "import os; os.lstat('$RK/srvdir/x.bin')" </dev/null >/dev/null 2>&1
    _k_pc=$(named "$W/trace-k-pc" || true); [[ "${_k_pc:-0}" -ge 1 ]] && _k_pc=yes || _k_pc=no
    assert_eq "known strace potency: a deliberate lstat under the served dir IS counted" "$_k_pc" "yes"
    timeout 120 strace -f -qq -e trace=file -o "$W/trace-k-m" python3 "$W/mut/m-nonamerefuse" "$PUT" --config "$CONF" --submit-dir "$RK" </dev/null >/dev/null 2>&1
    _k_m=$(named "$W/trace-k-m" || true); [[ "${_k_m:-0}" -ge 1 ]] && _k_m=yes || _k_m=no
    assert_eq "known strace potency: without the name refusal the walk DOES stat them" "$_k_m" "yes"
else
    th_skip "known strace: 0 file syscalls name the served dir or the twin" "strace unavailable on this host"
    th_skip "known strace potency: a deliberate lstat IS counted" "strace unavailable on this host"
    th_skip "known strace potency: without the name refusal the walk DOES stat them" "strace unavailable on this host"
fi
CONF="$_CONF0"
REPO="$R"


echo "── NUL bytes: tracked binaries holding /…\\0… runs are not paths (JP-INO r2, descent2's crash)"
# descent2's measurement (pinned 4dbe087d, head 31d03603) ended `JOB-PRECHECK ERROR check:
# internal ValueError: embedded null byte`. The trigger was not the job script: 12 tracked
# binaries (PNGs, TTF fonts) whose bytes hold absolute-path-like runs with a NUL inside.
# The repo scan extracted them as paths and the new inode probe lstat-ed them. The bytes
# below are SYNTHETIC copies of those two shapes (#1762: no lane file is copied).
fresh_repo lane-nul
python3 - "$REPO" <<'PY'
import os, sys
d = sys.argv[1]
os.makedirs(os.path.join(d, 'notes'), exist_ok=True)
os.makedirs(os.path.join(d, 'vendor'), exist_ok=True)
z = bytes([0])
with open(os.path.join(d, 'notes', 'plot.png'), 'wb') as f:      # the PNG shape
    f.write(b'\x89PNG\r\n\x1a\n' + z + b' /plot.example/\xff\xfe' + z + z + b'IEND')
with open(os.path.join(d, 'vendor', 'font.ttf'), 'wb') as f:     # the TTF shape
    f.write(b'\x00\x01\x00\x00' + z + b'(/\x1b\xff' + z + b'$' + z)
PY
G add -A && G commit -qm binaries
case_ "NUL: tracked binaries with /…\\0… runs give a verdict, not a crash" 11 "JOB-PRECHECK PASS small=no" "$BASE"
CASE_NUL="$BASE"
assert_not_contains "NUL: …and no ERROR line" "$OUTPUT" "JOB-PRECHECK ERROR"
# POTENCY, hermetic (#2090): the crash descent2's pinned binary showed, rebuilt from THIS file by
# reverting BOTH layers of the fix (the regex and no_nul). The mutant is written into the fixture
# repository with `git hash-object -w` and read back, so no blob of the primary's history is needed.
python3 - "$JP" "$W/mut/m-nulboth" <<'PY' || { printf '  FAIL: FIXTURE mutant m-nulboth did not apply\n' >&2; _th_fail; }
import sys
s = open(sys.argv[1]).read()
for o, n in (("[^\\s'\"`;|&<>()\\[\\],\\x00-\\x1f\\x7f]+)", "[^\\s'\"`;|&<>()\\[\\],]+)"),
             ("    if '\\0' in p:\n        raise PrecheckError('%s %r contains a NUL byte",
              "    if False:\n        raise PrecheckError('%s %r contains a NUL byte")):
    if s.count(o) != 1:
        sys.exit('pattern matches %d times: %r' % (s.count(o), o[:40]))
    s = s.replace(o, n)
open(sys.argv[2], 'w').write(s)
PY
NULBLOB=$(git -C "$REPO" hash-object -w "$W/mut/m-nulboth") && git -C "$REPO" cat-file blob "$NULBLOB" > "$W/mut/m-nulblob" && chmod +x "$W/mut/m-nulblob"
jpm m-nulblob "$CASE_NUL" "$CONF"
assert_contains "potency (NUL, hermetic): both layers reverted crash exactly as the pinned binary did" "$(LAST)" "JOB-PRECHECK ERROR check: internal ValueError: embedded null byte"
# the BACKSTOP: with the regex fix reverted, the NUL path reaches no_nul() and is a NAMED
# ERROR 70, never an unnamed internal crash
mutant m-nulregex "[^\\s'\"\`;|&<>()\\[\\],\\x00-\\x1f\\x7f]+)" "[^\\s'\"\`;|&<>()\\[\\],]+)"
jpm m-nulregex "$CASE_NUL" "$CONF"
assert_contains "NUL backstop: a NUL path is a NAMED ERROR" "$(LAST)" "contains a NUL byte: no filesystem call can take it"
assert_eq "NUL backstop: …exit 70" "$RC" "70"
# a job script with a NUL byte is not analysed (bash and the precheck would read it differently)
G rm -q --ignore-unmatch -- 'jobs/c*.sbatch' >/dev/null
python3 - "$REPO/jobs/cnul.sbatch" "$BASE" <<'PY'
import sys
open(sys.argv[1], 'wb').write(sys.argv[2].replace('set -euo pipefail', 'set -euo pipefail\n# x' + chr(0) + 'y', 1).encode() + b'\n')
PY
G add jobs/cnul.sbatch && G commit -qm cnul
jp "$REPO/jobs/cnul.sbatch" --config "$CONF" --submit-dir "$REPO"
assert_eq "NUL script: exit 10" "$RC" "10"
assert_contains "NUL script: FAILs syntax and says why" "$OUTPUT" "JOB-PRECHECK FAIL syntax: the script has 1 NUL byte(s)"
assert_not_contains "NUL script: no PASS line on a FAIL" "$OUTPUT" "JOB-PRECHECK PASS"
REPO="$R"

echo "── shared reader (B1): function_spans, [[ ]], case patterns, name=( ), is_outer_reexec on a run-tree copy"
RD="$W/reader"; mkdir -p "$RD/runs/abc1234/jobs"
printf 'echo outer\n' > "$RD/job.sbatch"; cp "$RD/job.sbatch" "$RD/runs/abc1234/jobs/job.sbatch"
printf 'echo other\n' > "$RD/runs/abc1234/jobs/other.sbatch"
READER=$(python3 - "$JP" "$RD" <<'PY'
import sys, importlib.machinery, importlib.util
l = importlib.machinery.SourceFileLoader('jp', sys.argv[1]); sp = importlib.util.spec_from_loader('jp', l)
jp = importlib.util.module_from_spec(sp); l.exec_module(jp)
rd = sys.argv[2]
src = """f() {
  echo in
}
if [ -n "$x" ]; then
  echo top
fi
g() { echo g; }
[[ $a == (x|y) && -n b ]] || echo no
case $a in
  foo|bar) echo one ;;
  (baz) ( echo two ) ;;
esac
arr=( one "two three" )
echo done
"""
cmds = jp.parse(src)
print('spans=%s' % jp.function_spans(cmds))
print('dbl=%s' % [c.words for c in cmds if c.kw == '[['])
print('words=%s' % sorted(w for c in cmds for w in c.words[:1] if w in ('foo', 'bar', 'baz', 'x', 'y', 'one')))
print('arr=%s' % [c.words for c in cmds if c.words and c.words[0].startswith('arr=')])
def outer(target):
    cm = jp.parse('if [ -z "$N" ]; then exec /usr/bin/timeout --kill-after=120 100 /bin/bash -p %s "$@"; fi\n' % target)
    return [jp.is_outer_reexec(x, (rd + '/job.sbatch',)) for x in cm if x.words[:1] == ['exec']]
ac = jp.parse('ARR=( /usr/bin/timeout -k 5 10 /bin/true )\n"${ARR[@]}"\n')
print('arrto=%s' % len(jp.collect_timeouts(ac)))
bc = jp.collect_timeouts(jp.parse('/bin/bash -c "/usr/bin/timeout -k 5 600 /bin/sleep 1"\n'))
print('bashc=%s' % [(t[1], t[2]) for t in bc])
wc = jp.parse('while [[ $i -lt 5 ]]; do echo x; done\n')
print('while=%s' % [(c.kw, c.dbl) for c in wc][:1])
try:
    jp.parse('[[ -n x\necho y\n'); print('unclosed=none')
except jp.LexError:
    print('unclosed=LexError')
print('copy=%s' % outer(rd + '/runs/abc1234/jobs/job.sbatch'))
print('other=%s' % outer(rd + '/runs/abc1234/jobs/other.sbatch'))
PY
)
assert_eq "reader: a function span stops at its own body, a later top-level if...fi is not in it (#2135)" \
    "$(grep '^spans=' <<<"$READER")" "spans=[('f', 1, 2), ('g', 7, 7)]"
assert_eq "reader: [[ ... && ( | ) ... ]] is ONE keyword command" "$(grep '^dbl=' <<<"$READER")" \
    "dbl=[['\$a', '==', '(', 'x', '|', 'y', ')', '&&', '-n', 'b', ']]']]"
assert_eq "reader: case pattern words and an array's elements are not commands" "$(grep '^words=' <<<"$READER")" "words=[]"
assert_eq "reader: name=( ... ) is one assignment word" "$(grep '^arr=' <<<"$READER")" "arr=[['arr=(one two three)']]"
assert_eq "reader: a sha-equal run-tree copy of the script is the outer re-exec (#2026)" "$(grep '^copy=' <<<"$READER")" "copy=[True]"
assert_eq "reader: the elements of a name=( ... ) array are data, never sized" "$(grep '^arrto=' <<<"$READER")" "arrto=0"
assert_eq "reader: bash -c \"<script>\" sizes the timeout inside its string" "$(grep '^bashc=' <<<"$READER")" "bashc=[(600.0, 5.0)]"
assert_eq "reader: while [[ ]] keeps its loop keyword and is a [[ command" "$(grep '^while=' <<<"$READER")" "while=[('while', True)]"
assert_eq "reader: an unclosed [[ is a parse error" "$(grep '^unclosed=' <<<"$READER")" "unclosed=LexError"
assert_eq "reader: a different file in a run tree is an inner timeout" "$(grep '^other=' <<<"$READER")" "other=[False]"
echo "── B3: deadline, conf identity, env, export, SERVEDBYPREFIX, step rule"
REPO="$R"
# the global deadline (#2036): a hung walk probe is cut at --deadline, loudly, with the timing summary
put "$BASE"
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=lstat-hang:walk "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" --deadline 2 2>&1) || RC=$?
assert_eq "deadline: a hung walk probe ends at the deadline with exit 70" "$RC" "70"
assert_eq "deadline: the LAST line names the phase and the limit" "$(LAST)" "JOB-PRECHECK ERROR untracked: deadline 2s"
assert_contains "deadline: the timing summary is printed first" "$OUTPUT" "jp-progress: ["
# the hard backstop (#2036, skeptic): a main-thread block no check_deadline() can interrupt ends at deadline + 5 s
RC=0; OUTPUT=$(NEXUS_JOB_PRECHECK_FAULT=hang:untracked timeout -k 5 40 "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" --deadline 1 2>&1) || RC=$?
assert_eq "deadline hard: a blocked main thread ends with exit 70" "$RC" "70"
assert_contains "deadline hard: the line names the phase and (hard)" "$OUTPUT" "JOB-PRECHECK ERROR untracked: deadline 1s (hard)"
jp "$PUT" --config "$CONF" --submit-dir "$REPO" --deadline 0.0001
assert_eq "deadline: a deadline already past is exit 70, never a verdict" "$RC" "70"
assert_contains "deadline: …and says deadline" "$(LAST)" ": deadline 0.0001s"
jp "$PUT" --config "$CONF" --submit-dir "$REPO" --deadline 0
assert_eq "deadline: --deadline 0 is a usage error" "$RC" "64"
# stderr never carries the verdict's name (#2082)
"$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" > /dev/null 2> "$W/stderr.txt"
assert_eq "progress: no stderr line contains the verdict's name in any case" "$(grep -ci 'job-precheck' "$W/stderr.txt")" "0"
assert_contains "progress: the stderr prefix is jp-progress" "$(cat "$W/stderr.txt")" "jp-progress: ["
# the conf identity (#2000)
jp "$PUT" --config "$CONF" --submit-dir "$REPO"
assert_contains "conf id: the PASS line names the conf path and the sha256 of its bytes" "$(LAST)" "conf=$CONF conf_sha=$(sha "$CONF")"
cp "$CONF" "$W/conf-b"; printf '# one more byte\n' >> "$W/conf-b"
jp "$PUT" --config "$W/conf-b" --submit-dir "$REPO"
assert_contains "conf id potency: a changed byte changes conf_sha" "$(LAST)" "conf_sha=$(sha "$W/conf-b")"
assert_not_contains "conf id potency: …and it is not the old one" "$(LAST)" "conf_sha=$(sha "$CONF")"
V '#SBATCH --exclude=node01,node02' ''
case_ "conf id: a FAIL names the conf too" 10 "conf=$CONF conf_sha=$(sha "$CONF")" "$VAR"
# env (#2099)
put "$BASE"
RC=0; OUTPUT=$(env -u NEXUS_ROOT -u NEXUS_JOB_PRECHECK_CONF "$JP" "$PUT" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "env: no config and no NEXUS_ROOT is exit 70" "$RC" "70"
assert_eq "env: ONE line names the variable" "$(LAST)" "JOB-PRECHECK ERROR env: NEXUS_ROOT unset"
RC=0; OUTPUT=$(env -i PATH="$PATH" LANG=C "$JP" "$PUT" --config "$CONF" --submit-dir "$REPO" 2>&1) || RC=$?
assert_eq "env: LANG=C and an empty environment give the same verdict (no UnicodeEncodeError)" "$RC" "0"
# --export=NONE on a hand-written job (#1999)
V '#SBATCH --job-name=w1 --export=NONE' '#SBATCH --job-name=w1'
case_ "export: no --export on a hand-written job" 10 "JOB-PRECHECK FAIL export: #SBATCH --export=NONE is required (effective: unset)" "$VAR"
V '#SBATCH --job-name=w1 --export=NONE' '#SBATCH --job-name=w1 --export=ALL'
case_ "export: --export=ALL" 10 "(effective: ALL)" "$VAR"
case_ "export: the command line wins over the header" 10 "(effective: ALL)" "$BASE" --sbatch-args "--export=ALL"
V '#SBATCH --job-name=w1 --export=NONE' '#SBATCH --job-name=w1'
case_ "export: --sbatch-args --export=NONE satisfies it" 0 "JOB-PRECHECK PASS small=yes" "$VAR" --sbatch-args "--export=NONE"
# SERVEDBYPREFIX (#2024): one row stands for the per-file rows
mkdir -p "$W/ro/farm/S1"
PFX="$W/ro/farm/"
TAB=$'\t'
pf_row() { printf 'SERVEDBYPREFIX\t%s\t%s\t%s\tsingle-hop\t-\t-\tw1\n' "$1" "$2" "$3"; }
fl_row() { printf 'SERVEDBYLINK\t%s\t%s\t%s\tsingle-hop\t-\t-\tw1\n' "$1" "$2" "$3"; }
mkmap "$W/map-pf.tsv" "$(pf_row "$W/farm:ns/" "../ro/farm/" "$PFX")"
mkmap "$W/map-fl.tsv" "$(fl_row "$W/farm/ns/S1/a.zarr" "../ro/farm/S1/a.zarr" "${PFX}S1/a.zarr")"
mkconf_map "$W/conf-pf" "$W/map-pf.tsv"
mkconf_map "$W/conf-fl" "$W/map-fl.tsv"
V 'jobs/run.py' "jobs/run.py ${PFX}S1/a.zarr"
CONF_SAVE="$CONF"
CONF="$W/conf-fl"; case_ "prefix: a per-file row serves its file" 11 "is under served prefix ${PFX}S1/a.zarr" "$VAR"
CONF="$W/conf-pf"; case_ "prefix: ONE SERVEDBYPREFIX row serves the same file" 11 "is under served prefix ${PFX%/}" "$VAR"
V 'jobs/run.py' "jobs/run.py ${PFX}S9/never-listed.zarr"
case_ "prefix: …and a file no per-file row lists" 11 "is under served prefix ${PFX%/}" "$VAR"
V 'jobs/run.py' "jobs/run.py $W/ro/farm2/x.zarr"
put "$VAR"; jp "$PUT" --config "$W/conf-pf" --submit-dir "$REPO"
assert_not_contains "prefix: a sibling directory outside the prefix is not served" "$OUTPUT" "under served prefix"
mkmap "$W/map-pfn.tsv" "$(pf_row "$W/farm:ns/" "../ro/farm/" "$PFX")" "$(pf_row "$W/farm:ns/S1/" "../ro/farm/S1/" "${PFX}S1/")"
mkconf_map "$W/conf-pfn" "$W/map-pfn.tsv"
put "$BASE"; jp "$PUT" --config "$W/conf-pfn" --submit-dir "$REPO"
assert_eq "prefix: nested prefix rows are refused at load: exit 70" "$RC" "70"
assert_contains "prefix: …naming the overlap" "$(LAST)" "SERVEDBYPREFIX $W/farm/ns/S1 overlaps the row at line"
mkmap "$W/map-pfb.tsv" "$(pf_row "$W/farm:ns/" "../ro/farm/" "${PFX%/}")"
mkconf_map "$W/conf-pfb" "$W/map-pfb.tsv"
jp "$PUT" --config "$W/conf-pfb" --submit-dir "$REPO"
assert_eq "prefix: a real-path prefix without a trailing / is refused: exit 70" "$RC" "70"
assert_contains "prefix: …says why" "$(LAST)" "SERVEDBYPREFIX realpath prefix must be an absolute directory ending in"
CONF="$CONF_SAVE"
# the step rule (#2095): $(…) bodies and non-first pipe stages are steps; builtins are not
V 'rc=$?' 'for i in 1 2; do if [ -z "$i" ]; then continue; fi; done
rc=$?'
case_ "steps: continue and [ are not steps" 11 "JOB-PRECHECK PASS small=no" "$VAR"
assert_not_contains "steps: …no FAIL names continue" "$OUTPUT" 'step `continue`'
V 'rc=$?' 'x=$(/usr/bin/sha256sum jobs/run.py)
rc=$?'
case_ "steps: an untimed external command substitution" 10 'step `sha256sum` is not under timeout' "$VAR"
V 'rc=$?' 'echo a | /usr/bin/sort
rc=$?'
case_ "steps: an untimed external pipe stage" 10 'step `sort` is not under timeout' "$VAR"
V 'rc=$?' 'echo a | timeout -k 5 30 /usr/bin/sort
rc=$?'
case_ "steps: the same pipe stage under timeout" 0 "JOB-PRECHECK PASS small=yes" "$VAR"
assert_not_contains "steps: …no FAIL time" "$OUTPUT" "FAIL time"
V 'rc=$?' 'echo a | while read -r l; do echo "$l"; done
rc=$?'
case_ "steps: a builtin pipe stage" 11 "JOB-PRECHECK PASS small=no" "$VAR"
assert_not_contains "steps: …no FAIL time or stdin" "$OUTPUT" "JOB-PRECHECK FAIL"
REPO="$R"

# EXPECTED census, predicted from the source before it was read off a run:
# 132 case_ calls (44 expect rc 10 and carry 3 asserts, 88 carry 2) = 308,
# 41 standalone asserts (the strace block counts as 4 on either branch: 4 asserts, or
# 4 declared SKIPs; +1 for the F2 fixture-potency check), 14 fault stages x 3 = 42.
# 308 + 41 + 42 = 391.
# (+99 over the first version: the #1997 skeptic's 27 cases and the subset-edge
# cases, each a fixture with its own reason.)
# +44 for served inodes (JP-INO): 2 fixture preconditions, 9 case_ x 2 + 1 (the alias
# not-served assert) = 19, 6 load-error maps x 2 = 12, 8 mutant potency asserts, and 3
# pre-fix asserts (3 declared SKIPs where history lacks the blob). 391 + 44 = 435.
# +3 for the major-0 exemption row (orchestrator JP-INO (b)): 1 case_ x 2 and 1 mutant
# assert, each a declared SKIP without a major-0 /dev/shm. 435 + 3 = 438.
# +57 for the #2003 skeptic round (F1, F2, F4, F5):
#   F1: the 11 cases x 2 = 22; 4 pre-fix "the gap" asserts (A2, A2b, A3, A9); the walk lane
#       4 case_ x 2 + 1 mutant = 9; the dir lane 2 case_ x 2 + 1 pre-fix + 2 mutants = 7
#   F2: 2 (the fake-mount check + M1b killed); F4: 4; F5: 2 load maps x 2 + 2 mutants = 6
#   the new fault stage `untracked` x 3 = 3.        438 + 57 = 495.
# +7 for the known-twin name refusal (orchestrator JP-INO r2 point 2): 1 case_ x 2, 2
# asserts (the twin's message, the walk counts), 3 strace asserts (or 3 declared SKIPs).
# 495 + 7 = 502.
# +9 for the NUL-byte crash (descent2, JP-INO r2): 1 case_ x 2 + 1 no-ERROR, 1 pinned-binary
# potency (or a declared SKIP), 2 backstop asserts, 3 NUL-script asserts. 502 + 9 = 511.
# +1: the history-free NUL potency (both fix layers reverted), which runs on a depth-1 CI
# checkout where the pinned blob is a SKIP. 511 + 1 = 512.
# +22 for the second-pass skeptic (jp-ino-sk2, F1-F3): F1 3 case_ x 2 + 3 mutants = 9;
# F2 1 case_ x 2 + 1 mutant = 3; M1 1 case_ x 2 + 1 mutant = 3; M2 1 case_ x 2 + 1 mutant
# = 3; M4 4 (probe-only hang rc + message, walk-only hang, the bare-lstat mutant). 512 + 22 = 534.
# +14 for #509 (the job template): O1 2, O2 3, O3 3 (outer re-exec sizing, the double-count
# fix), R1 2, R2 2, R3 2 (repeat regions). 534 + 14 = 548.
# +6 for B1 (the shared reader): function_spans, [[ ]], case patterns, name=( ), is_outer_reexec x2. 548 + 6 = 554.
# +4 for the B1 skeptic fixes (array data, bash -c, while [[ ]], unclosed [[). 554 + 4 = 558.
# +54 for B3: deadline 6, stderr prefix 2, conf identity 6, env 3, export 11, SERVEDBYPREFIX 11,
# the step rule 15; -1 for the NUL potency that needed a blob outside the clone (now hermetic,
# no SKIP). 554 - 1 + 54 + 4 (B1 fixes) = 611 (measured, job 1000118); +2 hard deadline = 613.
EXPECTED=613
_total=$(( PASS + FAIL + ${SKIP:-0} ))   # a declared SKIP is accounted, not lost
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. An assertion did not execute.\n' \
        "$_total" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
