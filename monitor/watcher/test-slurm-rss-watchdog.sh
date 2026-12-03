#!/usr/bin/env bash
# test-slurm-rss-watchdog.sh — monitor/slurm-rss-watchdog, the template's M2 (Chromium)
# memory guard (#509): RSS summed over the WHOLE process tree, orphans kept by a
# subreaper, the group killed on fire, SENTINEL lines.
#
# The self-test is the in-job proof; here each property it relies on is removed by a
# MUTANT (a copy; the subject is never edited) and the self-test must then refuse (9):
# no subreaper, group/session-only membership, per-process max instead of the sum.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/_test_helpers.sh"
. "$(dirname "${BASH_SOURCE[0]}")/../_guard_population.sh"
gp_population() { printf '%s\n' monitor/slurm-rss-watchdog; }
gp_handle "$@"
SUBJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/slurm-rss-watchdog"
PY=/usr/bin/python3
[[ -x "$PY" ]] || { echo "SKIP: no /usr/bin/python3"; exit 77; }
W=$(mktemp -d "${TMPDIR:-/tmp}/rssw.XXXXXX") || exit 2
trap 'rm -rf "$W"' EXIT
wd() { RC=0; OUT=$(timeout -k 10 120 "$PY" -I "$@" < /dev/null 2>&1) || RC=$?; }

echo "── the self-test"
wd "$SUBJ" --self-test
assert_eq "self-test: exit 0" "$RC" 0
assert_contains "self-test: proven" "$OUT" "SENTINEL slurm-rss-watchdog verdict=proven control=ok fire=tree-sum+setsid-orphan killed=all"
assert_contains "self-test: the control did not fire" "$OUT" "verdict=ok peak-mb="
assert_contains "self-test: the fire arm fired" "$OUT" "verdict=fired"

echo "── mutants: the self-test must refuse each"
mutant() {   # mutant <name> <old> <new>
    python3 - "$SUBJ" "$W/$1" "$2" "$3" <<'PY' || { printf '  FAIL: FIXTURE mutant %s did not apply\n' "$1" >&2; _th_fail; }
import sys
s = open(sys.argv[1]).read()
if s.count(sys.argv[3]) != 1:
    sys.exit('pattern matches %d times' % s.count(sys.argv[3]))
open(sys.argv[2], 'w').write(s.replace(sys.argv[3], sys.argv[4]))
PY
}
mutant no-subreaper 'libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0' 'False'
wd "$W/no-subreaper" --self-test
assert_eq "mutant no-subreaper: exit 9" "$RC" 9
assert_contains "mutant no-subreaper: did-not-fire" "$OUT" "verdict=did-not-fire"
mutant group-only '    out, stack = set(), [me]' '    out, stack = set(), []'
wd "$W/group-only" --self-test
assert_eq "mutant group/session only: exit 9" "$RC" 9
mutant per-process '        rss = sum(t[m][3] for m in mem if m in t)' '        rss = max([t[m][3] for m in mem if m in t] or [0])'
wd "$W/per-process" --self-test
assert_eq "mutant per-process max: exit 9" "$RC" 9
# the orphans the mutants leave behind sleep 30 s; they are reaped by init, not by this suite

echo "── guard behaviour"
wd "$SUBJ" --limit-mb 500 -- "$PY" -c 'import sys; sys.exit(3)'
assert_eq "the command's rc passes through" "$RC" 3
assert_contains "ok SENTINEL with the rc" "$OUT" "limit-mb=500 rc=3"
wd "$SUBJ" --limit-mb 500 -- "$PY" -c 'import os, signal; os.kill(os.getpid(), signal.SIGKILL)'
assert_eq "a signal death is 128+sig" "$RC" 137
wd "$SUBJ" --limit-mb 500 -- /nonexistent/chrome
assert_eq "an unexecutable command: 127" "$RC" 127
wd "$SUBJ" --limit-mb 500 -- "$PY" -c 'import os, time
if os.fork() == 0:
    time.sleep(60)
    os._exit(0)
print("main done")'
assert_eq "leftovers after the main command: its rc (0)" "$RC" 0
assert_contains "leftovers are killed and counted" "$OUT" "leftovers-killed=1"
# TERM to the watchdog (an outer timeout) kills the tree and exits 128+15
RC=0; OUT=$(timeout -k 5 3 "$PY" -I "$SUBJ" --limit-mb 500 -- "$PY" -c 'import time; time.sleep(60)' < /dev/null 2>&1) || RC=$?
assert_eq "TERM from an outer timeout: 124 (timeout's own code)" "$RC" 124
assert_contains "TERM: the watchdog says it was signalled" "$OUT" "verdict=signalled signal=15"
wd "$SUBJ" --limit-mb 0 -- true
assert_eq "--limit-mb 0: usage 2" "$RC" 2
wd "$SUBJ" --limit-mb 100
assert_eq "no command: usage 2" "$RC" 2

# The expected count is DERIVED from this file, never a hand constant (orchestrator, #509 r2):
# every assertion line outside a helper body counts 1, and each call of a helper counts the
# assertion lines in its body. Valid because no assertion sits in a loop or an if-branch here:
# this suite has none.
EXPECTED=$(python3 - "${BASH_SOURCE[0]}" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding='utf-8').read().split('\n')
ASSERT = re.compile(r'^\s*(assert_[a-z_]+|th_skip)\s')
helpers, cur, body = {}, None, set()
for i, l in enumerate(lines):
    m = re.match(r'^([a-z_][a-z0-9_]*)\(\) \{', l)
    if m and not l.rstrip().endswith('}'):
        cur = m.group(1); helpers[cur] = 0; body.add(i); continue
    if cur:
        body.add(i)
        if l == '}':
            cur = None
        elif ASSERT.match(l):
            helpers[cur] += 1
n = 0
for i, l in enumerate(lines):
    if i in body:
        continue
    if ASSERT.match(l):
        n += 1
        continue
    m = re.match(r'^\s*(?:[A-Z_]+=\S+\s+)*([a-z_][a-z0-9_]*)\s', l)
    if m and m.group(1) in helpers:
        n += helpers[m.group(1)]
print(n)
PY
) || EXPECTED=-1
echo "  derived EXPECTED=$EXPECTED (assertion sites in this file)"
_total=$(( PASS + FAIL + ${SKIP:-0} ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
