#!/usr/bin/env bash
# test-upload-asset-layout.sh — upload-asset.sh refuses a placement outside
# assets/<issue-N>/ (exit 8), BEFORE anything is
# staged or any network call (your-org/your-nexus#551). Positive control: a
# well-formed request is not refused (it reaches the later, unrelated exit 7).
#
# Run: bash monitor/watcher/test-upload-asset-layout.sh
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=monitor/watcher/_test_helpers.sh
. "$_test_dir/_test_helpers.sh"
UP="${UPLOAD_ASSET_UNDER_TEST:-$_test_dir/../upload-asset.sh}"
_d=$(mktemp -d "${TMPDIR:-/tmp}/ut-layout.XXXXXX"); trap 'rm -rf "$_d"' EXIT
echo SYNTHETIC > "$_d/f.png"
_rc() { timeout 60 bash "$UP" "$@" >"$_d/out" 2>"$_d/err"; echo $?; }

assert_eq "no --issue: refused (8)"                 "$(_rc "$_d/f.png" --asset-repo not-a-repo)" "8"
assert_eq "no --issue: no URL on stdout"            "$(wc -c < "$_d/out" | tr -d ' ')" "0"
assert_eq "refusal names the fix (--issue)"         "$(grep -c -- '--issue <N>' "$_d/err")" "1"
assert_eq "reports/ path no longer auto-routes"     "$(mkdir -p "$_d/reports"; cp "$_d/f.png" "$_d/reports/r.md"; _rc "$_d/reports/r.md")" "8"
assert_eq "--issue not a number: refused (8)"       "$(_rc "$_d/f.png" --issue abc --asset-repo not-a-repo)" "8"
assert_eq "--repo-path general/: refused (8)"       "$(_rc "$_d/f.png" --repo-path general/x.png --asset-repo not-a-repo)" "8"
assert_eq "--repo-path assets/reports/: refused (8)" "$(_rc "$_d/f.png" --repo-path assets/reports/x.png --asset-repo not-a-repo)" "8"
assert_eq "--repo-path with .. segment: refused (8), no commit to assets/general" "$(_rc "$_d/f.png" --repo-path assets/5/../general/f.txt --asset-repo not-a-repo)" "8"
assert_eq "--repo-path 5/../general: refused (8)"   "$(_rc "$_d/f.png" --repo-path 5/../general/f.txt --asset-repo not-a-repo)" "8"
assert_eq "--repo-path with . segment: refused (8)" "$(_rc "$_d/f.png" --repo-path 5/./f.txt --asset-repo not-a-repo)" "8"
assert_eq "--repo-path with empty segment: refused (8)" "$(_rc "$_d/f.png" --repo-path 5//f.txt --asset-repo not-a-repo)" "8"
assert_eq "--repo-path with an INTERIOR empty segment 5/a//f.txt: refused (8) (real negative control: the assets/<N>/ pattern alone lets it through)" "$(_rc "$_d/f.png" --repo-path 5/a//f.txt --asset-repo not-a-repo)" "8"
# CONTROL: layout accepted (not 8/9); a bogus destination repo then exits 7.
assert_eq "CONTROL well-formed request passes the layout gate" "$(_rc "$_d/f.png" --issue 5 --asset-repo not-a-repo)" "7"
assert_eq "CONTROL --repo-path under assets/<N>/ passes"        "$(_rc "$_d/f.png" --repo-path 5/sub/f.png --asset-repo not-a-repo)" "7"

echo
EXPECTED=14
if (( PASS + FAIL != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
