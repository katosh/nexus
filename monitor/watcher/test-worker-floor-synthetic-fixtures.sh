#!/usr/bin/env bash
# test-worker-floor-synthetic-fixtures.sh — the synthetic-fixture rule must
# reach every spawned worker, and the self-fix skill must carry the stand-in
# table a suite author consults (your-org/nexus-code#1762).
#
# WHY A TEST FOR PROSE. The rule's whole value is that it is IN the injected
# floor at the moment a worker pastes a captured pane into a fixture. The
# floor is extracted by spawn-worker.sh with an H2-bounded awk, so a rule that
# lands under the wrong heading, or after a stray `## `, is never injected
# while the file still "contains" it. This suite extracts the floor with the
# SAME awk program, read out of spawn-worker.sh rather than copied, so the
# two cannot drift apart.
#
#   W1  spawn-worker.sh's floor extraction program is found (non-vacuity)
#   W2  the extracted floor carries the rule (its issue tag and the stand-ins)
#   W3  the self-fix skill carries the stand-in table under its suite section
#   W4  the floor's own stand-in examples do not trip the leak gate's
#       sample-ID shape rows: the rule must not teach a value the gate refuses
#   W5  the extracted floor carries the sbatch-argument rule (#1778): no
#       multi-GB file as an sbatch argument, no `sbatch --wait` (#1728)
#   W6  the extracted floor carries the Slurm job-I/O rule (#1778): no
#       scratchpad/$TMPDIR in a job, the wrapper ends with the real rc
#   W7  the sbatch rule names the MEASURED mechanism (`bash -s --` + the
#       Falcon LSM reading the first positional) and the remedies (a FILE,
#       a python shebang), says the wrapper DROPS exported env, and does
#       NOT prescribe `--export=NAME=…` (unverified through the wrapper).
#       The Falcon attribution is INFERENCE in the source report, so the floor
#       must say so, and must not offer the unmeasured "pass the DIRECTORY"
#       (bundle 22, skeptic F1 on PR #1784)
#   W8  the floor says $TMPDIR is per agent only when a launcher set it,
#       and prescribes mktemp names (bundle 21)
#   W9  the floor says a success-only wait never wakes on an abort and
#       names the failure arm (bundle 21)
#   W7b the floor prescribes a BARE `--export=NONE` and the in-job
#       names-only assert (slurm-env-assert.sh), and W7 exempts only that
#       exact token (#1977)
#   W10 the floor says to do read-only aggregation in Python or a script
#       FILE, never a `bash -c '<script>'`, and to hand that rule to
#       in-process sub-agents (bundle 22)
#
# Operator request 2026-11-11: the floor keeps only the always-applies rules.
# The Slurm job-script traps (W5 argument, W6, W7, W7b), the success-only wait
# (W9) and the `bash -c` rule (W10) moved VERBATIM to the on-demand page
# reference/on-demand.md, which the floor names by section. Those assertions
# now read the PAGE; W5 still requires the floor to keep #1778 and the
# shared-chaperon `sbatch --wait` rule; W11 requires the floor to point at the
# page's Slurm section.
#
# Run: bash monitor/watcher/test-worker-floor-synthetic-fixtures.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail
export LC_ALL=C

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
SRC_ROOT=$(cd "$_test_dir/../.." && pwd)
SPAWN="$SRC_ROOT/monitor/spawn-worker.sh"
FLOOR_FILE="$SRC_ROOT/skills/nexus.worker-defaults/SKILL.md"
SELFFIX="$SRC_ROOT/skills/nexus.self-fix/SKILL.md"
MAP="$SRC_ROOT/monitor/public-mirror/mapping.tsv"
PAGE_FILE="$SRC_ROOT/skills/nexus.worker-defaults/reference/on-demand.md"

PASS=0; FAIL=0
pass(){ printf '  PASS: %s\n' "$1"; _th_pass; }
fail(){ printf '  FAIL: %s\n' "$1" >&2; _th_fail; }

for f in "$SPAWN" "$FLOOR_FILE" "$SELFFIX" "$PAGE_FILE"; do
    [ -r "$f" ] || { echo "missing $f" >&2; exit 1; }
done

# The awk program between `floor_body=$(awk '` and the closing `' "$FLOOR_FILE")`.
prog=$(awk '
  /^floor_body=\$\(awk '\''$/ { on=1; next }
  on && /^'\'' "\$FLOOR_FILE"\)$/ { exit }
  on { print }
' "$SPAWN")
if grep -q 'Worker floor' <<<"$prog"; then
    pass "W1: spawn-worker.sh's floor extraction program found"
else
    fail "W1: could not read the floor extraction program out of spawn-worker.sh"
fi

floor=$(awk "$prog" "$FLOOR_FILE")
page=$(cat "$PAGE_FILE")
if grep -qF '#1762' <<<"$floor" && grep -qF 'SAMPLE_A' <<<"$floor" \
   && grep -qF 'SYNTHETIC stand-ins' <<<"$floor"; then
    pass "W2: the injected floor carries the synthetic-fixture rule"
else
    fail "W2: the synthetic-fixture rule is not in the floor spawn-worker.sh injects"
fi

section=$(awk '
  /^## Writing a test suite here/ { on=1; next }
  on && /^## /                    { exit }
  on                              { print }
' "$SELFFIX")
if grep -qF '#1762' <<<"$section" && grep -qE '^\| sample ID \|' <<<"$section" \
   && grep -qE '^\| hostname \|' <<<"$section"; then
    pass "W3: the self-fix suite-writing section carries the stand-in table"
else
    fail "W3: the stand-in table is missing from the self-fix suite-writing section"
fi

# W4: the stand-ins the floor and table recommend, against the deny rows that
# are SHAPES (a regex class), read from the dictionary at run time. Value rows
# cannot match these nonsense stand-ins, and naming them here would publish
# them. A missing dictionary (a fresh operator's clone) is reported, not
# skipped: the assertion count below stays exact either way.
if [ -r "$MAP" ]; then
    shapes=$(awk -F'\t' '$1=="deny" && $2 ~ /[[{]/ {print $2}' "$MAP" | paste -sd'|')
    stand=$( { printf '%s\n' "$floor"; printf '%s\n' "$section"; } \
             | grep -oE 'SAMPLE_[A-Z]|proj-x|node01|1234567|192\.0\.2\.[0-9]+' | sort -u)
    if [ -z "$stand" ]; then
        fail "W4: no stand-in values found to check — the extraction above read nothing"
    elif [ -n "$shapes" ] && grep -qiE -e "$shapes" <<<"$stand"; then
        fail "W4: a recommended stand-in matches a leak-gate shape row"
    else
        pass "W4: none of the $(grep -c . <<<"$stand") recommended stand-ins trips a leak-gate shape row"
    fi
else
    pass "W4: no mapping.tsv in this clone — shape rows not checkable here (reported, not skipped)"
fi

# W5: the same extraction, for the Slurm launch rule (your-org/nexus-code#1778).
if grep -qF '#1778' <<<"$floor" && grep -qF 'sbatch` ARGUMENT' <<<"$page" \
   && grep -qF 'sbatch --wait' <<<"$floor" && grep -qF 'timeout -k 60' <<<"$floor"; then
    pass "W5: the floor keeps #1778, no --wait and the timeout bound; the page carries the sbatch-argument rule"
else
    fail "W5: the sbatch-argument rule is not in the floor spawn-worker.sh injects"
fi

# W6: the job-I/O / honest-exit rule, same extraction (your-org/nexus-code#1778).
if grep -qF 'must not read or write the session scratchpad' <<<"$page" \
   && grep -qF 'COMPLETED 0:0' <<<"$page" && grep -qF '/loc/scratch' <<<"$page"; then
    pass "W6: the on-demand page carries the Slurm job-I/O / real-rc rule"
else
    fail "W6: the Slurm job-I/O rule is not in the on-demand page"
fi

# W7: the mechanism and the remedies, not the first (wrong) account. The
# source report's own workaround was `--export=NAME=path`, and a separate
# measurement found the wrapper drops exported env, so the floor must not
# hand it out as the fix.
both="$floor
$page"
if grep -qF 'bash -s -- <args>' <<<"$page" && grep -qF 'Falcon' <<<"$page" \
   && grep -qF 'FIRST POSITIONAL' <<<"$page" && grep -qF 'python-shebang' <<<"$page" \
   && grep -qF 'DROPS the submitting shell' <<<"$page" && grep -qF 'UNVERIFIED' <<<"$page" \
   && grep -qF 'BY INFERENCE' <<<"$page" && ! grep -qF 'pass the DIRECTORY' <<<"$both" \
   && ! grep -qF -e '--export=' <<<"${both//'`--export=NONE`'/}"; then
    pass "W7: the sbatch rule names the measured mechanism and remedies, and prescribes no --export= but bare NONE"
else
    fail "W7: the sbatch rule lacks the mechanism/remedy wording, or prescribes an --export= other than bare NONE"
fi
# W7b (#1977): a BARE `--export=NONE` is the one measured-working form through
# the sandbox wrapper (`NONE,VAR` and any PATH export are refused), so it is the
# only one W7 exempts; the floor must carry it with the in-job names-only assert.
if grep -qF '`--export=NONE`' <<<"$page" && grep -qF 'slurm-env-assert.sh --self-test' <<<"$page" \
   && grep -qF 'never values' <<<"$page"; then
    pass "W7b: the page prescribes bare --export=NONE plus the in-job names-only assert"
else
    fail "W7b: the page lacks the bare --export=NONE rule or the slurm-env-assert step"
fi

# W8: per-agent TMPDIR, and the mktemp rule for what it cannot cover.
if grep -qF 'PER AGENT only if a launcher set it' <<<"$floor" && grep -qF 'agent-<window>' <<<"$floor" \
   && grep -qF 'mktemp "${TMPDIR:?}/' <<<"$floor"; then
    pass "W8: the floor carries the per-agent TMPDIR rule and the mktemp remedy"
else
    fail "W8: the per-agent TMPDIR rule is not in the injected floor"
fi

# W9: the success-only wait.
if grep -qF 'matches only the SUCCESS line never wakes on an abort' <<<"$page" \
   && grep -qF -e '--fail-pattern' <<<"$page"; then
    pass "W9: the page carries the success-only-wait rule and names --fail-pattern"
else
    fail "W9: the success-only-wait rule is not in the on-demand page"
fi

# W10: the `bash -c` permission-dialog rule (bundle 22).
if grep -qF 'never in a' <<<"$page" && grep -qF "\`bash -c '<script>'\`" <<<"$page" \
   && grep -qF 'PERMISSION DIALOG' <<<"$page" && grep -qF 'in-process' <<<"$page" \
   && grep -qF 'sub-agent' <<<"$page" && grep -qF 'bash "$f"' <<<"$page"; then
    pass "W10: the page carries the bash -c / Python-aggregation rule and the sub-agent hand-off"
else
    fail "W10: the bash -c / Python-aggregation rule is not in the on-demand page"
fi

# THE ASSERTION TOTAL IS EXACT: an assertion that silently stops running (a
# section that aborted, a loop over an empty set) is a red, not a smaller green.
# W11: the floor sends a job-script author to the page's Slurm section, and
# the section exists (a pointer to nothing is the moved rule deleted).
if grep -qF 'reference/on-demand.md' <<<"$floor" && grep -qF 'Read **Slurm** on demand' <<<"$floor" \
   && grep -qxF '## Slurm' "$PAGE_FILE"; then
    pass "W11: the floor points job-script authors at the on-demand Slurm section, which exists"
else
    fail "W11: the floor's Slurm pointer or the page's ## Slurm section is missing"
fi

EXPECTED=12   # +1: W7b (#1977); +1: W11 (on-demand page)
if (( PASS + FAIL != EXPECTED )); then
    printf '  FAIL: assertion census %d != EXPECTED %d — an assertion did not run, or one was added without updating EXPECTED\n' \
        "$(( PASS + FAIL ))" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
