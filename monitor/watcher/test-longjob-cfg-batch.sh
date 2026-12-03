#!/usr/bin/env bash
# monitor/watcher/test-longjob-cfg-batch.sh — longjob-watch.sh reads its config
# in ONE `config/load.sh --get`, including when every key is at its default
# (your-org/nexus-code#1924).
#
# Run: bash monitor/watcher/test-longjob-cfg-batch.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.
#
# THE DEFECT. `load.sh --get` answers a missing key with an EMPTY line, and
# `$(…)` deletes trailing empty lines. With every longjob key at its default,
# which is the normal config, the captured answer was the header alone, so the
# reader marked nothing as answered and fell back to ten per-key loads: the
# #1917 batch never took effect (measured 2026-10-23: 11 load.sh per
# `ledger-verdict`, ~5 s at load 85, and pane-state.sh asks once per window).
# Nothing failed and every value came out right, which is why no suite saw it.
# So this suite asserts the COUNT, and the value next to it.
#
# THE VALUE IS OBSERVED, NOT ASSUMED. `ledger-verdict` on a ledger that records
# no poll_seconds and polled long ago prints `stale … poll_seconds <P> + 30`,
# where P is the reader's own POLL_SECONDS. A count of 1 with the wrong P would
# be a batch that answered the wrong thing.
#
# THE NEGATIVE CONTROL is case D: a load.sh that dies part-way through the list
# must NOT have its missing lines read as empty values; the reader must fall
# back to per-key loads, as before.
#
# NO REAL CONFIG: a fixture NEXUS_ROOT with its own config/nexus.yml, and a
# load.sh wrapper that counts calls and execs the repo's real load.sh.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MON=$(cd "$_test_dir/.." && pwd)
REPO=$(cd "$MON/.." && pwd)
LJ="$MON/longjob-watch.sh"
REAL_LOAD="$REPO/config/load.sh"

# ---- POPULATION DECLARATION (your-org/nexus-code#1078) --------------------
. "$_test_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' "$LJ" "$REAL_LOAD"
}
gp_handle "$@"

. "$_test_dir/_test_helpers.sh"
PASS=0; FAIL=0; SKIP=0

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not on PATH"; exit 77; }
python3 -c 'import yaml' 2>/dev/null || { echo "SKIP: python3 yaml not importable (load.sh needs it)"; exit 77; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-longjob-cfg-batch.XXXXXX")
trap 'rm -rf "${WORK:?}"' EXIT
FROOT="$WORK/root"; mkdir -p "$FROOT/config" "$WORK/state"
COUNT="$WORK/load-calls"

# The counting wrapper. FAKE_MODE=crash prints the header and ONE value line,
# then exits 1: a load.sh that died part-way through a --get.
cat > "$FROOT/config/load.sh" <<EOF
#!/usr/bin/env bash
printf 'x\n' >> "$COUNT"
if [[ "\${FAKE_MODE:-}" == crash && "\${1:-}" == --get ]]; then
    printf 'load.sh --get v1\n7\n'; exit 1
fi
exec "$REAL_LOAD" "\$@"
EOF
chmod +x "$FROOT/config/load.sh"

# Every MONITOR_LONGJOB_* override would bypass the config read under test.
for v in $(compgen -v MONITOR_LONGJOB_); do unset "$v"; done

now=$(date +%s)
SP="$WORK/state/longjob/sp"; mkdir -p "$SP/watches"
printf '{"version":2,"service":"polling","pid":%s,"last_poll":%s}\n' "$$" "$(( now - 100000 ))" > "$SP/dispatcher.json"

run_case() {   # <yaml> [FAKE_MODE] -> sets CALLS and P
    printf '%s\n' "$1" > "$FROOT/config/nexus.yml"
    : > "$COUNT"
    local out
    out=$(FAKE_MODE="${2:-}" NEXUS_ROOT="$FROOT" NEXUS_STATE_DIR="$WORK/state" \
          "$LJ" ledger-verdict "$SP/dispatcher.json" --now "$now" 2>/dev/null)
    CALLS=$(grep -c . "$COUNT")
    P=$(sed -nE 's/.*poll_seconds ([0-9]+) \+ 30.*/\1/p' <<<"$out")
    OUT=$out
}

echo "=== A: every key at its default — ONE load.sh, defaults applied ==="
run_case 'monitor: {}'
assert_eq "A the verdict is the stale arm (the observation below is reachable)" "${OUT%%|*}" "stale"
assert_eq "A one load.sh for the whole config (the bug: 11)" "$CALLS" "1"
assert_eq "A POLL_SECONDS is the default 20" "$P" "20"

echo "=== B: the FIRST key set, the rest default — trailing empty lines lost — still ONE load.sh ==="
run_case $'monitor:\n  longjob:\n    poll_seconds: 7'
assert_eq "B one load.sh" "$CALLS" "1"
assert_eq "B POLL_SECONDS comes from the batch" "$P" "7"

echo "=== C: the LAST key set (no trailing empty line) — one load.sh (control: worked before too) ==="
run_case $'monitor:\n  longjob:\n    emit_min_gap_ms: 900'
assert_eq "C one load.sh" "$CALLS" "1"
assert_eq "C POLL_SECONDS is the default 20" "$P" "20"

echo "=== D: load.sh dies part-way through --get — its missing lines are NOT read as empty ==="
run_case 'monitor: {}' crash
# 1 batch + 9 per-key fallbacks: the keys after the one line it printed.
assert_eq "D the unanswered keys fall back to per-key loads" "$CALLS" "10"
assert_eq "D the one answered key is used" "$P" "7"

EXPECTED_ASSERTIONS=9
echo
if (( PASS + FAIL != EXPECTED_ASSERTIONS )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. Some assertion did not execute.\n' \
        "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS" >&2
    _th_fail
fi
th_summary_and_exit
