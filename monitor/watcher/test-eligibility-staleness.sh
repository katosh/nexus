#!/usr/bin/env bash
# Regression tests for the eligibility-staleness bug (live reproduction
# on your-org/your-nexus#128 comment 4560117367, 2026-05-27).
#
# Symptom — operator confirmed PR #188's null-safe filter + suppress-emit
# channel did NOT prevent the bug. A comment with bot-EYES (well-formed,
# non-null .user.login) and an entry in processed-comments.txt resurfaced
# every nudge cycle.
#
# Root cause — the v2 scheduler stages the eligibility-filtered output
# of `_snapshot_issue_comments` in `github_poll.out` once per 600s tick.
# Between ticks, `_v2_task_compose_emit` re-reads that staged file and
# pipes it through `_gh_filter_dedup_pipeline`. That pipeline only
# applied: author chokepoint, cross-repo gate, in-stream dedup,
# operator suppression. It did NOT re-apply the processed-comments
# dedup. When the bot reacts EYES on a fresh comment (writes to
# processed-comments.txt at the same instant), the staged file remains
# the pre-reaction snapshot for up to 600s, and every compose_emit
# during that window emits the comment as eligible.
#
# These tests assert two new behaviours expected to land in the same
# PR:
#
#   (1) `_filter_processed_comments` — last-hop awk filter that drops
#       any emit block whose `id=<N>` matches a `comment:<N>` line in
#       `$STATE_DIR/processed-comments.txt`. Wired into
#       `_gh_filter_dedup_pipeline` so the live state of the processed
#       cache is consulted every compose_emit, eliminating the 600s
#       staleness window.
#
#   (2) `_filter_emit_cooldown` — third-tier rate limiter. After an
#       emit of `id=<N>`, subsequent emits within
#       `MONITOR_EMIT_COOLDOWN_SECONDS` are dropped unless the body
#       content-hash changes (operator edited the comment).
#
# Both filters layer on top of, not replace, the existing reaction
# filter inside `_snapshot_issue_comments` and the suppress-emit
# channel from PR #188.
#
# Run: bash monitor/watcher/test-eligibility-staleness.sh

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_repo_root=$(cd "$_test_dir/../.." && pwd)
FIXTURE_DIR="$_test_dir/fixtures"

PASS=0
FAIL=0

assert_contains() {
    local label="$1" hay="$2" needle="$3"
    [[ -n "$needle" ]] || printf '  EMPTY needle — this assertion could only pass VACUOUSLY; fix the CALLER, whose expected value came back empty (your-org/nexus-code#1092).\n' >&2
    if [[ -n "$needle" ]] && grep -qF -- "$needle" <<<"$hay"; then
        printf '  PASS: %s\n' "$label"; PASS=$(( PASS + 1 ))
    else
        printf '  FAIL: %s\n' "$label" >&2
        printf '         expected to find: %s\n' "$needle" >&2
        printf '         in:\n%s\n' "$hay" | sed 's/^/           /' >&2
        FAIL=$(( FAIL + 1 ))
    fi
}
assert_not_contains() {
    local label="$1" hay="$2" needle="$3"
    if ! grep -qF -- "$needle" <<<"$hay"; then
        printf '  PASS: %s\n' "$label"; PASS=$(( PASS + 1 ))
    else
        printf '  FAIL: %s\n' "$label" >&2
        printf '         did NOT expect: %s\n' "$needle" >&2
        printf '         in:\n%s\n' "$hay" | sed 's/^/           /' >&2
        FAIL=$(( FAIL + 1 ))
    fi
}
assert_equal() {
    local label="$1" got="$2" want="$3"
    if [[ "$got" == "$want" ]]; then
        printf '  PASS: %s\n' "$label"; PASS=$(( PASS + 1 ))
    else
        printf '  FAIL: %s — got %q want %q\n' "$label" "$got" "$want" >&2
        FAIL=$(( FAIL + 1 ))
    fi
}

# ---- harness ----

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STATE_DIR="$WORK/state"
mkdir -p "$STATE_DIR"
REPO="your-org/your-nexus"
USER_LOGIN="operator"
BOT_LOGIN="your-org-bot"
CROSS_REPO_SURFACE="off"
export STATE_DIR REPO USER_LOGIN BOT_LOGIN CROSS_REPO_SURFACE

# The filter members live in _emit_filters.sh (issue 180 S2 seam) —
# functions-only, sourceable directly. Only the pipeline wrapper
# `_gh_filter_dedup_pipeline` remains in main.sh (heavy top-level
# state we can't source), so it keeps the awk-extract + eval trick
# `test-emit-suppression.sh` also uses.
. "$_test_dir/_github.sh"
. "$_test_dir/_emit_filters.sh"
for fn in _gh_filter_dedup_pipeline; do
    fn_def=$(awk -v fn="$fn" '
        $0 ~ "^" fn "\\(\\) \\{$" { capture=1 }
        capture { print; if ($0 == "}") capture=0 }
    ' "$_test_dir/main.sh")
    if [[ -z "$fn_def" ]]; then
        echo "test setup: could not extract $fn() from main.sh" >&2
        exit 1
    fi
    eval "$fn_def"
done

# ---- Captured-fixture verification ------------------------------------
# `regression-staleness-issue128.json` was captured byte-for-byte from
# the real GraphQL response at the time the bug was reproducing on the
# operator's watcher (2026-05-27 ~18:55 PDT). Every quirk of the
# response — `.user.login = "your-org-bot[bot]"` exact string,
# the trailing `[bot]` suffix, the ASCII-only body — is preserved.

echo '=== captured fixture: eyes-only comment is excluded by _snapshot_issue_comments ==='

ISSUE_FIXTURE=$(cat "$FIXTURE_DIR/regression-staleness-issue128.json")
PR_FIXTURE='{"data":{"search":{"nodes":[]}}}'
NEW_ISSUES_FIXTURE='{"data":{"search":{"nodes":[]}}}'

MINT_STUB="$WORK/mint-token.sh"
printf '#!/usr/bin/env bash\nprintf %%s test-token\n' > "$MINT_STUB"
chmod +x "$MINT_STUB"
MINT_TOKEN_BIN="$MINT_STUB"
export MINT_TOKEN_BIN

gh() {
    [[ "$1" == "api" && "$2" == "graphql" ]] || return 1
    shift 2
    local q=""
    while (( $# > 0 )); do
        case "$1" in
            -f) case "$2" in q=*) q="${2#q=}" ;; esac; shift 2 ;;
            *)  shift ;;
        esac
    done
    if [[ "$q" == *"is:issue"* && "$q" == *"author:"* ]]; then
        printf '%s' "$NEW_ISSUES_FIXTURE"
    elif [[ "$q" == *"is:issue"* ]]; then
        printf '%s' "$ISSUE_FIXTURE"
    elif [[ "$q" == *"is:pr"* ]]; then
        printf '%s' "$PR_FIXTURE"
    else
        printf '{}'
    fi
    return 0
}
export -f gh

# `timeout` shadow (issue #367). `_snapshot_graphql` wraps each gh call
# in `timeout -k <k> <s> gh …`; the real binary can't exec the `gh`
# bash-function shadow above, so intercept it: strip the `-k <k>` flag
# and the duration, then run the remaining argv (`gh …`) so the mock
# keeps serving fixtures (without this, the real gh runs and returns
# empty, making positive assertions silently fail).
timeout() {
    while [[ "${1:-}" == -* ]]; do
        case "$1" in
            -k|--kill-after) shift 2 ;;
            *)               shift ;;
        esac
    done
    shift   # drop the duration argument
    "$@"
}
export -f timeout

# Belt: snapshot_github runs the eligibility filter and MUST exclude
# the EYES'd comment in the fixture. Suspenders: the next assertion
# also confirms processed-comments dedup catches it.
out=$(snapshot_github)
assert_not_contains "fixture EYES-only id=4560117367 excluded" "$out" "id=4560117367"

# ---- Root-cause regression: stale staged input + live processed cache -
# Simulates the watcher's actual failure mode. `staged_input` is the
# byte-for-byte content `github_poll.out` carried at the time the
# operator added bot-EYES + processed-comments entry. It LOOKS
# eligible — the EYES filter ran 600s ago, before EYES was added.
# Now compose_emit fires; the pipeline must consult the live
# processed-comments cache and drop the block.

echo '=== stale-staged input is dropped by processed-comments re-check ==='

staged_input=$'issue=128 id=4560117367 author=operator\n  body: @your-org-bot please act on operator\'s instructions.\nissue=128 id=4560015629 author=operator\n  body: fresh request that should still surface\n'

# Live processed-comments cache: bot added EYES + appended after the
# github_poll snapshot was written.
printf 'comment:4560117367\n' > "$STATE_DIR/processed-comments.txt"
out=$(printf '%s' "$staged_input" | _filter_processed_comments)
assert_not_contains "live-processed: id=4560117367 dropped" "$out" "id=4560117367"
assert_contains     "live-processed: id=4560015629 surfaces" "$out" "id=4560015629"

echo '=== _gh_filter_dedup_pipeline now drops processed-cache entry ==='
# Reset cooldown stamps so the cooldown filter doesn't shadow this case.
rm -rf "$STATE_DIR/emit-history"
# emit-suppression file absent so suppress filter is passthrough.
rm -f "$STATE_DIR/emit-suppression.lines"
out=$(printf '%s' "$staged_input" | _gh_filter_dedup_pipeline)
assert_not_contains "pipeline: stale eligible id=4560117367 dropped" "$out" "id=4560117367"
assert_contains     "pipeline: fresh id=4560015629 surfaces"          "$out" "id=4560015629"

# ---- _filter_processed_comments unit assertions ----------------------

echo '=== _filter_processed_comments unit: absent file is passthrough ==='
rm -f "$STATE_DIR/processed-comments.txt"
input=$'issue=1 id=100 author=alice\n  body: hello\n'
out=$(printf '%s' "$input" | _filter_processed_comments)
assert_contains "absent processed cache passes block" "$out" "id=100"

echo '=== _filter_processed_comments unit: issue:<N> drops issue_new ==='
printf 'issue:55\n' > "$STATE_DIR/processed-comments.txt"
input=$'issue_new=55 author=alice\n  body: new issue\nissue_new=66 author=alice\n  body: another issue\n'
out=$(printf '%s' "$input" | _filter_processed_comments)
assert_not_contains "processed-issue: issue_new=55 dropped" "$out" "issue_new=55"
assert_contains     "processed-issue: issue_new=66 surfaces" "$out" "issue_new=66"

echo '=== _filter_processed_comments unit: id substring safety ==='
printf 'comment:100\n' > "$STATE_DIR/processed-comments.txt"
# `id=1001` must NOT match the `comment:100` entry — same token-boundary
# discipline `_filter_suppression` uses.
input=$'issue=1 id=1001 author=alice\n  body: should pass\nissue=2 id=100 author=alice\n  body: should drop\n'
out=$(printf '%s' "$input" | _filter_processed_comments)
assert_contains     "id=1001 (substring of 100) passes" "$out" "id=1001"
assert_not_contains "id=100 dropped"                     "$out" "id=100 author"

echo '=== _filter_processed_comments unit: blank + # comments tolerated ==='
printf '\n  comment:100  \n# explanation line\n\ncomment:200\nrubbish\n' > "$STATE_DIR/processed-comments.txt"
input3=$'issue=1 id=100 author=alice\n  body: drop1\nissue=2 id=200 author=alice\n  body: drop2\nissue=3 id=300 author=alice\n  body: pass\n'
out=$(printf '%s' "$input3" | _filter_processed_comments)
assert_not_contains "id=100 dropped (whitespace tolerated)" "$out" "id=100 author"
assert_not_contains "id=200 dropped"                        "$out" "id=200 author"
assert_contains     "id=300 passes (no entry)"              "$out" "id=300"

echo '=== _filter_processed_comments unit: a rocketed mention is dropped, a 👀-only one passes ==='
printf 'comment:700\nrocket:700\ncomment:800\n' > "$STATE_DIR/processed-comments.txt"
input4=$'mention=o/r kind=pr n=3 id=700 author=alice\n  body: done\nmention=o/r kind=pr n=3 id=800 author=alice\n  body: acked only\nmention=o/r kind=pr n=3 id=7000 author=alice\n  body: substring\n'
out=$(printf '%s' "$input4" | _filter_processed_comments)
assert_not_contains "rocket:700 drops mention id=700"          "$out" "id=700 author"
assert_contains     "comment:800 alone keeps mention id=800"   "$out" "id=800"
assert_contains     "id=7000 (substring of 700) passes"        "$out" "id=7000"

# ---- _filter_emit_cooldown unit assertions ---------------------------

echo '=== _filter_emit_cooldown: first emit passes + stamps history ==='
HIST_DIR="$STATE_DIR/emit-history"
rm -rf "$HIST_DIR"
MONITOR_EMIT_COOLDOWN_SECONDS=300
export MONITOR_EMIT_COOLDOWN_SECONDS
input=$'issue=10 id=1234 author=alice\n  body: first emit\n'
out=$(printf '%s' "$input" | _filter_emit_cooldown)
assert_contains "first emit surfaces" "$out" "id=1234"
[[ -f "$HIST_DIR/comment-1234.meta" ]] && {
    printf '  PASS: history file written for id=1234\n'; PASS=$(( PASS + 1 ))
} || {
    printf '  FAIL: history file MISSING for id=1234\n' >&2
    FAIL=$(( FAIL + 1 ))
}

echo '=== _filter_emit_cooldown: repeat within window dropped ==='
out=$(printf '%s' "$input" | _filter_emit_cooldown)
assert_not_contains "repeat within cooldown dropped" "$out" "id=1234"

echo '=== _filter_emit_cooldown: body change bypasses cooldown ==='
input_changed=$'issue=10 id=1234 author=alice\n  body: operator edited the request\n'
out=$(printf '%s' "$input_changed" | _filter_emit_cooldown)
assert_contains "edited body bypasses cooldown" "$out" "id=1234"

echo '=== _filter_emit_cooldown: expired stamp re-emits ==='
rm -rf "$HIST_DIR"
mkdir -p "$HIST_DIR"
# Stamp 1 hour ago with the original body sha — cooldown 300s, must expire.
old_ts=$(( $(date +%s) - 3600 ))
old_body=$'  body: first emit'
# Recompute sha exactly the same way the filter does (whole body line).
old_sha=$(printf '%s' "$old_body" | sha256sum | awk '{print $1}')
printf 'ts=%s\nbody_sha=%s\n' "$old_ts" "$old_sha" > "$HIST_DIR/comment-1234.meta"
out=$(printf '%s' "$input" | _filter_emit_cooldown)
assert_contains "expired stamp re-emits" "$out" "id=1234"

echo '=== _filter_emit_cooldown: cooldown=0 disables filter ==='
rm -rf "$HIST_DIR"
MONITOR_EMIT_COOLDOWN_SECONDS=0
out1=$(printf '%s' "$input" | _filter_emit_cooldown)
out2=$(printf '%s' "$input" | _filter_emit_cooldown)
assert_contains "cooldown=0: first emit surfaces"  "$out1" "id=1234"
assert_contains "cooldown=0: second emit surfaces" "$out2" "id=1234"
MONITOR_EMIT_COOLDOWN_SECONDS=300

echo '=== _filter_emit_cooldown: integration via _gh_filter_dedup_pipeline ==='
rm -rf "$HIST_DIR"
rm -f "$STATE_DIR/emit-suppression.lines"
rm -f "$STATE_DIR/processed-comments.txt"
USER_LOGIN="alice"
export USER_LOGIN
fresh_input=$'issue=20 id=9876 author=alice\n  body: brand-new request\n'
out=$(printf '%s' "$fresh_input" | _gh_filter_dedup_pipeline)
assert_contains "pipeline first emit surfaces" "$out" "id=9876"
out=$(printf '%s' "$fresh_input" | _gh_filter_dedup_pipeline)
assert_not_contains "pipeline second emit dropped by cooldown" "$out" "id=9876"
USER_LOGIN="operator"
export USER_LOGIN

# ---- Composition order: processed-cache + suppress + cooldown stack ---

echo '=== full pipeline composes all three drop layers ==='
rm -rf "$HIST_DIR"
printf 'comment:1\n' > "$STATE_DIR/processed-comments.txt"
printf 'comment:2\n' > "$STATE_DIR/emit-suppression.lines"
USER_LOGIN="alice"
export USER_LOGIN
input=$'issue=1 id=1 author=alice\n  body: drop by processed\nissue=2 id=2 author=alice\n  body: drop by suppress\nissue=3 id=3 author=alice\n  body: should surface\n'
out=$(printf '%s' "$input" | _gh_filter_dedup_pipeline)
assert_not_contains "processed: id=1 dropped" "$out" "id=1 author"
assert_not_contains "suppress: id=2 dropped"  "$out" "id=2 author"
assert_contains     "id=3 surfaces"           "$out" "id=3 author"
USER_LOGIN="operator"
export USER_LOGIN

# ---- #1953 item 6: the meta carries the comment's created_at ----------
#
# The meta recorded when a comment was EMITTED, never when it was POSTED, so
# comment-to-emit latency could not be read from the record. The timestamp
# arrives in a sidecar the snapshot wrote (`$STATE_DIR/comment-created/<id>`).
echo '=== #1953: created_at= copied from the sidecar into the meta ==='
MONITOR_EMIT_COOLDOWN_SECONDS=300
rm -rf "$HIST_DIR" "$STATE_DIR/comment-created"; mkdir -p "$STATE_DIR/comment-created"
printf '2026-10-24T20:01:02Z\n' > "$STATE_DIR/comment-created/4242"
out=$(printf '%s' $'issue=10 id=4242 author=alice\n  body: needs a timestamp\n' | _filter_emit_cooldown)
assert_contains "the block still surfaces" "$out" "id=4242"
_meta=$(cat "$HIST_DIR/comment-4242.meta" 2>/dev/null)
assert_contains "meta carries created_at= from the sidecar" "$_meta" "created_at=2026-10-24T20:01:02Z"
assert_equal    "…as an EXTRA line after ts= and body_sha=, which keep their place" \
    "$(sed -n '1s/=.*//p;2s/=.*//p;3s/=.*//p' <<<"$_meta" | paste -sd, -)" "ts,body_sha,created_at"
assert_equal    "the cooldown still reads ts= from the new meta (repeat dropped)" \
    "$(printf '%s' $'issue=10 id=4242 author=alice\n  body: needs a timestamp\n' | _filter_emit_cooldown)" ""

echo '=== #1953: no sidecar → the line is OMITTED, never empty ==='
out=$(printf '%s' $'issue=10 id=4343 author=alice\n  body: no sidecar\n' | _filter_emit_cooldown)
assert_not_contains "no created_at line at all" "$(cat "$HIST_DIR/comment-4343.meta" 2>/dev/null)" "created_at"
assert_contains     "…while ts= and body_sha= are still written" "$(cat "$HIST_DIR/comment-4343.meta" 2>/dev/null)" "body_sha="

echo '=== #1953: a malformed sidecar is not copied ==='
printf 'yesterday\n' > "$STATE_DIR/comment-created/4444"
out=$(printf '%s' $'issue=10 id=4444 author=alice\n  body: malformed\n' | _filter_emit_cooldown)
assert_not_contains "malformed sidecar → no created_at line" "$(cat "$HIST_DIR/comment-4444.meta" 2>/dev/null)" "created_at"

echo '=== #1953: a re-emit after the sidecar aged out KEEPS the meta value ==='
rm -f "$STATE_DIR/comment-created/4242"
_old_ts=$(( $(date +%s) - 3600 ))
sed -i "s/^ts=.*/ts=$_old_ts/" "$HIST_DIR/comment-4242.meta"
out=$(printf '%s' $'issue=10 id=4242 author=alice\n  body: needs a timestamp\n' | _filter_emit_cooldown)
assert_contains "expired stamp re-emits" "$out" "id=4242"
assert_contains "created_at survives the rewrite" "$(cat "$HIST_DIR/comment-4242.meta" 2>/dev/null)" "created_at=2026-10-24T20:01:02Z"

echo '=== #1953: an id that is NOT a comment id never reads a sidecar ==='
# issue_new= carries the issue NUMBER; a src=body mention an issue/PR databaseId.
printf '2026-10-24T20:09:09Z\n' > "$STATE_DIR/comment-created/77"
printf '2026-10-24T20:09:09Z\n' > "$STATE_DIR/comment-created/3388812345"
out=$(printf '%s' $'issue_new=77 id=77 author=alice\n  body: new issue\n' | _filter_emit_cooldown)
assert_contains     "issue_new block surfaces" "$out" "issue_new=77"
assert_not_contains "issue_new meta has no created_at" "$(cat "$HIST_DIR/comment-77.meta" 2>/dev/null)" "created_at"
assert_contains     "…but its meta IS written (the absence above is not vacuous)" "$(cat "$HIST_DIR/comment-77.meta" 2>/dev/null)" "body_sha="
out=$(printf '%s' $'mention=o/r kind=issue n=1499 id=3388812345 author=alice src=body\n  body: hi\n' | _filter_emit_cooldown)
assert_not_contains "src=body mention meta has no created_at" "$(cat "$HIST_DIR/comment-3388812345.meta" 2>/dev/null)" "created_at"
assert_contains     "…but its meta IS written" "$(cat "$HIST_DIR/comment-3388812345.meta" 2>/dev/null)" "body_sha="
rm -rf "$STATE_DIR/comment-created"

# ---- #1955 item 3: a RE-emit asks GitHub whether it was acked since the snapshot
#
# Measured on your-nexus#442 c6392294735: snapshot 19:13:14, a bot 👀 posted
# with a raw `gh api` (not `ng react`, so processed-comments.txt was NOT
# written) at 19:15:46, re-emitted at 19:20:08 from the 19:13 snapshot.
# `fake_gh` is the MONITOR_REEMIT_GH_CMD seam: a FUNCTION, so no network.
echo '=== #1955: live ack recheck before a RE-emit ==='
MONITOR_EMIT_COOLDOWN_SECONDS=300
FAKE_REACTIONS='[]'; FAKE_GH_RC=0; : > "$WORK/gh.calls"
fake_gh() { printf '%s\n' "$*" >> "$WORK/gh.calls"; (( FAKE_GH_RC == 0 )) || return "$FAKE_GH_RC"; printf '%s' "$FAKE_REACTIONS"; }
MONITOR_REEMIT_GH_CMD=fake_gh
MONITOR_EMIT_LIVE_ACK_RECHECK=true
export MONITOR_EMIT_COOLDOWN_SECONDS MONITOR_REEMIT_GH_CMD MONITOR_EMIT_LIVE_ACK_RECHECK
_expire() {   # <id> <body-line>: an earlier emit, past the cooldown, same body
    printf 'ts=%s\nbody_sha=%s\n' "$(( $(date +%s) - 3600 ))" \
        "$(printf '%s' "$2" | sha256sum | awk '{print $1}')" > "$HIST_DIR/comment-$1.meta"
}
_calls() { grep -c . "$WORK/gh.calls"; }
rm -rf "$HIST_DIR"; mkdir -p "$HIST_DIR"; rm -f "$STATE_DIR/processed-comments.txt"
B=$'  body: snapshots instead'
IN=$'issue=442 id=6392294735 author=operator\n  body: snapshots instead\n'

_expire 6392294735 "$B"
FAKE_REACTIONS='[{"content":"eyes","user":{"login":"your-org-bot[bot]"}}]'
out=$(printf '%s' "$IN" | _filter_emit_cooldown)
assert_equal "L1 a bot 👀 posted after the snapshot DROPS the re-emit" "$out" ""
assert_equal "L1 …after exactly one live read" "$(_calls)" "1"
assert_contains "L1 …of THIS comment's reactions endpoint" "$(cat "$WORK/gh.calls")" "api repos/your-org/your-nexus/issues/comments/6392294735/reactions"
assert_contains "L1 …and the ack is cached for _filter_processed_comments" \
    "$(cat "$STATE_DIR/processed-comments.txt" 2>/dev/null)" "comment:6392294735"

rm -f "$STATE_DIR/processed-comments.txt"; _expire 6392294735 "$B"
FAKE_REACTIONS='[{"content":"eyes","user":{"login":"operator"}}]'
out=$(printf '%s' "$IN" | _filter_emit_cooldown)
assert_contains "L2 the OPERATOR's own 👀 is not an ack: the re-emit goes out" "$out" "id=6392294735"
assert_equal    "L2 …and nothing is cached" "$(cat "$STATE_DIR/processed-comments.txt" 2>/dev/null)" ""

_expire 6392294735 "$B"
FAKE_REACTIONS='[{"content":"rocket","user":{"login":"operator"}}]'
out=$(printf '%s' "$IN" | _filter_emit_cooldown)
assert_equal "L3 a 🚀 by anyone drops it (the snapshot's own predicate)" "$out" ""

rm -f "$STATE_DIR/processed-comments.txt"; _expire 6392294735 "$B"
FAKE_REACTIONS='[{"content":"eyes","user":{"login":"your-org-bot[bot]"}}]'; FAKE_GH_RC=1
out=$(printf '%s' "$IN" | _filter_emit_cooldown)
assert_contains "L4 a FAILED read re-emits as before (never a false ack)" "$out" "id=6392294735"
FAKE_GH_RC=0
_expire 6392294735 "$B"; FAKE_REACTIONS='{"message":"Not Found"}'
out=$(printf '%s' "$IN" | _filter_emit_cooldown)
assert_contains "L4b an answer that is not a reactions ARRAY re-emits too" "$out" "id=6392294735"

rm -f "$HIST_DIR/comment-7001.meta"; : > "$WORK/gh.calls"
FAKE_REACTIONS='[{"content":"eyes","user":{"login":"your-org-bot[bot]"}}]'
out=$(printf '%s' $'issue=9 id=7001 author=operator\n  body: brand new\n' | _filter_emit_cooldown)
assert_contains "L5 a FIRST emit surfaces" "$out" "id=7001"
assert_equal    "L5 …without any network read" "$(_calls)" "0"

_expire 6392294735 "$B"; : > "$WORK/gh.calls"
out=$(printf '%s' "$IN" | MONITOR_EMIT_LIVE_ACK_RECHECK= _filter_emit_cooldown)
assert_contains "L6 knob UNSET (a suite that never loaded _config.sh): the re-emit goes out" "$out" "id=6392294735"
assert_equal    "L6 …and no read is made" "$(_calls)" "0"

_expire 5005 $'  body: inline'; : > "$WORK/gh.calls"
out=$(printf '%s' $'pr_review=12 id=5005 author=operator\n  body: inline\n' | _filter_emit_cooldown)
assert_equal    "L7 a pr_review= re-emit is acked too" "$out" ""
assert_contains "L7 …through the PULLS comments endpoint" "$(cat "$WORK/gh.calls")" "api repos/your-org/your-nexus/pulls/comments/5005/reactions"

_expire 77 $'  body: new issue'; : > "$WORK/gh.calls"
out=$(printf '%s' $'issue_new=77 id=77 author=operator\n  body: new issue\n' | _filter_emit_cooldown)
assert_contains "L8 issue_new= is not a comment: re-emitted, never asked" "$out" "issue_new=77"
assert_equal    "L8 …no read" "$(_calls)" "0"
# L9: the per-invocation read budget (default 2) — three acked re-emits in ONE
# pass: two are asked and dropped, the third re-emits unasked. The filter runs
# under a 30 s cap, so an unbounded loop of 10 s reads could empty the cycle.
for _i in 8001 8002 8003; do _expire "$_i" $'  body: many'; done
: > "$WORK/gh.calls"; rm -f "$STATE_DIR/processed-comments.txt"
out=$(printf '%s' $'issue=1 id=8001 author=operator
  body: many
issue=1 id=8002 author=operator
  body: many
issue=1 id=8003 author=operator
  body: many
' | _filter_emit_cooldown)
assert_equal    "L9 at most 2 live reads per pass" "$(_calls)" "2"
assert_equal    "L9 …the third, over budget, re-emits exactly as before" "$out" $'issue=1 id=8003 author=operator
  body: many'
unset MONITOR_REEMIT_GH_CMD MONITOR_EMIT_LIVE_ACK_RECHECK
rm -f "$STATE_DIR/processed-comments.txt"

echo
echo "=== summary: $PASS passed, $FAIL failed ==="
if (( FAIL == 0 )); then
    echo "ALL TESTS PASSED"
    exit 0
fi
exit 1
