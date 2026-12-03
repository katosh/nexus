#!/usr/bin/env bash
# test-recover-service-tz-env.sh — a service launched by recovery gets the
# nexus time zone WHATEVER its caller had (your-org/nexus-code#1885 item 10).
#
# THE DEFECT. `_recover_launch_service` is the one launch path for every
# registry service (svc.sh start/restart, the watcher's service-health
# recovery, bootstrap-recover). The supervisor inherited TZ from its CALLER.
# Agent shells have it (monitor/shellenv/tmpdir.sh); the watcher and a boot-time
# recovery do not. Measured after the 2026-10-18 host reboot: the watcher and
# the service it relaunched both had no TZ in /proc/<pid>/environ, and two
# analysis services logged in UTC.
#
# WHAT THIS PINS, against the REAL `_recover_launch_service` with a stub
# service that records its own environment (a short-lived script, never a real
# service, never the live registry, never the primary's .state):
#
#   A  a STRIPPED boot env (`env -i`, no TZ): the service gets the zone NAME
#      derived from the localtime link, with the matching TZDIR.
#   U  the caller's explicit TZ=UTC is kept.
#   E  the caller's explicit EMPTY TZ (libc's UTC) is kept, not overwritten.
#   T  TZ-only mode leaves the service's TMPDIR alone (unset stays unset) and
#      does not leak its own marker variable into the service.
#
# Hermetic: NEXUS_TZ_LOCALTIME points at a fixture link into a fixture zoneinfo
# tree, so the expected zone is this suite's, not the host's.
#
# Run: bash monitor/watcher/test-recover-service-tz-env.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$_test_dir/../.." && pwd)
SRC="$REPO_ROOT/monitor/bootstrap-recover.sh"
. "$_test_dir/_test_helpers.sh"
[[ -r "$SRC" ]] || th_abort "missing $SRC"
[[ -r "$REPO_ROOT/monitor/shellenv/tmpdir.sh" ]] || th_abort "missing monitor/shellenv/tmpdir.sh"

. "$_test_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' 'monitor/bootstrap-recover.sh' 'monitor/shellenv/tmpdir.sh' 'monitor/svc.sh'
}
gp_handle "$@"

WORK=$(mktemp -d -t nexus-recover-tzenv-XXXXXX) || th_abort "mktemp"
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/wd" "$WORK/home" "$WORK/zi/zoneinfo/Proj" "$WORK/state/services"
: > "$WORK/zi/zoneinfo/Proj/Zone"
ln -s "$WORK/zi/zoneinfo/Proj/Zone" "$WORK/localtime"

# The stub service: record the environment the supervised process starts with.
cat > "$WORK/wd/record.sh" <<'S'
#!/usr/bin/env bash
out="$1"
{
    printf 'TZ=%s\n'     "${TZ-<unset>}"
    printf 'TZDIR=%s\n'  "${TZDIR-<unset>}"
    printf 'TMPDIR=%s\n' "${TMPDIR-<unset>}"
    printf 'ONLY=%s\n'   "${NEXUS_SHELLENV_TZ_ONLY-<unset>}"
} > "$out.tmp" && mv -f "$out.tmp" "$out"
sleep 1
S
chmod +x "$WORK/wd/record.sh"

COMMON=(PATH=/usr/bin:/bin HOME="$WORK/home" NEXUS_ROOT="$REPO_ROOT" NEXUS_STATE_DIR="$WORK/state"
        NEXUS_TZ_LOCALTIME="$WORK/localtime")
# _launch <arm> [VAR=value …] — the REAL launch helper under a stripped env plus
# the given assignments, then wait (bounded) for the stub's record.
_launch() {
    local arm="$1"; shift
    local rec="$WORK/rec-$arm" i
    env -i "${COMMON[@]}" "$@" bash -c '
        source "$1" >/dev/null 2>&1 || exit 97
        _recover_launch_service "svc-$2" "$3/wd" "$3/wd/record.sh $3/rec-$2" "$3/svc-$2.log" >/dev/null 2>&1
    ' _ "$SRC" "$arm" "$WORK"
    for ((i = 0; i < 100; i++)); do [[ -s "$rec" ]] && break; sleep 0.1; done
}
_val() { sed -n "s/^$2=//p" "$WORK/rec-$1" 2>/dev/null; }

# ── A: a stripped boot env, no TZ at all ─────────────────────────────────────
_launch A
assert_file_exists "A: the stub service ran and recorded its env" "$WORK/rec-A"
assert_eq "A (no TZ in the caller): the service gets the zone NAME from the localtime link" "$(_val A TZ)" "Proj/Zone"
assert_eq "A: …with the matching TZDIR" "$(_val A TZDIR)" "$WORK/zi/zoneinfo"

# ── U / E: an explicit caller value wins ─────────────────────────────────────
_launch U TZ=UTC
assert_eq "U: the caller's explicit TZ=UTC is kept" "$(_val U TZ)" "UTC"
_launch E TZ=
assert_eq "E: the caller's explicit EMPTY TZ (libc's UTC) is kept, not replaced" "$(_val E TZ)" ""

# ── T: TZ-only mode touches nothing else ─────────────────────────────────────
assert_eq "T: the service's TMPDIR is left as the caller had it (unset)" "$(_val A TMPDIR)" "<unset>"
assert_eq "T: the TZ-only marker does not leak into the service" "$(_val A ONLY)" "<unset>"

EXPECTED=7
if (( PASS + FAIL != EXPECTED )); then
    printf '  FAIL: assertion census %d != EXPECTED %d — an assertion did not run, or one was added without updating EXPECTED\n' \
        "$(( PASS + FAIL ))" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
