#!/usr/bin/env bash
# secret-path.sh — the ONE resolver for a local secret's PATH. (your-org/nexus-code#1915)
#
#   Usage: secret-path.sh <service> <name>
#
# Prints the absolute path of secrets/<service>/<name> under the PRIMARY nexus
# root, after checking that nobody but you can read it. Services call this
# instead of hard-coding a path, so the location, the permission policy and the
# failure codes live in one place:
#
#   cert=$("$NEXUS_ROOT"/monitor/secret-path.sh jupyter tls-cert.pem) || exit $?
#
# It prints a PATH, never contents, and never opens the file. The convention
# (one subdir per consumer, dirs 700, files 600, nothing committed but the
# template README and the .gitignore) is documented in secrets/README.md and in
# skills/nexus.services/SKILL.md ("TLS for a registered service").
#
# Exit codes (fail CLOSED: on any non-zero nothing is printed on stdout):
#   0  ok — the path is on stdout
#   2  usage — wrong arg count, or a name that is not a plain path component
#   3  missing — the secrets root, the service dir or the file does not exist
#   4  loose permissions — the secrets root, the service dir or the file grants
#      ANY group/other bit (setgid on a dir is allowed; it grants no access)
#   5  wrong kind — not owned by you, not a regular file / directory, or a
#      symlink that resolves OUTSIDE the secrets root
#
# A symlink is allowed (one copy of a key shared by several consumers, e.g.
# secrets/myviewer/tls-key.pem -> ../jupyter/tls-key.pem) when it resolves
# inside the secrets root; the TARGET is what is checked.
#
# Root: $NEXUS_SECRETS_DIR when set (tests, or an operator keeping secrets
# elsewhere), else <primary nexus root>/secrets — de-nested out of any
# work/<clone>, so a worker in a secondary clone resolves the primary's secrets
# rather than its clone's empty template dir (your-org/nexus-code#577).

set -uo pipefail

die() { local rc="$1"; shift; echo "secret-path: $*" >&2; exit "$rc"; }

[[ $# -eq 2 ]] || die 2 "usage: secret-path.sh <service> <name>"
service="$1" name="$2"
for part in "$service" "$name"; do
    # A plain path component: no '/', not '.' or '..', no leading '-', no
    # whitespace or control characters. Refuses traversal by construction.
    [[ "$part" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ && "$part" != "." && "$part" != ".." ]] \
        || die 2 "not a plain name: '$part' (letters, digits, . _ -; no '/')"
done

if [[ -n "${NEXUS_SECRETS_DIR:-}" ]]; then
    root="$NEXUS_SECRETS_DIR"
else
    SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    # shellcheck source=_nexus-root.sh
    source "$SCRIPT_DIR/_nexus-root.sh"
    nroot=$(nexus_primary_root "${NEXUS_ROOT:-$SCRIPT_DIR/..}") \
        || die 3 "cannot resolve the nexus root from '${NEXUS_ROOT:-$SCRIPT_DIR/..}'"
    root="$nroot/secrets"
fi
[[ -d "$root" ]] || die 3 "no secrets root at $root — create it with: mkdir -m 700 '$root'"
root=$(cd "$root" && pwd -P) || die 3 "secrets root not accessible: $root"

me=$(id -u)

# check <path> <want-kind: d|f> <label> — owner, kind, and no group/other bits,
# all read from the symlink TARGET (stat -L).
check() {
    local p="$1" want="$2" label="$3" st uid mode kind
    st=$(stat -L -c '%u %a %F' -- "$p" 2>/dev/null) || die 3 "$label missing: $p"
    read -r uid mode kind <<<"$st"
    [[ "$uid" == "$me" ]] || die 5 "$label not owned by uid $me (owner uid $uid): $p"
    case "$want:$kind" in
        d:directory|f:"regular file"|f:"regular empty file") ;;
        *) die 5 "$label is a '$kind', expected a $([[ $want == d ]] && echo directory || echo regular file): $p" ;;
    esac
    (( (8#$mode & 8#077) == 0 )) \
        || die 4 "$label grants group/other access (mode $mode; want $([[ $want == d ]] && echo 700 || echo 600)): $p — fix: chmod $([[ $want == d ]] && echo 700 || echo 600) '$p'"
}

# inside <path> — a symlink anywhere in the chain must land inside the root.
inside() {
    local real
    real=$(readlink -f -- "$1" 2>/dev/null) || die 3 "cannot resolve: $1"
    [[ "$real" == "$root" || "$real" == "$root"/* ]] \
        || die 5 "resolves OUTSIDE the secrets root ($root): $1"
}

check "$root" d "secrets root"
sdir="$root/$service"
[[ -e "$sdir" ]] || die 3 "no secrets dir for service '$service': $sdir — create it with: mkdir -m 700 '$sdir'"
inside "$sdir"
check "$sdir" d "service dir"
path="$sdir/$name"
[[ -e "$path" || -L "$path" ]] || die 3 "missing: $path"
inside "$path"
check "$path" f "secret"
printf '%s\n' "$path"
