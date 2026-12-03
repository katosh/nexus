# shellcheck shell=bash
# monitor/_hb_rmw.sh — the ONE read-modify-rename for a worker heartbeat
# (`<state>/heartbeat/<window>.json`), serialised by an flock
# (your-org/nexus-code#1935).
#
# WHY. Four writers rewrite that file in full: the async-launch hook, the
# per-event `worker-heartbeat.sh` tick, `declare-wait.sh` and
# `declare-no-wait.sh` (async-run.sh and longjob-watch.sh write only through
# declare-wait). Each read the file, merged with jq, wrote a tmp and renamed
# it over, with no lock, so two that overlapped both read the same old file
# and the later rename dropped the earlier one's rows. Measured at 0ef9b7af
# (10 trials each): six concurrent launch-hook fires kept all six rows in 0/10
# trials; ONE launch beside concurrent `busy` ticks LOST the wait in 3/10 —
# the commonest shape, because `worker-heartbeat.sh busy` and the launch hook
# run in parallel on every Bash PostToolUse — and a dismissal racing a launch
# RESURRECTED the dismissed row in 1/10. A dropped wait is the fail-open
# direction: nothing wakes for that job and the wrap-up pre-flight never sees
# it.
#
# THE LOCK lives on host-LOCAL tmpfs, never beside the heartbeat on the
# filer, so a lock wait never touches NFS (the concern behind longjob-watch's
# no-flock choice, #1623). Every writer of one window's heartbeat runs on the
# same host, in the same sandbox. The directory is chosen by a FIXED order of
# paths, never from the environment: two writers that disagreed about
# `XDG_RUNTIME_DIR` would take two different locks and race exactly as before.
# `/dev/shm` first (always present, and not removed by logind the way
# `/run/user/<uid>` is when the last session ends), then `/tmp`.
# `NEXUS_HB_LOCK_DIR` overrides it for tests. The lock is keyed by the
# heartbeat directory's device:inode plus the file name, so two spellings of
# one path (a symlink, a trailing slash, NEXUS_ROOT vs NEXUS_STATE_DIR) take
# the SAME lock.
#
# NO DEADLOCK, NO STALE LOCK. One lock per file and no writer takes two, so
# there is no ordering to get wrong. flock(2) is released by the kernel when
# the holder dies, however it dies. A writer nested inside another's locked
# section (same process tree) is recognised by `_NEXUS_HB_LOCK_HELD` and does
# not wait on itself. The wait is bounded (`NEXUS_HB_LOCK_WAIT`, default 15 s).
#
# ON TIMEOUT (a holder stuck in a D-state filer read, say), or with no flock
# or no usable lock directory, it NEVER writes silently unlocked. It falls
# back to compare-and-swap: note the file's identity, compute, refuse the
# rename if the identity moved, then read back and re-apply the update; if
# re-applying changes nothing the update is in the file. Up to
# `NEXUS_HB_CAS_TRIES` (3) attempts. Every fallback prints one stderr line
# and appends a row to `<state>/hb-lock-fallback.tsv`
# (epoch, writer, file, reason, outcome) so it can be counted. The fallback
# NARROWS the race, it does not close it: the lock is the mechanism.
#
# usage:  hb_rmw <hb_file> <writer-name> <fn> [args...]
#
# <fn> runs IN THE CALLER'S SHELL (not a subshell) under the lock, so it can
# set variables the caller reads afterwards (a match count, say). It must
# read the heartbeat itself, compute the new content, and write it to the
# path given as its FIRST argument (followed by any [args...]). It must be
# idempotent and side-effect free apart from that file and shell variables,
# because the fallback may run it more than once.
#   fn rc 0              → its output file is renamed over <hb_file>
#   fn rc != 0           → nothing is written; hb_rmw returns fn's rc
# hb_rmw's own codes:
#   73  the tmp write or the rename failed (stderr names which)
#   75  the fallback could not confirm the update after every attempt
#       (stderr + a tsv row; the last rename may or may not have landed)

_hb_rmw_identity() {
    # inode, size and mtime with sub-second precision. Every writer renames a
    # NEW file in, so any write changes the inode; size and mtime cover inode
    # reuse. "absent" when there is no file.
    stat -c '%i %s %y' -- "$1" 2>/dev/null || printf 'absent'
}

_hb_rmw_lock_path() {
    # prints the lock file path for <hb_file>, or returns 1. Parameter
    # expansion rather than dirname/basename/id/cksum: this runs on EVERY
    # tool event, and under filer load the cost unit is the exec, not the CPU
    # (bundle 42, your-org/nexus-code#1917). Two forks remain: stat, flock.
    local hb_file="$1" dir base key lockdir
    [[ "$hb_file" == */* ]] && dir="${hb_file%/*}" || dir=.
    base="${hb_file##*/}"
    key=$(stat -L -c '%d_%i' -- "${dir:-/}" 2>/dev/null) || return 1
    if [[ -n "${NEXUS_HB_LOCK_DIR:-}" ]]; then
        lockdir="$NEXUS_HB_LOCK_DIR"
    elif [[ -d /dev/shm && -w /dev/shm ]]; then
        lockdir="/dev/shm/nexus-hb-locks-$EUID"
    else
        lockdir="/tmp/nexus-hb-locks-$EUID"
    fi
    if [[ ! -d "$lockdir" ]]; then
        mkdir -p -m 700 -- "$lockdir" 2>/dev/null || [[ -d "$lockdir" ]] || return 1
    fi
    # A world-writable parent: refuse a directory somebody else made for us.
    [[ -O "$lockdir" && -w "$lockdir" ]] || return 1
    # Sanitising can only make two names SHARE a lock, which costs a wait and
    # never a row.
    printf '%s/%s_%s.lock' "$lockdir" "$key" "${base//[^A-Za-z0-9._-]/_}"
}

_hb_rmw_note_fallback() {
    # <hb_file> <writer> <reason> <outcome>
    local state_dir row
    state_dir="${1%/*}"; state_dir="${state_dir%/*}"
    printf '%s: heartbeat write WITHOUT the lock (%s) — compare-and-swap fallback, %s: %s\n' \
        "$2" "$3" "$4" "$1" >&2
    row=$(printf '%s\t%s\t%s\t%s\t%s' "$(date +%s)" "$2" "$1" "$3" "$4")
    printf '%s\n' "$row" >> "$state_dir/hb-lock-fallback.tsv" 2>/dev/null || true
}

_hb_rmw_rename() {
    # <tmp> <hb_file> <writer>
    mv -f -- "$1" "$2" 2>/dev/null && return 0
    rm -f -- "$1" 2>/dev/null
    printf '%s: cannot rename %s to %s\n' "$3" "$1" "$2" >&2
    return 73
}

hb_rmw() {
    local hb_file="$1" writer="$2" fn="$3"
    shift 3
    local tmp="$hb_file.$$.${RANDOM}.tmp" rc=1 lock="" fd="" reason=""
    # NEXUS_HB_CAS_TRIES must be a positive integer (your-org/nexus-code#1946
    # N1). At 0 the holder loop below never ran, `rc` stayed unset, and the
    # `(( rc == 0 ))` after it aborted the CALLER under `set -u` (the
    # async-launch hook). And `(( … <= $VAR ))` evaluates the variable's TEXT as
    # arithmetic, so a value like `a[$(cmd)]` would RUN `cmd`. Anything that is
    # not a positive integer is read as the default, 3.
    local tries="${NEXUS_HB_CAS_TRIES:-3}"
    [[ "$tries" =~ ^[1-9][0-9]{0,2}$ ]] || tries=3

    if [[ -n "${_NEXUS_HB_LOCK_HELD:-}" && "$_NEXUS_HB_LOCK_HELD" == "$hb_file" ]]; then
        # Nested inside a section that already holds this file's lock.
        "$fn" "$tmp" "$@"; rc=$?
        if (( rc != 0 )); then rm -f -- "$tmp" 2>/dev/null; return "$rc"; fi
        _hb_rmw_rename "$tmp" "$hb_file" "$writer"; return $?
    fi

    if ! command -v flock >/dev/null 2>&1; then
        reason="no flock binary"
    elif ! lock=$(_hb_rmw_lock_path "$hb_file"); then
        reason="no usable host-local lock directory"
    elif ! { exec {fd}>>"$lock"; } 2>/dev/null; then
        reason="cannot open the lock file $lock"; fd=""
    elif ! flock -w "${NEXUS_HB_LOCK_WAIT:-15}" "$fd" 2>/dev/null; then
        reason="lock wait timed out after ${NEXUS_HB_LOCK_WAIT:-15}s"
    fi

    if [[ -z "$reason" ]]; then
        local _held_prev="${_NEXUS_HB_LOCK_HELD:-}"
        export _NEXUS_HB_LOCK_HELD="$hb_file"
        # THE HOLDER RE-CHECKS TOO (ncbundle43-sk F1b). The lock excludes every
        # LOCKED writer, but a writer that timed out falls back to an unlocked
        # compare-and-swap and can land while this holder sits between its read
        # and its rename — the stalled-filer case that makes others time out.
        # Renaming then would overwrite a row the fallback had already read back.
        # So: note the file's identity before the update, and if it moved by the
        # time the update is computed, recompute from the new file (bounded).
        local _id_pre _try
        for (( _try = 1; _try <= tries; _try++ )); do
            _id_pre=$(_hb_rmw_identity "$hb_file")
            "$fn" "$tmp" "$@"; rc=$?
            (( rc == 0 )) || break
            [[ "$(_hb_rmw_identity "$hb_file")" == "$_id_pre" ]] && break
        done
        if (( rc == 0 )); then
            _hb_rmw_rename "$tmp" "$hb_file" "$writer"; rc=$?
        else
            rm -f -- "$tmp" 2>/dev/null
        fi
        _NEXUS_HB_LOCK_HELD="$_held_prev"
        [[ -n "$_held_prev" ]] || unset _NEXUS_HB_LOCK_HELD
        exec {fd}>&-
        return "$rc"
    fi
    [[ -n "$fd" ]] && exec {fd}>&-

    # ---- compare-and-swap fallback (see the header) ----
    local n id_before check="$hb_file.$$.${RANDOM}.chk"
    for (( n = 1; n <= tries; n++ )); do
        id_before=$(_hb_rmw_identity "$hb_file")
        "$fn" "$tmp" "$@"; rc=$?
        if (( rc != 0 )); then
            rm -f -- "$tmp" 2>/dev/null
            _hb_rmw_note_fallback "$hb_file" "$writer" "$reason" "update declined rc=$rc, nothing written"
            return "$rc"
        fi
        if [[ "$(_hb_rmw_identity "$hb_file")" != "$id_before" ]]; then
            rm -f -- "$tmp" 2>/dev/null
            continue
        fi
        _hb_rmw_rename "$tmp" "$hb_file" "$writer" || return 73
        # In a SUBSHELL: re-running <fn> in this shell would recompute the
        # caller's variables (a match count) against the file it just wrote.
        ( "$fn" "$check" "$@" ) >/dev/null 2>&1; rc=$?
        if (( rc == 0 )) && cmp -s -- "$check" "$hb_file"; then
            rm -f -- "$check" 2>/dev/null
            _hb_rmw_note_fallback "$hb_file" "$writer" "$reason" "present on read-back (attempt $n)"
            return 0
        fi
        rm -f -- "$check" 2>/dev/null
    done
    _hb_rmw_note_fallback "$hb_file" "$writer" "$reason" "UNVERIFIED after $tries attempts"
    return 75
}
