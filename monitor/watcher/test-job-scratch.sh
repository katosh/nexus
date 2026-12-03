#!/usr/bin/env bash
# test-job-scratch.sh — monitor/job-scratch.sh (bundle 49, orchestrator: lanes
# ended jobs with `rm -rf /loc/scratch/$SLURM_JOB_ID` and deleted the sandbox
# chaperon's per-job contents). Two halves:
#   HELPER  create refuses an existing name, remove touches only a marked
#           subdir of THIS job, and the job root and a sibling survive.
#   LINT    planted offenders are flagged (positive control), the helper's own
#           prescribed forms are not, and no tracked shell file carries the
#           construct. Population (declared for `ng guards-for-diff`): every
#           tracked shell-ish file, since a job script anywhere can add it.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=monitor/watcher/_test_helpers.sh
. "$_test_dir/_test_helpers.sh"
REPO_ROOT=$(cd "$_test_dir/../.." && pwd)
SUBJ="$REPO_ROOT/monitor/job-scratch.sh"

_js_population() { ( cd "$REPO_ROOT" && git ls-files -- '*.sh' '*.sbatch' 'monitor/ng' ); }
# shellcheck disable=SC1091
. "$_test_dir/../_guard_population.sh"
gp_population() { _js_population; printf '%s\n' monitor/job-scratch.sh; }
gp_handle "$@"

W=$(mktemp -d "${TMPDIR:-/tmp}/jobscratch.XXXXXX"); trap 'rm -rf "$W"' EXIT
JR="$W/loc"; mkdir -p "$JR/1234567"
printf 'chaperon\n' > "$JR/1234567/chaperon-owned.file"   # what a bare rm -rf destroyed
_js() { out=$(env -i PATH=/usr/bin:/bin JOB_SCRATCH_ROOT="$JR" "$@" /bin/bash "$SUBJ" "${ARGS[@]}" 2>&1); rc=$?; }

echo "=== helper: create / remove ==="
ARGS=(create mg); _js SLURM_JOB_ID=1234567
assert_rc "create: rc 0" "$rc" 0
assert_eq "create: prints the new subdir" "$out" "$JR/1234567/mg"
assert_eq "create: writes the owner marker" "$(cat "$JR/1234567/mg/.job-scratch-owner")" "job=1234567 name=mg"
ARGS=(create mg); _js SLURM_JOB_ID=1234567
assert_rc "create: an EXISTING name is refused (4)" "$rc" 4
printf 'x\n' > "$JR/1234567/mg/work.dat"
mkdir "$JR/1234567/sibling"; printf 'keep\n' > "$JR/1234567/sibling/f"
ARGS=(remove mg); _js SLURM_JOB_ID=1234567
assert_rc "remove: rc 0" "$rc" 0
assert_eq "remove: the subdir is gone" "$([[ -e $JR/1234567/mg ]] && echo present || echo gone)" "gone"
assert_eq "remove: the job root survives" "$([[ -d $JR/1234567 ]] && echo yes)" "yes"
assert_eq "remove: the chaperon's file survives" "$(cat "$JR/1234567/chaperon-owned.file")" "chaperon"
assert_eq "remove: an unmarked sibling survives" "$(cat "$JR/1234567/sibling/f")" "keep"
ARGS=(remove sibling); _js SLURM_JOB_ID=1234567
assert_rc "remove: an UNMARKED dir is refused (5)" "$rc" 5
assert_eq "remove: …and left intact" "$(cat "$JR/1234567/sibling/f")" "keep"
mkdir -p "$JR/7654321"; ARGS=(create other); _js SLURM_JOB_ID=7654321
cp "$JR/7654321/other/.job-scratch-owner" "$JR/1234567/sibling/.job-scratch-owner"
ARGS=(remove sibling); _js SLURM_JOB_ID=1234567
assert_rc "remove: a marker for ANOTHER job/name is refused (5)" "$rc" 5
ln -s "$JR/1234567/sibling" "$JR/1234567/lnk"
ARGS=(remove lnk); _js SLURM_JOB_ID=1234567
assert_rc "remove: a symlink is refused (5)" "$rc" 5
ARGS=(remove nope); _js SLURM_JOB_ID=1234567
assert_rc "remove: an absent name is 6" "$rc" 6
for bad in '' . .. 'a/b' '../1234567'; do
    ARGS=(create "$bad"); _js SLURM_JOB_ID=1234567
    assert_rc "create: name [$bad] is a usage error (2)" "$rc" 2
    ARGS=(remove "$bad"); _js SLURM_JOB_ID=1234567
    assert_rc "remove: name [$bad] is a usage error (2), the root untouched" "$rc" 2
done
assert_eq "after every bad name: the chaperon's file still survives" "$(cat "$JR/1234567/chaperon-owned.file")" "chaperon"
ARGS=(create mg); _js
assert_rc "create outside a job (no SLURM_JOB_ID): 3" "$rc" 3
ARGS=(create mg); _js SLURM_JOB_ID=9999999
assert_rc "create when the job root does not exist: 3" "$rc" 3

echo "=== lint: positive control (planted offenders) ==="
P="$W/planted.sh"
cat > "$P" <<'FIX'
rm -rf /loc/scratch/$SLURM_JOB_ID
rm -rf "/loc/scratch/${SLURM_JOB_ID}/"
rm -r -f /loc/scratch/$SLURM_JOB_ID/*
S=/loc/scratch/$SLURM_JOB_ID
rm -rf "$S"
cd /x && rm --recursive --force "${S}"
rm -rf /loc/scratch/$SLURM_JOB_ID/mg
rm -f /loc/scratch/$SLURM_JOB_ID/.lock
T=/loc/scratch/$SLURM_JOB_ID/mg
rm -rf "$T"
echo "rm -rf /loc/scratch/$SLURM_JOB_ID is wrong"
FIX
hits=$(/bin/bash "$SUBJ" lint "$P" 2>/dev/null); lrc=$?
assert_rc "lint on the planted file: rc 1" "$lrc" 1
for ln in 1 2 3 5 6; do assert_contains "lint flags planted line $ln" "$hits" "planted.sh:$ln:"; done
for ln in 7 8 10 11; do assert_not_contains "lint does NOT flag line $ln (a named subdir, no -r, a subdir variable, or an echo)" "$hits" "planted.sh:$ln:"; done
assert_eq "lint: exactly 5 offenders" "$(printf '%s\n' "$hits" | grep -c "^$P:")" "5"   # ^-anchored: one offender per output line
# THE GLOB DEFECT, made observable (ncbundle49-sk F2). The lint splits a line
# into words; without `set -f` each word is also GLOBBED against the lint's
# CWD. A literal `/loc/scratch/$SLURM_JOB_ID/*` almost never matches anything,
# so the earlier assertion here (grepping the output for a host path) could not
# fail, and inside a Slurm job it MISFIRED: TMPDIR, hence $P, sat under
# /loc/scratch. The word that CAN be globbed is `"$S"/*`: its quotes are
# literal after splitting, so it matches a directory literally named `"$S"`.
# Plant that directory in a cwd this test owns: with globbing the word becomes
# `"$S"/planted-file`, no longer the bare-root variable, and the line is
# silently NOT flagged. A mutant that drops `set -f` reddens exactly this case.
G="$W/glob-cwd"; mkdir -p "$G/\"\$S\""; : > "$G/\"\$S\"/planted-file"
GP="$W/glob-planted.sh"
printf '%s\n' 'S=/loc/scratch/$SLURM_JOB_ID' 'rm -rf "$S"/*' > "$GP"
ghits=$(cd "$G" && /bin/bash "$SUBJ" lint "$GP" 2>/dev/null)
assert_eq "glob setup: the cwd really holds a directory named \"\$S\" with a file" "$(ls "$G/\"\$S\"")" "planted-file"
assert_contains "lint flags rm -rf \"\$S\"/* even where that word WOULD glob-match (words are never globbed)" "$ghits" "glob-planted.sh:2:"

echo "=== lint: the tracked corpus ==="
n=0; all=""
while IFS= read -r f; do
    [[ -n "$f" && -f "$REPO_ROOT/$f" ]] || continue
    # The two files that QUOTE the construct to teach or test it.
    [[ "$f" == monitor/watcher/test-job-scratch.sh || "$f" == monitor/job-scratch.sh ]] && continue
    n=$((n + 1))
    h=$(cd "$REPO_ROOT" && /bin/bash "$SUBJ" lint "$f" 2>/dev/null) && continue
    all+="$h"$'\n'
done < <(_js_population)
assert_eq "corpus is non-vacuous (>= 300 files)" "$(( n >= 300 ))" "1"
assert_eq "no tracked file runs rm -r on a bare /loc/scratch/\$SLURM_JOB_ID${all:+ — offenders:
$all}" "$(printf '%s' "$all" | grep -c . || true)" "0"

EXPECTED_ASSERTIONS=42
if (( PASS + FAIL != EXPECTED_ASSERTIONS )); then printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS" >&2; _th_fail; fi
th_summary_and_exit
