#!/usr/bin/env bash
# test-secrets-convention.sh — the secrets/ convention: the path resolver
# (monitor/secret-path.sh), the tracked-path guard (monitor/secrets-guard.sh)
# and the two ignore files.
#
# Every fixture secret is a SYNTHETIC placeholder string; nothing here reads
# the operator's real secrets/ tree. NEXUS_SECRETS_DIR points the resolver at
# a fixture, except in the de-nesting case, which builds a fixture primary +
# clone under a NEXUS_TEST_FENCE.

set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
REPO_ROOT=$(cd "$_test_dir/../.." && pwd)
RESOLVER="$REPO_ROOT/monitor/secret-path.sh"
GUARD="$REPO_ROOT/monitor/secrets-guard.sh"

# --population: both scripts under test and both ignore files, because an edit
# to any of them is exactly what can change a verdict below.
. "$_test_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' "$RESOLVER" "$GUARD" "$REPO_ROOT/.gitignore" "$REPO_ROOT/secrets/.gitignore"
}
gp_handle "$@"

WORK=$(mktemp -d -t nexus-secrets-XXXXXX)
trap 'rm -rf "$WORK"' EXIT
export NEXUS_TEST_FENCE="$WORK"
G=(git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false)

# run <cmd…> — sets OUT, ERR, RC.
run() {
    OUT=$("$@" 2>"$WORK/err"); RC=$?
    ERR=$(cat "$WORK/err")
}

# ---------------------------------------------------------------- resolver
S="$WORK/sec"
mkdir -p "$S/svc" && chmod 700 "$S" "$S/svc"
printf 'PLACEHOLDER-CERT\n' > "$S/svc/tls-cert.pem"
chmod 600 "$S/svc/tls-cert.pem"
export NEXUS_SECRETS_DIR="$S"
SR=$(cd "$S" && pwd -P)

run bash "$RESOLVER" svc tls-cert.pem
assert_rc  "R1 ok: rc 0"                "$RC" 0
assert_eq  "R1 ok: absolute path"       "$OUT" "$SR/svc/tls-cert.pem"
assert_not_contains "R1 never prints contents" "$OUT$ERR" "PLACEHOLDER"

run bash "$RESOLVER" svc nope.pem
assert_rc "R2 missing file: rc 3" "$RC" 3; assert_empty "R2 stdout empty" "$OUT"
run bash "$RESOLVER" other tls-cert.pem
assert_rc "R3 missing service dir: rc 3" "$RC" 3; assert_empty "R3 stdout empty" "$OUT"
NEXUS_SECRETS_DIR="$WORK/absent" run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R4 missing root: rc 3" "$RC" 3

chmod 640 "$S/svc/tls-cert.pem"
run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R5 file 640: rc 4" "$RC" 4; assert_empty "R5 stdout empty" "$OUT"
chmod 604 "$S/svc/tls-cert.pem"
run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R6 file 604 (other-read only): rc 4" "$RC" 4
chmod 600 "$S/svc/tls-cert.pem"
chmod 750 "$S/svc"
run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R7 service dir 750: rc 4" "$RC" 4
chmod 700 "$S/svc"; chmod 711 "$S"
run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R8 root 711: rc 4" "$RC" 4
chmod 700 "$S"
chmod 2700 "$S/svc"
run bash "$RESOLVER" svc tls-cert.pem
assert_rc "R9 setgid dir 2700 grants nothing: rc 0" "$RC" 0
chmod 700 "$S/svc"

# Symlinks: inside the tree is the shared-key convention; outside is refused.
mkdir -m 700 "$S/web"
ln -s ../svc/tls-cert.pem "$S/web/tls-cert.pem"
run bash "$RESOLVER" web tls-cert.pem
assert_rc "R10 symlink inside the root: rc 0" "$RC" 0
assert_eq "R10 prints the LINK path"  "$OUT" "$SR/web/tls-cert.pem"
printf 'PLACEHOLDER-OUT\n' > "$WORK/outside.pem"; chmod 600 "$WORK/outside.pem"
ln -s "$WORK/outside.pem" "$S/web/escape.pem"
run bash "$RESOLVER" web escape.pem
assert_rc "R11 file symlink OUTSIDE the root: rc 5" "$RC" 5; assert_empty "R11 stdout empty" "$OUT"
mkdir -m 700 "$WORK/outdir"; printf 'x\n' > "$WORK/outdir/k.pem"; chmod 600 "$WORK/outdir/k.pem"
ln -s "$WORK/outdir" "$S/linked"
run bash "$RESOLVER" linked k.pem
assert_rc "R12 service-dir symlink OUTSIDE the root: rc 5" "$RC" 5
chmod 644 "$S/svc/tls-cert.pem"
run bash "$RESOLVER" web tls-cert.pem
assert_rc "R13 symlink checks the TARGET's mode: rc 4" "$RC" 4
chmod 600 "$S/svc/tls-cert.pem"
ln -s ../svc/gone.pem "$S/web/dangling.pem"
run bash "$RESOLVER" web dangling.pem
assert_rc "R14 dangling symlink: rc 3" "$RC" 3

mkdir -m 700 "$S/svc/adir"
run bash "$RESOLVER" svc adir
assert_rc "R15 a directory as the secret: rc 5" "$RC" 5

for bad in .. . 'a/b' '-x' '' 'a b'; do
    run bash "$RESOLVER" svc "$bad"
    assert_rc "R16 name '$bad' refused: rc 2" "$RC" 2
done
run bash "$RESOLVER" .. tls-cert.pem
assert_rc "R17 service '..' refused: rc 2" "$RC" 2
run bash "$RESOLVER" svc
assert_rc "R18 one arg: rc 2" "$RC" 2
unset NEXUS_SECRETS_DIR

# De-nesting: a resolver run from a clone under <primary>/work/ answers with
# the PRIMARY's secrets, never the clone's own (template-only) secrets/.
P="$WORK/p"; C="$P/work/clone"
for t in "$P" "$C"; do
    mkdir -p "$t/monitor" "$t/config" "$t/secrets"
    cp "$RESOLVER" "$REPO_ROOT/monitor/_nexus-root.sh" "$t/monitor/"
    printf '#!/bin/sh\n' > "$t/monitor/ng"; chmod +x "$t/monitor/ng"
    chmod 700 "$t/secrets"
done
mkdir -m 700 "$P/secrets/svc"; printf 'x\n' > "$P/secrets/svc/k.pem"; chmod 600 "$P/secrets/svc/k.pem"
PR=$(cd "$P" && pwd -P)
run env -u NEXUS_ROOT bash "$C/monitor/secret-path.sh" svc k.pem
assert_rc "R19 clone resolves via the primary: rc 0" "$RC" 0
assert_eq "R19 primary's path"                         "$OUT" "$PR/secrets/svc/k.pem"
NEXUS_ROOT="$C" run bash "$C/monitor/secret-path.sh" svc k.pem
assert_eq "R20 NEXUS_ROOT=<clone> still de-nests"      "$OUT" "$PR/secrets/svc/k.pem"

# ------------------------------------------------------------------- guard
R="$WORK/repo"
mkdir -p "$R"
git -C "$R" init -q
th_require_fixture_repo "$R"
cp "$REPO_ROOT/.gitignore" "$R/.gitignore"
mkdir -p "$R/secrets" "$R/monitor"
cp "$REPO_ROOT/secrets/.gitignore" "$REPO_ROOT/secrets/README.md" "$R/secrets/"
printf 'x\n' > "$R/monitor/keep.sh"
"${G[@]}" -C "$R" add -A
"${G[@]}" -C "$R" commit -qm base

run bash "$GUARD" "$R"
assert_rc "G1 template only: rc 0" "$RC" 0
run bash "$GUARD" --ref HEAD "$R"
assert_rc "G2 template only, --ref HEAD: rc 0" "$RC" 0

# Both ignore files hold on their own.
mkdir -p "$R/secrets/svc"; printf 'PLACEHOLDER-KEY\n' > "$R/secrets/svc/tls-key.pem"
printf 'p\n' > "$R/secrets/PROVENANCE.md"
"${G[@]}" -C "$R" add -A
run bash "$GUARD" "$R"
assert_rc "G3 'git add -A' does not pick up secrets: rc 0" "$RC" 0
mv "$R/secrets/.gitignore" "$WORK/sg.bak"
run git -C "$R" check-ignore -q secrets/svc/tls-key.pem
assert_rc "G4 root .gitignore alone ignores secrets/<svc>/<file>" "$RC" 0
run git -C "$R" check-ignore -q secrets/README.md
assert_rc "G4b root .gitignore alone does NOT ignore the template" "$RC" 1
mv "$WORK/sg.bak" "$R/secrets/.gitignore"

# THE PLANT: bypass both ignore files with -f. The guard must refuse it.
"${G[@]}" -C "$R" add -f secrets/svc/tls-key.pem
run bash "$GUARD" "$R"
assert_rc       "G5 planted key (git add -f): rc 1" "$RC" 1
assert_contains "G5 names the path"                 "$ERR" "secrets/svc/tls-key.pem"
assert_not_contains "G5 never prints contents"      "$OUT$ERR" "PLACEHOLDER"
"${G[@]}" -C "$R" commit -qm plant
run bash "$GUARD" --ref HEAD "$R"
assert_rc "G6 planted key in the tree of HEAD: rc 1" "$RC" 1
run bash "$GUARD" --ref HEAD~1 "$R"
assert_rc "G7 the commit before the plant: rc 0" "$RC" 0
"${G[@]}" -C "$R" rm -q --cached secrets/svc/tls-key.pem
run bash "$GUARD" "$R"
assert_rc "G8 untracked again: index rc 0" "$RC" 0

"${G[@]}" -C "$R" add -f secrets/PROVENANCE.md
run bash "$GUARD" "$R"
assert_rc "G9 PROVENANCE.md tracked: rc 1" "$RC" 1
"${G[@]}" -C "$R" rm -q --cached secrets/PROVENANCE.md

mkdir -p "$R/Secrets"; printf 'x\n' > "$R/Secrets/k.pem"
"${G[@]}" -C "$R" add -f Secrets/k.pem
run bash "$GUARD" "$R"
assert_rc "G10 case variant Secrets/: rc 1" "$RC" 1
"${G[@]}" -C "$R" rm -q --cached Secrets/k.pem

mkdir -p "$R/secrets/sub"; printf 'x\n' > "$R/secrets/sub/README.md"
"${G[@]}" -C "$R" add -f secrets/sub/README.md
run bash "$GUARD" "$R"
assert_rc "G11 a README.md in a SUBDIR is not the template: rc 1" "$RC" 1
"${G[@]}" -C "$R" rm -q --cached secrets/sub/README.md

mkdir -p "$R/docs/secrets"; printf 'x\n' > "$R/docs/secrets/notes.md"
"${G[@]}" -C "$R" add docs/secrets/notes.md
run bash "$GUARD" "$R"
assert_rc "G12 a nested docs/secrets/ is not the secrets tree: rc 0" "$RC" 0

# Fail-closed: a probe that could not ask is never a pass.
run bash "$GUARD" --ref no-such-rev "$R"
assert_rc "G13 unknown rev: rc 2" "$RC" 2
mkdir -p "$WORK/plain"
run bash "$GUARD" "$WORK/plain"
assert_rc "G14 not a repo: rc 2" "$RC" 2
run bash "$GUARD" "$R/monitor"
assert_rc "G15 a SUBDIR of a repo (walk-up): rc 2" "$RC" 2
mkdir -p "$WORK/empty"; git -C "$WORK/empty" init -q
run bash "$GUARD" "$WORK/empty"
assert_rc "G16 a repo tracking nothing: rc 2" "$RC" 2

# This repository's own committed tree satisfies its own rule.
if git -C "$REPO_ROOT" rev-parse -q --verify HEAD >/dev/null; then
    run bash "$GUARD" --ref HEAD "$REPO_ROOT"
    assert_rc "G17 this repo's HEAD tree: rc 0" "$RC" 0
fi

# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
# G17 is conditional on a HEAD commit; every tree this suite runs in has one,
# so a run that skips it is a short run and must fail.
EXPECTED=53
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi

th_summary_and_exit
