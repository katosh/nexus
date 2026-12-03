#!/usr/bin/env bash
# secrets-guard.sh — refuse any TRACKED path under secrets/ other than the (your-org/nexus-code#1915)
# template README and the .gitignore.
#
#   Usage: secrets-guard.sh [--ref <rev>] [<repo-dir>]     (default: the repo
#          containing this script, read from its INDEX — i.e. what you are about
#          to commit, untracked files excluded)
#
#   --ref <rev>   read the tree of <rev> instead of the index (CI: HEAD, the
#                 merge preview of the PR)
#
# secrets/ holds local key material, one subdir per consumer (see
# secrets/README.md). Two ignore files keep it out of git — the root
# .gitignore and secrets/.gitignore — and both can be defeated in one command
# (`git add -f`, or a deleted/edited ignore file). This is the check that does
# not depend on either: it reads what git ACTUALLY tracks.
#
# The allowlist is exact: secrets/.gitignore and secrets/README.md. Anything
# else whose first path component is `secrets`, compared CASE-INSENSITIVELY
# (a `Secrets/key.pem` lands in the same directory on a case-insensitive
# filesystem), is refused, and named — by path only; this script never reads
# a tracked file's contents.
#
# Exit codes (fail CLOSED — a git error is never a pass):
#   0  clean
#   1  offending tracked path(s), listed on stderr
#   2  usage error, or git could not be asked (not a repo, unknown rev)

set -uo pipefail

ref=""
dir=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ref)   [[ -n "${2:-}" ]] || { echo "secrets-guard: --ref needs a value" >&2; exit 2; }
                 ref="$2"; shift 2 ;;
        --ref=*) ref="${1#--ref=}"; shift ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*)      echo "secrets-guard: unknown option: $1" >&2; exit 2 ;;
        *)       [[ -z "$dir" ]] || { echo "secrets-guard: one repo dir only" >&2; exit 2; }
                 dir="$1"; shift ;;
    esac
done
[[ -n "$dir" ]] || dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The repo must be DIR itself, not an enclosing one: `git -C <non-repo>` walks
# up and would answer about the parent at rc 0 (CLAUDE.md, REPO-WALKUP).
top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) \
    || { echo "secrets-guard: not a git repository: $dir" >&2; exit 2; }
want=$(cd "$dir" 2>/dev/null && pwd -P) || { echo "secrets-guard: unreadable: $dir" >&2; exit 2; }
[[ "$(cd "$top" && pwd -P)" == "$want" ]] \
    || { echo "secrets-guard: $dir is not a repository ROOT (enclosing repo: $top)" >&2; exit 2; }

list=$(mktemp "${TMPDIR:-/tmp}/secrets-guard.XXXXXX") || { echo "secrets-guard: mktemp failed" >&2; exit 2; }
trap 'rm -f "$list"' EXIT

# Enumerate WITHOUT a pathspec and filter afterwards: a pathspec glob is a
# confident zero under ls-tree and crosses '/' under ls-files (CLAUDE.md,
# LSTREE-PATHSPEC / PATHSPEC-GLOB-DEPTH). NUL-delimited so no name can hide.
if [[ -n "$ref" ]]; then
    git -C "$dir" rev-parse -q --verify "${ref}^{tree}" >/dev/null \
        || { echo "secrets-guard: unknown rev: $ref" >&2; exit 2; }
    git -C "$dir" ls-tree -r -z --name-only "$ref" > "$list" \
        || { echo "secrets-guard: git ls-tree failed for $ref" >&2; exit 2; }
    what="tree of $ref"
else
    git -C "$dir" ls-files -z > "$list" \
        || { echo "secrets-guard: git ls-files failed" >&2; exit 2; }
    what="index"
fi

total=0
bad=()
while IFS= read -r -d '' p; do
    total=$((total + 1))
    first="${p%%/*}"
    [[ "$first" != "$p" ]] || continue                 # a top-level FILE, not a dir
    [[ "${first,,}" == "secrets" ]] || continue
    case "$p" in
        secrets/.gitignore|secrets/README.md) ;;
        *) bad+=("$p") ;;
    esac
done < "$list"

# A repository that tracks nothing is not "clean", it is a probe that saw
# nothing (an empty index from a broken checkout reads exactly like this).
(( total > 0 )) || { echo "secrets-guard: $what lists ZERO tracked paths — refusing to call that clean" >&2; exit 2; }

if (( ${#bad[@]} )); then
    echo "secrets-guard: REFUSED — ${#bad[@]} tracked path(s) under secrets/ ($what):" >&2
    printf '  %s\n' "${bad[@]}" >&2
    echo "secrets-guard: only secrets/README.md (the generic template) and secrets/.gitignore may be tracked." >&2
    echo "secrets-guard: untrack with 'git rm --cached -- <path>'; if it was ever pushed, ROTATE the secret — history keeps it." >&2
    exit 1
fi
echo "secrets-guard: OK — $total tracked paths in the $what, none under secrets/ beyond the template"
