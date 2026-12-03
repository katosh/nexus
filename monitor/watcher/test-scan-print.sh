#!/usr/bin/env bash
# test-scan-print.sh — `ng scan-print` / monitor/scan-print.sh counts scan-rule
# matches BEFORE it prints anything (your-org/nexus-code#2143). Fixtures use
# invented tokens only.
#
# Run: bash monitor/watcher/test-scan-print.sh
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=monitor/watcher/_test_helpers.sh
. "$_test_dir/_test_helpers.sh"
SP="$_test_dir/../scan-print.sh"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ut-scanprint.XXXXXX"); trap 'rm -rf "$WORK"' EXIT

printf 'zztoken_1\n' > "$WORK/pat"
printf 'line one\nline two\nline three\n' > "$WORK/clean"
printf 'line one\nline two ZZTOKEN_1 here\nline three\n' > "$WORK/hit"
printf 'AB 12\n' > "$WORK/spaced"; printf 'ab_12\n' > "$WORK/pat2"
: > "$WORK/emptypat"; printf '\n  \n' > "$WORK/blankpat"
run() { out=$(timeout 30 bash "$SP" "$@" 2>"$WORK/err"); rc=$?; err=$(<"$WORK/err"); }

echo '=== a clean file prints the range ==='
run "$WORK/pat" "$WORK/clean" 2,3
assert_eq "clean range exit 0" "$rc" "0"
assert_eq "clean range prints lines 2-3" "$out" "$(printf 'line two\nline three')"
run "$WORK/pat" "$WORK/clean"
assert_eq "no range prints the whole file" "$out" "$(printf 'line one\nline two\nline three')"

echo '=== a hit refuses: stdout empty, exit 3 ==='
run "$WORK/pat" "$WORK/hit"
assert_eq "hit exit 3" "$rc" "3"
assert_empty "hit prints nothing on stdout" "$out"
echo '=== a hit outside the requested range still refuses ==='
run "$WORK/pat" "$WORK/hit" 1,1
assert_eq "out-of-range hit exit 3" "$rc" "3"
assert_empty "out-of-range hit prints nothing" "$out"

echo '=== the pattern file is lower case, the text upper case (-i) ==='
assert_contains "refusal states a count" "$err" "1 matching line(s)"

echo '=== the refusal leaks neither the pattern nor the matched line ==='
assert_not_contains "no pattern in the refusal" "$err" "zztoken"
assert_not_contains "no matched text in the refusal" "$err" "here"

echo '=== --normalised ==='
run "$WORK/pat2" "$WORK/spaced"
assert_eq "plain mode accepts 'AB 12' against AB_12" "$rc" "0"
run --normalised "$WORK/pat2" "$WORK/spaced"
assert_eq "--normalised refuses 'AB 12' against AB_12" "$rc" "3"
printf 'x\nZZTOKEN\xe2\x80\x901 y\n' > "$WORK/dash"
run --normalised "$WORK/pat" "$WORK/dash"
assert_eq "--normalised refuses a U+2010 hyphen variant" "$rc" "3"

echo '=== --check ==='
run --check "$WORK/pat" "$WORK/clean"
assert_eq "--check clean exit 0" "$rc" "0"
assert_empty "--check clean prints nothing" "$out"
run --check "$WORK/pat" "$WORK/hit"
assert_eq "--check hit exit 3" "$rc" "3"

echo '=== exit 2: nothing printed ==='
run "$WORK/emptypat" "$WORK/clean"
assert_eq "empty pattern file exit 2" "$rc" "2"
assert_empty "empty pattern file prints nothing" "$out"
printf 'zztoken_1\r\n' > "$WORK/crlfpat"
run "$WORK/crlfpat" "$WORK/clean"
assert_eq "CRLF pattern file exit 2 (refused, never a silent match-nothing)" "$rc" "2"
run "$WORK/blankpat" "$WORK/clean"
assert_eq "blank-only pattern file exit 2" "$rc" "2"
run "$WORK/pat" "$WORK/missing"
assert_eq "missing file exit 2" "$rc" "2"
run "$WORK/pat" "$WORK/clean" "2;3"
assert_eq "bad range exit 2" "$rc" "2"
assert_empty "bad range prints nothing" "$out"
run "$WORK/pat"
assert_eq "usage exit 2" "$rc" "2"

EXPECTED=24   # counted: 24 top-level assert_* calls in this file
if (( PASS + FAIL != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
