#!/usr/bin/env bash
# Unit tests for the root JupyterLab's scratch working directory
# (your-org/your-nexus#560):
#   monitor/jupyter-root-dir.sh            path / ensure / is-managed
#   monitor/jupyter-up.sh --root           scratch layout: registry row, start
#                                          opts, layout migration, --status/--down
#   monitor/bootstrap-recover.sh           _recover_heal_workdir
#
# Hermetic and fast: no server is started (--no-start); labsh and uv are PATH
# stubs; NEXUS_ROOT, the registry, the state dir and the scratch root are all
# fixture paths (NEXUS_JUPYTER_ROOT_DIR), so /shared-scratch is never touched.
#
# Run: bash monitor/watcher/test-jupyter-root-dir.sh
# Expected: ALL TESTS PASSED on stdout, exit 0.
set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
# Declared for `ng guards-for-diff`: the files whose bytes decide this verdict.
# shellcheck disable=SC1091
. "$_test_dir/../_guard_population.sh"
gp_population() { printf '%s\n' monitor/jupyter-root-dir.sh monitor/jupyter-up.sh monitor/bootstrap-recover.sh monitor/jupyter-health.sh; }
gp_handle "$@"
EXPECTED_ASSERTIONS=84   # counted BEFORE the census assertion itself

MON_DIR=$(cd "$_test_dir/.." && pwd)
RD="$MON_DIR/jupyter-root-dir.sh"
UP="$MON_DIR/jupyter-up.sh"

WORK=$(mktemp -d -t nexus-jupyter-rootdir-XXXXXX)
cleanup() {
    [[ -d "${WORK:-}/scratch" ]] && chmod -R u+w "$WORK/scratch" 2>/dev/null
    rm -rf "${WORK:?}"
}
trap cleanup EXIT

NX="$WORK/nx"                       # fixture NEXUS_ROOT
mkdir -p "$NX/work/projA" "$NX/reports" "$NX/secrets" "$NX/monitor" "$NX/figures" "$WORK/scratch"
NX=$(cd "$NX" && pwd)
SR="$WORK/scratch/root"             # fixture scratch root
export NEXUS_ROOT="$NX"
export NEXUS_JUPYTER_ROOT_DIR="$SR"
export NEXUS_STATE_DIR="$WORK/state"
export NEXUS_SERVICES_REGISTRY="$WORK/services.registry"
mkdir -p "$NEXUS_STATE_DIR/services"

# --- stubs: labsh (records calls, never serves) + uv -------------------------
STUBS="$WORK/stub-bin"; mkdir -p "$STUBS"
printf '#!/usr/bin/env bash\necho "$*" >> %q\nexit 0\n' "$WORK/labsh-calls" > "$STUBS/labsh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUBS/uv"
chmod +x "$STUBS/labsh" "$STUBS/uv"
export PATH="$STUBS:$PATH"

reg() { cat "$NEXUS_SERVICES_REGISTRY" 2>/dev/null; }
opts() { grep -v '^#' "$NX/work/.jupyter/labsh-service.opts" 2>/dev/null; }

echo '=== helper: path ==='
assert_eq "path honours NEXUS_JUPYTER_ROOT_DIR" "$("$RD" path)" "$SR"
NEXUS_JUPYTER_ROOT_DIR=none "$RD" path >/dev/null 2>&1; assert_eq "none disables the layout" "$?" "1"
NEXUS_JUPYTER_ROOT_DIR=relative/x "$RD" path >/dev/null 2>&1; assert_eq "relative override refused" "$?" "1"
assert_no_file "path has no side effects" "$SR"

echo '=== helper: ensure creates the root and its links ==='
out=$("$RD" ensure 2>"$WORK/err"); rc=$?
assert_eq "ensure exits 0" "$rc" "0"
assert_eq "ensure prints the root" "$out" "$SR"
assert_eq ".jupyter -> work/.jupyter (durable state)" "$(readlink "$SR/.jupyter")" "$NX/work/.jupyter"
assert_eq "work -> NEXUS_ROOT/work"       "$(readlink "$SR/work")"    "$NX/work"
assert_eq "reports -> NEXUS_ROOT/reports" "$(readlink "$SR/reports")" "$NX/reports"
assert_eq "figures -> NEXUS_ROOT/figures" "$(readlink "$SR/figures")" "$NX/figures"
assert_no_file "no link for an absent target (data)" "$SR/data"
assert_no_file "secrets is never linked" "$SR/secrets"
assert_no_file "monitor is never linked" "$SR/monitor"
assert_eq "root is read-only (no notebook can be saved at its top)" "$(stat -c %a "$SR")" "555"

echo '=== helper: ensure is idempotent and quiet when nothing is wrong ==='
"$RD" ensure >/dev/null 2>"$WORK/err2"; rc=$?
assert_eq "second ensure exits 0" "$rc" "0"
assert_empty "second ensure says nothing" "$(cat "$WORK/err2")"

echo '=== helper: ensure heals a purge, a wrong target and a stray link ==='
chmod u+w "$SR"
rm -f "$SR/work"
ln -sfn "$WORK" "$SR/reports"
ln -s "$NX/secrets" "$SR/stray"
echo keep > "$SR/real-file"
chmod 0555 "$SR"
"$RD" ensure >/dev/null 2>"$WORK/err3"; rc=$?
assert_eq "heal exits 0" "$rc" "0"
assert_eq "purged work link re-created"  "$(readlink "$SR/work")"    "$NX/work"
assert_eq "wrong reports target fixed"   "$(readlink "$SR/reports")" "$NX/reports"
assert_no_file "stray link removed" "$SR/stray"
assert_file_exists "a real file is never removed" "$SR/real-file"
assert_contains "heal reports what it changed" "$(cat "$WORK/err3")" "linked $SR/work"
chmod u+w "$SR"; rm -f "$SR/real-file"; chmod 0555 "$SR"

echo '=== helper: whole root purged ==='
chmod u+w "$SR"; rm -rf "${SR:?}"
"$RD" ensure >/dev/null 2>&1; rc=$?
assert_eq "re-created after a full purge" "$rc$(readlink "$SR/.jupyter")" "0$NX/work/.jupyter"

echo '=== helper: refused link names, is-managed ==='
err=$(NEXUS_JUPYTER_LINKS="work secrets ../x" "$RD" ensure 2>&1 >/dev/null)
assert_contains "secrets refused" "$err" "refusing link name 'secrets'"
assert_contains "path-like name refused" "$err" "refusing link name '../x'"
assert_no_file "still no secrets link" "$SR/secrets"
"$RD" ensure >/dev/null 2>&1   # restore the default link set
"$RD" is-managed "$SR";  assert_eq "is-managed: the root" "$?" "0"
"$RD" is-managed "$SR/"; assert_eq "is-managed: trailing slash" "$?" "0"
"$RD" is-managed "$NX/work"; assert_eq "is-managed: anything else is not" "$?" "1"

echo '=== recovery re-creates a purged scratch workdir before launching ==='
chmod u+w "$SR"; rm -rf "${SR:?}"
( . "$MON_DIR/bootstrap-recover.sh"; log() { :; }; _recover_heal_workdir jupyterlab "$SR" )
assert_eq "recovery heal re-created the root" "$(readlink "$SR/work")" "$NX/work"
( . "$MON_DIR/bootstrap-recover.sh"; log() { :; }; _recover_heal_workdir other "$WORK/not-managed" )
assert_no_file "recovery heal leaves other workdirs alone" "$WORK/not-managed"

echo '=== jupyter-up --root: legacy row at the work root migrates to the scratch layout ==='
printf 'jupyterlab\t%s\t%s\t%s\t%s\n' "$NX/work" "$MON_DIR/labsh-supervised.sh" \
    "$MON_DIR/jupyter-health.sh" "$NX/work/.jupyter/labsh-service.log" > "$NEXUS_SERVICES_REGISTRY"
mkdir -p "$NX/work/.jupyter"
printf -- '--ip\n127.0.0.1\n' > "$NX/work/.jupyter/labsh-service.opts"
out=$("$UP" --root --no-start 2>&1); rc=$?
assert_eq "activation exits 0" "$rc" "0"
assert_contains "layout announced" "$out" "root layout: scratch"
assert_contains "migration announced" "$out" "moving 'jupyterlab' from $NX/work to $SR"
assert_contains "row workdir is the scratch root" "$(reg)" "jupyterlab	$SR	"
assert_contains "row log is the DURABLE path" "$(reg)" "	$NX/work/.jupyter/labsh-service.log"
assert_eq "exactly one root row" "$(grep -c '^jupyterlab	' "$NEXUS_SERVICES_REGISTRY")" "1"
assert_contains "opts: server root = NEXUS_ROOT" "$(opts)" "--ServerApp.root_dir=$NX"
assert_contains "opts: browser root = scratch root" "$(opts)" "--FileContentsManager.root_dir=$SR"
assert_contains "opts: --ip preserved" "$(opts)" "127.0.0.1"
assert_contains "periodic crawl sweeps the WORK root" "$(cat "$NX/work/.jupyter/labsh-service.periodic")" "$NX/work"
assert_not_contains "periodic crawl never sweeps the scratch root" "$(cat "$NX/work/.jupyter/labsh-service.periodic")" "$SR"

echo '=== jupyter-up --root: re-run is idempotent ==='
before=$(reg; opts)
"$UP" --root --no-start >/dev/null 2>&1; rc=$?
assert_eq "re-run exits 0" "$rc" "0"
assert_eq "registry + opts unchanged" "$(reg; opts)" "$before"
assert_eq "root args not duplicated" "$(opts | grep -c 'root_dir=')" "2"

echo '=== jupyter-up --root --status/--down find the row by name ==='
out=$("$UP" --root --status 2>&1); rc=$?
assert_eq "--status: unhealthy (nothing serves) exits 1" "$rc" "1"
assert_contains "--status names the row and the scratch workdir" "$out" "jupyterlab  unhealthy"
assert_contains "--status shows the scratch workdir" "$out" "$SR"

echo '=== layout disabled: the scratch row migrates back, root opts stripped ==='
out=$(NEXUS_JUPYTER_ROOT_DIR=none "$UP" --root --no-start 2>&1); rc=$?
assert_eq "legacy activation exits 0" "$rc" "0"
assert_contains "legacy layout announced" "$out" "root layout: legacy"
assert_contains "row back at the work root" "$(reg)" "jupyterlab	$NX/work	"
assert_not_contains "root opts stripped" "$(opts)" "root_dir="
assert_contains "--ip still preserved" "$(opts)" "127.0.0.1"

echo '=== --down removes the row ==='
"$UP" --root --no-start >/dev/null 2>&1
out=$("$UP" --root --down 2>&1); rc=$?
assert_eq "--down exits 0" "$rc" "0"
assert_not_contains "row removed" "$(reg)" "jupyterlab"

echo '=== a fixture work root that is not NEXUS_ROOT/work keeps the legacy layout ==='
mkdir -p "$WORK/elsewhere"
out=$("$UP" --root "$WORK/elsewhere" --no-start 2>&1); rc=$?
assert_eq "elsewhere activation exits 0" "$rc" "0"
assert_contains "legacy for a foreign work root" "$out" "root layout: legacy"
assert_contains "row at that work root" "$(reg)" "jupyterlab	$WORK/elsewhere	"
"$UP" --root "$WORK/elsewhere" --down >/dev/null 2>&1

# =============================================================================
# UPGRADE PATH (operator, 2026-11-19: "Make sure it migragtes cleanly when they
# pul and might already have jupterlab running"). A clone pulls this change while
# an OLD-STYLE root session (workdir = the work root) is registered and running.
# =============================================================================
hook() {   # the launch-path hook, exactly as recovery and svc.sh call it
    ( . "$MON_DIR/bootstrap-recover.sh"; log() { echo "[recover] $*" >&2; }
      _recover_jupyter_root_layout "$@" )
}
old_row() {
    printf 'jupyterlab\t%s\t%s\t%s\t%s\n' "$NX/work" "$MON_DIR/labsh-supervised.sh" \
        "$MON_DIR/jupyter-health.sh" "$NX/work/.jupyter/labsh-service.log" > "$NEXUS_SERVICES_REGISTRY"
}
JS="$NX/work/.jupyter"
old_row
rm -f "$JS/labsh-service.opts"                       # an old clone has no root args
( umask 077; printf 'fixture-token-not-a-secret\n' > "$JS/token" )
# A registered project kernel whose interpreter EXISTS (the crawl that activation
# fires would rightly prune one whose interpreter is gone).
mkdir -p "$NX/work/alpha/.venv/bin" "$JS/share/jupyter/kernels/proj-alpha"
printf '#!/bin/bash\n' > "$NX/work/alpha/.venv/bin/python"; chmod +x "$NX/work/alpha/.venv/bin/python"
printf '{"argv":["%s"]}\n' "$NX/work/alpha/.venv/bin/python" > "$JS/share/jupyter/kernels/proj-alpha/kernel.json"
echo 99999999 > "$NEXUS_STATE_DIR/services/jupyterlab.pid"   # a stale supervisor record (no such pid)
# A token-checking stub server on a KERNEL-ASSIGNED port (bind to 0): the old
# session, serving. Its pid is recorded; it is the only process this test kills.
python3 - "$WORK/stub.port" <<'PY2' > /dev/null 2>&1 &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.path == '/api/status' and self.headers.get('Authorization') == 'token fixture-token-not-a-secret'
        self.send_response(200 if ok else 403); self.end_headers(); self.wfile.write(b'{}')
    def log_message(self, *a): pass
srv = http.server.HTTPServer(('127.0.0.1', 0), H)
open(sys.argv[1] + '.tmp', 'w').write(str(srv.server_address[1])); __import__('os').rename(sys.argv[1] + '.tmp', sys.argv[1])
srv.serve_forever()
PY2
STUB=$!
for _i in $(seq 1 100); do [[ -s "$WORK/stub.port" ]] && break; sleep 0.1; done
printf 'PORT=%s\nSCHEME=http\n' "$(cat "$WORK/stub.port" 2>/dev/null)" > "$JS/labsh-service.env"
state_sum() { cat "$JS/token" "$JS/labsh-service.env" "$JS/share/jupyter/kernels/proj-alpha/kernel.json" | sha256sum; }
before=$(state_sum)

echo '=== upgrade (1): the old session is SERVING: the launch hook adopts it in place, kills nothing ==='
assert_eq "fixture: the old session answers its healthcheck" "$("$MON_DIR/jupyter-health.sh" "$NX/work" >/dev/null 2>&1; echo $?)" "0"
out=$(hook jupyterlab "$NX/work" 2>/dev/null)
assert_eq "serving: launch stays in the work root" "$out" "$NX/work"
assert_contains "serving: the row is not rewritten" "$(reg)" "jupyterlab	$NX/work	"
assert_eq "serving: the running server was not killed" "$(kill -0 "$STUB" 2>/dev/null; echo $?)" "0"

echo '=== upgrade (1): nothing serving any more: the next launch moves it to the scratch root ==='
kill "$STUB" 2>/dev/null; wait "$STUB" 2>/dev/null
err=$(hook jupyterlab "$NX/work" 2>&1 >/dev/null); out=$(hook jupyterlab "$NX/work" 2>/dev/null)
assert_contains "the move is announced" "$err" "moving the root JupyterLab from $NX/work to $SR"
assert_eq "launch moves to the scratch root" "$out" "$SR"
assert_contains "the row now names the scratch root" "$(reg)" "jupyterlab	$SR	"
assert_eq "still exactly one root row" "$(grep -c '^jupyterlab	' "$NEXUS_SERVICES_REGISTRY")" "1"
assert_contains "start opts gained the split root" "$(opts)" "--FileContentsManager.root_dir=$SR"
assert_eq "port, token and kernelspecs are untouched" "$(state_sum)" "$before"
assert_no_file "the stale supervisor record is cleaned" "$NEXUS_STATE_DIR/services/jupyterlab.pid"
assert_eq "the scratch root links the old state" "$(readlink "$SR/.jupyter")" "$JS"

echo '=== upgrade (1): idempotent, and a caller holding the OLD workdir still launches in the new one ==='
r0=$(reg; opts)
assert_eq "re-run with the new workdir" "$(hook jupyterlab "$SR" 2>/dev/null)" "$SR"
assert_eq "a stale caller (old workdir) is redirected" "$(hook jupyterlab "$NX/work" 2>/dev/null)" "$SR"
assert_eq "registry and opts unchanged by the re-runs" "$(reg; opts)" "$r0"

echo '=== upgrade (3): the scratch root cannot be prepared: back to the work root, one WARNING, never failed ==='
chmod u+w "$SR"; rm -rf "${SR:?}"; chmod 0555 "$WORK/scratch"
err=$(hook jupyterlab "$SR" 2>&1 >/dev/null); out=$(hook jupyterlab "$SR" 2>/dev/null)
chmod 0755 "$WORK/scratch"
assert_eq "unwritable: launch falls back to the work root" "$out" "$NX/work"
assert_contains "unwritable: the row is back at the work root" "$(reg)" "jupyterlab	$NX/work	"
assert_contains "unwritable: one clear warning" "$err" "WARNING: root layout: legacy — could not prepare the scratch root"
assert_not_contains "unwritable: root args stripped" "$(opts)" "root_dir="
assert_eq "unwritable: state untouched" "$(state_sum)" "$before"

echo '=== upgrade (3): no scratch location on this host: the old layout stays, no move ==='
out=$(NEXUS_JUPYTER_ROOT_DIR=none hook jupyterlab "$NX/work" 2>/dev/null)
assert_eq "no scratch: launch stays in the work root" "$out" "$NX/work"
assert_no_file "no scratch: nothing created" "$SR"

echo '=== upgrade (2): a clone that never ran JupyterLab: nothing is started or created ==='
: > "$NEXUS_SERVICES_REGISTRY"
out=$("$MON_DIR/bootstrap-recover.sh" --services-only --dry-run 2>&1)
assert_not_contains "recovery names no jupyter service" "$out" "jupyterlab"
assert_no_file "no scratch root created" "$SR"
assert_empty "the registry stays empty" "$(reg)"
assert_eq "other services pass through the hook unchanged" "$(hook web "$NX/work" 2>/dev/null)" "$NX/work"

# ASSERTION CENSUS — a vanished assertion reddens here rather than shrinking the
# total in silence (your-org/nexus-code#807).
_total=$(( ${PASS:-0} + ${FAIL:-0} + ${SKIP:-0} ))
if [[ "$_total" == "$EXPECTED_ASSERTIONS" ]]; then
    printf '  PASS: assertion census — %s ran, %s declared\n' "$_total" "$EXPECTED_ASSERTIONS"; _th_pass
else
    printf '  FAIL: assertion census — %s ran, %s declared\n' "$_total" "$EXPECTED_ASSERTIONS" >&2; _th_fail
fi

th_summary_and_exit
