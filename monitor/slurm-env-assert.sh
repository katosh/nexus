#!/bin/bash
# monitor/slurm-env-assert.sh — IN-JOB, NAMES-ONLY credential assert for a
# Slurm job (your-org/nexus-code#1977).
#
# WHY. `sbatch` defaults to `--export=ALL`, and an agent shell holds
# credentials and credential paths. Slurm keeps the exported environment in its
# job record, and any step that dumps `env` writes it into a log. Submit with
# `--export=NONE`, then run this as the job's FIRST step to prove what the job
# actually received. Measured on the reference sandbox (#1977 thread): its
# wrapper drops the submitting shell's own variables in both modes but INJECTS
# names from the sandbox config; under `--export=NONE` one name remains. A
# zero-names rule therefore refuses every job, and the honest form is an EXACT
# allowlist the job author states with `--allow`.
#
# WHAT IT PRINTS: variable NAMES only, never a value. It reads the name list
# with the `compgen -e` builtin and matches with `[[ =~ ]]`, so it needs no
# external tool: under `--export=NONE` PATH is the bash default, and nothing
# here depends on it. Call it BY ABSOLUTE PATH from the job.
#
# Usage (inside the job):
#   /abs/path/monitor/slurm-env-assert.sh [--allow NAME]... [--self-test]
#
#   --allow NAME   tolerate this exact credential-shaped name (repeatable).
#                  Present or absent, both pass. Never `unset` a name to pass.
#   --self-test    POTENCY CONTROL first: plant a credential-shaped name in a
#                  child and require the predicate to flag it, then assert the
#                  real environment. A predicate that cannot see a plant has
#                  vouched for nothing, so its failure is its own exit code.
#
# Exit codes:
#   0  every credential-shaped name is on the allowlist
#   7  REFUSED: a credential-shaped name not on the allowlist is present
#   9  the --self-test plant was NOT flagged (the predicate is impotent here)
#   2  usage
#
# The predicate errs toward FLAGGING (a non-secret `CLAUDE_CODE_*` name is
# flagged): a false flag costs one `--allow`, a miss costs a credential in a
# job record. Output is one `SENTINEL slurm-env-assert …` line, so a job log
# shows that the step ran and what it saw, and a `REFUSED:` line on exit 7.
set -u

# Credential-shaped NAME predicate (anchored, extended regex).
SEA_PAT='^(GITHUB_PAT|GH_TOKEN|GITHUB_TOKEN|GH_CONFIG_DIR|.+_GH_CONFIG_DIR|SSH_AUTH_SOCK|CLAUDE_CODE_.+|ANTHROPIC_.+|.+_API_KEY|.+_TOKEN|.+_SECRET|.+_SECRET_.+|.*PASSWORD.*|.*PASSWD.*|.+_PAT|.*PRIVATE_KEY.*|.+_CREDENTIALS?|.+_ACCESS_KEY.*|AWS_SESSION_TOKEN)$'

usage() { sed -n '/^# Usage/,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

allow=" "
self_test=0
while (( $# > 0 )); do
    case "$1" in
        --allow)
            [[ $# -ge 2 && "$2" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] \
                || { echo "slurm-env-assert: --allow needs a variable NAME" >&2; exit 2; }
            allow+="$2 "; shift 2 ;;
        --self-test) self_test=1; shift ;;
        -h|--help) usage ;;
        *) echo "slurm-env-assert: unknown argument: ${1:0:40}" >&2; exit 2 ;;
    esac
done

# _sea_scan → sets globals `tol` and `bad` (space-separated names) for the
# CURRENT env. Globals, not a printed tab-separated pair: `read` with a
# whitespace IFS COLLAPSES an empty leading field, so "no tolerated names"
# shifted every unlisted name into the tolerated column and the assert passed
# a planted name (caught by this file's own plant while it was written).
_sea_scan() {
    local n
    tol=""; bad=""
    while IFS= read -r n; do
        [[ "$n" =~ $SEA_PAT ]] || continue
        if [[ "$allow" == *" $n "* ]]; then tol+="$n "; else bad+="$n "; fi
    done < <(compgen -e)
    tol="${tol% }"; bad="${bad% }"
}

if (( self_test )); then
    # The plant lives only in a child's environment; its value is a fixed
    # non-secret string. The child re-runs the scan with this same predicate.
    plant_out=$(SEA_SELFTEST_PLANT_TOKEN=planted "$BASH" -c '
        SEA_PAT=$1; allow=" "
        while IFS= read -r n; do
            [[ "$n" =~ $SEA_PAT ]] && [[ "$n" == SEA_SELFTEST_PLANT_TOKEN ]] && echo flagged
        done < <(compgen -e)' _ "$SEA_PAT")
    if [[ "$plant_out" != flagged ]]; then
        echo "SENTINEL slurm-env-assert self-test=FAILED"
        echo "REFUSED: the planted name SEA_SELFTEST_PLANT_TOKEN was not flagged; this check cannot vouch for the job's environment"
        exit 9
    fi
fi

_sea_scan
nt=0; nb=0
[[ -n "$tol" ]] && { set -f; nt=$(set -- $tol; echo $#); set +f; }
[[ -n "$bad" ]] && { set -f; nb=$(set -- $bad; echo $#); set +f; }
st=""; (( self_test )) && st=" self-test=ok"
echo "SENTINEL slurm-env-assert${st} tolerated=$nt${tol:+ [$tol]} other_credential_names=$nb${bad:+ [$bad]}"
if (( nb > 0 )); then
    echo "REFUSED: credential-shaped variable names outside the --allow list are present (names above, values never printed)"
    exit 7
fi
exit 0
