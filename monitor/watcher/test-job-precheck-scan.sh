#!/usr/bin/env bash
# test-job-precheck-scan.sh — #2075: the repository scan of `ng job-precheck` keeps its
# verdicts while its cost drops from O(literals x deny entries) to O(literals x path length).
#
# THE BAR: every relative literal checked before is still checked, with the same verdict.
# The pre-#2075 loops are kept verbatim in monitor/job-precheck as deny_hit_linear,
# text_deny_linear and MountTable.dev_of_linear (the REFERENCE); the driver patches them
# back in and runs job-precheck's own main() in-process, so "reference" IS the old scan:
#   (1) unit: the three indexes against their reference loops on ~100k random and
#       adversarial queries (trailing, doubled and lone slashes, relative and empty entries,
#       entries that prefix one another, ties, case, `..`/`.` segments, a 300-char component,
#       the same entries in shuffled orders, repeated mount points): zero mismatches;
#   (2) a planted tree: one hit of EVERY kind the scan reports (textual served/barred/deny,
#       dynamic import, absolute under/ancestor/unpinned/repo-dir, relative under/above/
#       ancestor/barred/deny/repo-dir/hard-link, tracked symlink, tracked and untracked
#       hard links, untracked code beside tracked code, a `/./` spelling, the code
#       file's own directory as the base): reference and indexed stdout are
#       BYTE-IDENTICAL, and every planted hit is in it (the comparison is not vacuous);
#   (3) a large tree (1,400 files, planted, a small map so the reference finishes):
#       byte-identical stdout again;
#   (4) the cost pin: 1,400 files against a 90,000-row served map (the live map's size),
#       indexed, under COST_BOUND_S, with the progress and timing lines on stderr.
# SYNTHETIC fixtures only (#1762). Slurm: this suite runs minutes (the reference scans).
#
# Run: bash monitor/watcher/test-job-precheck-scan.sh

set -uo pipefail
if [[ -z "${_JP_SCAN_TEST_REEXEC:-}" ]]; then
    export _JP_SCAN_TEST_REEXEC=1
    exec env -u NEXUS_ROOT -u NEXUS_JOB_PRECHECK_CONF -u NEXUS_JOB_PRECHECK_FAULT \
        bash "${BASH_SOURCE[0]}" "$@"
fi
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' monitor/job-precheck monitor/repo-root.sh monitor/watcher/job_precheck_scan_fixture.py \
        monitor/watcher/test-job-precheck-scan.sh
}
gp_handle "$@"
. "$_dir/_test_helpers.sh"
JP="$(cd "$_dir/.." && pwd)/job-precheck"
DRV="$_dir/job_precheck_scan_fixture.py"
PY=${NEXUS_TEST_PYTHON:-python3}
export OMP_NUM_THREADS=1 PYTHONDONTWRITEBYTECODE=1

# chosen: measured 1,400 files x 90,000 rows at about 20 s on node01 (#2075 PR); the
# pre-#2075 scan did not finish 100 files in 25 min. 120 s is the bound: a 6x margin for
# a loaded node, still 12x under the 1,500 s caller bound that produced rc 124.
COST_BOUND_S=${JP_SCAN_COST_BOUND_S:-120}

W=$(mktemp -d "${TMPDIR:-/tmp}/test-job-precheck-scan.XXXXXX") || { echo "mktemp failed" >&2; exit 2; }
trap 'rm -rf "$W"' EXIT

# (1) unit differential: 4 assertions
U=$(timeout -k 10 600 "$PY" -u "$DRV" unit "$JP" 2>&1); urc=$?
assert_eq "unit: the driver exits 0 (no mismatch)" "0" "$urc"
assert_contains "unit: deny_hit, zero mismatches" "$(grep "^UNIT deny_hit cases=[0-9]" <<<"$U")" " mismatches=0"
assert_contains "unit: text_deny, zero mismatches" "$(grep "^UNIT text_deny cases=[0-9]" <<<"$U")" " mismatches=0"
assert_contains "unit: dev_of, zero mismatches" "$(grep "^UNIT dev_of cases=[0-9]" <<<"$U")" " mismatches=0"
[[ $urc == 0 ]] || grep MISMATCH <<<"$U" >&2      # no -m: an early-exit reader (test-early-exit-reader-manifest)
# potency: each unit differential goes red on a one-token mutant of its index (3 assertions)
mutant() {   # mutant <name> <old> <new> -> $W/mut-<name> (exactly one replacement, or a FAIL)
    "$PY" - "$JP" "$W/mut-$1" "$2" "$3" <<'PY' || { printf '  FAIL: FIXTURE mutant %s did not apply\n' "$1" >&2; _th_fail; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1:
    sys.exit('pattern matches %d times' % s.count(sys.argv[3]))
open(sys.argv[2], 'w').write(s.replace(sys.argv[3], sys.argv[4]))
PY
}
mutant tie 'if best is not None and (a is None or best <= a):' 'if best is not None and (a is None or best < a):'
mutant needle 'for k in range(2, min(node[2], end - p) + 1):' 'for k in range(2, min(node[2], end - p)):'
mutant mount "            j = p.rfind('/', 0, j)" "            j = p.rfind('/', 0, j - 1)"
for m in tie:deny_hit needle:text_deny mount:dev_of; do
    MU=$(timeout -k 10 600 "$PY" -u "$DRV" unit "$W/mut-${m%%:*}" 2>&1)
    ML=$(grep "^UNIT ${m#*:} cases=[0-9]" <<<"$MU")
    # no UNIT line (a crashed driver) must not read as "caught": the stand-in contains the needle
    assert_not_contains "potency: the ${m%%:*} mutant is caught by the ${m#*:} differential" \
        "${ML:-no UNIT line, mismatches=0}" " mismatches=0"
done

# diff_tree <label> <nfiles> <nrows> : reference vs indexed on one planted tree
diff_tree() {
    local label=$1 T="$W/$1"
    timeout -k 10 600 "$PY" "$DRV" gen "$T" "$2" "$3" --plants > /dev/null 2>"$T.gen.err"
    assert_eq "$label: fixture generated" "0" "$?"
    local rr ri
    # --deadline 1200 (chosen): the precheck's default whole-run deadline is 120 s and the REFERENCE
    # is the old slow scan; on a loaded CI runner (a --jobs band) the large case ran ~220-240 s and
    # the reference ended ERROR 70 (deadline) where 10 is the verdict, then PASSED serially (FLAKY,
    # dev->main run 46695121258). The deadline is the code under test elsewhere; here it must not
    # decide a reference-vs-indexed equality. Under the outer `timeout 1500` of the reference.
    ( cd "$T/lane" && timeout -k 10 1500 "$PY" "$DRV" run "$JP" reference "$T.ref" jobs/c.sbatch --config "$T/conf" --deadline 1200 < /dev/null 2>"$T.ref.err" ); rr=$?
    ( cd "$T/lane" && timeout -k 10 600 "$PY" "$DRV" run "$JP" indexed "$T.new" jobs/c.sbatch --config "$T/conf" --deadline 1200 < /dev/null 2>"$T.new.err" ); ri=$?
    assert_eq "$label: same exit code (reference $rr)" "$rr" "$ri"
    assert_eq "$label: the reference reached a verdict (rc 10: the planted tracked hard link is a repo FAIL)" "10" "$rr"
    if cmp -s "$T.ref" "$T.new"; then
        assert_eq "$label: stdout byte-identical (reference vs indexed)" same same
    else
        assert_eq "$label: stdout byte-identical (reference vs indexed)" same differs
        diff "$T.ref" "$T.new" > "$T.diff"; sed -n 1,20p "$T.diff" >&2
    fi
    local got want
    got=$(grep -c '' "$T/expect.txt")
    assert_eq "$label: 20 planted hits expected" "20" "$got"
    while IFS= read -r want; do
        if [[ $want == LSTAT$'\t'* && $4 == over-budget ]]; then continue; fi
        assert_contains "$label: planted hit reported: ${want:0:60}" "$(cat "$T.new")" "${want#LSTAT$'\t'}"
    done < "$T/expect.txt"
    if [[ $4 == over-budget ]]; then
        # past SCAN_FILES_MAX distinct in-repo literals the scan is small=no and stops lstat-ing
        # (fail-closed, unchanged by #2075): the 2 LSTAT-tagged plants are then not reached
        assert_contains "$label: the lstat budget note (fail-closed)" "$(cat "$T.new")" \
            "relative literals in tracked code exceed the lstat budget of 20000"
    fi
}

# (2) planted tree, small: 5 + 20 = 25 assertions
diff_tree planted 30 500 under-budget
# (3) large planted tree: 5 + 18 + the budget note = 24 assertions
diff_tree large 1400 150 over-budget

# (4) cost pin: 7 assertions
T="$W/cost"
timeout -k 10 600 "$PY" "$DRV" gen "$T" 1400 90000 --plants > /dev/null 2>"$T.gen.err"
assert_eq "cost: fixture generated" "0" "$?"
t0=$(date +%s.%N)
( cd "$T/lane" && timeout -k 10 $(( COST_BOUND_S * 3 )) "$JP" jobs/c.sbatch --config "$T/conf" < /dev/null > "$T.out" 2> "$T.err" ); rc=$?
t1=$(date +%s.%N)
el=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')
echo "  cost: 1400 files x 90000 map rows: ${el}s (bound ${COST_BOUND_S}s), rc $rc"
assert_eq "cost: a verdict (rc 10, the planted repo FAIL)" "10" "$rc"
ok=$(awk -v e="$el" -v b="$COST_BOUND_S" 'BEGIN { print (e <= b) ? "yes" : "no" }')
assert_eq "cost: ${el}s <= ${COST_BOUND_S}s" "yes" "$ok"
assert_contains "cost: progress line per 200 files on stderr" "$(cat "$T.err")" "repo scan: 1400/14"
assert_contains "cost: timing summary on stderr" "$(cat "$T.err")" "jp-progress: ["
assert_contains "cost: the timing summary names the scan stage" "$(grep 'timing:' "$T.err")" " scan "
assert_not_contains "cost: progress never on stdout (the verdict channel)" "$(cat "$T.out")" "repo scan:"

# unit 4 (rc + 3 lines) + potency 3 + planted 25 + large 24 + cost 7 = 63
EXPECTED=63
_total=$(( PASS + FAIL + ${SKIP:-0} ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. An assertion did not execute.\n' \
        "$_total" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
