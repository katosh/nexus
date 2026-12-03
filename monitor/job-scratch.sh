#!/bin/bash
# monitor/job-scratch.sh — a NAMED subdirectory of a Slurm job's node-local
# scratch, created and removed without ever touching the job's scratch root.
#
# WHY. In this sandbox `/loc/scratch/$SLURM_JOB_ID` is provisioned per job and
# the chaperon keeps its own per-job contents there. Lanes ended jobs with
# `rm -rf /loc/scratch/$SLURM_JOB_ID` (or `rm -rf "$S"` with S set to it) and
# deleted the chaperon's files along with their own. Work in a subdirectory
# this helper made, and remove only that.
#
# Usage (inside a job, by absolute path):
#   d=$(job-scratch.sh create <name>) || exit 3   # prints the new directory
#   …work in "$d"…
#   job-scratch.sh remove <name>                  # removes ONLY that subdir
#   job-scratch.sh lint <file>…                   # flag rm -r on a bare job root
#
#   <name>   [A-Za-z0-9._-]+, not `.` or `..`, no `/`.
#   create   REFUSES if <name> already exists (a stale or foreign directory is
#            not silently adopted), writes an owner marker inside it.
#   remove   removes <root>/<job>/<name> only when it is a real directory (not
#            a symlink) whose owner marker names THIS job and THIS name.
#   lint     prints `file:line: text` for every `rm -r…` whose target is the
#            bare job root: `/loc/scratch/$SLURM_JOB_ID` (braced or quoted, with
#            or without a trailing `/` or `/*`), or a variable assigned exactly
#            that value in the same file. BOUNDARY: one assignment hop in one
#            file; a root passed through a function argument or another file
#            is not seen.
#
# Environment: SLURM_JOB_ID (required for create/remove); JOB_SCRATCH_ROOT
# overrides the root `/loc/scratch` (tests only).
#
# Exit codes: 0 ok · 1 lint found offenders · 2 usage · 3 not in a job, or the
# job root is missing / not writable · 4 create: <name> already exists ·
# 5 remove: not a directory this helper created for this job (no or foreign
# marker, a symlink, or outside the root) · 6 remove: <name> does not exist.
set -u
ROOT="${JOB_SCRATCH_ROOT:-/loc/scratch}"
MARK=.job-scratch-owner

die() { echo "job-scratch: $2" >&2; exit "$1"; }
_name_ok() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != . && "$1" != .. ]]; }
_job_base() {
    [[ -n "${SLURM_JOB_ID:-}" && "$SLURM_JOB_ID" =~ ^[0-9]+(_[0-9]+)?$ ]] \
        || die 3 "not inside a Slurm job (SLURM_JOB_ID unset or malformed)"
    BASE="$ROOT/$SLURM_JOB_ID"
    [[ -d "$BASE" && ! -L "$BASE" ]] || die 3 "job scratch root $BASE does not exist (or is a symlink)"
    [[ -w "$BASE" ]] || die 3 "job scratch root $BASE is not writable"
}

# The lint. A target is the bare root when, after stripping quotes and braces,
# it is /loc/scratch/$SLURM_JOB_ID, optionally followed by `/` or `/*`.
_bare_re='^/loc/scratch/\$SLURM_JOB_ID(/|/\*)?$'
# Regexes live in VARIABLES: an inline `[[ =~ ]]` holding `(`, `|` or `;` is
# parsed as shell grammar first.
_rm_re='(^|[;&|({[:space:]])rm[[:space:]]'
_assign_re='^[[:space:]]*(export[[:space:]]+|local[[:space:]]+|readonly[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=([^[:space:];]+)[[:space:]]*(;|$|#)'
_var_re='^\$([A-Za-z_][A-Za-z0-9_]*)(/|/\*)?$'
_lint_file() {
    local f="$1" n=0 line vars=" " v t norm hit
    # Words are split but never GLOBBED: `rm -rf /loc/scratch/$SLURM_JOB_ID/*`
    # must be read as text, not expanded against this host's filesystem.
    local -; set -f
    # pass 1: variables assigned exactly the bare root
    while IFS= read -r line; do
        if [[ "$line" =~ $_assign_re ]]; then
            v=${BASH_REMATCH[2]}; t=${BASH_REMATCH[3]}
            norm=${t//\"/}; norm=${norm//\'/}; norm=${norm//\{/}; norm=${norm//\}/}
            [[ "$norm" =~ $_bare_re ]] && vars+="$v "
        fi
    done < "$f"
    # pass 2: rm with a recursive flag, each word checked
    while IFS= read -r line; do
        n=$((n + 1))
        [[ "$line" =~ $_rm_re ]] || continue
        local seg=${line#*rm } rec=0 w
        hit=0
        for w in $seg; do
            case "$w" in
                ';'*|'&&'*|'||'*|'|'*) break ;;
                --recursive) rec=1; continue ;;
                --*) continue ;;
                -*) [[ "$w" == *[rR]* ]] && rec=1; continue ;;
            esac
            norm=${w//\"/}; norm=${norm//\'/}; norm=${norm//\{/}; norm=${norm//\}/}; norm=${norm%;}
            if [[ "$norm" =~ $_bare_re ]]; then hit=1; fi
            if [[ "$norm" =~ $_var_re ]] && [[ "$vars" == *" ${BASH_REMATCH[1]} "* ]]; then hit=1; fi
        done
        (( rec && hit )) && printf '%s:%d: %s\n' "$f" "$n" "$line"
    done < "$f"
    return 0
}

cmd="${1:-}"; shift || true
case "$cmd" in
    create)
        [[ $# -eq 1 ]] && _name_ok "$1" || die 2 "usage: create <name>  ([A-Za-z0-9._-]+, not . or ..)"
        _job_base
        d="$BASE/$1"
        [[ -e "$d" || -L "$d" ]] && die 4 "$d already exists: refusing to adopt it (pick a new name)"
        mkdir -- "$d" || die 3 "could not create $d"
        printf 'job=%s name=%s\n' "$SLURM_JOB_ID" "$1" > "$d/$MARK" || die 3 "could not write the owner marker in $d"
        printf '%s\n' "$d" ;;
    remove)
        [[ $# -eq 1 ]] && _name_ok "$1" || die 2 "usage: remove <name>  ([A-Za-z0-9._-]+, not . or ..)"
        _job_base
        d="$BASE/$1"
        [[ -e "$d" || -L "$d" ]] || die 6 "$d does not exist"
        [[ -d "$d" && ! -L "$d" ]] || die 5 "$d is not a real directory: not removed"
        [[ "$(readlink -f -- "$d")" == "$(readlink -f -- "$BASE")/$1" ]] || die 5 "$d resolves outside $BASE: not removed"
        [[ "$(cat -- "$d/$MARK" 2>/dev/null)" == "job=$SLURM_JOB_ID name=$1" ]] \
            || die 5 "$d carries no owner marker for job $SLURM_JOB_ID: not created by this helper here, not removed"
        rm -rf -- "$d" || die 5 "rm failed on $d" ;;
    lint)
        [[ $# -ge 1 ]] || die 2 "usage: lint <file>…"
        out=""
        for f in "$@"; do
            [[ -f "$f" ]] || die 2 "lint: not a file: $f"
            out+=$(_lint_file "$f")$'\n'
        done
        out=$(printf '%s' "$out" | grep . || true)
        [[ -z "$out" ]] && exit 0
        printf '%s\n' "$out"
        echo "job-scratch lint: rm -r on the BARE job scratch root deletes the chaperon's per-job files. Use job-scratch.sh create/remove <name>." >&2
        exit 1 ;;
    *) die 2 "usage: job-scratch.sh create|remove <name> | lint <file>…" ;;
esac
