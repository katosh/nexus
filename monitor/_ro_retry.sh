#!/usr/bin/env bash
# _ro_retry.sh — ride out a SHORT read-only blip of the project tree in a nexus
# state write (your-org/nexus-code#1905). Sourced; defines functions only.
#
# WHY. The sandbox mount guard now repairs a lost project bind within about one
# guard interval (5 s), and during that window every write by path fails with
# EROFS. Operator rule, 2026-10-21: blips "will become common", the watcher may
# report them, but "things should not break if it gets fixed immediately". So a
# state write that lands in a blip waits and retries instead of failing.
#
# WHAT IS RETRIED, AND WHAT IS NOT. Only a failure whose target directory is
# READ-ONLY right now: a fresh create in that directory fails with EROFS
# ("Read-only file system", read under LC_ALL=C). Every other failure (EACCES,
# ENOSPC, a missing directory, a bug in the command) returns at once with the
# command's own rc. So retry cannot turn a wrong write into a slow one.
#
# IT NEVER HIDES A PERSISTENT FAILURE. The wait is bounded by
# NEXUS_RO_RETRY_BUDGET_SECONDS (default 8: chosen as one 5 s mount-guard
# interval plus margin, measured 2026-10-21). When the budget is spent the
# helper returns the LAST attempt's rc and its stderr, so the caller fails
# exactly as it did before this helper existed, only later. A persistent outage
# is the watcher's fs-guard's business (STOP/RESUME), not this helper's.
#
# INVISIBLE WHEN IT WORKS. The command runs in a subshell per attempt with its
# stderr captured; a failed attempt that is followed by a retry has its stderr
# dropped, so a healed blip prints nothing. Stdout passes straight through.
# Consequence: the command must not depend on setting variables in the caller
# (wrap a single write, never a function with side effects in the shell).
#
# THE INCIDENT COUNTER. Every write that had to retry appends one row to an
# OFF-TREE ledger (it must be writable during the blip):
#   ${NEXUS_RO_RETRY_LOG:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/nexus-degraded/ro-retries.tsv}
#   <epoch> TAB <healed|exhausted> TAB <attempts> TAB <waited_ms> TAB <label> TAB <dir>
# The watcher reads it and reports blips the writers saw (fs-guard). Best-effort:
# a row that cannot be written never changes the helper's verdict.
#
# Seam (tests only): NEXUS_RO_RETRY_CLASSIFY_FN names a function `<dir>` that
# prints ro|ok|other instead of the real probe. No fixture here can make a real
# EROFS without a mount, which a suite must not create.

_nexus_ro_retry_classify() {   # <dir> -> ro | ok | other
    local dir="$1" t err
    if [[ -n "${NEXUS_RO_RETRY_CLASSIFY_FN:-}" ]]; then
        "$NEXUS_RO_RETRY_CLASSIFY_FN" "$dir"; return 0
    fi
    # The nearest existing directory: a target whose directory is not created
    # yet is probed at its parent (a missing dir on a healthy tree is not RO).
    while [[ -n "$dir" && "$dir" != / && ! -d "$dir" ]]; do dir="${dir%/*}"; [[ -n "$dir" ]] || dir=/; done
    [[ -d "$dir" ]] || { printf other; return 0; }
    _NEXUS_RO_RETRY_SEQ=$(( ${_NEXUS_RO_RETRY_SEQ:-0} + 1 ))
    t="$dir/.nexus-ro-probe.$$.${RANDOM}.${_NEXUS_RO_RETRY_SEQ}"
    if err=$( LC_ALL=C; { : > "$t"; } 2>&1 ); then
        rm -f "$t" 2>/dev/null
        printf ok; return 0
    fi
    case "$err" in
        *'Read-only file system'*) printf ro ;;
        *) printf other ;;
    esac
}

# A DECLARED OUTAGE IS NOT A BLIP (skeptic F3 on your-org/nexus-code#1911).
# When the watcher's fs-guard has declared a read-only OUTAGE for a nexus root,
# it lists that root in an off-tree marker; a write under a listed root is
# tried ONCE, as before this helper existed, instead of waiting out the budget
# on every write for the length of the outage. A stale marker (a watcher that
# died mid-outage) only disables the retry, the pre-#1905 behaviour; the
# watcher's next writable tick clears it.
#   ${NEXUS_FS_OUTAGE_MARKER:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/nexus-degraded/outage.roots}
_nexus_ro_outage_declared() {   # <dir> -> 0 when <dir> is under a root fs-guard declared out
    local f="${NEXUS_FS_OUTAGE_MARKER:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/nexus-degraded/outage.roots}" r
    [[ -s "$f" ]] || return 1
    while IFS= read -r r; do
        [[ -n "$r" ]] || continue
        [[ "$1" == "$r" || "$1" == "$r"/* ]] && return 0
    done < "$f" 2>/dev/null
    return 1
}

_nexus_ro_retry_note() {   # <outcome> <attempts> <waited_ms> <label> <dir>
    local f="${NEXUS_RO_RETRY_LOG:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/nexus-degraded/ro-retries.tsv}"
    { mkdir -p "${f%/*}" && printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$(date +%s)" "$1" "$2" "$3" "${4:-?}" "$5" >> "$f"; } 2>/dev/null || :
}

# nexus_ro_retry [--label <word>] <dir> <command> [args...]
#   <dir>  the directory the command writes into (its EROFS is what is retried)
#   rc     the command's rc: 0 on success (first try or after a retry); on
#          failure the LAST attempt's rc, at once for a non-EROFS failure,
#          after the budget for a persistent EROFS.
nexus_ro_retry() {
    local label=""
    if [[ "${1:-}" == --label ]]; then label="${2:-}"; shift 2; fi
    local dir="${1:?nexus_ro_retry: dir required}"; shift
    (( $# )) || { echo "nexus_ro_retry: command required" >&2; return 2; }
    local budget="${NEXUS_RO_RETRY_BUDGET_SECONDS:-8}"
    [[ "$budget" =~ ^[0-9]+$ ]] || budget=8
    local -a naps=(0.25 0.5 1 2 2 2 2 2 2 2)
    local n=0 rc err t0 ms=0 nap
    t0=$(date +%s%N 2>/dev/null || echo 0)
    while :; do
        # One attempt: stdout through, stderr captured (fd 3 carries stdout).
        { err=$( "$@" 2>&1 1>&3 3>&- ); rc=$?; } 3>&1
        n=$(( n + 1 ))
        if (( rc == 0 )); then
            if (( n > 1 )); then
                ms=$(( ( $(date +%s%N 2>/dev/null || echo 0) - t0 ) / 1000000 ))
                _nexus_ro_retry_note healed "$n" "$ms" "$label" "$dir"
            fi
            [[ -n "$err" ]] && printf '%s\n' "$err" >&2
            return 0
        fi
        if [[ "$(_nexus_ro_retry_classify "$dir")" != ro ]] || _nexus_ro_outage_declared "$dir"; then
            [[ -n "$err" ]] && printf '%s\n' "$err" >&2
            return "$rc"
        fi
        ms=$(( ( $(date +%s%N 2>/dev/null || echo 0) - t0 ) / 1000000 ))
        if (( ms >= budget * 1000 )); then
            _nexus_ro_retry_note exhausted "$n" "$ms" "$label" "$dir"
            [[ -n "$err" ]] && printf '%s\n' "$err" >&2
            return "$rc"
        fi
        nap="${naps[n-1]:-2}"
        sleep "$nap"
    done
}
