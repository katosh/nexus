#!/usr/bin/env bash
# _cwd_heal.sh — detect and heal a working directory that sits on a DETACHED
# mount (your-org/nexus-code#1904). Sourced; defines functions only.
#
# WHY. On NFS a revalidation can detach the project bind mount in every
# namespace; the sandbox mount guard then re-creates the bind as a NEW mount
# within seconds. Every process whose cwd was inside the tree keeps its cwd on
# the OLD, detached mount. Its dev:ino is unchanged and relative opens still
# work, but getcwd() fails for the rest of the process's life: git exits 128
# "Unable to read current working directory", `pwd -P` fails, python's
# os.getcwd() raises ENOENT. A one-second blip becomes a permanent defect.
# Measured 2026-10-21: 193 of 289 processes, 20 of 21 registered services.
#
# DETECTION IS BY PATH, NEVER BY INODE. stat(/proc/<pid>/cwd) and a fresh
# stat of the same directory by path return the SAME dev:ino, so an inode
# comparison reads every detached cwd as healthy. What changes is the path:
# the kernel renders a detached cwd relative to the detached mount's root
# (`/work/x` instead of `<nexus>/work/x`), and that path no longer resolves
# to the cwd's inode. A deleted cwd (`<path> (deleted)`) fails the same way.
#
# HEALING IS `cd -- "$PWD"`, unconditionally (see nexus_cwd_heal for why it
# cannot be gated). $PWD still holds the path string the process was given;
# resolving it again walks the LIVE mount and lands on the same directory. A
# cd to NEXUS_ROOT would change what relative arguments mean, so it is never
# used. When $PWD no longer resolves, the cwd is left alone
# (relative opens may still work through the old dentry).

# nexus_cwd_reachable <pid>
#   0  the cwd sits on the SAME MOUNT a fresh lookup of its path reaches
#   1  it does not (prints the reason): a detached mount, a deleted directory,
#      a different directory at that path, or a READ-ONLY mount the path no
#      longer falls through to
#   2  cannot tell (process gone, /proc unreadable): NEITHER verdict
#
# WHY MOUNTS, NOT PATHS OR INODES (measured 2026-10-21). Two broken states:
#   * DETACHED: the cwd is on an old copy of the project bind. readlink prints
#     `/work/x`; getcwd() fails (git 128); writes still work.
#   * READ-ONLY FALL-THROUGH: a process that resolved its cwd DURING a blip
#     (a restart, a `cd` by path) sits on the read-only PARENT mount the path
#     fell through to. readlink prints the normal path, dev:ino matches (one
#     NFS superblock), getcwd works, and every RELATIVE write fails with EROFS
#     for the rest of its life (heartbeat renames, git-sync: 181 and ~240
#     failures in a row on two services).
# Both read as healthy to a path or inode check. Both differ in the MOUNT: the
# cwd's mnt_id (an fd opened through /proc/<pid>/cwd) against the mnt_id a
# fresh open of its path gets. Only compared within one mount namespace; a
# process in another namespace falls back to the path + dev:ino check.
# Seam (tests only): NEXUS_CWD_MNT_FN <path> prints a mount id.
_nexus_mnt_id() {   # <dir path> -> its mount id, rc 1 when it cannot be opened
    if [[ -n "${NEXUS_CWD_MNT_FN:-}" ]]; then "$NEXUS_CWD_MNT_FN" "$1"; return; fi
    local d m=""
    { exec {d}<"$1"; } 2>/dev/null || return 1
    { read -r m < <(awk '/^mnt_id:/{print $2}' "/proc/$BASHPID/fdinfo/$d"); } 2>/dev/null
    { exec {d}<&-; } 2>/dev/null
    [[ "$m" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$m"
}
_nexus_mnt_desc() {   # <mnt id> -> "read-only" | "detached" | "" (attached, rw)
    local o
    o=$(awk -v i="$1" '$1 == i {print $6; f=1} END {if (!f) print "DETACHED"}' /proc/self/mountinfo 2>/dev/null)
    case "$o" in DETACHED) printf detached ;; ro|ro,*) printf read-only ;; esac
}
# _nexus_cwd_ro <pid> -> 0 when the mount its cwd sits on is READ-ONLY (every
# relative write fails with EROFS), 1 when not or when it cannot tell. An
# attached mount answers from the mount table; a detached one is absent from
# it, so statvfs() through /proc/<pid>/cwd reads that mount's own flags.
# Seam (tests only): NEXUS_CWD_RO_FN <pid> answers instead.
_nexus_cwd_ro() {
    if [[ -n "${NEXUS_CWD_RO_FN:-}" ]]; then "$NEXUS_CWD_RO_FN" "$1"; return; fi
    local m o
    m=$(_nexus_mnt_id "/proc/$1/cwd") || return 1
    o=$(_nexus_mnt_desc "$m")
    [[ "$o" == read-only ]] && return 0
    [[ "$o" == detached ]] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -c 'import os, sys; sys.exit(0 if os.statvfs(sys.argv[1]).f_flag & os.ST_RDONLY else 1)' \
        "/proc/$1/cwd" 2>/dev/null
}
# The reason printed on rc 1 starts with its CLASS, which callers select on:
#   `cwd deleted:`    the directory is gone
#   `cwd read-only:`  its mount is read-only: relative writes fail (EROFS)
#   `cwd detached:`   writes work, getcwd() fails (git 128)
nexus_cwd_reachable() {
    local _nr_why _nr_rc=0
    _nr_why=$(_nexus_cwd_reachable_raw "$@") || _nr_rc=$?
    if (( _nr_rc == 1 )) && [[ "$_nr_why" != 'cwd deleted:'* ]] && _nexus_cwd_ro "$1"; then
        _nr_why="cwd read-only: ${_nr_why#cwd *: } — its mount is READ-ONLY, so every relative write fails (EROFS)"
    fi
    [[ -n "$_nr_why" ]] && printf '%s' "$_nr_why"
    return "$_nr_rc"
}
_nexus_cwd_reachable_raw() {
    local pid="${1:?pid required}" link have fresh hm fm what
    [[ "$pid" =~ ^[0-9]+$ ]] || return 2
    link=$(readlink "/proc/$pid/cwd" 2>/dev/null) || return 2
    [[ -n "$link" ]] || return 2
    case "$link" in
        *' (deleted)') printf 'cwd deleted: %s' "${link% (deleted)}"; return 1 ;;
        /*) ;;
        *) return 2 ;;
    esac
    have=$(stat -L -c '%d:%i' "/proc/$pid/cwd" 2>/dev/null) || return 2
    if ! fresh=$(stat -c '%d:%i' -- "$link" 2>/dev/null); then
        printf 'cwd detached: %s no longer resolves (a mount was replaced under it)' "$link"
        return 1
    fi
    if [[ "$fresh" != "$have" ]]; then
        printf 'cwd detached: %s now names a different directory' "$link"
        return 1
    fi
    if [[ -n "${NEXUS_CWD_MNT_FN:-}" \
          || "$(readlink "/proc/$pid/ns/mnt" 2>/dev/null)" == "$(readlink /proc/self/ns/mnt 2>/dev/null)" ]]; then
        hm=$(_nexus_mnt_id "/proc/$pid/cwd") || return 2
        fm=$(_nexus_mnt_id "$link") || return 2
        if [[ "$hm" != "$fm" ]]; then
            what=$(_nexus_mnt_desc "$hm")
            printf 'cwd detached: %s sits on mount %s%s, but the path now resolves to mount %s' \
                "$link" "$hm" "${what:+ ($what)}" "$fm"
            return 1
        fi
    fi
    return 0
}

# nexus_cwd_heal — for the CALLING shell: re-resolve $PWD by path. 0 = done
# (or nothing to do), 1 = $PWD is not absolute or no longer exists (the cwd is
# left alone). Silent, builtins only, no fork.
#
# UNCONDITIONAL ON PURPOSE: there is no cheap test for "my own cwd is
# detached". bash's builtin `pwd -P` does NOT call getcwd(); it resolves the
# shell's cached $PWD string by path, which succeeds. Measured 2026-10-21 on a
# live detached service cwd, in a fresh bash that inherited the correct $PWD
# (bash trusts it: same dev:ino): builtin `pwd -P` rc 0, /bin/pwd -P rc 1, git
# rc 128. A heal gated on `pwd -P` therefore never fires in exactly the case it
# exists for. One chdir by path costs a path walk and is a no-op when healthy.
nexus_cwd_heal() {
    [[ "${PWD:-}" == /* ]] || return 1
    # GUARDED (skeptic F1 on your-org/nexus-code#1911). Inside a blip window the
    # path falls through to the READ-ONLY parent, so an unguarded cd can turn a
    # detached-but-writable cwd into a read-only one, for the life of a
    # one-shot caller. When the old cwd was writable and the new one is not,
    # go back through an fd opened BEFORE the cd, and keep $PWD. OLDPWD is
    # restored exactly (set or unset), so callers see no side effect (F4).
    local _fd _p="$PWD" _w=0 _os=${OLDPWD+x} _o=${OLDPWD-} _rc=0
    { exec {_fd}<.; } 2>/dev/null || return 1
    [[ -w . ]] && _w=1
    builtin cd -- "$PWD" >/dev/null 2>&1 || _rc=1
    if (( _w )) && [[ ! -w . ]]; then
        builtin cd -- "/proc/self/fd/$_fd" >/dev/null 2>&1 && PWD=$_p
        _rc=1
    fi
    if [[ -n "$_os" ]]; then OLDPWD=$_o; else unset OLDPWD; fi
    { exec {_fd}<&-; } 2>/dev/null
    return "$_rc"
}

# nexus_cwd_tree_reachable <pid> [max] — nexus_cwd_reachable over <pid>, its
# descendants (skeptic F2 on your-org/nexus-code#1911), AND, when <pid> leads a
# session, every member of that SESSION (your-org/nexus-code#1947 item 2): a
# supervisor loop that re-chdirs every iteration reads healthy while a
# long-lived child it started before keeps a detached or read-only cwd, and a
# child that DAEMONIZED (reparented to init, so no longer a descendant) was
# invisible: measured 2026-10-24, the jupyterlab server (ppid 1, still in the
# supervisor's session) sat on a detached cwd while its row read UP. Recovery
# `setsid`s every supervisor, so its session id is its pid, and a pid still in
# use as a session id cannot be given to another process: the session is the
# service. A child that calls setsid itself leaves it and stays invisible.
# Walks /proc/<p>/task/*/children breadth-first from <pid> and the session
# members, at most <max> processes (default 64). Prints the MOST SEVERE reason
# (read-only or deleted before detached), its class prefix first, with the pid
# appended; rc 1 when any process is unreachable, 0 when none, 2 when <pid>
# itself cannot be read. The read-only test runs once per MOUNT.
#
# A labsh REPLACE HAND-OFF moves the server out of the walked set
# (your-org/nexus-code#1952 F2). After #1693's hand-off the successor adopts a
# healthy server that still sits in the DEAD predecessor's session, so it is
# neither a descendant nor a session member, and the row read UP on a detached
# cwd. A labsh supervisor runs in its project dir, so the server it owns is
# named by <its cwd>/.jupyter/labsh-server.owner (`server_pid=`), and that pid
# is walked as one more root (see _nexus_labsh_owner_pid for its identity
# check). The extra root can only ADD processes to the walk: an absent,
# malformed or stale owner record leaves exactly the walk above, so a row
# already found unreachable can never be turned into a reachable one by it.
_nexus_session_members() {   # <sid> -> pids whose session is <sid>, one per line
    local sid="$1" p st
    if command -v ps >/dev/null 2>&1; then
        ps -s "$sid" -o pid= 2>/dev/null | tr -d ' '
        return 0
    fi
    for p in /proc/[0-9]*; do
        { read -r st < "$p/stat"; } 2>/dev/null || continue
        st=${st#*") "}; set -- $st      # 1 state, 2 ppid, 3 pgrp, 4 session
        [[ "${4:-}" == "$sid" ]] && printf '%s\n' "${p#/proc/}"
    done
}
_nexus_is_descendant() {   # <pid> <ancestor> -> 0 when <ancestor> is on <pid>'s parent chain
    local p="$1" a="$2" st i
    for (( i = 0; i < 64; i++ )); do
        { read -r st < "/proc/$p/stat"; } 2>/dev/null || return 1
        st=${st#*") "}; set -- $st      # 1 state, 2 ppid
        p="${2:-}"
        [[ "$p" == "$a" ]] && return 0
        [[ "$p" =~ ^[0-9]+$ ]] && (( p > 1 )) || return 1
    done
    return 1
}
# _nexus_labsh_owner_pid <dir> -> the live server pid <dir>/.jupyter/labsh-server.owner
# names (rc 0), or nothing (rc 1). Identity: a pid that was recycled AFTER the
# record was written has a start time later than the record's mtime, so a
# process that started after the record (+1 s of rounding) is not the server
# the record names. Every failure (no file, no `server_pid=`, a non-numeric
# value, a dead pid, an unreadable stat or btime) is rc 1: the walk then simply
# has no extra root, and never walks a stranger whose cwd could fail the row.
_nexus_labsh_owner_pid() {
    local f="$1/.jupyter/labsh-server.owner" line opid="" st mt btime="" hz
    [[ -r "$f" ]] || return 1
    while IFS= read -r line; do
        [[ "$line" == server_pid=* ]] && { opid=${line#server_pid=}; break; }
    done < "$f" 2>/dev/null
    [[ "$opid" =~ ^[0-9]+$ ]] && (( opid > 1 )) || return 1
    { read -r st < "/proc/$opid/stat"; } 2>/dev/null || return 1
    st=${st##*") "}; set -- $st         # comm may hold ') ': split after the LAST one
    [[ "${20:-}" =~ ^[0-9]+$ ]] || return 1     # field 22 of the whole line
    mt=$(stat -c %Y -- "$f" 2>/dev/null) && [[ "$mt" =~ ^[0-9]+$ ]] || return 1
    while IFS=' ' read -r line hz; do
        [[ "$line" == btime ]] && { btime=$hz; break; }
    done < /proc/stat 2>/dev/null
    [[ "$btime" =~ ^[0-9]+$ ]] || return 1
    hz=$(getconf CLK_TCK 2>/dev/null) && [[ "$hz" =~ ^[0-9]+$ ]] && (( hz > 0 )) || hz=100
    (( btime + ${20} / hz <= mt + 1 )) || return 1
    printf '%s\n' "$opid"
}
nexus_cwd_tree_reachable() {
    local root="${1:?pid required}" max="${2:-64}" q p c cf n=0 why rc best="" bestsev=0 sev m st
    [[ -d "/proc/$root" ]] || return 2
    local -A _ro_by_mnt=() _seen=() _insess=()
    local owner=""
    q=("$root")
    # The labsh server this supervisor adopted, walked right after the root so
    # the <max> budget cannot starve it (#1952 F2, see above).
    owner=$(_nexus_labsh_owner_pid "/proc/$root/cwd") && [[ "$owner" != "$root" ]] && q+=("$owner")
    # A session leader brings its whole session in (see above).
    { read -r st < "/proc/$root/stat"; } 2>/dev/null && st=${st#*") "} && set -- $st \
        && [[ "${4:-}" == "$root" ]] \
        && while IFS= read -r c; do
               [[ "$c" =~ ^[0-9]+$ && "$c" != "$root" ]] && { q+=("$c"); _insess[$c]=1; }
           done < <(_nexus_session_members "$root")
    while (( ${#q[@]} )) && (( n < max )); do
        p=${q[0]}; q=("${q[@]:1}")
        [[ -n "${_seen[$p]+x}" ]] && continue
        _seen[$p]=1; n=$(( n + 1 ))
        # A glob LOOP, never a bare-form `cat <glob>`: under an inherited
        # nullglob an unmatched glob vanishes and `cat` would read STDIN
        # (nullglob-bare-form.manifest); here an exited process just skips.
        for cf in /proc/"$p"/task/*/children; do
            [[ -r "$cf" ]] || continue
            for c in $(< "$cf"); do q+=("$c"); done
        done 2>/dev/null
        rc=0; why=$(_nexus_cwd_reachable_raw "$p") || rc=$?
        (( rc == 1 )) || continue
        if [[ "$why" == 'cwd deleted:'* ]]; then
            sev=2
        else
            m=$(_nexus_mnt_id "/proc/$p/cwd" 2>/dev/null) || m="?$p"
            if [[ -z "${_ro_by_mnt[$m]+x}" ]]; then
                if _nexus_cwd_ro "$p"; then _ro_by_mnt[$m]=1; else _ro_by_mnt[$m]=0; fi
            fi
            if [[ "${_ro_by_mnt[$m]}" == 1 ]]; then
                why="cwd read-only: ${why#cwd *: } — its mount is READ-ONLY, so every relative write fails (EROFS)"; sev=2
            else
                sev=1
            fi
        fi
        if (( sev > bestsev )); then
            bestsev=$sev
            if [[ "$p" == "$root" ]]; then
                best=$why
            elif _nexus_is_descendant "$p" "$root"; then
                best="$why [descendant pid $p]"
            elif [[ -n "$owner" && -z "${_insess[$p]+x}" ]] \
                 && { [[ "$p" == "$owner" ]] || _nexus_is_descendant "$p" "$owner"; }; then
                best="$why [adopted labsh server pid $owner (.jupyter/labsh-server.owner), pid $p, outside the supervisor's session]"
            else
                best="$why [session member pid $p, reparented out of the supervisor's tree]"
            fi
        fi
        (( bestsev == 2 )) && break
    done
    (( bestsev )) || return 0
    printf '%s' "$best"
    return 1
}
