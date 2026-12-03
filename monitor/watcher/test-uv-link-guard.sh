#!/usr/bin/env bash
# test-uv-link-guard.sh — monitor/uvwrap/uv refuses a COPY into a venv that
# holds hard-linked files, and passes everything else through untouched
# (your-org/your-nexus#541; operator ruling on your-org/nexus-code#2041:
# "keep it at hardlink and avoid ever running copy after hardlink").
#
# Hermetic: fixtures under mktemp; the "real uv" is a stub that records its
# argv. PATH is <uvwrap>:<stubs>:/usr/bin:/bin and the suite ABORTS unless
# the wrapper resolves to that stub, so no real uv can run.
#
# Pinned down:
#   refused   copy (env or --link-mode / --link-mode=), clone, and hardlink
#             across filesystems, into: a venv by --python, a project .venv
#             (`uv sync`, `uv add` with --directory before the subcommand), a
#             workspace root .venv from a member; and a target whose scan
#             fails (fail closed). The stub is NEVER reached, rc is 3, and the
#             message names BOTH recoveries (hardlink retry, EMPTY dir).
#   passed    copy into an EMPTY dir, a missing .venv, a venv with no
#             hard-linked files; hardlink on one filesystem; `run --no-sync`;
#             non-installing commands; UV_UNWRAPPED=1 (loud). argv reaches the
#             stub byte-for-byte (an argument with spaces included).
#   resolve   a second COPY of the wrapper earlier on PATH is never taken for
#             the real uv (pipwrap's #1033 gate).
#
# Run: bash monitor/watcher/test-uv-link-guard.sh

set -uo pipefail
_here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_mon=$(cd "$_here/.." && pwd)
_subjects() { printf '%s\n' monitor/uvwrap/uv; }
# shellcheck disable=SC1091
. "$_mon/_guard_population.sh"
gp_population() { _subjects; }
gp_handle "$@"
# shellcheck source=_test_helpers.sh
. "$_here/_test_helpers.sh"

UVW_DIR="$_mon/uvwrap"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/uv-link-guard-test.XXXXXX") || exit 1
SHM="" XFS=0
cleanup() {
    chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"
    [[ -n "$SHM" ]] && rm -rf "$SHM"
}
trap cleanup EXIT
STUBS="$WORK/stubs"; CALLS="$WORK/calls"
mkdir -p "$STUBS"
cat > "$STUBS/uv" <<'EOF'
#!/bin/bash
{ printf 'CALL'; for a in "$@"; do printf ' [%s]' "$a"; done; printf '\n'; } >> "$STUB_CALLS"
exit 0
EOF
chmod +x "$STUBS/uv"
BASEPATH="$UVW_DIR:$STUBS:/usr/bin:/bin"

# --- fixtures ----------------------------------------------------------------
CACHE="$WORK/cache"; mkdir -p "$CACHE"; printf 'shared\n' > "$CACHE/blob"
mkvenv() {   # mkvenv <dir> linked|plain
    mkdir -p "$1/bin" "$1/lib/python3.12/site-packages/pkg"
    printf 'home = /usr/bin\n' > "$1/pyvenv.cfg"
    printf '#!/bin/sh\n' > "$1/bin/python"; chmod +x "$1/bin/python"
    if [[ "$2" == linked ]]; then
        ln "$CACHE/blob" "$1/lib/python3.12/site-packages/pkg/__init__.py"
    else
        printf 'own\n' > "$1/lib/python3.12/site-packages/pkg/__init__.py"
    fi
}
mkvenv "$WORK/lv" linked
mkvenv "$WORK/cv" plain
mkdir -p "$WORK/empty"
mkdir -p "$WORK/proj"; printf '[project]\nname="p"\n' > "$WORK/proj/pyproject.toml"; mkvenv "$WORK/proj/.venv" linked
mkdir -p "$WORK/fresh"; printf '[project]\nname="f"\n' > "$WORK/fresh/pyproject.toml"
mkdir -p "$WORK/ws/member"; printf '[project]\nname="w"\n\n[tool.uv.workspace]\nmembers = ["member"]\n' > "$WORK/ws/pyproject.toml"
printf '[project]\nname="m"\n' > "$WORK/ws/member/pyproject.toml"; mkvenv "$WORK/ws/.venv" linked
mkvenv "$WORK/locked" plain
mkdir -p "$WORK/locked/lib/sealed"; printf 'x\n' > "$WORK/locked/lib/sealed/f"; chmod 000 "$WORK/locked/lib/sealed"

# run_uv <cwd> [VAR=val ...] -- <uv args...>; sets OUT, RC, CALLED (0/1)
run_uv() {
    local cwd="$1"; shift
    local -a envs=()
    while [[ "$1" != -- ]]; do envs+=("$1"); shift; done; shift
    rm -f "$CALLS"
    OUT=$(cd "$cwd" && env -i HOME="$WORK" PATH="$BASEPATH" STUB_CALLS="$CALLS" \
          UV_CACHE_DIR="$CACHE" "${envs[@]}" uv "$@" 2>&1); RC=$?
    CALLED=0; [[ -s "$CALLS" ]] && CALLED=1
}
refused() {  # refused <label>
    assert_eq "$1: rc 3" "$RC" "3"
    assert_eq "$1: the real uv was NOT reached" "$CALLED" "0"
    assert_contains "$1: names the hardlink retry" "$OUT" "UV_LINK_MODE=hardlink uv"
    assert_contains "$1: names the EMPTY-dir rebuild" "$OUT" "rebuild into an EMPTY directory"
}
passed() {   # passed <label> <expected stub line>
    assert_eq "$1: rc 0" "$RC" "0"
    assert_eq "$1: argv reached the real uv unchanged" "$(cat "$CALLS" 2>/dev/null)" "$2"
}

# --- safety + non-vacuity preconditions ---------------------------------------
resolved=$(env -i PATH="$STUBS:/usr/bin:/bin" bash -c 'command -v uv')
[[ "$resolved" == "$STUBS/uv" ]] || th_abort "uv behind the wrapper resolves to '$resolved', not the stub — refusing to run"
n_links=$(stat -c %h "$WORK/lv/lib/python3.12/site-packages/pkg/__init__.py")
assert_eq "fixture: the linked venv's file really is hard-linked (4 = cache + three venvs)" "$n_links" "4"
assert_eq "fixture: the plain venv's file has link count 1" \
    "$(stat -c %h "$WORK/cv/lib/python3.12/site-packages/pkg/__init__.py")" "1"

echo '=== refused: a copy into a venv holding hard-linked files ==='
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/lv/bin/python" foo
refused "env copy, pip install --python"
assert_contains "env copy: names the target" "$OUT" "target:    $WORK/lv"
assert_contains "env copy: names a linked file and its count" "$OUT" "pkg/__init__.py, link count 4"
run_uv "$WORK" UV_LINK_MODE=hardlink -- pip install --link-mode copy --python "$WORK/lv" foo
refused "--link-mode copy overrides env hardlink"
run_uv "$WORK" -- pip sync --link-mode=clone -p "$WORK/lv/bin/python" req.txt
refused "--link-mode=clone (falls back to copy on NFS)"
run_uv "$WORK/proj" UV_LINK_MODE=copy -- sync
refused "uv sync in a project whose .venv is linked"
run_uv "$WORK" -- --directory "$WORK/proj" --link-mode copy add numpy
refused "global --directory before the subcommand, uv add"
run_uv "$WORK/ws/member" UV_LINK_MODE=copy -- sync
refused "workspace member resolves to the root .venv"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/locked/bin/python" foo
refused "a target whose scan fails is refused (fail closed)"
assert_contains "fail closed: says the scan failed" "$OUT" "could not be scanned"

echo '=== passed: nothing to write through ==='
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --target "$WORK/empty" foo
passed "copy into an EMPTY dir" "CALL [pip] [install] [--link-mode] [copy] [--target] [$WORK/empty] [foo]"
run_uv "$WORK/fresh" UV_LINK_MODE=copy -- sync
passed "copy, project with no .venv yet" "CALL [sync] [--link-mode] [copy]"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/cv/bin/python" foo
passed "copy into a venv with no hard-linked files" "CALL [pip] [install] [--link-mode] [copy] [--python] [$WORK/cv/bin/python] [foo]"
run_uv "$WORK" -- pip install --python "$WORK/lv/bin/python" foo
passed "default hardlink into the linked venv, one filesystem" "CALL [pip] [install] [--link-mode] [hardlink] [--python] [$WORK/lv/bin/python] [foo]"
run_uv "$WORK/proj" UV_LINK_MODE=copy -- run --no-sync python -c 'print(1 2)'
passed "run --no-sync, an argument with spaces" "CALL [run] [--no-sync] [python] [-c] [print(1 2)]"
run_uv "$WORK/proj" UV_LINK_MODE=copy -- lock
passed "a non-installing command" "CALL [lock]"
run_uv "$WORK" UV_LINK_MODE=copy UV_UNWRAPPED=1 -- pip install --python "$WORK/lv/bin/python" foo
passed "UV_UNWRAPPED=1 passes" "CALL [pip] [install] [--python] [$WORK/lv/bin/python] [foo]"
assert_contains "UV_UNWRAPPED=1 is loud" "$OUT" "UV_UNWRAPPED=1"

echo '=== symlinks: followed, not read as empty or copy (dep-manager skeptic case 1) ==='
ln -s "$WORK/lv" "$WORK/lvlink"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/lvlink" foo
refused "a symlinked venv ROOT"
assert_contains "symlinked root: names the physical target" "$OUT" "(-> $WORK/lv)"
mkvenv "$WORK/innerv" plain; rm -rf "$WORK/innerv/lib"; ln -s "$WORK/lv/lib" "$WORK/innerv/lib"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/innerv/bin/python" foo
refused "a symlinked dir INSIDE the venv"
mkvenv "$WORK/loopv" plain; ln -s .. "$WORK/loopv/lib/python3.12/site-packages/loop"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/loopv/bin/python" foo
refused "a symlink LOOP inside the venv"
assert_contains "symlink loop: fails closed as a scan failure" "$OUT" "could not be scanned"
mkdir -p "$WORK/base"; printf '#!/bin/sh\n' > "$WORK/base/python3"; ln "$WORK/base/python3" "$WORK/base/python3.x"
mkvenv "$WORK/interpv" plain; rm -f "$WORK/interpv/bin/python"; ln -s "$WORK/base/python3" "$WORK/interpv/bin/python"
assert_eq "fixture: the base interpreter really is hard-linked" "$(stat -L -c %h "$WORK/interpv/bin/python")" "2"
run_uv "$WORK" UV_LINK_MODE=copy -- pip install --python "$WORK/interpv" foo
passed "a hard-linked BASE interpreter behind bin/python is not counted" "CALL [pip] [install] [--link-mode] [copy] [--python] [$WORK/interpv] [foo]"

echo '=== relative paths resolve as uv resolves them (dep-manager skeptic case 2) ==='
mkdir -p "$WORK/sub" "$WORK/proj3"; printf '[project]\nname="p3"\n' > "$WORK/proj3/pyproject.toml"; mkvenv "$WORK/proj3/envx" linked
run_uv "$WORK" UV_LINK_MODE=copy UV_PROJECT_ENVIRONMENT=envx -- --directory proj3 sync
refused "a RELATIVE UV_PROJECT_ENVIRONMENT, against the project"
assert_contains "relative UPE: the target is the project's envx" "$OUT" "target:    $WORK/proj3/envx"
mkdir -p "$WORK/proj3/src"
run_uv "$WORK/proj3/src" UV_LINK_MODE=copy UV_PROJECT_ENVIRONMENT=envx -- sync
refused "a RELATIVE UV_PROJECT_ENVIRONMENT from a subdir: the project, not the cwd"
assert_contains "relative UPE from a subdir: still the project's envx" "$OUT" "target:    $WORK/proj3/envx"
run_uv "$WORK/sub" UV_LINK_MODE=copy -- --directory "$WORK" --project proj sync
refused "a RELATIVE --project, against --directory"
run_uv "$WORK/sub" UV_LINK_MODE=copy -- --directory "$WORK" pip install --python lv/bin/python foo
refused "a RELATIVE --python, against --directory"

echo '=== config link-mode cannot override the checked mode (dep-manager skeptic case 3) ==='
mkdir -p "$WORK/proj4"; printf '[project]\nname="p4"\n\n[tool.uv]\nlink-mode = "copy"\n' > "$WORK/proj4/pyproject.toml"; mkvenv "$WORK/proj4/.venv" linked
run_uv "$WORK/proj4" -- sync
passed "env unset + [tool.uv] link-mode=copy: hardlink is put on the CLI" "CALL [sync] [--link-mode] [hardlink]"
run_uv "$WORK/proj" -- sync --link-mode hardlink
passed "a user --link-mode is not duplicated" "CALL [sync] [--link-mode] [hardlink]"

echo '=== resolution: a second copy of the wrapper is never the real uv ==='
mkdir -p "$WORK/wrapcopy"; cp "$UVW_DIR/uv" "$WORK/wrapcopy/uv"
rm -f "$CALLS"
OUT=$(env -i HOME="$WORK" PATH="$UVW_DIR:$WORK/wrapcopy:$STUBS:/usr/bin:/bin" STUB_CALLS="$CALLS" uv --version 2>&1); RC=$?
assert_eq "two wrapper copies on PATH: rc 0" "$RC" "0"
assert_eq "two wrapper copies on PATH: the stub was reached" "$(cat "$CALLS" 2>/dev/null)" "CALL [--version]"

echo '=== cross-filesystem hardlink falls back to copy: refused ==='
if [[ -d /dev/shm && -w /dev/shm ]] && [[ "$(stat -c %d /dev/shm)" != "$(stat -c %d "$WORK")" ]]; then
    XFS=1
    SHM=$(mktemp -d /dev/shm/uv-link-guard.XXXXXX)
    run_uv "$WORK" UV_CACHE_DIR="$SHM" -- pip install --python "$WORK/lv/bin/python" foo
    refused "hardlink with the cache on another filesystem"
    assert_contains "cross-fs: says it falls back to copy" "$OUT" "falls back to COPY"
else
    for _i in 1 2 3 4 5; do th_skip "cross-filesystem case: no writable /dev/shm on another device here"; done
fi

# EXACT assertion total: an assertion lost to a subshell or early exit is RED.
_EXPECTED_ASSERTIONS=$(( 89 + 5 * XFS ))
_ran=$(( PASS + FAIL ))
if (( _ran == _EXPECTED_ASSERTIONS )); then
    printf '  PASS: every declared assertion executed (%d)\n' "$_EXPECTED_ASSERTIONS"; _th_pass
else
    printf '  FAIL: assertion count drifted — ran %d, expected %d\n' "$_ran" "$_EXPECTED_ASSERTIONS" >&2; _th_fail
fi
th_summary_and_exit
