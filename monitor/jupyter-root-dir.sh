#!/usr/bin/env bash
# jupyter-root-dir.sh — the ROOT JupyterLab session's working directory on a
# stable scratch mount, holding only symlinks (your-org/your-nexus#560).
#
#   monitor/jupyter-root-dir.sh path          print the directory; no side effects
#   monitor/jupyter-root-dir.sh ensure        create it and its symlinks (idempotent); print it
#   monitor/jupyter-root-dir.sh is-managed D  exit 0 iff D is that directory
#
# WHY. The nexus tree is a sandbox bind mount that has gone READ-ONLY and been
# replaced under running processes (your-org/nexus-code#1904). A supervisor or
# server whose cwd sits on it is then "cwd read-only/detached", and the watcher
# restarts it, killing every kernel. The root session therefore RUNS in a
# directory on the scratch mount (/shared-scratch/<lab>/<user>/, its own nfs4 mount),
# while every byte worth keeping stays on the nexus tree:
#
#   <dir>/.jupyter -> $NEXUS_ROOT/work/.jupyter  token, kernelspecs, server pin,
#                                                runtime, logs (durable state)
#   <dir>/work     -> $NEXUS_ROOT/work           notebooks + project venvs
#   <dir>/reports  -> $NEXUS_ROOT/reports        reports (read side)
#   <dir>/data     -> $NEXUS_ROOT/data           shared data root
#   <dir>/figures  -> $NEXUS_ROOT/figures        figure exports
#
# Only targets that exist are linked. secrets/ and monitor/ are refused.
#
# PURGE. /shared-scratch deletes files 30 days after CREATION (access does not reset
# it). Nothing irreplaceable lives here: `ensure` re-creates the directory and
# any missing or wrong link, and it runs at every activation, at every
# supervisor tick, and before recovery launches the service. The directory is
# left mode 0555 so nobody (the Lab UI included) can save a notebook into it:
# a notebook at its top level would be purged; inside work/ it is on the
# durable tree.
#
# NAMES MIRROR $NEXUS_ROOT. Each link is named after its target's path under
# $NEXUS_ROOT, so an API path relative to <dir> ("work/p/a.ipynb") is the same
# string relative to $NEXUS_ROOT. That is what lets the server run with
# ServerApp.root_dir=$NEXUS_ROOT (labsh maps notebooks by this, after resolving
# symlinks) and FileContentsManager.root_dir=<dir> (what the browser shows).
#
# ENV
#   NEXUS_ROOT              default: this script's own checkout
#   NEXUS_JUPYTER_ROOT_DIR  the directory to use (tests, other hosts). "none"
#                           disables the layout: `path` exits 1.
#   NEXUS_JUPYTER_LINKS     space-separated link names (default below)
#
# EXIT  path/ensure: 0 ok; 1 no scratch location (layout unavailable);
#       2 ensure could not make the directory or a REQUIRED link (.jupyter, work).

set -uo pipefail

_script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
NEXUS_ROOT="${NEXUS_ROOT:-$(cd "$_script_dir/.." && pwd)}"
LINKS="${NEXUS_JUPYTER_LINKS:-work reports data figures}"

say() { echo "jupyter-root-dir: $*" >&2; }

# Deterministic: depends only on NEXUS_ROOT, the user and which scratch base
# EXISTS (not on whether it is writable right now, so a transient fault never
# moves the service to a different directory).
root_dir_path() {
    local base user hash
    if [[ -n "${NEXUS_JUPYTER_ROOT_DIR:-}" ]]; then
        [[ "$NEXUS_JUPYTER_ROOT_DIR" == none ]] && return 1
        [[ "$NEXUS_JUPYTER_ROOT_DIR" == /* ]] || { say "NEXUS_JUPYTER_ROOT_DIR must be absolute"; return 1; }
        printf '%s\n' "${NEXUS_JUPYTER_ROOT_DIR%/}"; return 0
    fi
    user=$(id -un 2>/dev/null) || return 1
    for base in /shared-scratch/*/"$user"; do
        [[ -d "$base" ]] || continue
        hash=$(printf '%s' "$NEXUS_ROOT" | cksum | awk '{printf "%04x", $1 % 65536}')
        printf '%s/nexus-jupyter-%s-%s\n' "$base" "$(basename "$NEXUS_ROOT")" "$hash"
        return 0
    done
    return 1
}

# _ensure_link <dir> <name> <target>: make <dir>/<name> a symlink to <target>.
# Atomic replace of a wrong/dangling link; never touches a non-link entry.
_ensure_link() {
    local dir="$1" name="$2" target="$3" cur tmp
    if [[ -L "$dir/$name" ]]; then
        cur=$(readlink "$dir/$name")
        [[ "$cur" == "$target" ]] && return 0
    elif [[ -e "$dir/$name" ]]; then
        say "NOT replacing $dir/$name: it is a real file/directory, not a link"
        return 1
    fi
    tmp="$dir/.$name.tmp.$$"
    rm -f "$tmp"
    ln -s "$target" "$tmp" && mv -T -f "$tmp" "$dir/$name" \
        || { rm -f "$tmp"; say "could not link $dir/$name -> $target"; return 1; }
    say "linked $dir/$name -> $target"
}

ensure() {
    local dir name target rc=0 n e
    dir=$(root_dir_path) || { say "no scratch location (no /shared-scratch/*/$(id -un) and no NEXUS_JUPYTER_ROOT_DIR)"; return 1; }
    local work="$NEXUS_ROOT/work"
    mkdir -p "$work/.jupyter" 2>/dev/null || [[ -d "$work/.jupyter" ]] \
        || { say "cannot create $work/.jupyter"; return 2; }
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir" || { say "cannot create $dir"; return 2; }
        say "created $dir"
    fi
    # Fast path (every supervisor tick): everything already right, no writes.
    local want=(".jupyter=$work/.jupyter")
    for name in $LINKS; do
        case "$name" in
            */*|.|..|''|secrets|monitor|.jupyter) say "refusing link name '$name'"; continue ;;
        esac
        [[ -e "$NEXUS_ROOT/$name" ]] && want+=("$name=$NEXUS_ROOT/$name")
    done
    local ok=1
    for e in "${want[@]}"; do
        [[ -L "$dir/${e%%=*}" && "$(readlink "$dir/${e%%=*}")" == "${e#*=}" ]] || { ok=0; break; }
    done
    if (( ok )); then
        for n in "$dir"/* "$dir"/.[!.]*; do
            [[ -L "$n" ]] || continue
            [[ " ${want[*]} " == *" ${n##*/}="* ]] || { ok=0; break; }
        done
    fi
    if (( ok )); then printf '%s\n' "$dir"; return 0; fi

    chmod u+w "$dir" 2>/dev/null
    for e in "${want[@]}"; do
        name=${e%%=*} target=${e#*=}
        if ! _ensure_link "$dir" "$name" "$target"; then
            [[ "$name" == .jupyter || "$name" == work ]] && rc=2
        fi
    done
    # Drop links no longer in the set (a narrowed NEXUS_JUPYTER_LINKS) and
    # leftover temp links. Only symlinks: a real entry is never removed.
    for n in "$dir"/* "$dir"/.[!.]*; do
        [[ -L "$n" ]] || continue
        [[ " ${want[*]} " == *" ${n##*/}="* ]] && continue
        rm -f "$n" && say "removed stale link $n"
    done
    chmod 0555 "$dir" 2>/dev/null
    printf '%s\n' "$dir"
    return "$rc"
}

case "${1:-}" in
    path)        root_dir_path ;;
    ensure)      ensure ;;
    is-managed)  d=$(root_dir_path) && [[ -n "${2:-}" && "${2%/}" == "$d" ]] ;;
    -h|--help)   sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//' ;;
    *)           echo "usage: $0 path|ensure|is-managed DIR" >&2; exit 64 ;;
esac
