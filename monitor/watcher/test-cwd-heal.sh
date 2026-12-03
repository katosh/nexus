#!/usr/bin/env bash
# test-cwd-heal.sh — a cwd left on a DETACHED mount (your-org/nexus-code#1904).
#
# After a sandbox mount repair, every process whose cwd was in the tree keeps
# it on the old, detached mount: getcwd() fails forever (git rc 128). A real
# detached mount needs a mount namespace, which a suite here must not create.
# The fixture is the nearest REAL kernel state with the same property: a
# process whose cwd directory was REMOVED and re-created at the same path. Its
# dentry is live, its path no longer reaches it, getcwd() fails with ENOENT,
# and `cd -- "$PWD"` lands on the directory now at that path. Measured: git
# fails identically in both ("Unable to read current working directory").
#
# Properties:
#   P1 nexus_cwd_reachable: 0 healthy, 1 unreachable (with a reason), 2 cannot tell
#   P2 nexus_cwd_heal re-resolves $PWD; a no-op when healthy; rc 1 when $PWD is gone
#   P3 EVERY entry point in the list carries the inline heal line, and that
#      exact line heals (extracted and RUN, not merely grepped)
#   P4 svc.sh status: a supervisor on an unreachable cwd is DEGRADED, not UP
#   P5 the watcher's service-health tick reads it as DOWN (grace, then restart)
#
# Run: bash monitor/watcher/test-cwd-heal.sh

set -uo pipefail
_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# ---- POPULATION DECLARATION (your-org/nexus-code#1078) ----
. "$_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' \
        "$_dir/../_cwd_heal.sh" \
        "$_dir/../svc.sh" \
        "$_dir/_service_health.sh" \
        "$_dir/../ng" \
        "$_dir/../longjob-watch.sh" \
        "$_dir/../longjob-plugin/dispatch.sh" \
        "$_dir/../shellenv/bash_env.sh" \
        "$_dir/../remote-sshd-supervised.sh" \
        "$_dir/../labsh-supervised.sh" \
        "$_dir/../tmpfs-guard.sh"
}
gp_handle "$@"
_mon=$(cd "$_dir/.." && pwd)
. "$_dir/_test_helpers.sh"
. "$_mon/_cwd_heal.sh"

W=$(mktemp -d "${TMPDIR:-/tmp}/cwdheal.XXXXXX")
PIDS=()
cleanup() {
    local p c; for p in "${PIDS[@]:-}"; do
        [[ -n "$p" ]] || continue
        for c in $(cat "/proc/$p/task/$p/children" 2>/dev/null); do kill -KILL "$c" 2>/dev/null; done
        th_kill_own_child "$p" KILL
    done
    rm -rf "$W"
}
trap cleanup EXIT

# Start a child whose cwd is <dir>, then remove and re-create <dir>: the
# child's cwd is now unreachable by path. Sets SPAWNED to the child's pid.
# NOT called inside $(...): the background child would inherit the
# substitution's pipe and hold it open for its whole life, and would not be a
# child of this shell (so th_kill_own_child could not reap it).
STUB="$W/bin/stub-supervised.sh"
mkdir -p "$W/bin"
printf '#!/usr/bin/env bash\nsleep 600 & wait\n' > "$STUB"; chmod +x "$STUB"
SPAWNED=""
spawn_in() {   # <dir> -> SPAWNED=<pid>, a child of THIS shell
    ( cd "$1" && exec bash "$STUB" ) </dev/null >/dev/null 2>&1 &
    SPAWNED=$!; PIDS+=("$SPAWNED")
}
orphan_cwd() {   # <dir>
    rmdir "$1" && mkdir "$1"
}

echo "== P1 nexus_cwd_reachable"
mkdir -p "$W/a"
spawn_in "$W/a"; pa=$SPAWNED
for _ in $(seq 1 50); do [[ "$(readlink "/proc/$pa/cwd" 2>/dev/null)" == "$W/a" ]] && break; sleep 0.1; done
why=$(nexus_cwd_reachable "$pa"); rc=$?
assert_rc "P1a healthy cwd -> 0" "$rc" 0
assert_eq "P1a …and silent" "$why" ""
orphan_cwd "$W/a"
why=$(nexus_cwd_reachable "$pa"); rc=$?
assert_rc "P1b cwd removed + re-created at the same path -> 1" "$rc" 1
assert_contains "P1b …with a reason naming the path" "$why" "$W/a"
assert_rc "P1c a non-numeric pid -> 2 (cannot tell)" "$(nexus_cwd_reachable abc >/dev/null; echo $?)" 2
true & gone=$!; wait "$gone" 2>/dev/null
assert_rc "P1d a pid that is gone -> 2 (cannot tell, NEITHER verdict)" "$(nexus_cwd_reachable "$gone" >/dev/null; echo $?)" 2
# The fixture reproduces the defect it stands in for: git cannot run there.
grc=$( cd "/proc/$pa/cwd" && git hash-object "$STUB" >/dev/null 2>&1; echo $? )
assert_rc "P1e fixture precondition: git FAILS in that cwd (the #1904 symptom)" "$grc" 128

# P1g/P1h: the cwd is reachable by path with the right inode, but sits on a
# DIFFERENT MOUNT than its path now reaches: the read-only fall-through of a
# process that resolved its cwd during a blip (EROFS on every relative write;
# measured on two services 2026-10-21). A suite cannot create mounts, so the
# mount ids come from the NEXUS_CWD_MNT_FN seam; the real reader is pinned on
# a healthy cwd (P1i), where both ids must agree.
mkdir -p "$W/m"
spawn_in "$W/m"; pm=$SPAWNED
for _ in $(seq 1 50); do [[ "$(readlink "/proc/$pm/cwd" 2>/dev/null)" == "$W/m" ]] && break; sleep 0.1; done
fake_mnt_split() { case "$1" in /proc/*) printf 19328 ;; *) printf 664 ;; esac; }
fake_mnt_same()  { printf 664; }
ro_yes() { return 0; }
ro_no()  { return 1; }
why=$(NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no nexus_cwd_reachable "$pm"); rc=$?
assert_rc "P1g cwd on another mount than its path reaches -> 1" "$rc" 1
assert_contains "P1g …the reason names both mounts" "$why" "sits on mount 19328"
assert_eq "P1g …class: detached (writes work)" "${why%%:*}" "cwd detached"
why=$(NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_yes nexus_cwd_reachable "$pm"); rc=$?
assert_rc "P1j …on a READ-ONLY mount -> 1" "$rc" 1
assert_eq "P1j …class: read-only (relative writes fail)" "${why%%:*}" "cwd read-only"
why=$(NEXUS_CWD_MNT_FN=fake_mnt_same nexus_cwd_reachable "$pm"); rc=$?
assert_rc "P1h the same mount -> 0" "$rc" 0
a=$(_nexus_mnt_id "/proc/$pm/cwd"); b=$(_nexus_mnt_id "$W/m")
assert_eq "P1i the real mount-id reader: a healthy cwd and its path agree" "${a:-none}" "${b:-other}"
[[ "$a" =~ ^[0-9]+$ ]] && aok=yes || aok=no
assert_eq "P1i …and it read a number" "$aok" yes

kids_of() { local f; for f in /proc/"$1"/task/*/children; do [[ -r "$f" ]] && echo $(< "$f"); done 2>/dev/null; }   # no bare `cat <glob>`
# P1k (F2, skeptic on #1911): the supervisor's own cwd is fine, a CHILD's is
# not. nexus_cwd_reachable(supervisor) says 0; the tree check must say 1 and
# name the descendant. The child is started by a stub whose cwd stays healthy.
mkdir -p "$W/tp" "$W/tc"
printf '#!/usr/bin/env bash\n( cd "$1" && exec sleep 600 ) &\nsleep 600 & wait\n' > "$W/bin/tree-stub.sh"
( cd "$W/tp" && exec bash "$W/bin/tree-stub.sh" "$W/tc" ) </dev/null >/dev/null 2>&1 &
pt=$!; PIDS+=("$pt")
for _ in $(seq 1 50); do [[ -n "$(kids_of "$pt")" ]] && break; sleep 0.1; done
for _ in $(seq 1 50); do
    kids=$(kids_of "$pt")
    for k in $kids; do [[ "$(readlink /proc/$k/cwd 2>/dev/null)" == "$W/tc" ]] && break 2; done
    sleep 0.1
done
orphan_cwd "$W/tc"
nexus_cwd_reachable "$pt" >/dev/null; rc=$?
assert_rc "P1k precondition: the supervisor itself is reachable" "$rc" 0
why=$(nexus_cwd_tree_reachable "$pt"); rc=$?
assert_rc "P1k the tree check finds the broken descendant -> 1" "$rc" 1
assert_contains "P1k …names it as a descendant" "$why" "[descendant pid"
assert_eq "P1k …class: deleted" "${why%%:*}" "cwd deleted"
# P1m (#1952 F2): a MALFORMED owner record must not make the walk vacuous. The
# extra root is absent, the broken descendant is still found.
mkdir -p "$W/tp/.jupyter"; printf 'server_pid=12x\nport=1\n' > "$W/tp/.jupyter/labsh-server.owner"
why=$(nexus_cwd_tree_reachable "$pt"); rc=$?
assert_rc "P1m a malformed labsh owner record: the broken descendant is still found -> 1" "$rc" 1
assert_contains "P1m …and still named as a descendant" "$why" "[descendant pid"
for k in $(kids_of "$pt"); do kill -KILL "$k" 2>/dev/null; done

# P1l (#1952 F2): a labsh REPLACE hand-off (#1693). The successor supervisor
# adopted a server that lives in ANOTHER session (the dead predecessor's) and
# is not its descendant, so neither the tree nor the session walk reaches it.
# The supervisor's project dir names it in .jupyter/labsh-server.owner, which
# makes it one more walk root. The server is setsid'd into its own session on
# a cwd that is then removed: the stand-in for a detached cwd.
mkdir -p "$W/hs" "$W/hc"
spawn_in "$W/hs"; hsup=$SPAWNED
( cd "$W/hc" && exec setsid sleep 600 ) </dev/null >/dev/null 2>&1 &
hsrv=$!; PIDS+=("$hsrv")
for _ in $(seq 1 50); do
    [[ "$(readlink "/proc/$hsup/cwd" 2>/dev/null)" == "$W/hs" && "$(readlink "/proc/$hsrv/cwd" 2>/dev/null)" == "$W/hc" \
       && "$(ps -o sid= -p "$hsrv" 2>/dev/null | tr -d ' ')" == "$hsrv" ]] && break
    sleep 0.1
done
orphan_cwd "$W/hc"
_hsid=$(ps -o sid= -p "$hsrv" 2>/dev/null | tr -d ' ')
_nexus_is_descendant "$hsrv" "$hsup" && _hdesc=yes || _hdesc=no
assert_eq "P1l precondition: the server leads its OWN session and is no descendant of the supervisor" "$_hsid/$_hdesc" "$hsrv/no"
why=$(nexus_cwd_tree_reachable "$hsup"); rc=$?
assert_rc "P1l control: with NO owner record the server is invisible to the walk -> 0" "$rc" 0
mkdir -p "$W/hs/.jupyter"
printf 'server_pid=%s\nport=8888\nfp=x\nsupervisor=%s\nrecorded=now\n' "$hsrv" "$hsup" > "$W/hs/.jupyter/labsh-server.owner"
why=$(nexus_cwd_tree_reachable "$hsup"); rc=$?
assert_rc "P1l the owner record makes the adopted server a walk root -> 1" "$rc" 1
assert_eq "P1l …class: deleted" "${why%%:*}" "cwd deleted"
assert_contains "P1l …named as the adopted labsh server" "$why" "[adopted labsh server pid $hsrv"
# Identity: a record OLDER than the process it names describes an earlier
# process with a recycled pid, and must not be walked.
touch -d '@1000000000' "$W/hs/.jupyter/labsh-server.owner"
assert_rc "P1l a record older than the named process (a recycled pid) names nobody" \
    "$(_nexus_labsh_owner_pid "$W/hs" >/dev/null; echo $?)" 1
touch "$W/hs/.jupyter/labsh-server.owner"
assert_eq "P1l …a fresh record names the server" "$(_nexus_labsh_owner_pid "$W/hs")" "$hsrv"
printf 'server_pid=%s\n' "$gone" > "$W/hs/.jupyter/labsh-server.owner"
assert_rc "P1l a record naming a DEAD pid names nobody" "$(_nexus_labsh_owner_pid "$W/hs" >/dev/null; echo $?)" 1
printf 'port=8888\n' > "$W/hs/.jupyter/labsh-server.owner"
why=$(nexus_cwd_tree_reachable "$hsup"); rc=$?
assert_rc "P1l a record with no server_pid: the walk stays as before (rc 0, not 2)" "$rc" 0

echo "== P2 nexus_cwd_heal"
# Checked with REAL getcwd() callers (/bin/pwd -P, git), never bash's builtin
# `pwd -P`: the builtin resolves the cached $PWD string by path and reports
# success on a broken cwd (measured on a live detached cwd, see _cwd_heal.sh).
# In this fixture the builtin says "fine" too, so a heal GATED on it would not
# fire and P2a would fail: the fixture is potent against exactly that mutant.
mkdir -p "$W/b"
out=$( cd "$W/b" && rmdir "$W/b" && mkdir "$W/b" && : > "$W/b/marker"
       /bin/pwd -P >/dev/null 2>&1 && echo "pre=ok" || echo "pre=broken"
       builtin pwd -P >/dev/null 2>&1 && echo "builtin=says-ok" || echo "builtin=says-broken"
       nexus_cwd_heal; echo "rc=$?"
       /bin/pwd -P >/dev/null 2>&1 && echo "post=ok" || echo "post=broken"
       [[ -e marker ]] && echo "sees=new" || echo "sees=old"
       git hash-object "$STUB" >/dev/null 2>&1 && echo "git=ok" || echo "git=fail" )
assert_contains "P2a precondition: getcwd broken before the heal" "$out" "pre=broken"
assert_contains "P2a precondition: the builtin pwd -P LIES about it (why the heal is unconditional)" "$out" "builtin=says-ok"
assert_contains "P2a heal rc 0" "$out" "rc=0"
assert_contains "P2a getcwd works after the heal" "$out" "post=ok"
assert_contains "P2a …the shell is in the directory NOW at \$PWD" "$out" "sees=new"
assert_contains "P2a …and git works again" "$out" "git=ok"
out=$( cd "$W" && nexus_cwd_heal; echo "rc=$? pwd=$PWD" )
assert_eq "P2b healthy cwd: rc 0, cwd unchanged" "$out" "rc=0 pwd=$W"
mkdir -p "$W/g1"
out=$( cd "$W/g1" && rmdir "$W/g1" && mkdir -m 0555 "$W/g1"
       nexus_cwd_heal; echo "rc=$?"; l=$(readlink /proc/$BASHPID/cwd); [[ "$l" == *" (deleted)" ]] && echo stayed || echo "moved:$l" )
chmod 0755 "$W/g1"
assert_contains "P2d F1: the path now leads to a NON-writable dir: rc 1" "$out" "rc=1"
assert_contains "P2d F1: …and the writable cwd is kept" "$out" "stayed"
mkdir -p "$W/c"
out=$( cd "$W/c" && rmdir "$W/c"; nexus_cwd_heal; echo "rc=$?" )
assert_eq "P2c \$PWD no longer exists: rc 1, cwd left alone" "$out" "rc=1"

echo "== P3 every entry point carries the SAME heal block, and the block heals"
# The list IS the scope (#1904): process entry points that agents, services
# and the watcher invoke with an inherited cwd, plus the two nexus supervisor
# loops. Every copy of the block (between its markers, indentation stripped)
# must be byte-identical to the prelude's, and that one copy is RUN below.
ENTRIES=(ng longjob-watch.sh longjob-plugin/dispatch.sh shellenv/bash_env.sh remote-sshd-supervised.sh labsh-supervised.sh tmpfs-guard.sh)
extract_blocks() {   # <file> -> every heal block, indentation stripped, separated by @@
    awk '/# >>> nexus cwd heal/{on=1} on{sub(/^[ \t]+/, ""); print} /# <<< nexus cwd heal <<</{on=0; print "@@"}' "$1"
}
extract_blocks "$_mon/shellenv/bash_env.sh" | awk 'done {next} /^@@$/ {done = 1; next} {print}' > "$W/heal-block.sh"
assert_eq "P3 the canonical block is non-empty (9+ lines)" "$(( $(wc -l < "$W/heal-block.sh") >= 9 ))" 1
for e in "${ENTRIES[@]}"; do
    nb=$(extract_blocks "$_mon/$e" | grep -c '^@@$')
    diffs=$(extract_blocks "$_mon/$e" | awk -v ref="$W/heal-block.sh" '
        BEGIN { while ((getline l < ref) > 0) r = r l "\n" }
        /^@@$/ { if (b != r) d++; b = ""; next } { b = b $0 "\n" } END { print d + 0 }')
    assert_eq "P3 monitor/$e carries the heal block ($nb), every copy identical" "$(( nb >= 1 ))/$diffs" "1/0"
done
mkdir -p "$W/d"
out=$( cd "$W/d" && rmdir "$W/d" && mkdir "$W/d"
       bash -c '. "$1"; /bin/pwd -P >/dev/null 2>&1 && echo healed || echo broken' _ "$W/heal-block.sh" 2>&1 | grep -v '^shell-init: ' )
assert_eq "P3 the block, run in a broken cwd, heals it" "$out" "healed"
# F1 (skeptic on #1911): when the path now leads to a NON-writable directory
# (inside a blip: the read-only parent), the block must NOT move there from a
# writable cwd. Fixture: the dir is re-created 0555 at the same path.
mkdir -p "$W/f1"
out=$( cd "$W/f1" && rmdir "$W/f1" && mkdir -m 0555 "$W/f1"
       bash -c '. "$1"; l=$(readlink /proc/$BASHPID/cwd); [[ "$l" == *" (deleted)" ]] && echo stayed || echo "moved:$l"; echo "pwd=$PWD"' _ "$W/heal-block.sh" 2>&1 | grep -v '^shell-init: ' )
chmod 0755 "$W/f1"
assert_contains "P3 F1: a writable cwd is NOT traded for a read-only path" "$out" "stayed"
assert_contains "P3 F1: …and \$PWD still names the path" "$out" "pwd=$W/f1"
# F4: OLDPWD is left exactly as found: unset stays unset, set stays its value.
out=$( cd "$W" && env -u OLDPWD bash -c '. "$1"; echo "oldpwd=${OLDPWD-<unset>}"' _ "$W/heal-block.sh" )
assert_eq "P3 F4: an unset OLDPWD stays unset" "$out" "oldpwd=<unset>"
out=$( cd "$W" && OLDPWD="$W/b" bash -c '. "$1"; echo "oldpwd=${OLDPWD-<unset>}"' _ "$W/heal-block.sh" )
assert_eq "P3 F4: a set OLDPWD keeps its value" "$out" "oldpwd=$W/b"
out=$( cd "$W" && bash -c '. "$1"; compgen -v | grep -c "^_nx_h"' _ "$W/heal-block.sh" )
assert_eq "P3 the block leaves no variable behind" "$out" "0"
mkdir -p "$W/e"
out=$( cd "$W/e" && rmdir "$W/e" && mkdir "$W/e"
       env -u NEXUS_ROOT BASH_ENV="$_mon/shellenv/bash_env.sh" bash -c '/bin/pwd -P >/dev/null 2>&1 && echo healed || echo broken' 2>&1 | grep -v '^shell-init: ' )
assert_eq "P3 the bash prelude heals the inherited cwd and prints nothing else" "$out" "healed"

echo "== P4 svc.sh status flags a supervisor on an unreachable cwd"
R="$W/root"; mkdir -p "$R/monitor/.state/services" "$W/tmx" "$W/svcdir"
REG="$W/registry"
printf '%s\t%s\t%s\t%s\n' cwdsvc "$W/svcdir" ./stub-supervised.sh 'true' > "$REG"
spawn_in "$W/svcdir"; ps1=$SPAWNED
for _ in $(seq 1 50); do [[ "$(readlink "/proc/$ps1/cwd" 2>/dev/null)" == "$W/svcdir" ]] && break; sleep 0.1; done
st=$(awk '{print $22}' "/proc/$ps1/stat")
printf '%s\nns=%s\nstart=%s\n' "$ps1" "$(readlink /proc/$$/ns/pid)" "$st" > "$R/monitor/.state/services/cwdsvc.pid"
run_status() {
    env -u TMUX TMUX_TMPDIR="$W/tmx" NEXUS_ROOT="$R" NEXUS_STATE_DIR="$R/monitor/.state" \
        NEXUS_SERVICES_REGISTRY="$REG" SVC_STARTUP_GRACE_SECONDS=0 \
        timeout 120 bash "$_mon/svc.sh" status 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'
}
row() { grep -E "^ *[0-9-]+ +cwdsvc " <<<"$1"; }
run_status_env() {
    env -u TMUX TMUX_TMPDIR="$W/tmx" NEXUS_ROOT="$R" NEXUS_STATE_DIR="$R/monitor/.state" \
        NEXUS_SERVICES_REGISTRY="$REG" SVC_STARTUP_GRACE_SECONDS=0 "$@" \
        timeout 120 bash "$_mon/svc.sh" status 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'
}
OUT=$(run_status)
assert_eq "P4a healthy cwd -> UP" "$(row "$OUT" | awk '{print $3}')" "UP"
orphan_cwd "$W/svcdir"
OUT=$(run_status)
assert_eq "P4b unreachable cwd -> DEGRADED" "$(row "$OUT" | awk '{print $3}')" "DEGRADED"
assert_contains "P4b …the detail says why and how to fix it" "$(row "$OUT")" "svc.sh restart cwdsvc"
assert_contains "P4b …a DELETED cwd is one the watcher restarts" "$(row "$OUT")" "restarted by the watcher"
assert_contains "P4b …and the footer explains the state" "$OUT" "DEGRADED/cwd"
# P4c (#1952 F2): the P1l hand-off, end to end. The supervisor's own cwd is
# healthy and the adopted server (another session, deleted cwd) is named only
# by the owner record: the row reads DEGRADED, not UP.
printf '%s\t%s\t%s\t%s\n' cwdsvc "$W/hs" ./stub-supervised.sh 'true' > "$REG"
printf '%s\nns=%s\nstart=%s\n' "$hsup" "$(readlink /proc/$$/ns/pid)" "$(awk '{print $22}' "/proc/$hsup/stat")" > "$R/monitor/.state/services/cwdsvc.pid"
printf 'server_pid=%s\nport=8888\n' "$hsrv" > "$W/hs/.jupyter/labsh-server.owner"
OUT=$(run_status)
assert_eq "P4c a labsh hand-off server on a deleted cwd -> DEGRADED" "$(row "$OUT" | awk '{print $3}')" "DEGRADED"
assert_contains "P4c …naming the adopted server" "$(row "$OUT")" "adopted labsh server pid $hsrv"
kill -KILL "$hsrv" 2>/dev/null
# P5 reads the P4 row (ps1 on the removed svcdir): put it back.
printf '%s\t%s\t%s\t%s\n' cwdsvc "$W/svcdir" ./stub-supervised.sh 'true' > "$REG"
printf '%s\nns=%s\nstart=%s\n' "$ps1" "$(readlink /proc/$$/ns/pid)" "$st" > "$R/monitor/.state/services/cwdsvc.pid"

echo "== P5 the service-health tick treats it as DOWN"
SHD="$R/monitor/.state/service-health"; mkdir -p "$SHD"
SVC_CALLS="$W/svc-calls"; : > "$SVC_CALLS"
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$SVC_CALLS" > "$W/svc-stub.sh"; chmod +x "$W/svc-stub.sh"
p5() {   # <now> [env...] -> runs one tick in a subshell
    local now="$1"; shift
    ( export NEXUS_ROOT="$R" STATE_DIR="$R/monitor/.state" SERVICE_HEALTH_STATE_DIR="$SHD" \
             NEXUS_SERVICES_REGISTRY="$REG" SERVICE_HEALTH_SVC_BIN="$W/svc-stub.sh" \
             MONITOR_SERVICE_HEALTH_GRACE_SECONDS=30 MONITOR_SERVICE_HEALTH_DEFAULT_POLICY=auto-restart \
             NEXUS_TEST_NOW="$now" "$@"
      . "$_dir/_service_health.sh"; _service_health_check_tick ) > "$W/p5.log" 2>&1
}
p5 1000
assert_eq "P5a first detection: grace, no restart yet" "$(grep -c restart "$SVC_CALLS")" 0
assert_contains "P5a …the state records the reason" "$(cat "$SHD"/cwdsvc* 2>/dev/null)" "cwd"
p5 1100
assert_eq "P5b still unreachable after grace: restarted via svc.sh" "$(grep -c '^restart cwdsvc' "$SVC_CALLS")" 1
: > "$SVC_CALLS"; rm -rf "$SHD"; mkdir -p "$SHD"
p5 2000 MONITOR_SERVICE_HEALTH_DETACHED_CWD=0
p5 2100 MONITOR_SERVICE_HEALTH_DETACHED_CWD=0
assert_eq "P5c the knob off: a passing healthcheck stays healthy, no restart" "$(grep -c restart "$SVC_CALLS")" 0

# P5d/P5e: a merely DETACHED cwd (writes work, getcwd fails), planted through
# the mount-id seam on a live, healthy process.
mkdir -p "$W/svc2"
printf '%s\t%s\t%s\t%s\n' cwdsvc "$W/svc2" ./stub-supervised.sh 'true' > "$REG"
spawn_in "$W/svc2"; ps2=$SPAWNED
for _ in $(seq 1 50); do [[ "$(readlink "/proc/$ps2/cwd" 2>/dev/null)" == "$W/svc2" ]] && break; sleep 0.1; done
printf '%s\nns=%s\nstart=%s\n' "$ps2" "$(readlink /proc/$$/ns/pid)" "$(awk '{print $22}' "/proc/$ps2/stat")" > "$R/monitor/.state/services/cwdsvc.pid"
export -f fake_mnt_split ro_no
: > "$SVC_CALLS"; rm -rf "$SHD"; mkdir -p "$SHD"
p5 3000 NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no
first_log=$(cat "$W/p5.log")
p5 3100 NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no
assert_eq "P5d default (stale): a DETACHED cwd is NOT restarted" "$(grep -c restart "$SVC_CALLS")" 0
assert_contains "P5d …but logged once as DEGRADED, not restarted" "$first_log" "DEGRADED, not restarted"
assert_not_contains "P5d …and not re-logged while unchanged" "$(cat "$W/p5.log")" "DEGRADED, not restarted"
OUT=$(run_status_env NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no)
assert_eq "P5d …and svc.sh status shows it DEGRADED" "$(row "$OUT" | awk '{print $3}')" "DEGRADED"
assert_contains "P5d …saying it is NOT auto-restarted" "$(row "$OUT")" "NOT auto-restarted"
: > "$SVC_CALLS"; rm -rf "$SHD"; mkdir -p "$SHD"
p5 4000 MONITOR_SERVICE_HEALTH_DETACHED_CWD=all NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no
p5 4100 MONITOR_SERVICE_HEALTH_DETACHED_CWD=all NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_no
assert_eq "P5e =all: the same DETACHED cwd IS restarted after grace" "$(grep -c '^restart cwdsvc' "$SVC_CALLS")" 1
export -f ro_yes
: > "$SVC_CALLS"; rm -rf "$SHD"; mkdir -p "$SHD"
p5 5000 NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_yes
p5 5100 NEXUS_CWD_MNT_FN=fake_mnt_split NEXUS_CWD_RO_FN=ro_yes
assert_eq "P5f default (stale): a READ-ONLY cwd IS restarted after grace" "$(grep -c '^restart cwdsvc' "$SVC_CALLS")" 1

# EXPECTED-COUNT GUARD (test-summary-honesty-manifest.sh, count=exact).
EXPECTED=73
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected.\n' "$_total" "$EXPECTED" >&2
    _th_fail
fi

th_summary_and_exit
