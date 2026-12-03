#!/usr/bin/env bash
# monitor/watcher/test-force-push-check-credential-redaction.sh
#
# force-push-check.sh must never PRINT a credential, on either of its two
# output channels. It legitimately RESOLVES an authentic push URL — that is
# your-org/nexus-code#898's fix, and the fetch needs the credentials — but the
# authentic URL must not reach the report.
#
# THE TWO CHANNELS ARE COMPLEMENTARY, which is why one fixture cannot find
# both, and why an earlier probe reported a clean negative:
#
#   A. the script's OWN verdict print  — fires when the remote IS reachable.
#      Introduced by #898: before it, `_url` came straight from git's `To`
#      line, which git ANONYMISES. After it, `_url` is recovered via
#      `git remote get-url --push` and carries userinfo.
#   B. git's stderr, passed through on the REFUSED path — fires when the
#      remote is NOT reachable. Pre-existing and ref-invariant: git does NOT
#      anonymise `fatal: unable to access '<url>'`.
#
# A probe whose fixture had no server could only ever reach B, which is
# identical at every ref — so it measured "both refs leak, via git's fatal"
# and read that as exonerating #898. A probe that cannot reach the path is a
# dead instrument and its negative is not a refutation. Hence the CONTROLs
# below, which assert the classifier was actually reached.
#
# THIS REPO CONFIGURES EXACTLY THE LEAKING SHAPE: monitor/upload-asset.sh sets
# origin to `https://x-access-token:<TOKEN>@github.com/<repo>.git` (line 685),
# a live GitHub App installation token, and force-push-check.sh is wired into
# monitor/bash-footgun-patterns.conf so it runs before pushes and its verdict
# lands in agent context, reports and issue comments.
#
# EVERY POSITIVE ASSERTION IS PAIRED WITH A MUTANT that removes the redaction
# and is asserted to LEAK. Without that, an assertion that the secret is
# absent passes just as well when the fixture never reached the print at all.

set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHECK="$_test_dir/../force-push-check.sh"

. "$_test_dir/_test_helpers.sh"

for _th in assert_eq assert_rc assert_contains assert_not_contains th_summary_and_exit; do
    declare -F "$_th" >/dev/null 2>&1 || {
        echo "FATAL: assertion helper '$_th' is not defined by _test_helpers.sh." >&2
        exit 1
    }
done

# SYNTHETIC credential. Never a real token.
SECRET='s3cr3tSYNTHETICNOTAREALTOKEN'
CRED_URL="http://alice:${SECRET}@127.0.0.1:1/remote.git"   # argv-credential-ok: synthetic secret; this suite proves force-push-check REDACTS it
SAFE_URL="http://127.0.0.1:1/remote.git"

TMP=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0

# A real repo with a real, credentialed origin — so `git remote get-url --push`
# answers authentically without being stubbed.
REPO="$TMP/repo"; mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" config user.name Fixture
git -C "$REPO" config user.email fixture@example.invalid
: > "$REPO/f.txt"; git -C "$REPO" add f.txt
git -C "$REPO" commit -qm seed
git -C "$REPO" remote add origin "$CRED_URL"

# ---- stubs: only `push --dry-run --porcelain` is synthetic ------------------
# forge_push <mode>: PATH-front git stub. Everything else forwards to real git.
forge_push() {
    local mode="$1"
    local dir="$TMP/stub.$mode"
    rm -rf "$dir"; mkdir -p "$dir"
    local realgit; realgit=$(command -v git)
    {
      printf '#!/usr/bin/env bash\n'
      printf 'ispush=; porc=\n'
      printf 'for a in "$@"; do [ "$a" = push ] && ispush=1; [ "$a" = --porcelain ] && porc=1; done\n'
      printf 'if [ -n "$ispush" ] && [ -n "$porc" ]; then\n'
      if [ "$mode" = delete ]; then
        # Reachable remote, a ref DELETION: reaches the verdict print with NO
        # fetch, so channel A is exercised without a live server.
        printf '  printf "To %s\\n"\n' "$SAFE_URL"
        printf '  printf -- "-\\trefs/heads/feature:refs/heads/feature\\t[deleted]\\n"\n'
        printf '  printf "Done\\n"; exit 0\n'
      else
        # Unreachable remote: no refs on stdout, git's own fatal on stderr,
        # carrying the credential verbatim. Exercises channel B.
        printf '  printf "fatal: unable to access '"'"'%s/'"'"': Failed to connect\\n" >&2\n' "$CRED_URL"
        printf '  exit 128\n'
      fi
      printf 'fi\n'
      printf 'exec %s "$@"\n' "$realgit"
    } > "$dir/git"
    chmod +x "$dir/git"
    STUBDIR="$dir"
}

# An UNREDACTED copy of the check: the mutant. Reverting the display variable
# to the authentic one restores exactly the defect under test.
MUTANT="$TMP/mutant.sh"
sed -e 's/on ${_url_show}/on ${_url}/g' \
    -e "s/| _redact_userinfo_stream >&2/>\&2/" "$CHECK" > "$MUTANT"

# PROVE THE MUTATION APPLIED. An inert mutant and a real surviving mutant
# produce byte-identical output, so the mutant must be shown to DIFFER.
_mutdiff=$(diff "$CHECK" "$MUTANT" | grep -c '^[<>]')
assert_eq "the mutant genuinely differs from the shipped check" \
    "$( [ "${_mutdiff:-0}" -ge 2 ] && echo differs || echo identical )" differs

echo '--- channel A: the script'"'"'s OWN verdict print (remote REACHABLE) ---'
forge_push delete
cd "$REPO"

outA=$(PATH="$STUBDIR:$PATH" bash "$CHECK" origin feature 2>&1); rcA=$?
assert_rc "a ref deletion is UNSAFE => rc 1" 1 "$rcA"
assert_contains "CONTROL: the classifier was REACHED (the DELETE line printed)" \
    "$outA" "DELETE"
assert_not_contains "named remote: the verdict does NOT print the credential" \
    "$outA" "$SECRET"
assert_contains "named remote: it still names the destination, anonymised" \
    "$outA" "127.0.0.1:1/remote.git"

outBare=$(PATH="$STUBDIR:$PATH" bash "$CHECK" 2>&1)
assert_contains "CONTROL: the bare-push path was REACHED too" "$outBare" "DELETE"
assert_not_contains "bare push (To-line reconciliation) does NOT print the credential" \
    "$outBare" "$SECRET"

outAM=$(PATH="$STUBDIR:$PATH" bash "$MUTANT" origin feature 2>&1)
assert_contains "MUTANT (channel A): without redaction the credential IS printed" \
    "$outAM" "$SECRET"

echo '--- channel B: git'"'"'s stderr, passed through (remote UNREACHABLE) ---'
forge_push refuse
errB=$(PATH="$STUBDIR:$PATH" bash "$CHECK" origin feature 2>&1 >/dev/null); rcB=$?
assert_rc "an unresolvable push is REFUSED => rc 2" 2 "$rcB"
assert_not_contains "git's diagnostic is passed through WITHOUT the credential" \
    "$errB" "$SECRET"
# Redaction must not become SUPPRESSION. When _redact_userinfo_stream was
# defined AFTER its call site it was `command not found`, the whole diagnostic
# vanished, and the secret count went to zero FOR THE WRONG REASON.
assert_contains "…and the diagnostic SURVIVES (redacted, not swallowed)" \
    "$errB" "unable to access"
assert_not_contains "…and the redactor itself resolved (no 'command not found')" \
    "$errB" "command not found"

errBM=$(PATH="$STUBDIR:$PATH" bash "$MUTANT" origin feature 2>&1 >/dev/null)
assert_contains "MUTANT (channel B): without redaction the credential IS printed" \
    "$errBM" "$SECRET"

echo '--- channel C: the forced-update fetch must not hand a URL credential to the helpers ---'
# git STOREs a URL credential to every configured helper when the request
# succeeds, and ERASEs the matching entry when it fails. With a global
# `credential.helper cache` the first makes a bot token the cached github.com
# credential for every later command (a user-identity push answered 403,
# your-org/your-nexus#489); the second wipes the user's own entry. A
# RECORDER helper in $HOME/.gitconfig stands in for the cache, and a local
# Basic-auth dumb-HTTP server makes the fetch genuinely authenticate.
command -v python3 >/dev/null 2>&1 || { echo "FATAL: channel C needs python3" >&2; exit 1; }
SRV="$TMP/srv"; mkdir -p "$SRV"
git -C "$REPO" branch -q feature 2>/dev/null || true
git clone -q --bare "$REPO" "$SRV/remote.git"
git -C "$SRV/remote.git" update-server-info
cat > "$TMP/srv.py" <<'PY'
import base64, http.server, os, sys
os.chdir(sys.argv[1])
want = 'Basic ' + base64.b64encode(('alice:' + sys.argv[2]).encode()).decode()
class H(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get('Authorization') != want:
            self.send_response(401); self.send_header('WWW-Authenticate', 'Basic realm="t"')
            self.send_header('Content-Length', '0'); self.end_headers(); return
        with open(sys.argv[3], 'a') as f: f.write('authed ' + self.path + '\n')
        return http.server.SimpleHTTPRequestHandler.do_GET(self)
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
print(s.server_address[1], flush=True); s.serve_forever()
PY
python3 "$TMP/srv.py" "$SRV" "$SECRET" "$TMP/srv.log" > "$TMP/srv.port" 2>"$TMP/srv.err" &
_srv_pid=$!
trap 'kill "$_srv_pid" 2>/dev/null; rm -rf "$TMP"' EXIT
for _i in $(seq 1 50); do [ -s "$TMP/srv.port" ] && break; sleep 0.1; done
_port=$(cat "$TMP/srv.port")
LIVE_URL="http://alice:${SECRET}@127.0.0.1:${_port}/remote.git"   # argv-credential-ok: synthetic secret; this suite proves the fetch does not cache it
WRONG_URL="http://alice:WRONGsynthetic@127.0.0.1:${_port}/remote.git"   # argv-credential-ok: synthetic wrong secret
printf '[credential]\n\thelper = "!f() { echo op=$1 >> %s/rec.log; cat >> %s/rec.log; }; f"\n' "$TMP" "$TMP" > "$HOME/.gitconfig"

# forge_forced <url>: the push reports a FORCED update of feature on <url>,
# which sends force-push-check into its fetch of that URL.
forge_forced() {
    local dir="$TMP/stub.forced"; rm -rf "$dir"; mkdir -p "$dir"
    local realgit; realgit=$(command -v git)
    {
      printf '#!/usr/bin/env bash\n'
      printf 'ispush=; porc=\n'
      printf 'for a in "$@"; do [ "$a" = push ] && ispush=1; [ "$a" = --porcelain ] && porc=1; done\n'
      printf 'if [ -n "$ispush" ] && [ -n "$porc" ]; then\n'
      printf '  printf "To http://127.0.0.1:%s/remote.git\\n"\n' "$_port"
      printf '  printf "+\\trefs/heads/feature:refs/heads/feature\\t(forced update)\\n"\n'
      printf '  printf "Done\\n"; exit 0\n'
      printf 'fi\n'
      printf 'exec %s "$@"\n' "$realgit"
    } > "$dir/git"
    chmod +x "$dir/git"; STUBDIR="$dir"
}
NOFIX="$TMP/nofix.sh"
sed -e 's/&& _fetch_cfg=(-c credential.helper=)$/\&\& :/' "$CHECK" > "$NOFIX"
_nfdiff=$(diff "$CHECK" "$NOFIX" | grep -c '^[<>]')
assert_eq "the no-fix mutant genuinely differs from the shipped check" \
    "$( [ "${_nfdiff:-0}" -ge 2 ] && echo differs || echo identical )" differs

forge_forced "$LIVE_URL"
_run_c() { # _run_c <check> <url>: rec.log after one forced-update check
    rm -f "$TMP/rec.log" "$TMP/srv.log"
    git -C "$REPO" remote set-url origin "$2"
    (cd "$REPO" && PATH="$STUBDIR:$PATH" bash "$1" origin feature >/dev/null 2>&1)
    cat "$TMP/rec.log" 2>/dev/null
}
recC=$(_run_c "$CHECK" "$LIVE_URL")
assert_contains "CONTROL: the fetch authenticated against the live server" \
    "$(cat "$TMP/srv.log" 2>/dev/null)" "authed /remote.git/info/refs"
assert_not_contains "shipped: a successful URL-credential fetch stores nothing in the helpers" \
    "$recC" "op=store"
recCM=$(_run_c "$NOFIX" "$LIVE_URL")
assert_contains "MUTANT (no fix): the helpers are handed the URL credential (store)" \
    "$recCM" "$SECRET"
recW=$(_run_c "$CHECK" "$WRONG_URL")
assert_not_contains "shipped: a failing URL-credential fetch erases nothing in the helpers" \
    "$recW" "op=erase"
recWM=$(_run_c "$NOFIX" "$WRONG_URL")
assert_contains "MUTANT (no fix): a failing URL credential ERASES the helpers' entry" \
    "$recWM" "op=erase"
git -C "$REPO" remote set-url origin "$CRED_URL"

# EXACT count, not a floor: a case that stops running is silently absent from
# the tally unless it is compared against a declared total.
_EXPECTED_ASSERTIONS=19
_ran=$(( PASS + FAIL ))
assert_eq "every declared assertion executed ($_EXPECTED_ASSERTIONS)" "$_ran" "$_EXPECTED_ASSERTIONS"

th_summary_and_exit
