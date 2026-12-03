#!/usr/bin/env bash
# test-slurm-env-assert.sh — monitor/slurm-env-assert.sh, the in-job
# names-only credential assert (your-org/nexus-code#1977).
#
# Every case runs the subject under `env -i`, which is the shape of an
# `--export=NONE` job: bash default PATH, nothing from this shell. A case that
# inherited this agent shell's environment would be testing the agent, not the
# job (and the agent shell holds real credential names).
set -u
. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"

SUBJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/slurm-env-assert.sh"
[[ -x "$SUBJ" ]] || { echo "missing subject: $SUBJ" >&2; exit 1; }

_run() {   # <env assignments…> -- <args…>  → sets out, rc
    local -a ev=()
    while (( $# )) && [[ "$1" != -- ]]; do ev+=("$1"); shift; done
    shift
    out=$(env -i "${ev[@]}" /bin/bash "$SUBJ" "$@" 2>&1); rc=$?
}

echo "=== a clean job environment passes, and says it ran ==="
_run HOME=/data/proj-x LANG=C -- --self-test
assert_rc       "clean env: rc 0" "$rc" 0
assert_contains "clean env: the sentinel line names the self-test and zero names" "$out" \
    "SENTINEL slurm-env-assert self-test=ok tolerated=0 other_credential_names=0"

echo "=== PLANTED credential names refuse (each shape the predicate claims) ==="
for n in GITHUB_PAT GH_TOKEN GITHUB_TOKEN GH_CONFIG_DIR OPERATOR_GH_CONFIG_DIR \
         CLAUDE_CODE_MESSAGING_TOKEN ANTHROPIC_API_KEY FOO_API_KEY BAR_TOKEN \
         X_SECRET DB_PASSWORD BOT_PRIVATE_KEY_PATH AWS_SECRET_ACCESS_KEY SSH_AUTH_SOCK; do
    _run "$n=planted-value" --
    assert_rc       "plant $n: refused (rc 7)" "$rc" 7
    assert_contains "plant $n: …named in the sentinel" "$out" "other_credential_names=1 [$n]"
done

echo "=== ordinary names are not flagged ==="
_run HOME=/x PATH=/usr/bin:/bin SLURM_JOB_ID=1234567 TOKENIZERS_PARALLELISM=false KEYBOARD=us AUTHOR=x --
assert_rc "ordinary names: rc 0" "$rc" 0

echo "=== --allow is EXACT: the allowed name passes, anything else beside it refuses ==="
_run NEXUS_BOT_PRIVATE_KEY_PATH=/data/proj-x/k -- --allow NEXUS_BOT_PRIVATE_KEY_PATH
assert_rc       "allowed name: rc 0" "$rc" 0
assert_contains "allowed name: …counted as tolerated" "$out" "tolerated=1 [NEXUS_BOT_PRIVATE_KEY_PATH] other_credential_names=0"
_run -- --allow NEXUS_BOT_PRIVATE_KEY_PATH
assert_rc "allowed name ABSENT also passes" "$rc" 0
_run NEXUS_BOT_PRIVATE_KEY_PATH=/x GH_TOKEN=y -- --allow NEXUS_BOT_PRIVATE_KEY_PATH
assert_rc       "allowed + a 2nd name: refused" "$rc" 7
assert_contains "allowed + a 2nd name: …the 2nd is the one named" "$out" "other_credential_names=1 [GH_TOKEN]"
# The empty-first-field regression: with NO tolerated name, an unlisted name
# must land in the refused column (a `read` with IFS=tab once shifted it left).
_run FOO_API_KEY=x -- --allow NEXUS_BOT_PRIVATE_KEY_PATH
assert_contains "no tolerated + 1 unlisted: tolerated=0, the name is refused" "$out" \
    "tolerated=0 other_credential_names=1 [FOO_API_KEY]"
_run NEXUS_BOT_PRIVATE_KEY_PATH_X=x -- --allow NEXUS_BOT_PRIVATE_KEY_PATH
assert_rc "an allowed name's PREFIX does not allow a longer name" "$rc" 7

echo "=== a value is NEVER printed ==="
_run GH_TOKEN=SEA_VALUE_MUST_NOT_PRINT_1 ANTHROPIC_API_KEY=SEA_VALUE_MUST_NOT_PRINT_2 --
assert_rc           "values: refused" "$rc" 7
assert_not_contains "values: the first value is absent from all output" "$out" "SEA_VALUE_MUST_NOT_PRINT_1"
assert_not_contains "values: the second value is absent from all output" "$out" "SEA_VALUE_MUST_NOT_PRINT_2"

echo "=== usage refusals ==="
_run -- --allow 'not a name'
assert_rc "--allow with a non-name: rc 2" "$rc" 2
_run -- --bogus
assert_rc "unknown flag: rc 2" "$rc" 2

echo "=== the self-test is a POTENCY control: an impotent predicate exits 9 ==="
# Mutant of the subject with the predicate replaced by one that matches
# nothing. --self-test must catch it; without --self-test the same mutant
# passes a planted name, which is exactly what the control is for.
MUT=$(mktemp "${TMPDIR:-/tmp}/sea-mutant.XXXXXX")
sed "s/^SEA_PAT=.*/SEA_PAT='^NEVER_MATCHES_ANYTHING\$'/" "$SUBJ" > "$MUT"
assert_not_contains "mutant setup: the predicate line was replaced" "$(grep '^SEA_PAT=' "$MUT")" "GITHUB_PAT"
out=$(env -i GH_TOKEN=y /bin/bash "$MUT" --self-test 2>&1); rc=$?
assert_rc       "impotent predicate + --self-test: exit 9" "$rc" 9
assert_contains "impotent predicate + --self-test: …says so" "$out" "self-test=FAILED"
out=$(env -i GH_TOKEN=y /bin/bash "$MUT" 2>&1); rc=$?
assert_rc "impotent predicate WITHOUT --self-test passes a planted name (why the control exists)" "$rc" 0
rm -f "$MUT"

EXPECTED_ASSERTIONS=47
if (( PASS + FAIL != EXPECTED_ASSERTIONS )); then printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS" >&2; _th_fail; fi
th_summary_and_exit
