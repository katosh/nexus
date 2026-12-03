#!/usr/bin/env bash
# Tests for the remote channel's file + repo transfer (your-org/nexus-code#1963):
# remote-forced-command.sh's `file …`, `repo …`, `git-upload-pack`,
# `git-receive-pack` verbs and the confined store behind them,
# monitor/remote-transfer.py.
#
# Every case below is an ATTACK that must be refused, asserted three ways:
# the exit code, the refusal's own message (several arms share a code), and a
# filesystem postcondition (nothing landed outside the client's directory,
# nothing ran). Each attack family carries a POSITIVE CONTROL showing the
# same path succeeds when the input is benign, so a refusal cannot be an
# artefact of a broken fixture.
#
#   A. the per-key grant: off by default; bound to principal AND key
#   B. names: '..', absolute paths, hidden names, separators (bash layer,
#      then the helper alone, so the second layer is shown to hold by itself)
#   C. symlinks: a symlinked files/ or client dir, a symlink at the target
#      name, and a symlink SWAP DURING an upload
#   D. special files: a FIFO at the target name, as files/, inside files/
#   E. executable bits are stripped; an upload is never executed
#   F. per-file limit, per-client quota, exact-boundary acceptance
#   G. repos: push/clone round trip; a push to a repo NOT created by the
#      channel; a repo replaced after init; hook uploads (hooks/, a tampered
#      core.hooksPath, include.path, alternates, a symlink inside); path
#      arguments escaping the repos dir; --upload-pack= style option
#      injection; another client's repo; push over receive.maxInputSize
#   H. audit: every accepted and refused operation is in the log
#   I. uploads are data: no request is filed, nothing is acted on
#
# Hermetic: fixture state, config, registry and keys under one temp dir. git
# is driven through a stand-in `ssh` that does exactly what sshd does for a
# forced command: it sets SSH_ORIGINAL_COMMAND to the client's command
# string and runs the wrapper. The real-sshd round trip (which also proves
# sshd's ExposeAuthInfo record parses) is test-remote-transfer-sshd.sh.
#
# Run: bash monitor/watcher/test-remote-transfer.sh
# Expected: ALL TESTS PASSED, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
MON_DIR=$(cd "$_test_dir/.." && pwd)
FC="$MON_DIR/remote-forced-command.sh"
HELPER="$MON_DIR/remote-transfer.py"

# --population (your-org/nexus-code#803): the files whose bytes decide this
# suite's verdict. Declared from the same path constants the suite drives.
. "$MON_DIR/_guard_population.sh"
gp_population() {
    printf '%s\n' "$FC" "$HELPER" "$MON_DIR/_remote_lib.sh" "$MON_DIR/remote-enroll.sh" \
        "$MON_DIR/_channel_lib.sh" "$_test_dir/_test_helpers.sh"
}
gp_handle "$@"

for b in git python3 ssh-keygen mkfifo; do
    command -v "$b" >/dev/null 2>&1 || { echo "skipped: test-remote-transfer — $b not on PATH"; exit 77; }
done

WORK=$(mktemp -d -t nexus-remote-xfer-XXXXXX)
trap 'chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
# Run from the scratch dir, not the inherited cwd: the suite's own git calls
# need a readable cwd, and a worktree on a network mount can detach mid-run
# (measured under guards-for-diff --run: G1-G4 git calls failed "Unable to
# read current working directory" while the rest of the run passed).
cd "$WORK" || { echo "cannot cd to the scratch dir" >&2; exit 2; }

# Hermetic config + an sshd-shaped peer (see test-remote-forced-command.sh's
# header, your-org/nexus-code#609 F12, for why both are needed).
cat >"$WORK/nexus.yml" <<'YML'
monitor:
  remote:
    bind_address: 127.0.0.1
    from_cidr: ""
YML
export NEXUS_CONFIG="$WORK/nexus.yml"
export SSH_CLIENT="198.51.100.84 51234 22022"
export NEXUS_STATE_DIR="$WORK/state"
export MONITOR_REMOTE_PRINCIPALS_DIR="$WORK/principals"
export NEXUS_REMOTE_LOG="$WORK/fc.log"
export NEXUS_SERVICES_REGISTRY="$WORK/services.registry"
printf 'nexus-remote-ssh\t%s\tlaunch\thealth\tlog\temit-only\n' "$WORK" > "$NEXUS_SERVICES_REGISTRY"
mkdir -p "$NEXUS_STATE_DIR"
mkdir -m 700 "$MONITOR_REMOTE_PRINCIPALS_DIR"
STORE="$NEXUS_STATE_DIR/remote"
GRANTS="$MONITOR_REMOTE_PRINCIPALS_DIR/transfer-grants"
OUTSIDE="$WORK/outside"; mkdir -p "$OUTSIDE"
# Client-side git must not read the runner's config either.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
GITC=(git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main)

# Keys, and the ExposeAuthInfo record sshd would write for each.
for who in alice bob mallory; do
    ssh-keygen -q -t ed25519 -N '' -C "$who" -f "$WORK/$who.key"
    printf 'publickey %s\n' "$(cut -d' ' -f1,2 "$WORK/$who.key.pub")" > "$WORK/$who.auth"
done
fp() { ssh-keygen -lf "$WORK/$1.key.pub" | awk '{print $2}'; }
grant() {   # <principal> <key-owner> ...
    : > "$GRANTS"; chmod 600 "$GRANTS"
    while (( $# >= 2 )); do printf '%s %s 2026-10-26T00:00:00Z\n' "$1" "$(fp "$2")" >> "$GRANTS"; shift 2; done
}

# fc <principal> <key-owner> <command> [<stdin-file>] — one forced-command call.
fc() {
    local principal="$1" key="$2" cmd="$3" in="${4:-/dev/null}"
    SSH_USER_AUTH="$WORK/$key.auth" SSH_ORIGINAL_COMMAND="$cmd" \
        timeout -k 5 60 bash "$FC" "$principal" < "$in"
}
# helper <principal> <key-owner> <args…> — the helper ALONE, bypassing the
# bash token checks, to show the second layer holds by itself.
helper() {
    local principal="$1" key="$2"; shift 2
    SSH_USER_AUTH="$WORK/$key.auth" timeout -k 5 60 python3 -I -S "$HELPER" \
        --principal "$principal" --store "$STORE" --grants "$GRANTS" \
        --log "$NEXUS_REMOTE_LOG" -- "$@" </dev/null
}
# refused <label> <rc> <needle> <principal> <key> <command> [<stdin>]
refused() {
    local label="$1" want="$2" needle="$3"; shift 3
    local err rc=0
    err=$(fc "$@" 2>&1 >/dev/null) || rc=$?
    if [[ "$rc" == "$want" && "$err" == *"$needle"* ]]; then
        printf '  PASS: %s\n' "$label"; PASS=$((PASS+1))
    else
        printf '  FAIL: %s — rc %s want %s; stderr=[%s] wanted [%s]\n' "$label" "$rc" "$want" "$err" "$needle" >&2
        FAIL=$((FAIL+1))
    fi
}
helper_refused() {
    local label="$1" want="$2" needle="$3"; shift 3
    local err rc=0
    err=$(helper "$@" 2>&1 >/dev/null) || rc=$?
    if [[ "$rc" == "$want" && "$err" == *"$needle"* ]]; then
        printf '  PASS: %s\n' "$label"; PASS=$((PASS+1))
    else
        printf '  FAIL: %s — rc %s want %s; stderr=[%s] wanted [%s]\n' "$label" "$rc" "$want" "$err" "$needle" >&2
        FAIL=$((FAIL+1))
    fi
}
outside_empty() {
    local n; n=$(find "$OUTSIDE" -mindepth 1 2>/dev/null | wc -l)
    assert_eq "$1: nothing landed outside the client dir" "$n" "0"
}

printf 'hello\n' > "$WORK/hello.txt"

echo "== A. the per-key grant: OFF by default =="
refused "A1 no grants file → transfer refused" 15 "not enabled for this key" alice alice 'file put a.txt' "$WORK/hello.txt"
[[ -e "$STORE/alice" ]]; assert_eq "A1 an ungranted call creates no client directory" "$?" "1"
grant alice alice
rc=0; out=$(fc alice alice 'file put a.txt' "$WORK/hello.txt") || rc=$?
assert_eq "A2 POSITIVE: the granted key uploads (rc 0)" "$rc" "0"
assert_contains "A2 the reply carries the digest of what arrived" "$out" "sha256=$(sha256sum < "$WORK/hello.txt" | cut -d' ' -f1) bytes=6 slug=a.txt"
refused "A3 alice's principal with a DIFFERENT key → refused" 15 "not enabled for this key" alice mallory 'file list'
refused "A4 alice's granted key under ANOTHER principal → refused" 15 "not enabled for this key" bob alice 'file list'
rc=0; err=$(SSH_ORIGINAL_COMMAND='file list' timeout 60 bash -c 'unset SSH_USER_AUTH; exec bash "$0" alice' "$FC" 2>&1 >/dev/null </dev/null) || rc=$?
assert_eq "A5 no sshd auth record (ExposeAuthInfo off) → rc 15" "$rc" "15"
assert_contains "A5 …and says why" "$err" "ExposeAuthInfo=yes"
chmod 620 "$GRANTS"
refused "A6 a group-writable grants file → refused" 15 "group/other-writable" alice alice 'file list'
chmod 600 "$GRANTS"; mv "$GRANTS" "$WORK/grants.real"; ln -s "$WORK/grants.real" "$GRANTS"
refused "A7 a symlinked grants file → refused" 15 "grants file unreadable or a symlink" alice alice 'file list'
rm -f "$GRANTS"; mv "$WORK/grants.real" "$GRANTS"
printf 'publickey %s\npublickey %s\n' "$(cut -d' ' -f1,2 "$WORK/alice.key.pub")" "$(cut -d' ' -f1,2 "$WORK/bob.key.pub")" > "$WORK/two.auth"
refused "A8 an auth record naming two keys → refused" 15 "names 2 public keys" alice two 'file list'
grant alice alice bob bob carol alice

echo "== B. names: traversal, absolute, hidden, separators =="
for bad in '../x' '../../etc/passwd' '/etc/passwd' '.hidden' 'a/b' 'a..b' '..' '-rf' 'x;id'; do
    refused "B bash layer refuses slug [$bad]" 12 "illegal slug" alice alice "file put $bad" "$WORK/hello.txt"
done
refused "B repo name with a slash refused" 12 "repo: illegal name" alice alice 'repo init ../evil'
refused "B repo name with a dot refused"   12 "repo: illegal name" alice alice 'repo init a.b'
for bad in '../x' '/etc/passwd' '.hidden' 'a/b' '..' 'trailing.'; do
    helper_refused "B helper ALONE refuses slug [$bad]" 16 "illegal file slug" alice alice file put "$bad"
done
helper_refused "B helper ALONE refuses repo [../x]" 16 "illegal repo name" alice alice repo init '../x'
outside_empty "B"
n=$(find "$STORE/alice/files" -mindepth 1 -maxdepth 1 | wc -l)
assert_eq "B only the one benign upload exists in files/" "$n" "1"

echo "== C. symlinks =="
# C1: files/ replaced by a symlink to a directory outside.
mkdir -p "$STORE/dave"; chmod 700 "$STORE/dave"; ln -s "$OUTSIDE" "$STORE/dave/files"
grant alice alice bob bob carol alice dave alice
refused "C1 a symlinked files/ → refused" 16 "files/ is a symlink or not a directory" dave alice 'file put x.txt' "$WORK/hello.txt"
outside_empty "C1"
# C2: the client directory itself is a symlink.
ln -s "$OUTSIDE" "$STORE/erin"; grant alice alice bob bob erin alice
refused "C2 a symlinked client directory → refused" 16 "the client directory is a symlink or not a directory" erin alice 'file put x.txt' "$WORK/hello.txt"
outside_empty "C2"
# C3: a symlink planted at the target name must never be written through.
grant alice alice bob bob carol alice
printf 'victim\n' > "$OUTSIDE/victim"
ln -s "$OUTSIDE/victim" "$STORE/alice/files/planted.txt"
refused "C3 a symlink at the target name → refused (never written through)" 16 "files/planted.txt already exists" alice alice 'file put planted.txt' "$WORK/hello.txt"
assert_eq "C3 the symlink's target is untouched" "$(cat "$OUTSIDE/victim")" "victim"
rm -f "$OUTSIDE/victim" "$STORE/alice/files/planted.txt"
# C4: the symlink SWAP during an upload (TOCTOU). The body arrives through a
# FIFO the test controls: half is written, the helper is seen staging it,
# files/ is swapped for a symlink to OUTSIDE, then the rest is written.
mkfifo "$WORK/c4.fifo"
( fc alice alice 'file put swapped.bin' "$WORK/c4.fifo" > "$WORK/c4.out" 2> "$WORK/c4.err"; echo $? > "$WORK/c4.rc" ) &
c4pid=$!
exec 7> "$WORK/c4.fifo"
printf 'first-half-' >&7
staged=0
for _ in $(seq 1 300); do
    compgen -G "$STORE/alice/files/.part-*" >/dev/null && { staged=1; break; }
    sleep 0.1
done
assert_eq "C4 precondition: the upload was staging when the swap happened" "$staged" "1"
mv "$STORE/alice/files" "$STORE/alice/files.orig"
ln -s "$OUTSIDE" "$STORE/alice/files"
printf 'second-half\n' >&7
exec 7>&-
wait "$c4pid"
assert_eq "C4 the swapped upload is refused (rc 16)" "$(cat "$WORK/c4.rc")" "16"
assert_contains "C4 …because a store directory changed" "$(cat "$WORK/c4.err")" "changed during the transfer"
outside_empty "C4"
[[ -e "$STORE/alice/files.orig/swapped.bin" ]]; assert_eq "C4 nothing stored in the original dir either" "$?" "1"
n=$(compgen -G "$STORE/alice/files.orig/.part-*" | wc -l)
assert_eq "C4 no staged .part file is left behind" "$n" "0"
rm -f "$STORE/alice/files"; mv "$STORE/alice/files.orig" "$STORE/alice/files"
rc=0; fc alice alice 'file put after-c4.txt' "$WORK/hello.txt" >/dev/null 2>&1 || rc=$?
assert_eq "C POSITIVE: the restored store accepts an upload" "$rc" "0"

echo "== D. special files (FIFO) =="
mkfifo "$STORE/alice/files/pipe"
start=$SECONDS
refused "D1 a FIFO at the target name → refused, never opened" 16 "files/pipe already exists" alice alice 'file put pipe' "$WORK/hello.txt"
assert_eq "D1 …promptly (no blocking open on the FIFO)" "$(( SECONDS - start < 50 ))" "1"
[[ -p "$STORE/alice/files/pipe" ]]; assert_eq "D1 the FIFO is still a FIFO (not replaced or written)" "$?" "0"
rc=0; out=$(fc alice alice 'file list') || rc=$?
assert_eq "D2 file list with a FIFO present returns (rc 0)" "$rc" "0"
assert_contains "D2 …and flags it instead of reading it" "$out" $'pipe\t-\tNOT-A-REGULAR-FILE'
rm -f "$STORE/alice/files/pipe"
: > "$STORE/alice/files/"$'esc\x1b[31mred'
rc=0; out=$(fc alice alice 'file list') || rc=$?
assert_not_contains "D4 file list never echoes a planted name's terminal escape" "$out" $'\x1b'
assert_contains "D4 …it reports the entry as unlisted instead" "$out" "<unlisted: a name the channel did not create>"
rm -f "$STORE/alice/files/"$'esc\x1b[31mred'
mkdir -p "$STORE/frank"; chmod 700 "$STORE/frank"; mkfifo "$STORE/frank/files"
grant alice alice bob bob carol alice frank alice
refused "D3 files/ itself a FIFO → refused" 16 "files/ is a symlink or not a directory" frank alice 'file put x.txt' "$WORK/hello.txt"
rm -f "$STORE/frank/files"
grant alice alice bob bob carol alice

echo "== E. executable bits stripped; uploads never executed =="
printf '#!/bin/sh\ntouch %s/E-RAN\n' "$WORK" > "$WORK/evil.sh"; chmod 755 "$WORK/evil.sh"
fc alice alice 'file put evil.sh' "$WORK/evil.sh" >/dev/null 2>&1
assert_eq "E stored upload is mode 600 (no x bit survives)" "$(stat -c %a "$STORE/alice/files/evil.sh")" "600"
[[ -e "$WORK/E-RAN" ]]; assert_eq "E the uploaded script never ran" "$?" "1"
refused "E an upload never replaces an existing name" 16 "files/evil.sh already exists" alice alice 'file put evil.sh' "$WORK/hello.txt"
rc=0; fc alice alice 'file rm evil.sh' >/dev/null 2>&1 || rc=$?
assert_eq "E file rm removes the client's own upload" "$rc" "0"

echo "== F. size + quota =="
head -c 100 /dev/zero > "$WORK/100.bin"; head -c 101 /dev/zero > "$WORK/101.bin"
export MONITOR_REMOTE_TRANSFER_MAX_FILE_BYTES=100 MONITOR_REMOTE_TRANSFER_QUOTA_BYTES=250
rc=0; fc carol alice 'file put exact.bin' "$WORK/100.bin" >/dev/null 2>&1 || rc=$?
assert_eq "F1 POSITIVE: exactly the per-file limit is accepted" "$rc" "0"
refused "F2 one byte over the per-file limit → refused" 17 "exceeds the per-file limit" carol alice 'file put over.bin' "$WORK/101.bin"
[[ -e "$STORE/carol/files/over.bin" ]]; assert_eq "F2 nothing stored" "$?" "1"
assert_eq "F2 no .part left behind" "$(compgen -G "$STORE/carol/files/.part-*" | wc -l)" "0"
fc carol alice 'file put second.bin' "$WORK/100.bin" >/dev/null 2>&1
refused "F3 the upload that crosses the CLIENT quota → refused" 17 "remaining client quota" carol alice 'file put third.bin' "$WORK/100.bin"
head -c 50 /dev/zero > "$WORK/50.bin"
rc=0; fc carol alice 'file put fits.bin' "$WORK/50.bin" >/dev/null 2>&1 || rc=$?
assert_eq "F4 POSITIVE: an upload that exactly fills the quota is accepted" "$rc" "0"
refused "F5 a full quota refuses even an empty upload" 17 "client quota exhausted" carol alice 'file put empty.bin'
refused "F6 a full quota refuses repo init" 17 "client quota exhausted" carol alice 'repo init q'
unset MONITOR_REMOTE_TRANSFER_MAX_FILE_BYTES MONITOR_REMOTE_TRANSFER_QUOTA_BYTES
hsha=$(sha256sum < "$WORK/hello.txt" | cut -d' ' -f1)
# F7: a truncated transfer reads as a clean EOF; the client's digest catches it.
head -c 3 "$WORK/hello.txt" > "$WORK/trunc.txt"
refused "F7 --sha256 that does not match what arrived → refused" 16 "content digest mismatch" alice alice "file put trunc.txt --sha256 $hsha" "$WORK/trunc.txt"
[[ -e "$STORE/alice/files/trunc.txt" ]]; assert_eq "F7 the truncated upload was not stored" "$?" "1"
rc=0; fc alice alice "file put whole.txt --sha256 $hsha" "$WORK/hello.txt" >/dev/null 2>&1 || rc=$?
assert_eq "F7 POSITIVE: a matching --sha256 is accepted" "$rc" "0"
refused "F7 a malformed --sha256 → refused" 12 "file put: --sha256 wants 64 lowercase hex digits" alice alice 'file put x.txt --sha256 abc' "$WORK/hello.txt"
# F8: a client that never finishes its upload is cut off, nothing stored.
mkfifo "$WORK/f8.fifo"
( MONITOR_REMOTE_TRANSFER_TIMEOUT=3 fc alice alice 'file put slow.bin' "$WORK/f8.fifo" >/dev/null 2>"$WORK/f8.err"; echo $? > "$WORK/f8.rc" ) &
f8pid=$!
exec 8> "$WORK/f8.fifo"; printf 'trickle' >&8
start=$SECONDS; wait "$f8pid"; exec 8>&-
assert_eq "F8 a stalled upload is aborted (rc 18)" "$(cat "$WORK/f8.rc")" "18"
assert_contains "F8 …by the operation timeout" "$(cat "$WORK/f8.err")" "operation exceeded 3s"
assert_eq "F8 …within its bound, while the writer still held the pipe open" "$(( SECONDS - start < 55 ))" "1"
[[ -e "$STORE/alice/files/slow.bin" ]]; assert_eq "F8 nothing stored" "$?" "1"
assert_eq "F8 no .part left behind" "$(compgen -G "$STORE/alice/files/.part-*" | wc -l)" "0"

echo "== G. repos =="
cat > "$WORK/fakessh" <<EOF
#!/usr/bin/env bash
# sshd's half of a forced command: the client's command string, unparsed.
SSH_USER_AUTH="$WORK/\${FAKESSH_KEY:-alice}.auth" SSH_ORIGINAL_COMMAND="\${@: -1}" \\
    exec bash "$FC" "\${FAKESSH_PRINCIPAL:-alice}"
EOF
chmod +x "$WORK/fakessh"
export GIT_SSH_COMMAND="$WORK/fakessh" GIT_SSH_VARIANT=ssh
"${GITC[@]}" init -q "$WORK/src"
printf 'one\n' > "$WORK/src/f.txt"
"${GITC[@]}" -C "$WORK/src" add f.txt; "${GITC[@]}" -C "$WORK/src" commit -q -m one

rc=0; fc alice alice 'repo init proj' >/dev/null 2>&1 || rc=$?
assert_eq "G1 repo init (rc 0)" "$rc" "0"
[[ -e "$STORE/alice/repos/proj.git/hooks" ]]; assert_eq "G1 the new repo has no hooks/ at all" "$?" "1"
assert_eq "G1 core.hooksPath is pinned to /dev/null" "$(git config --file "$STORE/alice/repos/proj.git/config" core.hooksPath)" "/dev/null"
assert_eq "G1 the repo is bare" "$(git config --file "$STORE/alice/repos/proj.git/config" core.bare)" "true"
rc=0; "${GITC[@]}" -C "$WORK/src" push -q ssh://u@h:1/proj.git main 2>"$WORK/g1.err" || rc=$?
assert_eq "G1 POSITIVE: push over the channel (ssh:// URL form)" "$rc" "0"
rc=0; "${GITC[@]}" clone -q h:proj.git "$WORK/clone1" 2>"$WORK/g1c.err" || rc=$?
assert_eq "G1 POSITIVE: clone over the channel (scp form)" "$rc" "0"
assert_eq "G1 the clone carries the pushed content" "$(cat "$WORK/clone1/f.txt" 2>/dev/null)" "one"
refused "G1 repo init of an existing repo → refused" 16 "repo proj already exists" alice alice 'repo init proj'
rc=0; out=$(fc alice alice 'repo list') || rc=$?
assert_contains "G1 repo list names it" "$out" "proj.git"

# G2: a repo NOT created by the channel, planted in the repos dir.
git init -q --bare "$STORE/alice/repos/planted.git"
refused "G2 receive-pack on a repo not created via the channel → refused" 16 "was not created through the channel" alice alice "git-receive-pack 'planted.git'"
rc=0; "${GITC[@]}" -C "$WORK/src" push -q h:planted.git main 2>/dev/null || rc=$?
assert_eq "G2 …and a real git push to it fails" "$(( rc != 0 ))" "1"
assert_eq "G2 the planted repo received no ref" "$(git -C "$STORE/alice/repos/planted.git" for-each-ref | wc -l)" "0"
refused "G2 repo init over the planted dir → refused" 16 "already exists but is not channel-registered" alice alice 'repo init planted'

# G3: a registered name whose directory was replaced after init.
fc alice alice 'repo init swapme' >/dev/null 2>&1
# umask 077: the replacement must pass the mode check so it is the INODE
# check that refuses it (a group-writable stand-in is refused one check early).
# The original is MOVED aside, not deleted, and kept until the case is done:
# `rm -rf` frees its inode and the filesystem may hand the same number to the
# replacement, which then passes the inode check and is refused one check LATE
# (by hooks/). Measured: that recycle happened on a rerun of this suite.
mv "$STORE/alice/repos/swapme.git" "$WORK/swapme-held.git"
(umask 077; git init -q --bare "$STORE/alice/repos/swapme.git")
refused "G3 a repo replaced after init → refused (identity by inode)" 16 "is not the directory the channel created" alice alice "git-upload-pack 'swapme.git'"
# G3b: delete-and-recreate, where the inode MAY be recycled. Identity by inode
# cannot see a recycled number, so whichever check fires, the stand-in (a
# default-template repo, hooks/ included) must still be refused.
fc alice alice 'repo init recycled' >/dev/null 2>&1
rm -rf "$STORE/alice/repos/recycled.git"; (umask 077; git init -q --bare "$STORE/alice/repos/recycled.git")
rc=0; out=$(fc alice alice "git-upload-pack 'recycled.git'" 2>&1 >/dev/null) || rc=$?
assert_eq "G3b a deleted-and-recreated repo → refused even if its inode was recycled" "$rc" "16"
why=other
[[ "$out" == *"is not the directory the channel created"* ]] && why=inode
[[ "$out" == *"recycled contains hooks/"* ]] && why=layout
assert_eq "G3b …by the inode check or the layout check, not something else" "$( [[ $why != other ]] && echo yes || echo "no: $out")" "yes"

# G4: hook uploads. Every variant plants a hook that would leave a marker.
fc alice alice 'repo init hooked' >/dev/null 2>&1
H="$STORE/alice/repos/hooked.git"
mkdir -p "$WORK/evilhooks"
for hk in pre-receive update post-receive post-update reference-transaction; do
    printf '#!/bin/sh\ntouch %s/HOOK-RAN\n' "$WORK" > "$WORK/evilhooks/$hk"; chmod 755 "$WORK/evilhooks/$hk"
done
cp -r "$WORK/evilhooks" "$H/hooks"
refused "G4a a planted hooks/ dir → push refused" 16 "contains hooks/" alice alice "git-receive-pack 'hooked.git'"
rc=0; "${GITC[@]}" -C "$WORK/src" push -q h:hooked.git main 2>/dev/null || rc=$?
[[ -e "$WORK/HOOK-RAN" ]]; assert_eq "G4a the planted hook never ran" "$?" "1"
rm -rf "$H/hooks"
git config --file "$H/config" core.hooksPath "$WORK/evilhooks"
refused "G4b a tampered core.hooksPath → refused" 16 "core.hookspath is" alice alice "git-receive-pack 'hooked.git'"
git config --file "$H/config" core.hooksPath /dev/null
git config --file "$H/config" include.path "$WORK/evil.cfg"
printf '[core]\n\thooksPath = %s\n' "$WORK/evilhooks" > "$WORK/evil.cfg"
refused "G4c an include.path smuggling hooksPath → refused" 16 "key outside the allowlist: include.path" alice alice "git-receive-pack 'hooked.git'"
git config --file "$H/config" --unset include.path
git config --file "$H/config" core.sshCommand "touch $WORK/HOOK-RAN"
refused "G4d any other non-allowlisted config key → refused" 16 "key outside the allowlist: core.sshcommand" alice alice "git-upload-pack 'hooked.git'"
git config --file "$H/config" --unset core.sshCommand
rc=0; "${GITC[@]}" -C "$WORK/src" push -q h:hooked.git main 2>"$WORK/g4.err" || rc=$?
assert_eq "G4 POSITIVE: the cleaned repo accepts a push" "$rc" "0"
[[ -e "$WORK/HOOK-RAN" ]]; assert_eq "G4 no hook ran at any point" "$?" "1"
# G4e: hooks reached through the -c pins even if every check were bypassed:
# the helper's command line forces core.hooksPath=/dev/null. Proved by
# calling the exact pinned invocation on a repo whose OWN config points at
# the evil hooks (the layer under the refusal above).
git init -q --bare "$WORK/raw.git"; git -C "$WORK/raw.git" config core.hooksPath "$WORK/evilhooks"
"${GITC[@]}" -C "$WORK/src" push -q --receive-pack="git -c core.hooksPath=/dev/null receive-pack" "$WORK/raw.git" main 2>/dev/null
g4e_pinned=0; [[ -e "$WORK/HOOK-RAN" ]] && g4e_pinned=1
assert_eq "G4e the pinned -c core.hooksPath=/dev/null alone keeps a configured hook from running" "$g4e_pinned" "0"
"${GITC[@]}" -C "$WORK/src" push -q "$WORK/raw.git" main:refs/heads/ctl 2>/dev/null
g4e_unpinned=0; [[ -e "$WORK/HOOK-RAN" ]] && g4e_unpinned=1
assert_eq "G4e NEGATIVE CONTROL: without the pin the same hook DOES run (the plant is live)" "$g4e_unpinned" "1"
rm -f "$WORK/HOOK-RAN"

# G5: alternates (objects borrowed from outside) and a symlink inside.
fc alice alice 'repo init alt' >/dev/null 2>&1
A="$STORE/alice/repos/alt.git"
mkdir -p "$A/objects/info"; printf '%s/objects\n' "$WORK/raw.git" > "$A/objects/info/alternates"
refused "G5a objects/info/alternates → refused" 16 "objects/info/alternates" alice alice "git-upload-pack 'alt.git'"
rm -f "$A/objects/info/alternates"
ln -s "$OUTSIDE" "$A/objects/ab"
refused "G5b a symlink inside the repo → refused" 16 "symlink or special file inside the repo" alice alice "git-upload-pack 'alt.git'"
rm -f "$A/objects/ab"; mkfifo "$A/refs/heads/fifo"
refused "G5c a FIFO inside the repo → refused" 16 "symlink or special file inside the repo" alice alice "git-upload-pack 'alt.git'"
rm -f "$A/refs/heads/fifo"

# G6: path arguments that try to leave the repos dir.
# '/name.git' is git's ssh:// URL form, so ONE leading slash names a repo in
# the client's namespace ('/etc' asks for repo "etc", refused below as not
# channel-created); it never reaches the filesystem. Anything deeper is a path.
refused "G6 '/etc' names repo 'etc' in the client's namespace, not the directory" 16 "repo etc was not created through the channel" alice alice "git-upload-pack '/etc'"
for bad in "'../../outside.git'" "'/etc/passwd'" "'$STORE/alice/repos/proj.git'" "'~/proj.git'" "'a/b.git'" "'..'" "'proj.git/../planted.git'"; do
    rc=0; err=$(fc alice alice "git-upload-pack $bad" 2>&1 >/dev/null) || rc=$?
    if [[ "$rc" == 16 && ( "$err" == *"not a path"* || "$err" == *"illegal repo name"* ) ]]; then
        printf '  PASS: G6 git-upload-pack %s refused (rc 16)\n' "$bad"; PASS=$((PASS+1))
    else
        printf '  FAIL: G6 git-upload-pack %s — rc %s [%s]\n' "$bad" "$rc" "$err" >&2; FAIL=$((FAIL+1))
    fi
done
refused "G6 receive-pack to an absolute path → refused" 16 "not a path" alice alice "git-receive-pack '$OUTSIDE/x.git'"
outside_empty "G6"

# G7: option injection, the --upload-pack= family.
refused "G7 git-upload-pack --upload-pack=… → refused" 12 "git service: exactly one repo argument" alice alice "git-upload-pack --upload-pack=touch $WORK/INJ proj.git"
refused "G7 git-upload-pack '--upload-pack=…' (one token) → refused" 12 "option-shaped argument refused" alice alice "git-upload-pack '--upload-pack=touch'"
refused "G7 git-upload-pack --help → refused" 12 "option-shaped argument refused" alice alice 'git-upload-pack --help'
refused "G7 git-receive-pack -c core.hooksPath=… → refused" 12 "git service: exactly one repo argument" alice alice "git-receive-pack -c core.hooksPath=$WORK/evilhooks proj.git"
refused "G7 a trailing extra token → refused" 12 "git service: exactly one repo argument" alice alice "git-upload-pack 'proj.git' --strict"
refused "G7 the space-separated 'git upload-pack' spelling is not a verb" 12 "unknown verb: 'git'" alice alice "git upload-pack 'proj.git'"
refused "G7 git-upload-archive is not allowlisted" 12 "unknown verb: 'git-upload-archive'" alice alice "git-upload-archive 'proj.git'"
helper_refused "G7 helper ALONE refuses '--upload-pack=x'" 16 "option-shaped git argument" alice alice git upload-pack "'--upload-pack=x'"
helper_refused "G7 helper ALONE refuses an unknown service" 16 "unknown transfer operation" alice alice git upload-archive proj.git
[[ -e "$WORK/INJ" ]]; assert_eq "G7 no injected command ran" "$?" "1"

# G8: another client's repo is not addressable.
rc=0; FAKESSH_PRINCIPAL=bob FAKESSH_KEY=bob "${GITC[@]}" clone -q h:proj.git "$WORK/bobclone" 2>/dev/null || rc=$?
assert_eq "G8 bob cannot clone alice's proj (no such repo in bob's namespace)" "$(( rc != 0 ))" "1"
refused "G8 …refused as not channel-created for bob" 16 "repo proj was not created through the channel" bob bob "git-upload-pack 'proj.git'"

# G9: a push over receive.maxInputSize.
head -c 200000 /dev/urandom > "$WORK/src/big.bin"
"${GITC[@]}" -C "$WORK/src" add big.bin; "${GITC[@]}" -C "$WORK/src" commit -q -m big
before=$(git -C "$STORE/alice/repos/proj.git" rev-parse main)
rc=0; MONITOR_REMOTE_TRANSFER_MAX_PUSH_BYTES=20000 "${GITC[@]}" -C "$WORK/src" push -q h:proj.git main 2>"$WORK/g9.err" || rc=$?
assert_eq "G9 a push over the size bound fails" "$(( rc != 0 ))" "1"
assert_eq "G9 the ref did not move" "$(git -C "$STORE/alice/repos/proj.git" rev-parse main)" "$before"
rc=0; "${GITC[@]}" -C "$WORK/src" push -q h:proj.git main 2>/dev/null || rc=$?
assert_eq "G9 POSITIVE: the same push within the default bound succeeds" "$rc" "0"

echo "== J. ng remote transfer grant|list|revoke (the operator's per-key act) =="
ENR="$MON_DIR/remote-enroll.sh"
AK="$MONITOR_REMOTE_PRINCIPALS_DIR/authorized_keys"
saved_grants=$(cat "$GRANTS")
# Production-shaped lines, as cmd_enroll writes them.
ssh-keygen -q -t ed25519 -N '' -f "$WORK/jay.key"; ssh-keygen -q -t ed25519 -N '' -f "$WORK/kim.key"
for who in jay kim; do printf 'publickey %s\n' "$(cut -d' ' -f1,2 "$WORK/$who.key.pub")" > "$WORK/$who.auth"; done
: > "$AK"
for who in jay kim; do
    printf 'command="%s %s",restrict %s %s@nexus-remote\n' "$FC" "$who" "$(cut -d' ' -f1,2 "$WORK/$who.key.pub")" "$who" >> "$AK"
done
chmod 600 "$AK"
: > "$GRANTS"; chmod 600 "$GRANTS"
rc=0; out=$(bash "$ENR" transfer grant --principal jay </dev/null 2>&1) || rc=$?
assert_eq "J1 grant without --fingerprint grants nothing (rc 2)" "$rc" "2"
assert_contains "J1 …and prints the enrolled key to confirm" "$out" "$(fp jay)"
assert_eq "J1 the grants file is still empty" "$(wc -c < "$GRANTS")" "0"
rc=0; bash "$ENR" transfer grant --principal jay --fingerprint "$(fp kim)" </dev/null >/dev/null 2>&1 || rc=$?
assert_eq "J2 another principal's key is refused (rc 2)" "$rc" "2"
rc=0; out=$(bash "$ENR" transfer grant --principal jay --fingerprint "$(fp jay)" </dev/null 2>&1) || rc=$?
assert_eq "J3 no terminal → refused (rc 3): an agent cannot grant" "$rc" "3"
assert_contains "J3 …saying so" "$out" "no terminal"
assert_eq "J3 nothing granted" "$(wc -c < "$GRANTS")" "0"
if command -v script >/dev/null 2>&1; then
    rc=0; printf 'nope\n' | script -qec "bash $ENR transfer grant --principal jay --fingerprint $(fp jay)" /dev/null >/dev/null 2>&1 || rc=$?
    assert_eq "J4 a wrong confirmation at the terminal grants nothing" "$(wc -c < "$GRANTS")" "0"
    printf 'jay\n' | script -qec "bash $ENR transfer grant --principal jay --fingerprint $(fp jay)" /dev/null >/dev/null 2>&1
    assert_contains "J5 the typed confirmation grants exactly that key" "$(cat "$GRANTS")" "jay $(fp jay) "
    assert_eq "J5 the grants file is 0600" "$(stat -c %a "$GRANTS")" "600"
    rc=0; fc jay jay 'file list' >/dev/null 2>&1 || rc=$?
    assert_eq "J5 the granted key can now transfer" "$rc" "0"
    rc=0; fc kim kim 'file list' >/dev/null 2>&1 || rc=$?
    assert_eq "J5 the other enrolled key still cannot (rc 15)" "$rc" "15"
    out=$(bash "$ENR" transfer list 2>&1)
    assert_contains "J6 list shows the grant as enrolled" "$out" $'jay\t'"$(fp jay)"
    bash "$ENR" revoke --principal jay >/dev/null 2>&1
    assert_not_contains "J7 revoking the principal drops its transfer grant" "$(cat "$GRANTS")" "jay "
    rc=0; fc jay jay 'file list' >/dev/null 2>&1 || rc=$?
    assert_eq "J7 …and transfer is refused again (rc 15)" "$rc" "15"
    assert_contains "J8 grant and revoke are in the audit log" "$(cat "$MONITOR_REMOTE_PRINCIPALS_DIR/forced-command.log")" "transfer-grant GRANTED key=$(fp jay)"
else
    th_skip "J4-J8" "script(1) not on PATH; the terminal-confirmation path needs a pty"
fi
printf '%s\n' "$saved_grants" > "$GRANTS"; chmod 600 "$GRANTS"

echo "== K. security-skeptic regressions (your-org/nexus-code#1963 B1-B3, N1, D1, E1) =="
# K1 (B1): a delta-heavy pack under the default unpack limit (100 objects) is
# EXPANDED by unpack-objects into full loose objects. Pinned unpackLimit=1
# keeps it a pack, so what lands is what receive.maxInputSize bounded.
"${GITC[@]}" init -q "$WORK/bomb"
head -c $((512<<10)) /dev/urandom > "$WORK/bomb/base.bin"
for i in $(seq 1 60); do
    cp "$WORK/bomb/base.bin" "$WORK/bomb/v$i.bin"
    printf '%04d' "$i" | dd of="$WORK/bomb/v$i.bin" bs=1 seek=0 conv=notrunc status=none
done
"${GITC[@]}" -C "$WORK/bomb" add -A; "${GITC[@]}" -C "$WORK/bomb" commit -q -m bomb
pack=$(git -C "$WORK/bomb" pack-objects --stdout --revs <<<HEAD 2>/dev/null | wc -c)
# NEGATIVE CONTROL: the same push into a stock bare repo really does explode.
git init -q --bare "$WORK/bomb-ctl.git"
"${GITC[@]}" -C "$WORK/bomb" push -q "$WORK/bomb-ctl.git" HEAD:refs/heads/main 2>/dev/null
ctl=$(du -sb --apparent-size "$WORK/bomb-ctl.git/objects" | cut -f1)
assert_eq "K1 NEGATIVE CONTROL: a stock receive-pack expands the pack more than 10x" "$(( ctl > 10 * pack ))" "1"
fc alice alice 'repo init bomb' >/dev/null 2>&1
rc=0; MONITOR_REMOTE_TRANSFER_QUOTA_BYTES=$((64<<20)) MONITOR_REMOTE_TRANSFER_MAX_PUSH_BYTES=$((8<<20)) \
    "${GITC[@]}" -C "$WORK/bomb" push -q h:bomb.git HEAD:refs/heads/main 2>"$WORK/k1.err" || rc=$?
assert_eq "K1 POSITIVE: the delta-heavy push is accepted" "$rc" "0"
got=$(du -sb --apparent-size "$STORE/alice/repos/bomb.git/objects" | cut -f1)
assert_eq "K1 the channel stores about the pack, not the expansion (<2x pack)" "$(( got < 2 * pack ))" "1"
assert_eq "K1 no loose objects were written" \
    "$(find "$STORE/alice/repos/bomb.git/objects" -type f -path '*/objects/??/*' | wc -l)" "0"

# K2 (B3): a push's ref COMMANDS are counted in the relay, before the flush.
"${GITC[@]}" init -q "$WORK/many"
echo x > "$WORK/many/f"; "${GITC[@]}" -C "$WORK/many" add f; "${GITC[@]}" -C "$WORK/many" commit -q -m c
c=$(git -C "$WORK/many" rev-parse HEAD)
for i in $(seq 1 1000); do printf 'create refs/heads/r/%d %s\n' "$i" "$c"; done | git -C "$WORK/many" update-ref --stdin
fc alice alice 'repo init many' >/dev/null 2>&1
k2_from=$(wc -l < "$NEXUS_REMOTE_LOG")
rc=0; "${GITC[@]}" -C "$WORK/many" push -q h:many.git 'refs/heads/*:refs/heads/*' 2>"$WORK/k2.err" || rc=$?
assert_eq "K2 a push of 1001 ref updates (cap 1000) fails" "$(( rc != 0 ))" "1"
assert_contains "K2 …and the client is told why" "$(cat "$WORK/k2.err")" "more than 1000 ref updates"
assert_eq "K2 not one ref was written" "$(find "$STORE/alice/repos/many.git/refs" -type f | wc -l)" "0"
assert_contains "K2 the refusal is audited" "$(tail -n +"$((k2_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "REFUSED: more than 1000 ref commands; stream cut before the flush, no ref written"
for i in 999 1000; do git -C "$WORK/many" update-ref -d "refs/heads/r/$i"; done
used_before=$(fc alice alice 'file list' 2>/dev/null | sed -n 's/^# used=\([0-9]*\) .*/\1/p')
rc=0; "${GITC[@]}" -C "$WORK/many" push -q h:many.git 'refs/heads/*:refs/heads/*' 2>/dev/null || rc=$?
assert_eq "K2 POSITIVE: 999 ref updates (under the cap) are accepted" "$rc" "0"
assert_eq "K2 …and all 999 landed" "$(find "$STORE/alice/repos/many.git/refs" -type f | wc -l)" "999"
# K3 (B3): repos are charged by ALLOCATION, so many tiny ref files cost what
# they occupy (>=512 B each), not their 41 bytes. Measured as the push's
# DELTA: the store already holds more than 999*512 from earlier cases, so a
# total would pass with size-charging too (a mutation showed exactly that).
used=$(fc alice alice 'file list' 2>/dev/null | sed -n 's/^# used=\([0-9]*\) .*/\1/p')
assert_eq "K3 precondition: usage was read before and after" "$([[ -n "$used_before" && -n "$used" ]] && echo yes)" "yes"
assert_eq "K3 the 999-ref push is charged at least 512 B per ref file" \
    "$(( ${used:-0} - ${used_before:-0} >= 999 * 512 ))" "1"
assert_contains "K3 the push's ref audit line was written" "$(tail -n +"$((k2_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "git receive-pack repo=many rc=0 refs=999 commands=999"

# K4 (B2): the operation timeout kills git's WHOLE process group; nothing
# keeps reading the client stream after the helper gives up.
cat > "$WORK/throttle.py" <<'PY'
import os, time
n = 0
while True:
    b = os.read(0, 4096)
    if not b:
        break
    try:
        os.write(1, b)
    except OSError:
        break
    n += len(b)
    if n > 8192:
        time.sleep(0.125)
PY
cat > "$WORK/slowssh" <<EOF
#!/usr/bin/env bash
python3 -I -S "$WORK/throttle.py" | SSH_USER_AUTH="$WORK/alice.auth" SSH_ORIGINAL_COMMAND="\${@: -1}" \\
    MONITOR_REMOTE_TRANSFER_TIMEOUT=4 bash "$FC" alice
EOF
chmod +x "$WORK/slowssh"
"${GITC[@]}" init -q "$WORK/slow"
head -c $((3<<20)) /dev/urandom > "$WORK/slow/big"
"${GITC[@]}" -C "$WORK/slow" add big; "${GITC[@]}" -C "$WORK/slow" commit -q -m c
fc alice alice 'repo init slow' >/dev/null 2>&1
k4_from=$(wc -l < "$NEXUS_REMOTE_LOG")
rc=0; GIT_SSH_COMMAND="$WORK/slowssh" timeout -k 5 120 "${GITC[@]}" -C "$WORK/slow" push -q h:slow.git HEAD:refs/heads/main 2>/dev/null || rc=$?
assert_eq "K4 the throttled push fails (not the wrapper's 124)" "$(( rc != 0 && rc != 124 && rc != 137 ))" "1"
assert_contains "K4 …by the operation timeout, with the group killed" "$(tail -n +"$((k4_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "repo=slow TIMEOUT after 4s (process group killed)"
alive=0
for d in /proc/[0-9]*; do
    c=$(readlink "$d/cwd" 2>/dev/null) || continue
    [[ "$c" == "$STORE"/* ]] && alive=$((alive + 1))
done
assert_eq "K4 no process is left inside the store after the timeout" "$alive" "0"
left=$(find "$STORE/alice/repos/slow.git/objects" -maxdepth 1 -name 'tmp_objdir-incoming-*' | wc -l)
assert_eq "K4 precondition: the killed push left a quarantine dir to sweep" "$(( left > 0 ))" "1"
rc=0; "${GITC[@]}" clone -q h:slow.git "$WORK/slowclone" 2>/dev/null || rc=$?
assert_eq "K4 the next git op on that repo succeeds" "$rc" "0"
assert_eq "K4 …and the leftover quarantine is gone" \
    "$(find "$STORE/alice/repos/slow.git/objects" -maxdepth 1 -name 'tmp_objdir-incoming-*' | wc -l)" "0"
assert_contains "K4 the sweep is audited" "$(tail -n +"$((k4_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "repo=slow swept"

# K4b (B2), unit level: the group kill reaches git's DESCENDANTS. End to end
# (K4) the relay already ends index-pack when the helper exits, so a kill of
# the leader alone also passes K4; this case is what tells them apart.
k4b=$(cd "$WORK" && timeout 60 python3 -I -S - "$HELPER" <<'PY'
import importlib.util, os, subprocess, sys, time
spec = importlib.util.spec_from_file_location('rt', sys.argv[1])
rt = importlib.util.module_from_spec(spec); spec.loader.exec_module(rt)
# a git whose shell alias leaves a long-lived child in git's group
p = rt.spawn_git(['-c', 'alias.slp=!sleep 300; :', 'slp'], stdin=subprocess.DEVNULL)
time.sleep(1.5)
pg = p.pid
rt.kill_group(p)
time.sleep(0.5)
try:
    os.killpg(pg, 0)
    print('group-alive')
    os.killpg(pg, 9)            # clean up after a broken kill_group
except ProcessLookupError:
    print('group-gone')
PY
)
assert_eq "K4b kill_group leaves no member of git's process group alive" "$k4b" "group-gone"

# K5 (N1): control bytes in client tokens never reach the log raw.
k5_from=$(wc -l < "$NEXUS_REMOTE_LOG")
fc alice alice "git-upload-pack x"$'\r'"2026-01-01T00:00:00Z"$'\v'"principal=bob" >/dev/null 2>&1
fc alice alice "file "$'\r'"FORGED" >/dev/null 2>&1
k5=$(tail -n +"$((k5_from + 1))" "$NEXUS_REMOTE_LOG")
assert_eq "K5 no raw control byte reaches the log" "$(LC_ALL=C grep -c $'[\r\v\f\x1b]' <<<"$k5")" "0"
assert_contains "K5 the token is still recorded, escaped" "$k5" "?FORGED"

# K6 (D1): receive-pack parses an UNADVERTISED push-cert block, and every
# command line in its body becomes a ref update the relay did not count. The
# relay admits only shallow lines and ref commands before the flush.
cat > "$WORK/pushcert.py" <<'PY'
import subprocess, sys
src, sha, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
def pkt(b):
    return ('%04x' % (len(b) + 4)).encode() + b
out = [pkt(b'push-cert\0report-status\n'),
       pkt(b'certificate version 0.1\npusher p <p@x> 0 +0000\npushee x\nnonce n\n\n')]
cmds = ['%s %s refs/heads/c%05d\n' % ('0' * 40, sha, i) for i in range(n)]
for i in range(0, n, 600):
    out.append(pkt(''.join(cmds[i:i + 600]).encode()))
out += [pkt(b'push-cert-end\n'), b'0000']
pack = subprocess.run(['git', '-C', src, 'pack-objects', '--revs', '--stdout', '-q'],
                      input=(sha + '\n').encode(), stdout=subprocess.PIPE, check=True).stdout
sys.stdout.buffer.write(b''.join(out) + pack)
PY
# K4 reuses $c for a cwd path, so take the commit afresh.
k6c=$(git -C "$WORK/many" rev-parse HEAD)
python3 -I -S "$WORK/pushcert.py" "$WORK/many" "$k6c" 1200 > "$WORK/k6.stream"
# NEGATIVE CONTROL: a stock receive-pack really lands the cert body's 1200 refs.
git init -q --bare "$WORK/k6-ctl.git"
git receive-pack "$WORK/k6-ctl.git" < "$WORK/k6.stream" >/dev/null 2>&1
assert_eq "K6 NEGATIVE CONTROL: a stock receive-pack writes every ref in a push-cert body" \
    "$(git -C "$WORK/k6-ctl.git" for-each-ref | wc -l)" "1200"
fc alice alice 'repo init cert' >/dev/null 2>&1
k6_from=$(wc -l < "$NEXUS_REMOTE_LOG")
refused "K6 a push-cert block carrying 1200 ref commands → refused" 16 "not a ref command" \
    alice alice "git-receive-pack 'cert.git'" "$WORK/k6.stream"
assert_eq "K6 not one ref was written" "$(find "$STORE/alice/repos/cert.git/refs" -type f | wc -l)" "0"
assert_contains "K6 the refusal is audited" "$(tail -n +"$((k6_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "repo=cert REFUSED: a pkt-line before the flush is not a ref command"

# K7 (N1, the helper's own log): control bytes in any value the HELPER
# audits are escaped there too, independently of the bash layer (K5).
k7=$(cd "$WORK" && timeout 60 python3 -I -S - "$HELPER" "$WORK/k7.log" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('rt', sys.argv[1])
rt = importlib.util.module_from_spec(spec); spec.loader.exec_module(rt)
rt.Audit(sys.argv[2], 'alice')('x\r2026-01-01T00:00:00Z\x1b[2J\x7fy\nforged')
print(open(sys.argv[2], 'rb').read().decode('ascii', 'replace'), end='')
PY
)
assert_eq "K7 the helper's audit writes exactly one line" "$(wc -l < "$WORK/k7.log")" "1"
assert_eq "K7 no raw control byte reaches the helper's log line" \
    "$(LC_ALL=C tr -d '\n' < "$WORK/k7.log" | LC_ALL=C grep -c $'[\r\x1b\x7f]')" "0"
assert_contains "K7 …and the value is recorded, escaped" "$k7" "transfer x?2026-01-01T00:00:00Z?[2J?y?forged"

# K8 (B3): when the accounting AFTER a landed push refuses (entry ceiling),
# the push's ref audit line is already written. In process, with the ceiling
# lowered, on a fresh store.
mkdir -m 700 "$WORK/k8store"
k8=$(cd "$WORK" && SSH_USER_AUTH="$WORK/alice.auth" timeout 120 python3 -I -S - "$HELPER" \
        "$WORK/k8store" "$GRANTS" "$WORK/k8.log" "$WORK/many" "$k6c" <<'PY' 2>"$WORK/k8.err"
import importlib.util, os, subprocess, sys
helper, store, grants, log, src, sha = sys.argv[1:7]
spec = importlib.util.spec_from_file_location('rt', helper)
rt = importlib.util.module_from_spec(spec); spec.loader.exec_module(rt)
base = ['--principal', 'alice', '--store', store, '--grants', grants, '--log', log, '--']
devnull = os.open(os.devnull, os.O_RDWR)
saved = os.dup(1)
os.dup2(devnull, 0); os.dup2(devnull, 1)
# its own process: an in-process call would keep the client lock until exit
subprocess.run([sys.executable, '-I', '-S', helper] + base + ['repo', 'init', 'k8'], check=True)
entries = sum(len(d) + len(f) for _, d, f in os.walk(store))
rt.MAX_WALK_ENTRIES = entries + 10            # passes before, fails after 30 refs
def pkt(b):
    return ('%04x' % (len(b) + 4)).encode() + b
cmds = [pkt(('%s %s refs/heads/k%02d%s\n' % ('0' * 40, sha, i, '\0report-status' if i == 0 else '')).encode())
        for i in range(30)]
pack = subprocess.run(['git', '-C', src, 'pack-objects', '--revs', '--stdout', '-q'],
                      input=(sha + '\n').encode(), stdout=subprocess.PIPE, check=True).stdout
with open(store + '/../k8.stream', 'wb') as f:
    f.write(b''.join(cmds) + b'0000' + pack)
fd = os.open(store + '/../k8.stream', os.O_RDONLY); os.dup2(fd, 0)
rt.main(base + ['git', 'receive-pack', 'k8'])
os.dup2(saved, 1)
print('refs=%d' % len(os.listdir(store + '/alice/repos/k8.git/refs/heads')))
PY
)
assert_eq "K8 precondition: the push landed its 30 refs" "$k8" "refs=30"
[[ "$k8" == refs=30 ]] || sed -n '1,20s/^/        k8: /p' "$WORK/k8.err" >&2
assert_contains "K8 precondition: the post-push accounting refused" "$(cat "$WORK/k8.log")" \
    "repo=k8 accounting refused after the push: entry ceiling"
assert_contains "K8 the landed push's ref audit line was still written" "$(cat "$WORK/k8.log")" \
    "git receive-pack repo=k8 rc=0 refs=30 commands=30"

# K9 (E1): shallow lines are bounded too; receive-pack keeps each in memory.
cat > "$WORK/shallow.py" <<'PY'
import hashlib, subprocess, sys
src, sha, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
def pkt(b):
    return ('%04x' % (len(b) + 4)).encode() + b
out = [pkt(b'shallow ' + hashlib.sha1(b'%d' % i).hexdigest().encode() + b'\n') for i in range(n)]
out += [pkt(('%s %s refs/heads/s\0report-status\n' % ('0' * 40, sha)).encode()), b'0000']
pack = subprocess.run(['git', '-C', src, 'pack-objects', '--revs', '--stdout', '-q'],
                      input=(sha + '\n').encode(), stdout=subprocess.PIPE, check=True).stdout
sys.stdout.buffer.write(b''.join(out) + pack)
PY
python3 -I -S "$WORK/shallow.py" "$WORK/many" "$k6c" 1001 > "$WORK/k9.stream"
python3 -I -S "$WORK/shallow.py" "$WORK/many" "$k6c" 1000 > "$WORK/k9ok.stream"
fc alice alice 'repo init shal' >/dev/null 2>&1
k9_from=$(wc -l < "$NEXUS_REMOTE_LOG")
refused "K9 a push with 1001 shallow lines (cap 1000) → refused" 16 "more than 1000 shallow lines" \
    alice alice "git-receive-pack 'shal.git'" "$WORK/k9.stream"
assert_eq "K9 not one ref was written" "$(find "$STORE/alice/repos/shal.git/refs" -type f | wc -l)" "0"
assert_contains "K9 the refusal is audited" "$(tail -n +"$((k9_from + 1))" "$NEXUS_REMOTE_LOG")" \
    "repo=shal REFUSED: more than 1000 shallow lines"
k9ok_from=$(wc -l < "$NEXUS_REMOTE_LOG")
fc alice alice "git-receive-pack 'shal.git'" "$WORK/k9ok.stream" >/dev/null 2>&1
k9ok=$(tail -n +"$((k9ok_from + 1))" "$NEXUS_REMOTE_LOG")
assert_contains "K9 POSITIVE precondition: the 1000-line push reached receive-pack" "$k9ok" "git receive-pack repo=shal rc="
assert_eq "K9 POSITIVE: 1000 shallow lines are not refused by the relay" \
    "$(grep -c 'shallow lines' <<<"$k9ok")" "0"

echo "== H. audit =="
LOG=$(cat "$NEXUS_REMOTE_LOG")
assert_contains "H accepted upload logged with its digest" "$LOG" "file put slug=a.txt bytes=6 sha256=$(sha256sum < "$WORK/hello.txt" | cut -d' ' -f1) stored"
assert_contains "H a push logs its ref updates" "$LOG" "git receive-pack repo=proj rc=0 refs=1 commands=1 refs/heads/main:"
assert_contains "H a grant refusal is logged" "$LOG" "REFUSED(15): file/repo transfer is not enabled for this key"
assert_contains "H a confinement refusal is logged" "$LOG" "REFUSED(16): repo planted was not created through the channel"
assert_contains "H a quota refusal is logged" "$LOG" "REFUSED(17): upload exceeds the per-file limit"
assert_not_contains "H upload CONTENT is never logged" "$LOG" "first-half"
ledger=$(cat "$STORE/alice/.meta/uploads.tsv")
assert_contains "H the per-client ledger records the upload" "$ledger" $'\tput\ta.txt\t6\t'

echo "== I. uploads are data =="
n=$(find "$NEXUS_STATE_DIR/requests" -name '*.md' 2>/dev/null | wc -l)
assert_eq "I no upload or push filed a request (nothing is auto-acted on)" "$n" "0"
assert_eq "I the client dir is owner-only" "$(stat -c %a "$STORE/alice")" "700"
assert_eq "I files/ is owner-only" "$(stat -c %a "$STORE/alice/files")" "700"

th_summary_and_exit
