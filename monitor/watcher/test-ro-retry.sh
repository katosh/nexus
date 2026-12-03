#!/usr/bin/env bash
# test-ro-retry.sh — bounded retry of nexus state writes through a short
# read-only blip (your-org/nexus-code#1905; monitor/_ro_retry.sh).
#
# THE PLANT. A real EROFS needs a read-only MOUNT, which a suite must not
# create. The fixture makes the WRITE fail for real (a 0555 directory, EACCES)
# and plants the one judgement the helper makes, "is this directory read-only
# right now", through NEXUS_RO_RETRY_CLASSIFY_FN reading a flag file. The
# blip "heals" when a background timer restores 0755 and drops the flag.
# R6 pins the REAL classifier separately: EACCES is NOT read-only.
#
# Properties:
#   R1 success first time: rc 0, nothing logged
#   R2 a blip that heals inside the budget: rc 0, stderr SILENT, one `healed` row
#   R3 a persistent read-only dir: the command's own rc after the budget,
#      its stderr shown, one `exhausted` row (retry never hides a failure)
#   R4 a non-read-only failure returns AT ONCE with its rc (no retry, no row)
#   R5 stdout passes through untouched
#   R6 the real classifier: writable -> ok; missing subdir -> its parent;
#      EACCES -> other (never retried)
#   R7 ng report-init: a blip is waited out; a persistent failure is a loud
#      rc 1 with NO path printed (it used to print the path and exit 0)
#   R8 every in-scope write site goes through the helper (enumerated)
#
# Run: bash monitor/watcher/test-ro-retry.sh

set -uo pipefail
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# ---- POPULATION DECLARATION (your-org/nexus-code#1078) ----
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' \
        "$_dir/../_ro_retry.sh" \
        "$_dir/../send.sh" \
        "$_dir/../paste-followup.sh" \
        "$_dir/_lib.sh" \
        "$_dir/../ng" \
        "$_dir/../_channel_lib.sh" \
        "$_dir/../request-channel.sh" \
        "$_dir/../longjob-watch.sh" \
        "$_dir/../hooks/decision-emit.sh"
}
gp_handle "$@"
_mon=$(cd "$_dir/.." && pwd)
. "$_dir/_test_helpers.sh"
. "$_mon/_ro_retry.sh"

W=$(mktemp -d "${TMPDIR:-/tmp}/roretry.XXXXXX")
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
if [[ "$(id -u)" == 0 ]]; then th_skip "root ignores 0555; the plant cannot make a write fail"; fi

export NEXUS_RO_RETRY_LOG="$W/ro-retries.tsv"
export NEXUS_FS_OUTAGE_MARKER="$W/outage.roots"   # never the real one
FLAG="$W/ro-flag"
# DETERMINISTIC heal (no timer): with HEAL_ON_CLASSIFY set, the FIRST
# classification of a failure restores 0755 and drops the flag, so exactly one
# attempt fails and the retry succeeds. A timer is NOT used: under load `ng`
# takes longer to start than a 1 s blip lasts, and the planted failure then
# never happened (R7b passed VACUOUSLY on the loaded host and failed in CI).
planted_classify() {
    [[ -e "$FLAG" ]] || { printf ok; return 0; }
    if [[ -n "${HEAL_ON_CLASSIFY:-}" ]]; then chmod 0755 "$HEAL_ON_CLASSIFY"; rm -f "$FLAG"; fi
    printf ro
}
export -f planted_classify
export FLAG
D="$W/d"; mkdir -p "$D"
write_line() { printf '%s\n' "$2" >> "$1"; }
rows() { local n=0; [[ -f "$NEXUS_RO_RETRY_LOG" ]] && n=$(wc -l < "$NEXUS_RO_RETRY_LOG"); printf '%s' "$(( n ))"; }
# blip: make D read-only (for real: 0555) and flag it; the planted classifier
# heals it on its first call (see above). A 0555 dir refuses a NEW file only:
# every planted write targets a new name.
blip() { chmod 0555 "$D"; : > "$FLAG"; }

echo "== R1 success first time"
NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify nexus_ro_retry --label t "$D" write_line "$D/f" one 2>"$W/err"; rc=$?
assert_rc "R1 rc 0" "$rc" 0
assert_eq "R1 no ledger row" "$(rows)" 0
assert_eq "R1 the line was written" "$(cat "$D/f")" "one"

echo "== R2 a blip that heals within the budget"
blip
t0=$SECONDS
HEAL_ON_CLASSIFY="$D" NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify NEXUS_RO_RETRY_BUDGET_SECONDS=8 \
    nexus_ro_retry --label r2 "$D" write_line "$D/f2" two 2>"$W/err"; rc=$?
assert_rc "R2 rc 0 after the blip healed" "$rc" 0
assert_eq "R2 the write landed exactly once" "$(grep -c '^two$' "$D/f2")" 1
assert_eq "R2 stderr SILENT (the failed attempts' errors are dropped)" "$(cat "$W/err")" ""
assert_eq "R2 one ledger row" "$(rows)" 1
assert_contains "R2 …marked healed, with its label" "$(tail -1 "$NEXUS_RO_RETRY_LOG")" $'\thealed\t'
assert_contains "R2 …and its label" "$(tail -1 "$NEXUS_RO_RETRY_LOG")" $'\tr2\t'
(( SECONDS - t0 <= 6 )) && fast=yes || fast=no
assert_eq "R2 it returned soon after the heal, not at the budget" "$fast" yes

echo "== R3 a persistent read-only dir: the original failure, after the budget"
chmod 0555 "$D"; : > "$FLAG"
t0=$SECONDS
NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify NEXUS_RO_RETRY_BUDGET_SECONDS=2 \
    nexus_ro_retry --label r3 "$D" write_line "$D/g" three 2>"$W/err"; rc=$?
el=$(( SECONDS - t0 ))
chmod 0755 "$D"; rm -f "$FLAG"
assert_rc "R3 the command's own rc (1), not a success" "$rc" 1
assert_contains "R3 its stderr is shown" "$(cat "$W/err")" "Permission denied"
(( el >= 2 && el <= 6 )) && bounded=yes || bounded="no (${el}s)"
assert_eq "R3 it waited the budget and no longer" "$bounded" yes
assert_contains "R3 an exhausted row" "$(tail -1 "$NEXUS_RO_RETRY_LOG")" $'\texhausted\t'
assert_no_file "R3 nothing was written" "$D/g"

echo "== R4 a failure that is not read-only returns at once"
n0=$(rows); t0=$SECONDS
NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify nexus_ro_retry "$D" bash -c 'echo boom >&2; exit 7' 2>"$W/err"; rc=$?
assert_rc "R4 rc preserved (7)" "$rc" 7
assert_eq "R4 no wait" "$(( SECONDS - t0 <= 1 ))" 1
assert_eq "R4 stderr shown" "$(cat "$W/err")" "boom"
assert_eq "R4 no ledger row" "$(rows)" "$n0"

echo "== R5 stdout passes through"
out=$(NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify nexus_ro_retry "$D" printf 'a b\n')
assert_eq "R5 stdout intact" "$out" "a b"

echo "== R6 the real classifier"
assert_eq "R6 writable dir -> ok" "$(_nexus_ro_retry_classify "$D")" ok
assert_eq "R6 a missing subdir is probed at its parent -> ok" "$(_nexus_ro_retry_classify "$D/not/yet")" ok
mkdir -p "$W/ro"; chmod 0555 "$W/ro"
assert_eq "R6 EACCES -> other (NOT retried: permissions are not a blip)" "$(_nexus_ro_retry_classify "$W/ro")" other
chmod 0755 "$W/ro"
assert_eq "R6 the probe leaves nothing behind" "$(find "$D" -name '.nexus-ro-probe.*' | wc -l)" 0

echo "== R7 ng report-init"
FN="$W/nexus"; mkdir -p "$FN/monitor" "$FN/config" "$FN/reports"
for f in ng _bookkeeping.sh _nexus-root.sh _ro_retry.sh; do cp "$_mon/$f" "$FN/monitor/$f"; done
printf '#!/bin/bash\ncase "${1:-}" in github.repo) printf o/r;; github.user_login) printf u;; *) exit 2;; esac\n' > "$FN/config/load.sh"
chmod +x "$FN/config/load.sh"
# The session id is PINNED (a synthetic UUID, CODEX_THREAD_ID removed): with no
# CLAUDE_CODE_SESSION_ID, report-init falls through to its transcript-scan
# heuristic, which WARNS on stderr wherever ~/.claude transcripts exist. So R7b's
# "no error printed" measured the caller's environment rather than the retry
# path: green in an agent shell, red in a Slurm job (dev gate 1000101), green in
# CI (no transcripts). Measured: 60/0 with the variable, 59/1 on R7b without it.
ri() {   # <slug> [env...] -> RI_OUT RI_ERR RI_RC
    local slug="$1"; shift
    ( cd "$FN" && env -u CODEX_THREAD_ID NEXUS_WORKER_WINDOW="" NEXUS_ROOT="$FN" \
        CLAUDE_CODE_SESSION_ID=00000000-0000-4000-8000-000000000001 "$@" \
        "$FN/monitor/ng" report-init "$slug" --reports-dir "$FN/reports" ) >"$W/ri.out" 2>"$W/ri.err"
    RI_RC=$?; RI_OUT=$(cat "$W/ri.out"); RI_ERR=$(cat "$W/ri.err")
}
ri baseline
assert_rc "R7a healthy: rc 0" "$RI_RC" 0
assert_file_exists "R7a …the file exists" "$RI_OUT"
D="$FN/reports"; blip
ri blipped HEAL_ON_CLASSIFY="$D" NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify NEXUS_RO_RETRY_BUDGET_SECONDS=8
assert_rc "R7b a blip during report-init: rc 0" "$RI_RC" 0
assert_file_exists "R7b …and the report EXISTS" "${RI_OUT:-/nonexistent}"
assert_eq "R7b …with no error printed" "$RI_ERR" ""
assert_contains "R7b …and the planted failure REALLY happened (a healed retry is logged)" \
    "$(tail -1 "$NEXUS_RO_RETRY_LOG" 2>/dev/null)" $'\thealed\t'
assert_contains "R7b …for report-init" "$(tail -1 "$NEXUS_RO_RETRY_LOG" 2>/dev/null)" $'\treport-init\t'
chmod 0555 "$FN/reports"
ri refused
chmod 0755 "$FN/reports"
assert_rc "R7c unwritable reports dir: rc 1 (was a manufactured rc 0)" "$RI_RC" 1
assert_eq "R7c …and NO path on stdout" "$RI_OUT" ""
assert_contains "R7c …a refusal that says nothing was created" "$RI_ERR" "NO report was created"

echo "== R9 a DECLARED outage is tried once, not waited out (skeptic F3 on #1911)"
mkdir -p "$W/root9/x"; D9="$W/root9/x"
printf '%s\n' "$W/root9" > "$NEXUS_FS_OUTAGE_MARKER"
chmod 0555 "$D9"; : > "$FLAG"
t0=$SECONDS
NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify NEXUS_RO_RETRY_BUDGET_SECONDS=4 \
    nexus_ro_retry "$D9" write_line "$D9/n" x 2>/dev/null; rc=$?
assert_rc "R9 under a declared outage: the command's own rc" "$rc" 1
assert_eq "R9 …at once, no wait" "$(( SECONDS - t0 <= 1 ))" 1
printf '%s\n' "$W/elsewhere" > "$NEXUS_FS_OUTAGE_MARKER"
t0=$SECONDS
NEXUS_RO_RETRY_CLASSIFY_FN=planted_classify NEXUS_RO_RETRY_BUDGET_SECONDS=2 \
    nexus_ro_retry "$D9" write_line "$D9/n" x 2>/dev/null; rc=$?
assert_rc "R9 a marker for ANOTHER root: still retried, then its rc" "$rc" 1
assert_eq "R9 …after waiting the budget" "$(( SECONDS - t0 >= 2 ))" 1
chmod 0755 "$D9"; rm -f "$FLAG" "$NEXUS_FS_OUTAGE_MARKER"

echo "== R8 every in-scope write site goes through the helper"
# The scope (#1905): nexus STATE writes that a blip must not fail. One
# <file>:<label> per site; a site rewritten without the helper fails here.
SITES=(
  send.sh:ng-send-ledger send.sh:ng-send-stamp
  paste-followup.sh:paste-followup-stamp
  watcher/_lib.sh:machine-input-stamp
  ng:action-log ng:report-init ng:skeptic-arm-ledger ng:skeptic-marker
  ng:decision-ack ng:decision-answer
  _channel_lib.sh:chan-publish request-channel.sh:request-id
  longjob-watch.sh:longjob-spool longjob-watch.sh:longjob-spec
  hooks/decision-emit.sh:decision-emit
)
for site in "${SITES[@]}"; do
    f=${site%%:*}; l=${site#*:}
    n=$(grep -cF -- "nexus_ro_retry --label $l " "$_mon/$f")
    assert_eq "R8 monitor/$f routes '$l' through nexus_ro_retry" "$n" 1
done
# And every file that calls the helper either sources it or defines the
# documented pass-through fallback, so a partial copy still writes once.
for f in send.sh paste-followup.sh watcher/_lib.sh ng _channel_lib.sh longjob-watch.sh hooks/decision-emit.sh; do
    n=$(grep -c 'declare -F nexus_ro_retry >/dev/null 2>&1 || nexus_ro_retry()' "$_mon/$f")
    assert_eq "R8 monitor/$f has the pass-through fallback" "$n" 1
done

# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
EXPECTED=60
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi

th_summary_and_exit
