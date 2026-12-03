#!/usr/bin/env bash
# test-upload-asset-readonly-source.sh — a read-only source must never produce a
# read-only staged blob or destination, one failing request must not stop the
# batch, and a file larger than 100 MiB (104,857,600 bytes) is refused before anything is staged or
# committed (your-org/nexus-code#2011, #2042, #2050; your-nexus#551).
#
# Run: bash monitor/watcher/test-upload-asset-readonly-source.sh
# Red against the pre-fix script: UPLOAD_ASSET_UNDER_TEST=<old upload-asset.sh>.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=monitor/watcher/_test_helpers.sh
. "$_test_dir/_test_helpers.sh"
_real_script="${UPLOAD_ASSET_UNDER_TEST:-$_test_dir/../upload-asset.sh}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ut-ro.XXXXXX"); trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
REAL_GIT=$(command -v git)
FAKE_NEXUS="$WORK/nexus"; BARE="$WORK/asset-repo.git"
mkdir -p "$FAKE_NEXUS/monitor" "$FAKE_NEXUS/config"
"$REAL_GIT" init --quiet --bare "$BARE"; "$REAL_GIT" --git-dir="$BARE" symbolic-ref HEAD refs/heads/main
seed="$WORK/seed"; "$REAL_GIT" clone --quiet "$BARE" "$seed" 2>/dev/null
"$REAL_GIT" -C "$seed" -c user.name=t -c user.email=t@example.com commit --quiet --allow-empty -m seed
"$REAL_GIT" -C "$seed" branch -M main 2>/dev/null || true; "$REAL_GIT" -C "$seed" push --quiet origin HEAD:main; rm -rf "$seed"
cp "$_real_script" "$FAKE_NEXUS/monitor/upload-asset.sh"; chmod +x "$FAKE_NEXUS/monitor/upload-asset.sh"
cp "$_test_dir/../_nexus-root.sh" "$FAKE_NEXUS/monitor/_nexus-root.sh"
cp "$_test_dir/../scan-print.sh" "$FAKE_NEXUS/monitor/scan-print.sh"; chmod +x "$FAKE_NEXUS/monitor/scan-print.sh"
printf '#!/usr/bin/env bash\nprintf %%s fake-token-for-tests\n' > "$FAKE_NEXUS/monitor/mint-token.sh"; chmod +x "$FAKE_NEXUS/monitor/mint-token.sh"
cat > "$FAKE_NEXUS/config/load.sh" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    github.asset_repo|github.repo) printf 'fake-owner/fake-repo' ;;
    github.upload_scan_patterns) printf '%s' "${TEST_SCAN_PATTERNS:-}" ;;
    github.bot_git_name)  printf 'test-bot[bot]' ;;
    github.bot_git_email) printf 'test-bot[bot]@users.noreply.github.com' ;;
    *) printf '%s' "${2-}" ;;
esac
STUB
chmod +x "$FAKE_NEXUS/config/load.sh"
"$REAL_GIT" clone --quiet "$BARE" "$FAKE_NEXUS/assets"
STUB_DIR="$WORK/bin"; mkdir -p "$STUB_DIR"
printf '#!/usr/bin/env bash\nfor a in "$@"; do [[ "$a" == set-url ]] && exit 0; done\nexec "%s" "$@"\n' "$REAL_GIT" > "$STUB_DIR/git"; chmod +x "$STUB_DIR/git"
STAGING="$FAKE_NEXUS/assets.staging"
run_upload() { local _l="$1"; shift
    env -u NEXUS_ASSET_REPO -u NEXUS_CONFIG -u NEXUS_ROOT PATH="$STUB_DIR:$PATH" \
        timeout 120 "$FAKE_NEXUS/monitor/upload-asset.sh" "$_l" "$@" >"$WORK/o" 2>"$WORK/e"; rc=$?
    stdout=$(<"$WORK/o"); stderr=$(<"$WORK/e"); }
remote_has() { "$REAL_GIT" --git-dir="$BARE" cat-file -e "main:$1" 2>/dev/null && echo yes || echo no; }

echo '=== a 0444 source: uploads, and neither the destination nor the staging area is read-only ==='
printf 'sealed-record\n' > "$WORK/ro.txt"; chmod 0444 "$WORK/ro.txt"
run_upload "$WORK/ro.txt" --issue 9
assert_eq "0444 source uploads (rc 0)" "$rc" "0"
assert_eq "destination in the asset clone is writable" "$([[ -w "$FAKE_NEXUS/assets/assets/9/ro.txt" ]] && echo yes || echo no)" "yes"
assert_eq "no read-only blob left in staging" "$(find "$STAGING" -name '*.blob' ! -perm -u+w 2>/dev/null | wc -l | tr -d ' ')" "0"

echo '=== the same 0444 source again (a retry): rc 0, and it does not wedge the next caller ==='
run_upload "$WORK/ro.txt" --issue 9
assert_eq "duplicate 0444 request rc 0" "$rc" "0"
printf 'next-caller\n' > "$WORK/next.txt"
run_upload "$WORK/next.txt" --issue 9
assert_eq "the next, unrelated upload succeeds" "$rc" "0"
assert_eq "...and landed on the remote" "$(remote_has assets/9/next.txt)" "yes"

echo '=== a read-only leftover at the destination does not block a new upload ==='
mkdir -p "$FAKE_NEXUS/assets/assets/9"; printf 'old\n' > "$FAKE_NEXUS/assets/assets/9/leftover.txt"; chmod 0444 "$FAKE_NEXUS/assets/assets/9/leftover.txt"
printf 'new-bytes\n' > "$WORK/leftover.txt"
run_upload "$WORK/leftover.txt" --issue 9
assert_eq "upload over a read-only untracked leftover rc 0" "$rc" "0"

echo '=== one failing request in the batch does not stop the others ==='
printf 'repo_path\tassets/9/orphan.txt\nshape\tpin\nmessage\torphan\nreplace\t0\n' > "$STAGING/req.ZZorphan001.req"   # a marker whose blob is missing
printf 'survivor\n' > "$WORK/survivor.txt"
run_upload "$WORK/survivor.txt" --issue 9
assert_eq "the healthy request in the same batch succeeds (rc 0)" "$rc" "0"
assert_eq "...and landed on the remote" "$(remote_has assets/9/survivor.txt)" "yes"
assert_eq "the broken request was refused on its own and reported" "$([[ -f "$STAGING/req.ZZorphan001.refused" ]] && echo yes || echo no)" "yes"
assert_eq "...and its marker was cleared (no later caller re-drains it)" "$([[ -f "$STAGING/req.ZZorphan001.req" ]] && echo still-there || echo cleared)" "cleared"

echo '=== over 100 MiB: refused before anything is staged or committed ==='
truncate -s 101M "$WORK/big.zip"
ahead_before=$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)
staged_before=$(find "$STAGING" -name 'req.*' ! -name '*.url' ! -name '*.refused' | wc -l | tr -d ' ')
run_upload "$WORK/big.zip" --issue 9
assert_eq "101 MiB file refused (9)" "$rc" "9"
assert_contains "message names the release-asset alternative" "$stderr" "gh release create"
assert_eq "no new staged request" "$(find "$STAGING" -name 'req.*' ! -name '*.url' ! -name '*.refused' | wc -l | tr -d ' ')" "$staged_before"
assert_eq "no local commit in the asset clone" "$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)" "$ahead_before"
truncate -s 99M "$WORK/ok.bin"
run_upload "$WORK/ok.bin" --issue 9
assert_eq "CONTROL: 99 MiB file is accepted" "$rc" "0"

echo '=== a symlink to a >100 MiB file: measured at the TARGET (cp follows the link) ==='
ln -s "$WORK/big.zip" "$WORK/link.zip"
ahead_before=$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)
staged_before=$(find "$STAGING" -name 'req.*' ! -name '*.url' ! -name '*.refused' | wc -l | tr -d ' ')
run_upload "$WORK/link.zip" --issue 9
assert_eq "symlink to a 101 MiB file refused (9)" "$rc" "9"
assert_eq "...nothing staged" "$(find "$STAGING" -name 'req.*' ! -name '*.url' ! -name '*.refused' | wc -l | tr -d ' ')" "$staged_before"
assert_eq "...no local commit" "$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)" "$ahead_before"
assert_eq "...and not on the remote" "$(remote_has assets/9/link.zip)" "no"
ln -s "$WORK/ok.bin" "$WORK/oklink.bin"
run_upload "$WORK/oklink.bin" --issue 9
assert_eq "CONTROL: symlink to a 99 MiB file is accepted" "$rc" "0"

echo '=== the opt-in scan gate (github.upload_scan_patterns, #1992): invented witness token ==='
printf 'zzwitness_9\n' > "$WORK/scan.pat"
printf 'report\nZZWITNESS_9 inside\n' > "$WORK/witness.md"
printf 'report\nnothing here\n' > "$WORK/cleanrep.md"
unset TEST_SCAN_PATTERNS
run_upload "$WORK/witness.md" --issue 9
assert_eq "key unset: a file holding the witness uploads as before" "$rc" "0"
assert_eq "...and is on the remote" "$(remote_has assets/9/witness.md)" "yes"
printf 'report\nZZWITNESS_9 second\n' > "$WORK/witness2.md"
export TEST_SCAN_PATTERNS="$WORK/scan.pat"
ahead_before=$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)
run_upload "$WORK/witness2.md" --issue 9
assert_eq "key set + witness: refused (1)" "$rc" "1"
assert_contains "refusal says scan positive" "$stderr" "upload refused: scan positive"
assert_eq "...nothing on the remote" "$(remote_has assets/9/witness2.md)" "no"
assert_eq "...no local commit" "$("$REAL_GIT" -C "$FAKE_NEXUS/assets" rev-list --count origin/main..HEAD)" "$ahead_before"
run_upload "$WORK/cleanrep.md" --issue 9
assert_eq "key set + clean report uploads" "$rc" "0"
assert_eq "...and is on the remote" "$(remote_has assets/9/cleanrep.md)" "yes"
# Classified by CONTENT, not extension. A real PNG (magic + NUL bytes) is
# scanned as raw bytes: text in a tEXt/EXIF chunk refuses, a clean one uploads.
printf '\x89PNG\r\n\x1a\n\0\0\0\rtEXtComment\0ZZWITNESS_9' > "$WORK/witness.png"
run_upload "$WORK/witness.png" --issue 9
assert_eq "key set: a PNG whose tEXt holds the witness is refused (1)" "$rc" "1"
assert_contains "...as scan positive" "$stderr" "upload refused: scan positive"
printf '\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x10' > "$WORK/clean.png"
run_upload "$WORK/clean.png" --issue 9
assert_eq "key set: a clean PNG uploads" "$rc" "0"
printf '<svg xmlns="http://www.w3.org/2000/svg"><text>ZZWITNESS_9</text></svg>\n' > "$WORK/fig.svg"
run_upload "$WORK/fig.svg" --issue 9
assert_eq "key set + witness in an .svg (text): refused (1)" "$rc" "1"
assert_contains "...as scan positive" "$stderr" "upload refused: scan positive"
printf 'ZZWITNESS_9\n' > "$WORK/fake.png"
run_upload "$WORK/fake.png" --issue 9
assert_eq "key set: text named .png is scanned and refused (1)" "$rc" "1"
printf 'PK\x03\x04\x14\0\0\0' > "$WORK/bundle.zip"
run_upload "$WORK/bundle.zip" --issue 9
assert_eq "key set: a zip is refused (1)" "$rc" "1"
assert_contains "...as an archive" "$stderr" "archive's members cannot be scanned"
printf 'x\n' > "$WORK/member.txt"; tar czf "$WORK/bundle.tar.gz" -C "$WORK" member.txt
run_upload "$WORK/bundle.tar.gz" --issue 9
assert_eq "key set: a tar.gz of clean text is refused (1)" "$rc" "1"
printf 'abc\0def ZZ' > "$WORK/blob.bin"
run_upload "$WORK/blob.bin" --issue 9
assert_eq "key set: a non-image binary is refused (1)" "$rc" "1"
assert_contains "...as unscannable" "$stderr" "non-image binary cannot be scanned"
# A relative key resolves against the nexus root, not the caller's cwd: the
# refusal must be "scan positive", never "could not run".
mkdir -p "$FAKE_NEXUS/pats"; cp "$WORK/scan.pat" "$FAKE_NEXUS/pats/scan.pat"
printf 'report\nZZWITNESS_9 third\n' > "$WORK/witness3.md"
export TEST_SCAN_PATTERNS="pats/scan.pat"
run_upload "$WORK/witness3.md" --issue 9
assert_eq "key relative to the nexus root + witness: refused (1)" "$rc" "1"
assert_contains "...as scan positive, so the relative path was found" "$stderr" "upload refused: scan positive"
export TEST_SCAN_PATTERNS="$WORK/no-such-patterns"
run_upload "$WORK/cleanrep.md" --issue 9 --replace
assert_eq "key set to an unusable pattern file: refused (1)" "$rc" "1"
assert_contains "...and names the config key" "$stderr" "github.upload_scan_patterns"
unset TEST_SCAN_PATTERNS

echo
EXPECTED=44
if (( PASS + FAIL != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$(( PASS + FAIL ))" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
