#!/usr/bin/env bash
# test-slurm-mem-guard.sh — monitor/slurm-mem-guard.sh (bundle 49, the defect
# class the orchestrator raised: a fire test that counts ANY non-zero rc as
# "fired" passes on a missing interpreter).
#
# FAKE INTERPRETERS stand in for every way the fire arm can fail without the
# guard firing. Each one passes the CONTROL (a small allocation prints the
# right line and exits 0), so only the FIRE arm is under test, and each must
# land on 16 (inconclusive), never 0. A fake that fails the control must land
# on 14. The REAL python3 is the positive control: rc 0, verdict=proven.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"
SUBJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/slurm-mem-guard.sh"
[[ -x "$SUBJ" ]] || { echo "missing subject: $SUBJ" >&2; exit 1; }
PY=/usr/bin/python3
[[ -x "$PY" ]] || { echo "SKIP: no /usr/bin/python3"; exit 77; }
LIM=2097152   # 2 GiB, CHOSEN: small enough that the fire arm is cheap
W=$(mktemp -d "${TMPDIR:-/tmp}/smg.XXXXXX"); trap 'rm -rf "$W"' EXIT

# fake <name> <fire-arm body>: control-sized allocations (< 100 MiB) succeed
# properly; anything larger runs <fire-arm body>.
fake() {
    cat > "$W/$1" <<EOF
#!/bin/bash
if [ "\${3:-0}" -lt 104857600 ]; then echo MEMGUARD_ALLOC_OK; exit 0; fi
$2
EOF
    chmod +x "$W/$1"
}
fake rc1   'exit 1'
fake rc2   'exit 2'
fake rc126 'exit 126'
fake rc127 'exit 127'
fake rc139 'kill -SEGV $$'
fake sig-wrong-rc 'echo "MEMGUARD_FIRED MemoryError"; exit 1'
fake rc42-no-sig  'exit 42'
fake succeeds     'echo MEMGUARD_ALLOC_OK; exit 0'

_g() { out=$(env -i /bin/bash "$SUBJ" "$@" 2>&1); rc=$?; }

echo "=== the real interpreter: the guard is PROVEN, and a command runs under it ==="
_g --mem-kb $LIM --python "$PY"
assert_rc       "real python3: rc 0" "$rc" 0
assert_contains "real python3: verdict=proven with the MemoryError signature" "$out" "verdict=proven ulimit-v=$LIM control=ok fire=MemoryError"
# The CHILD reports its own RLIMIT_AS (ncbundle49-sk F3): the earlier form
# matched $LIM in the guard's SENTINEL line, so it passed with the command
# never run. CHILD-ULIMIT-V= can only come from the command itself.
_g --mem-kb $LIM --python "$PY" -- /bin/bash -c 'echo "CHILD-ULIMIT-V=$(ulimit -v)"'
assert_rc       "exec: the command runs (rc 0)" "$rc" 0
assert_contains "exec: …and the command itself reports the inherited limit" "$out" "CHILD-ULIMIT-V=$LIM"
_g --mem-kb $LIM --python "$PY" -- /bin/bash -c 'exit 7'
assert_rc "exec: the command's own rc is returned" "$rc" 7

echo "=== the defect class: every non-MemoryError failure of the fire arm is INCONCLUSIVE (16) ==="
for f in rc1 rc2 rc126 rc127 rc139 sig-wrong-rc rc42-no-sig; do
    _g --mem-kb $LIM --python "$W/$f"
    assert_rc       "fire arm $f: inconclusive (16), never proven" "$rc" 16
    assert_not_contains "fire arm $f: …does not say proven" "$out" "verdict=proven"
done
_g --mem-kb $LIM --python "$W/rc127" -- /bin/bash -c 'echo SHOULD-NOT-RUN'
assert_not_contains "an inconclusive guard never runs the command" "$out" "SHOULD-NOT-RUN"

echo "=== an over-limit allocation that SUCCEEDS is did-not-fire (15) ==="
_g --mem-kb $LIM --python "$W/succeeds"
assert_rc "allocation succeeded: 15" "$rc" 15

echo "=== the CONTROL arm: an interpreter that does not run is 14, not a fire ==="
_g --mem-kb $LIM --python "$W/does-not-exist"
assert_rc       "missing interpreter: control failed (14)" "$rc" 14
assert_contains "missing interpreter: …control-rc=127 named" "$out" "control-rc=127"
printf '#!/bin/bash\nkill -SEGV $$\n' > "$W/crash-all"; chmod +x "$W/crash-all"
_g --mem-kb $LIM --python "$W/crash-all"
assert_rc "interpreter that always crashes: 14" "$rc" 14

echo "=== --check proves an EXISTING limit, refuses a missing or larger one ==="
out=$(env -i /bin/bash -c "ulimit -v $LIM; /bin/bash '$SUBJ' --mem-kb $LIM --check --python $PY" 2>&1); rc=$?
assert_rc "--check under a set limit: 0" "$rc" 0
out=$(env -i /bin/bash -c "/bin/bash '$SUBJ' --mem-kb $LIM --check --python $PY" 2>&1); rc=$?
assert_rc "--check with no limit (unlimited): 13" "$rc" 13
out=$(env -i /bin/bash -c "ulimit -v $((LIM * 2)); /bin/bash '$SUBJ' --mem-kb $LIM --check --python $PY" 2>&1); rc=$?
assert_rc "--check with a LARGER limit than --mem: 13" "$rc" 13

echo "=== usage ==="
_g --python "$PY"
assert_rc "no --mem-kb: 2" "$rc" 2
_g --mem-kb 8G
assert_rc "non-integer --mem-kb: 2" "$rc" 2
_g --mem-kb $LIM --check -- true
assert_rc "--check with a command: 2" "$rc" 2

EXPECTED_ASSERTIONS=30
if (( PASS + FAIL != EXPECTED_ASSERTIONS )); then printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED_ASSERTIONS" >&2; _th_fail; fi
th_summary_and_exit
