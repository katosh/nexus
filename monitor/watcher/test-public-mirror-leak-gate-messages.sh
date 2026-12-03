#!/usr/bin/env bash
# test-public-mirror-leak-gate-messages.sh — `leak-gate.sh --messages
# <base>..<head>` must screen EVERY commit message in the range.
#
# THE HOLE THIS FILLS (your-org/nexus-code#1889 item 9). A commit on dev named
# three live internal services in its MESSAGE. The tree was clean, and the only
# message screen (`--commit`) runs on the ONE published sync commit, so nothing
# read it. The mirror squashes, so it stayed private, but nothing would have
# stopped the next one.
#
# WHAT THIS ASSERTS, against the REAL gate with a SYNTHETIC dictionary
# (`zarquon`, a nonsense token in no real mapping, held OUTSIDE the fixture):
#
#   A. three clean commits                       -> rc 0, PASS counts 3.
#   B. token on line 3 of the MIDDLE commit      -> rc 1 naming <sha2>:message:3,
#                                                   naming no other commit, and
#                                                   NOT repeating the token.
#   C. a keep-listed use of the token            -> rc 0.
#   D. token in the AUTHOR EMAIL only            -> rc 0: identities are not
#                                                   this screen's subject
#                                                   (private commits carry the
#                                                   operator's; --commit screens
#                                                   the one that ships).
#   E. an empty range / an unresolvable range / a missing value / --messages
#      with --commit                             -> REFUSED rc 2, never PASS.
#   F. an UNSTAGED edit in the work tree         -> no exit-5 refusal: commit
#                                                   objects are the subject.
#   G. a deny row that does not compile          -> REFUSED rc 7.
#   H. a MERGE commit whose generated message carries the token, beside a
#      clean side commit                         -> rc 0 counting 1: merge
#                                                   messages are generated from
#                                                   ref names (measured red on
#                                                   every PR merge), so skipped.
#
# Run: bash monitor/watcher/test-public-mirror-leak-gate-messages.sh
# Expected: ALL TESTS PASSED on stdout, exit 0. Exit 77 = declined to run.

set -uo pipefail
export LC_ALL=C
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
SRC_ROOT=$(cd "$_test_dir/../.." && pwd)
GATE="$SRC_ROOT/monitor/public-mirror/leak-gate.sh"

PASS=0; FAIL=0
pass(){ printf '  PASS: %s\n' "$1"; _th_pass; }
fail(){ printf '  FAIL: %s\n' "$1" >&2; _th_fail; }
decline(){ printf 'DECLINED (exit 77): %s\n' "$1" >&2; exit 77; }

[ -r "$GATE" ] || decline "missing $GATE"
command -v git >/dev/null 2>&1 || decline "git not on PATH"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pmmsgs.XXXXXX") || decline "mktemp failed"
cleanup(){ [ -n "${WORK:-}" ] && rm -rf -- "$WORK"; }
trap cleanup EXIT

MAP="$WORK/synthetic-map.tsv"
{
  printf 'deny\tzarquon\n'
  printf 'keep\tzarquon-public/assets\n'
} > "$MAP"

# commit_msg <message> [author-email] -> prints the new commit's sha. Identity
# through the command's own environment, never the global config.
commit_msg(){
  printf '%s\n' "$RANDOM$RANDOM" >> "$REPO/plain.txt"
  git -C "$REPO" add -A
  env GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL="${2:-fixture@example.invalid}" \
      GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
      git -C "$REPO" commit -q -m "$1" >/dev/null 2>&1 || return 1
  git -C "$REPO" rev-parse HEAD
}
run_gate(){ GOUT=$(bash "$GATE" "$GMAP" "$REPO" "$@" 2>&1); GRC=$?; return 0; }
has(){ grep -qF -e "$1" <<<"$GOUT"; }
GMAP="$MAP"

REPO="$WORK/repo"
mkdir -p "$REPO"
( cd "$REPO" && git init -q . ) || decline "git init failed"
th_require_fixture_repo "$REPO" "leak-gate messages fixture"
BASE=$(commit_msg "base")
if [[ "$BASE" =~ ^[0-9a-f]{40}$ ]] && git -C "$REPO" diff --quiet; then
  pass "fixture: one clean base commit, clean tree"
else
  fail "fixture malformed — every verdict below would be meaningless"
fi

# ------------------------------------------------------------------ A ------
commit_msg $'first\n\nplain body' >/dev/null
commit_msg $'second\n\nplain body' >/dev/null
commit_msg $'third\n\nplain body' >/dev/null
run_gate --messages "$BASE..HEAD"
if (( GRC == 0 )) && has "3 commit message(s)"; then
  pass "A: three clean messages -> rc 0, the PASS counts 3"
else
  fail "A: want rc 0 counting 3, got $GRC (out: $GOUT)"
fi

# ------------------------------------------------------------------ B ------
B0=$(git -C "$REPO" rev-parse HEAD)
S1=$(commit_msg $'one\n\nplain')
S2=$(commit_msg $'two\n\nsee the zarquon tracker')
S3=$(commit_msg $'three\n\nplain')
run_gate --messages "$B0..HEAD"
if (( GRC == 1 )) && has "$S2:message:3" && ! has "$S1" && ! has "$S3" && ! has zarquon; then
  pass "B: token on line 3 of the middle commit -> rc 1, names only that commit's message:3, and does not repeat the token"
else
  fail "B: want rc 1 naming only the middle commit's line 3 without the token, got $GRC (out: $GOUT)"
fi

# ------------------------------------------------------------------ C ------
C0=$(git -C "$REPO" rev-parse HEAD)
commit_msg $'asset\n\nserved from zarquon-public/assets now' >/dev/null
run_gate --messages "$C0..HEAD"
if (( GRC == 0 )); then
  pass "C: a keep-listed use of the token -> rc 0"
else
  fail "C: want rc 0, got $GRC (out: $GOUT)"
fi

# ------------------------------------------------------------------ D ------
D0=$(git -C "$REPO" rev-parse HEAD)
commit_msg $'ident\n\nplain' "dev@zarquon.example" >/dev/null
run_gate --messages "$D0..HEAD"
if (( GRC == 0 )); then
  pass "D: a token in the AUTHOR EMAIL only -> rc 0 (identities are --commit's subject, not this one's)"
else
  fail "D: want rc 0, got $GRC (out: $GOUT)"
fi

# ------------------------------------------------------------------ E ------
run_gate --messages "HEAD..HEAD"
(( GRC == 2 )) && has "holds no non-merge commit" \
  && pass "E: an EMPTY range is REFUSED (rc 2), never a PASS over nothing" \
  || fail "E: empty range: want rc 2, got $GRC (out: $GOUT)"
run_gate --messages "nosuchref..HEAD"
(( GRC == 2 )) && has "does not resolve" \
  && pass "E: an unresolvable range is REFUSED (rc 2)" \
  || fail "E: unresolvable range: want rc 2, got $GRC (out: $GOUT)"
run_gate --messages
(( GRC == 2 )) \
  && pass "E: --messages with no value is REFUSED (rc 2)" \
  || fail "E: missing value: want rc 2, got $GRC (out: $GOUT)"
run_gate --messages "$BASE..HEAD" --commit HEAD
(( GRC == 2 )) && has "separate screens" \
  && pass "E: --messages with --commit is REFUSED (rc 2)" \
  || fail "E: combined flags: want rc 2, got $GRC (out: $GOUT)"

# ------------------------------------------------------------------ F ------
printf 'unstaged edit\n' >> "$REPO/plain.txt"
run_gate --messages "$BASE..$B0"
if (( GRC == 0 )) && ! has "index and the working tree disagree"; then
  pass "F: an unstaged work-tree edit does not refuse a message screen"
else
  fail "F: want rc 0 with no exit-5 refusal, got $GRC (out: $GOUT)"
fi
git -C "$REPO" checkout -q -- plain.txt

# ------------------------------------------------------------------ G ------
GMAP="$WORK/bad-map.tsv"
printf 'deny\tzarquon(\n' > "$GMAP"
run_gate --messages "$BASE..HEAD"
(( GRC == 7 )) \
  && pass "G: an uncompilable deny row is REFUSED (rc 7) before any message is read" \
  || fail "G: want rc 7, got $GRC (out: $GOUT)"
GMAP="$MAP"

# ------------------------------------------------------------------ H ------
H0=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" checkout -q -b side
commit_msg $'side work

plain' >/dev/null
git -C "$REPO" checkout -q -
env GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
    GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
    git -C "$REPO" merge -q --no-ff -m "Merge branch from zarquon/side" side >/dev/null 2>&1
run_gate --messages "$H0..HEAD"
if (( GRC == 0 )) && has "1 commit message(s)" \
   && [ "$(git -C "$REPO" rev-list --merges --count "$H0..HEAD")" = 1 ]; then
  pass "H: a merge commit's generated message is skipped; its clean side commit is screened (rc 0, counts 1)"
else
  fail "H: want rc 0 counting 1 with one merge in range, got $GRC (out: $GOUT)"
fi

# --- assertion-count guard ------------------------------------------------
# 1 (fixture) + A1 + B1 + C1 + D1 + E4 + F1 + G1 + H1 + this one = 13.
EXPECTED_ASSERTIONS=13
TOTAL_ASSERTIONS=$(( ${PASS:-0} + ${FAIL:-0} + 1 ))
if (( TOTAL_ASSERTIONS == EXPECTED_ASSERTIONS )); then
  pass "assertion total is exactly $EXPECTED_ASSERTIONS — no arm was silently skipped"
else
  fail "assertion total $TOTAL_ASSERTIONS != expected $EXPECTED_ASSERTIONS — an arm ran short or was skipped"
fi

th_summary_and_exit
