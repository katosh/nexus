#!/usr/bin/env bash
# test-remote-transfer-sshd.sh — the real-sshd tier for the remote channel's
# file + repo transfer (your-org/nexus-code#1963).
#
# test-remote-transfer.sh drives the forced command through a stand-in for
# sshd. Two things only a REAL sshd can show:
#   * the per-key grant reads sshd's ExposeAuthInfo record ($SSH_USER_AUTH).
#     Its format is sshd's, not ours; a stand-in that writes the format we
#     EXPECT would agree with the parser by construction. Here OpenSSH writes
#     it, so a granted key working and an ungranted key refused is evidence
#     the parser reads what this sshd actually emits.
#   * git's own ssh transport (the command string it sends, the quoting, the
#     ssh:// path form) arriving through sshd's SSH_ORIGINAL_COMMAND.
#
# Cases: granted key → file put, repo init, git push, git clone (byte-exact);
# an enrolled but UNGRANTED key → every transfer verb refused with 15 while
# the request channel still works for it; a push to a repo not created via
# the channel fails over real ssh.
#
# GATING: SLOW (SLOW_TESTS=1), and skips (77) when ssh/sshd/git/ssh-keygen
# are absent or the throwaway sshd cannot start, exactly like
# test-channel-integration.sh, whose sshd_config this mirrors plus
# ExposeAuthInfo=yes (the one option remote-sshd-supervised.sh adds for this).
#
# Run: SLOW_TESTS=1 bash monitor/watcher/test-remote-transfer-sshd.sh

set -uo pipefail

_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=_test_helpers.sh
. "$_dir/_test_helpers.sh"
REPO_ROOT=$(cd "$_dir/../.." && pwd)
WRAPPER="$REPO_ROOT/monitor/remote-forced-command.sh"

# --population (your-org/nexus-code#803), declared before the SLOW gate so the
# index can ask even when the suite would skip.
. "$REPO_ROOT/monitor/_guard_population.sh"
gp_population() {
    printf '%s\n' "$WRAPPER" "$REPO_ROOT/monitor/remote-transfer.py" \
        "$REPO_ROOT/monitor/_remote_lib.sh" "$REPO_ROOT/monitor/remote-sshd-supervised.sh" \
        "$_dir/_test_helpers.sh"
}
gp_handle "$@"

if [[ -z "${SLOW_TESTS:-}" ]]; then
    echo "skipped: test-remote-transfer-sshd (SLOW_TESTS unset; set SLOW_TESTS=1 to run the real-sshd round trip)"
    exit 77
fi
skip() { echo "skipped: test-remote-transfer-sshd — $*"; exit 77; }

for b in ssh ssh-keygen git python3; do
    command -v "$b" >/dev/null 2>&1 || skip "$b not found on PATH"
done
SSHD_BIN=""
for c in "$(command -v sshd 2>/dev/null)" /usr/sbin/sshd /sbin/sshd /usr/local/sbin/sshd; do
    [[ -n "$c" && -x "$c" ]] && { SSHD_BIN="$c"; break; }
done
[[ -n "$SSHD_BIN" ]] || skip "sshd binary not found"

FX=$(mktemp -d "${TMPDIR:-/tmp}/nexus-xfer-sshd.XXXXXX") || skip "mktemp -d failed"
SSHD_PID=""
cleanup() {
    [[ -n "$SSHD_PID" ]] && th_kill_fixture_pid "$SSHD_PID" "$FX" TERM
    rm -rf "$FX"
}
trap cleanup EXIT
trap 'cleanup; trap - INT TERM EXIT; exit 130' INT TERM
# Run from the scratch dir: see test-remote-transfer.sh for the detached-cwd
# failure this avoids.
cd "$FX" || skip "cannot cd to the scratch dir"

PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()' 2>/dev/null) \
    || skip "could not find a free loopback port"
STATE="$FX/state"; PRIN="$FX/principals"
mkdir -p "$STATE"; mkdir -m 700 "$PRIN"
printf 'nexus-remote-ssh\tremote\n' > "$FX/services.registry"
cat > "$FX/nexus.yml" <<'YML'
monitor:
  remote:
    bind_address: 127.0.0.1
    from_cidr: ""
YML

ssh-keygen -q -t ed25519 -N '' -f "$FX/hostkey" </dev/null || skip "ssh-keygen (host) failed"
for who in granted ungranted; do
    ssh-keygen -q -t ed25519 -N '' -C "$who" -f "$FX/$who" </dev/null || skip "ssh-keygen failed"
done
chmod 600 "$FX/hostkey"

# The production authorized_keys shape (command="<wrapper> <principal>",restrict),
# with the fixture env baked in as test-channel-integration.sh does: sshd
# strips the client env and OpenSSH 7.6 has no per-key SetEnv.
ENVP="env NEXUS_CONFIG=$FX/nexus.yml NEXUS_STATE_DIR=$STATE NEXUS_SERVICES_REGISTRY=$FX/services.registry MONITOR_REMOTE_PRINCIPALS_DIR=$PRIN NEXUS_REMOTE_LOG=$PRIN/forced-command.log"
: > "$FX/authkeys"
for who in granted ungranted; do
    printf 'command="%s %s %s",restrict %s %s@nexus-remote\n' \
        "$ENVP" "$WRAPPER" "$who" "$(cut -d' ' -f1,2 "$FX/$who.pub")" "$who" >> "$FX/authkeys"
done
chmod 600 "$FX/authkeys"
printf 'granted %s 2026-10-26T00:00:00Z\n' "$(ssh-keygen -lf "$FX/granted.pub" | awk '{print $2}')" > "$PRIN/transfer-grants"
chmod 600 "$PRIN/transfer-grants"

cat > "$FX/sshd_config" <<EOF
Port $PORT
ListenAddress 127.0.0.1
HostKey $FX/hostkey
PidFile $FX/sshd.pid
AuthorizedKeysFile $FX/authkeys
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
HostbasedAuthentication no
PermitRootLogin no
AllowUsers $USER
AllowTcpForwarding no
AllowAgentForwarding no
X11Forwarding no
PermitTunnel no
PermitTTY no
PermitUserRC no
PermitUserEnvironment no
ExposeAuthInfo yes
UsePAM no
PrintMotd no
StrictModes no
LoginGraceTime 15
MaxSessions 4
LogLevel VERBOSE
EOF
if ! cfg_err=$("$SSHD_BIN" -t -f "$FX/sshd_config" 2>&1); then
    printf '  FAIL: generated sshd_config rejected by sshd -t:\n%s\n' "$cfg_err" >&2
    FAIL=$(( FAIL + 1 )); th_summary_and_exit
fi
LC_ALL=C LANG=C "$SSHD_BIN" -D -e -f "$FX/sshd_config" > "$FX/sshd.log" 2>&1 &
SSHD_PID=$!
up=0
for _ in $(seq 1 50); do
    grep -q 'Server listening' "$FX/sshd.log" 2>/dev/null && { up=1; break; }
    kill -0 "$SSHD_PID" 2>/dev/null || break
    sleep 0.1
done
(( up )) || { sed 's/^/    /' "$FX/sshd.log" >&2; SSHD_PID=""; skip "throwaway sshd did not come up"; }
echo "sshd up on 127.0.0.1:$PORT (pid $SSHD_PID)"

SSHOPTS="-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes"
rssh() { local who="$1"; shift; ssh -p "$PORT" -i "$FX/$who" $SSHOPTS 127.0.0.1 "$@"; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
GITC=(git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main)
URL="ssh://$USER@127.0.0.1:$PORT"

echo "== R1. granted key: file put over real ssh, digest echoed =="
head -c 70000 /dev/urandom > "$FX/payload.bin"
want=$(sha256sum < "$FX/payload.bin" | cut -d' ' -f1)
out=$(rssh granted file put payload.bin < "$FX/payload.bin" 2>"$FX/r1.err"); rc=$?
assert_eq "R1 file put rc 0 (the sshd ExposeAuthInfo record parsed and matched)" "$rc" "0"
assert_contains "R1 the server echoes the digest of what it stored" "$out" "sha256=$want bytes=70000"
assert_eq "R1 stored bytes are byte-exact" "$(sha256sum < "$STATE/remote/granted/files/payload.bin" | cut -d' ' -f1)" "$want"

echo "== R2. granted key: repo init, git push, git clone over real ssh =="
rc=0; rssh granted repo init proj </dev/null >/dev/null 2>"$FX/r2.err" || rc=$?
assert_eq "R2 repo init rc 0" "$rc" "0"
"${GITC[@]}" init -q "$FX/src"; printf 'content\n' > "$FX/src/f.txt"
"${GITC[@]}" -C "$FX/src" add f.txt; "${GITC[@]}" -C "$FX/src" commit -q -m one
export GIT_SSH_COMMAND="ssh -i $FX/granted $SSHOPTS"
rc=0; "${GITC[@]}" -C "$FX/src" push -q "$URL/proj.git" main 2>"$FX/r2p.err" || rc=$?
assert_eq "R2 git push over real ssh rc 0" "$rc" "0"
[[ $rc == 0 ]] || sed 's/^/     /' "$FX/r2p.err" >&2
rc=0; "${GITC[@]}" clone -q "$URL/proj.git" "$FX/clone" 2>"$FX/r2c.err" || rc=$?
assert_eq "R2 git clone over real ssh rc 0" "$rc" "0"
assert_eq "R2 the clone is byte-exact" "$(cat "$FX/clone/f.txt" 2>/dev/null)" "content"

echo "== R3. a repo NOT created via the channel, over real ssh =="
git init -q --bare "$STATE/remote/granted/repos/planted.git"
rc=0; "${GITC[@]}" -C "$FX/src" push -q "$URL/planted.git" main 2>"$FX/r3.err" || rc=$?
assert_eq "R3 push to a planted repo fails" "$(( rc != 0 ))" "1"
assert_contains "R3 …refused by the channel, not by chance" "$(cat "$FX/r3.err")" "was not created through the channel"
assert_eq "R3 the planted repo received nothing" "$(git -C "$STATE/remote/granted/repos/planted.git" for-each-ref | wc -l)" "0"

echo "== R4. an enrolled but UNGRANTED key =="
rc=0; rssh ungranted file put x.bin < "$FX/payload.bin" >/dev/null 2>"$FX/r4.err" || rc=$?
assert_eq "R4 file put refused rc 15" "$rc" "15"
assert_contains "R4 …naming the per-key toggle" "$(cat "$FX/r4.err")" "not enabled for this key"
rc=0; rssh ungranted repo init x </dev/null >/dev/null 2>&1 || rc=$?
assert_eq "R4 repo init refused rc 15" "$rc" "15"
export GIT_SSH_COMMAND="ssh -i $FX/ungranted $SSHOPTS"
rc=0; "${GITC[@]}" clone -q "$URL/proj.git" "$FX/clone2" 2>/dev/null || rc=$?
assert_eq "R4 git clone with the ungranted key fails" "$(( rc != 0 ))" "1"
[[ -e "$STATE/remote/ungranted" ]]; assert_eq "R4 no store directory was created for it" "$?" "1"
id=$(rssh ungranted request file --slug still-works --message hi </dev/null 2>/dev/null)
assert_contains "R4 the request channel still works for the ungranted key" "$id" "still-works"

echo "== R5. audit =="
LOG=$(cat "$PRIN/forced-command.log")
assert_contains "R5 the stored upload is logged with its digest" "$LOG" "file put slug=payload.bin bytes=70000 sha256=$want stored"
assert_contains "R5 the push is logged with its ref update" "$LOG" "git receive-pack repo=proj rc=0 refs=1 commands=1 refs/heads/main:"
assert_contains "R5 the ungranted attempt is logged" "$LOG" "principal=ungranted transfer REFUSED(15)"

th_summary_and_exit
