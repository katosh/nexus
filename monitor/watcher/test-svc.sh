#!/usr/bin/env bash
# Tests for monitor/svc.sh — the service cockpit + unified service CLI.
#
# Strategy (mirrors test-bootstrap-recover.sh): build an isolated fake
# nexus tree, copy the real svc.sh + bootstrap-recover.sh + watcher/_lib.sh
# in at the canonical depth, and stub config/load.sh, watcher/launcher.sh
# (records its argv), and tmux (file-backed window list). Unit cases
# source svc.sh for its functions; verb cases run it as a CLI. Every
# launch happens inside the fake tree — never against live services.
#
# Cases:
#   1. svc_parse_registry — comments/blanks/malformed skipped, ~ and
#      $NEXUS_ROOT expanded, 5th <logfile> field carried separately.
#   2. svc_logfile — default <workdir>/serve.log, relative resolved
#      under workdir, absolute kept.
#   3. svc_endpoint — URL for curl checks, else the service's own
#      <workdir>/.deploy/endpoint declaration (#1144), else pid for
#      pgrep -f, else '-';
#      localhost URLs rewritten to the FQDN iff the port's live listener
#      binds beyond loopback (stubbed ss/hostname), untouched for
#      loopback-only binds and down services.
#   4. svc_supervisor — '-' (no pidfile), pid:N (live + cmdline match),
#      stale (dead pid), orphan (dead pid but the healthcheck passes);
#      _recover_supervisor_state's absent/stale/alive split.
#   5. `status` verb — pinned watcher + orchestrator rows, registry
#      rows, plain output (no ANSI escapes) when piped, exit 0.
#   6. `start` — down service relaunched headless (marker + pidfile);
#      idempotent second start does not double-launch.
#   7. `stop` — live supervisor TERM'd via its process group, pidfile
#      removed; second stop is a benign no-op.
#   8. `start watcher` / `restart watcher` — delegate to launcher.sh
#      (bare / --replace).
#   9. `up` — delegates to bootstrap-recover.sh (dead watcher =>
#      launcher invoked) and ends with a status table.
#  9b. `up --no-services` — core only: watcher relaunched, registered
#      services untouched; the conflicting --no-services
#      --services-only combo propagates as a hard failure (rc 1).
#  10. unknown service / orchestrator verbs — refuse with guidance.
#  11. `logs` — tails the resolved logfile; a workdir with a labsh
#      server log (.jupyter/labsh.bg.log) gets BOTH files tailed;
#      `logs watcher` tails the startup log AND the live scheduler
#      jsonl (watcher_log_files unit-tested in cases 1-4).
#  12. advertised jupyterlab — virtual DOWN row when no real
#      registry row exists; labsh-aware hint (activate vs install);
#      renders without labsh on PATH; real row wins (no duplicate);
#      bootstrap-recover never sees/auto-starts it; verbs redirect
#      to activation.
#  13. DETAIL column — an UP labsh service renders its reachable
#      URL (FQDN on external bind, ?token= REDACTED to a 0600 file,
#      bare URL without a token, fallback when DOWN); the
#      WINDOW column is gone.
#  14. height-aware priority rendering — in dashboard mode (INPLACE=1)
#      the frame is budgeted to the pane height: core + DOWN rows are
#      NEVER hidden, healthy rows page (n/p) with an explicit
#      `+N more UP — page X/Y` indicator, hidden-unhealthy goes loud,
#      URL wraps are priced into the budget, SVC_PAGE clamps, and the
#      non-TTY `status` verb stays unbudgeted (full table, no paging).
#  16. DEGRADED/orphan rendering — a service whose recorded supervisor pid
#      is dead while its healthcheck still passes is NEVER reported as a
#      healthy `UP`: STATUS degrades to `DEGRADED`, SUPERVISOR reads
#      `orphan`, and a legend explains it + names the reconcile action. A
#      DOWN service with the same dead record keeps the honest `stale`.
# 16b. a healthcheck that does not finish within SVC_STATUS_HEALTH_TIMEOUT
#      renders UNKNOWN with the bound named, and status returns; a check's
#      own rc 124 inside the bound stays DOWN (your-org/nexus-code#1601).
#  18. stop request (your-org/nexus-code#1827) — `stop` writes
#      .state/services/<name>.stop-requested; status reads STOPPED; an
#      automated restart (SVC_RESTART_ACTOR=watcher) is refused rc 76 and
#      the `up` sweep skips it; an explicit start/restart clears it.
# hold-1. operator HOLD (#1938) — stops nothing; automated and plain operator
#      start/restart refused rc 77; recovery leaves a held row down; --force
#      overrides once; release ends it (control: the same restart proceeds).
# lint-1. `svc.sh lint` flags relative workdir/logfile/launch paths only.
# mnt-s. one hung probe costs its own row; `status` honours its total
#      deadline (control: one probe slot does not finish the fast rows).
# mnt-st. a record past its bound renders STALE with its age and last verdict
#      (control: the same record inside the bound renders as current).
# mnt-c. the live cockpit under a pty: q answered while a probe hangs; cwd /
#      for the cockpit and its prober; no prober outlives its cockpit.
# sess-1. a child that left the supervisor's GROUP but not its SESSION is
#      stopped by restart, which then re-supervises (#1926).
# sess-2. a child that left the SESSION too: restart says UNSUPERVISED rc 1,
#      and status reads DEGRADED/none, not UP with '-' (#1926).
# orphan-abs. an orphan at cwd / with an ABSOLUTE launch is located by its
#      argv path and reconciled (#1947 item 1).
# walk. a REPARENTED session member on a deleted cwd makes the row DEGRADED,
#      named as a session member (#1947 item 2).
# starve. a hung probe stops holding a slot: with one slot, the row behind a
#      hung one is still probed (#1947 item 3).
# ident. the session sweep signals a pid only while its start time matches the
#      snapshot taken at listing time; a reused or unreadable pid is never
#      signalled (#1952 F4).
#
# Run: bash monitor/watcher/test-svc.sh
# Expected: ALL TESTS PASSED, exit 0.

set -uo pipefail

_real_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REAL_SVC="$_real_test_dir/../svc.sh"
REAL_RECOVER="$_real_test_dir/../bootstrap-recover.sh"
REAL_LIB="$_real_test_dir/_lib.sh"
# The canonical fresh-open() writability probe (your-org/nexus-code#473).
# svc.sh's `fs` row reaches it through _lib.sh; copy it into the fixture so
# the tests exercise the REAL module, not _lib.sh's partial-tree fallback.
REAL_FS_PROBE="$_real_test_dir/../_fs_probe.sh"

PASS=0
FAIL=0
fail() { echo "FAIL: $*" >&2; FAIL=$(( FAIL + 1 )); }
pass() { echo "ok:   $*"; PASS=$(( PASS + 1 )); }

# th_kill_fixture_pid / th_kill_own_child (PID-recycling-safe cleanup).
# shellcheck source=_test_helpers.sh
. "$_real_test_dir/_test_helpers.sh"

build_case() {
    local label="$1"
    ROOT=$(mktemp -d -t "nexus-svc-${label}-XXXXXX")
    mkdir -p "$ROOT/monitor/watcher" "$ROOT/monitor/.state/services" \
             "$ROOT/config" "$ROOT/bin"
    cp "$REAL_SVC" "$ROOT/monitor/svc.sh"
    cp "$REAL_RECOVER" "$ROOT/monitor/bootstrap-recover.sh"
    cp "$REAL_LIB" "$ROOT/monitor/watcher/_lib.sh"
    cp "$REAL_FS_PROBE" "$ROOT/monitor/_fs_probe.sh"
    # The logged-out predicate the orchestrator row reads (#1548 row E).
    cp "$_real_test_dir/_auth_hold.sh" "$ROOT/monitor/watcher/_auth_hold.sh"
    chmod +x "$ROOT/monitor/svc.sh" "$ROOT/monitor/bootstrap-recover.sh"
    SVC="$ROOT/monitor/svc.sh"
    REG="$ROOT/monitor/services.registry"
    BIN="$ROOT/bin"
    WINDOWS="$ROOT/windows";    : > "$WINDOWS"
    LAUNCHER_CALLS="$ROOT/launcher.calls"

    printf '#!/usr/bin/env bash\necho "${2:-}"\n' > "$ROOT/config/load.sh"
    chmod +x "$ROOT/config/load.sh"

    printf '#!/usr/bin/env bash\necho "$@" >> "%s"\n' "$LAUNCHER_CALLS" \
        > "$ROOT/monitor/watcher/launcher.sh"
    chmod +x "$ROOT/monitor/watcher/launcher.sh"

    cat > "$BIN/tmux" <<TM
#!/usr/bin/env bash
case "\$1" in
  list-windows) cat "$WINDOWS" 2>/dev/null ;;
  has-session)  exit 0 ;;
  *)            : ;;
esac
exit 0
TM
    chmod +x "$BIN/tmux"
}

cleanup_case() {
    # Every kill below is identity-verified (th_kill_*): pidfiles can
    # name PIDs whose process died mid-case (the case-4 sleeper is
    # killed+waited before cleanup runs), and after a PID-space wrap a
    # blind `kill -KILL -- "-$p"` group-SIGKILLs whatever innocent
    # process recycled the number — observed killing a sibling test's
    # grep in the R3-tail stress campaign. Real fixture supervisors
    # are setsid'd with cwd inside $ROOT, so the fixture-root check
    # identifies them; anything else in the pidfile is stale.
    [[ -n "${FAUX_PID:-}" ]] && th_kill_fixture_pid "$FAUX_PID" "$ROOT"
    local pf p
    for pf in "$ROOT"/monitor/.state/services/*.pid; do
        [[ -f "$pf" ]] || continue
        read -r p < "$pf" 2>/dev/null
        [[ "$p" =~ ^[0-9]+$ ]] && th_kill_fixture_pid "$p" "$ROOT" KILL --group
    done
    [[ -n "${HELPER_PID:-}" ]] && th_kill_own_child "$HELPER_PID"
    rm -rf "$ROOT"
    unset ROOT SVC REG BIN WINDOWS LAUNCHER_CALLS FAUX_PID HELPER_PID
}

# Run svc.sh as a CLI inside the fake tree. Output in $ROOT/out|err, rc
# in $RC.
run_svc() {
    PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
        bash "$SVC" "$@" >"$ROOT/out" 2>"$ROOT/err"
    RC=$?
}

reg_line()  { printf '%s\t%s\t%s\t%s\n'     "$1" "$2" "$3" "$4"; }
reg_line5() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5"; }

svc_pidfile() { printf '%s/monitor/.state/services/%s.pid' "$ROOT" "$1"; }

make_fake_wrapper() {
    local workdir="$1" script="$2" marker="$3"
    cat > "$workdir/$script" <<EOF
#!/usr/bin/env bash
echo "up \$\$" > "$marker"
while true; do sleep 1; done
EOF
    chmod +x "$workdir/$script"
}

# Live faux watcher process whose argv matches monitor/watcher/main.sh,
# heartbeat pointing at it, plus the watcher window. Sets FAUX_PID.
seed_healthy_watcher() {
    mkdir -p "$ROOT/faux/monitor/watcher"
    printf '#!/usr/bin/env bash\nsleep 60\n' > "$ROOT/faux/monitor/watcher/main.sh"
    chmod +x "$ROOT/faux/monitor/watcher/main.sh"
    bash "$ROOT/faux/monitor/watcher/main.sh" &
    FAUX_PID=$!
    sleep 0.2
    printf 'pid=%d\nts=%s\ntarget=orchestrator\n' "$FAUX_PID" "$(date -Is)" \
        > "$ROOT/monitor/.state/watcher-heartbeat"
    echo watcher >> "$WINDOWS"
}

# --- Cases 1-4: sourced function units ---------------------------------------
echo '=== cases 1-4: sourced units (parse / logfile / endpoint / supervisor) ==='
build_case units
# Deterministic socket + hostname state for the endpoint-rewrite cases:
# the REAL host may have the test ports bound externally, so svc_endpoint
# must never consult the live ss here. ss replays $ROOT/ss.out (absent ->
# empty, i.e. "no listener"); hostname returns a fixed FQDN.
printf '#!/usr/bin/env bash\ncat "%s" 2>/dev/null\nexit 0\n' "$ROOT/ss.out" > "$BIN/ss"
printf '#!/usr/bin/env bash\necho host.example.org\n' > "$BIN/hostname"
chmod +x "$BIN/ss" "$BIN/hostname"
export NEXUS_ROOT="$ROOT"
PATH="$BIN:$PATH"
# shellcheck source=/dev/null
source "$SVC"   # BASH_SOURCE guard: functions only, no cockpit

{
    echo '# comment'
    echo ''
    reg_line svcA '~/wd-a' 'echo a' 'true'
    echo 'malformed no tabs'
    reg_line5 svcB '$NEXUS_ROOT/wd-b' 'echo b' 'false' '$NEXUS_ROOT/wd-b/b.log'
} > "$REG"
parsed=$(svc_parse_registry "$REG")
[[ "$(printf '%s\n' "$parsed" | wc -l)" == 2 ]] \
    && pass "parse: 2 valid records (comment/blank/malformed dropped)" \
    || fail "parse: expected 2 records, got: $parsed"
grep -qF "$HOME/wd-a" <<<"$parsed" \
    && pass "parse: ~ expanded in workdir" || fail "parse: ~ not expanded"
b_health=$(printf '%s\n' "$parsed" | awk -F'\t' '$1=="svcB"{print $4}')
b_log=$(printf '%s\n' "$parsed" | awk -F'\t' '$1=="svcB"{print $5}')
[[ "$b_health" == 'false' && "$b_log" == "$ROOT/wd-b/b.log" ]] \
    && pass "parse: 5th field carried separately, \$NEXUS_ROOT expanded" \
    || fail "parse: health=[$b_health] log=[$b_log]"

[[ "$(svc_logfile /srv/x '')" == '/srv/x/serve.log' ]] \
    && pass "logfile: empty field defaults to <workdir>/serve.log" \
    || fail "logfile default: $(svc_logfile /srv/x '')"
[[ "$(svc_logfile /srv/x 'rel/a.log')" == '/srv/x/rel/a.log' ]] \
    && pass "logfile: relative resolves under workdir" \
    || fail "logfile relative: $(svc_logfile /srv/x 'rel/a.log')"
[[ "$(svc_logfile /srv/x '/var/log/a.log')" == '/var/log/a.log' ]] \
    && pass "logfile: absolute kept" \
    || fail "logfile absolute: $(svc_logfile /srv/x '/var/log/a.log')"

# watcher_log_files — the watcher core row's resolved log set: startup
# log + live scheduler jsonl, existing files only, never an error.
[[ -z "$(watcher_log_files)" ]] \
    && pass "watcher logs: neither file yet -> empty set, rc 0" \
    || fail "watcher logs empty-state: [$(watcher_log_files)]"
touch "$ROOT/monitor/.state/watcher.log"
[[ "$(watcher_log_files)" == "$ROOT/monitor/.state/watcher.log" ]] \
    && pass "watcher logs: fresh boot (no jsonl yet) -> startup log alone" \
    || fail "watcher logs startup-only: [$(watcher_log_files)]"
touch "$ROOT/monitor/.state/watcher-scheduler.jsonl"
wlf=$(watcher_log_files)
if [[ "$(printf '%s\n' "$wlf" | wc -l)" == 2 ]] \
   && grep -qx "$ROOT/monitor/.state/watcher-scheduler.jsonl" <<<"$wlf"; then
    pass "watcher logs: scheduler jsonl joins the resolved set"
else
    fail "watcher logs dual: [$wlf]"
fi
rm -f "$ROOT/monitor/.state/watcher.log" \
      "$ROOT/monitor/.state/watcher-scheduler.jsonl"

[[ "$(svc_endpoint 'curl -fsS http://localhost:8765/')" == 'http://localhost:8765/' ]] \
    && pass "endpoint: URL extracted from curl check (no listener -> localhost kept)" \
    || fail "endpoint url: $(svc_endpoint 'curl -fsS http://localhost:8765/')"
[[ "$(svc_endpoint 'test -f x')" == '-' ]] \
    && pass "endpoint: non-curl/pgrep check shows '-'" \
    || fail "endpoint other: $(svc_endpoint 'test -f x')"
# External bind (0.0.0.0) -> FQDN substituted, path preserved.
printf 'LISTEN 0 4096 0.0.0.0:8765 0.0.0.0:*\n' > "$ROOT/ss.out"
SVC_LISTEN_FRESH=0
ep=$(svc_endpoint 'curl -fsS -o /dev/null http://localhost:8765/')
[[ "$ep" == 'http://host.example.org:8765/' ]] \
    && pass "endpoint: external bind rewrites localhost -> FQDN" \
    || fail "endpoint external: [$ep]"
# IPv6 wildcard bind counts as external too.
printf 'LISTEN 0 4096 [::]:8766 [::]:*\n' > "$ROOT/ss.out"
SVC_LISTEN_FRESH=0
ep=$(svc_endpoint 'curl -fsS http://localhost:8766/')
[[ "$ep" == 'http://host.example.org:8766/' ]] \
    && pass "endpoint: [::] bind rewrites localhost -> FQDN" \
    || fail "endpoint v6 external: [$ep]"
# Loopback-only listener -> localhost kept.
printf 'LISTEN 0 4096 127.0.0.1:8765 0.0.0.0:*\n' > "$ROOT/ss.out"
SVC_LISTEN_FRESH=0
ep=$(svc_endpoint 'curl -fsS http://localhost:8765/')
[[ "$ep" == 'http://localhost:8765/' ]] \
    && pass "endpoint: loopback-only bind keeps localhost" \
    || fail "endpoint loopback: [$ep]"
# Different external port must not bleed onto this URL's port.
printf 'LISTEN 0 4096 0.0.0.0:9999 0.0.0.0:*\n' > "$ROOT/ss.out"
SVC_LISTEN_FRESH=0
ep=$(svc_endpoint 'curl -fsS http://localhost:8765/')
[[ "$ep" == 'http://localhost:8765/' ]] \
    && pass "endpoint: unrelated external port leaves URL untouched" \
    || fail "endpoint port-mismatch: [$ep]"
rm -f "$ROOT/ss.out"
SVC_LISTEN_FRESH=0

# --- #1144: the DETAIL cell stops being a property of how a healthcheck is
# --- SPELLED, and becomes a property of the SERVICE.
#
# Before this, svc_endpoint derived the cell ENTIRELY from the healthcheck
# COMMAND TEXT, so the better probe lost: an inline `curl … http://…` rendered a
# copy-pasteable URL while a SCRIPT healthcheck — the one you must write when the
# endpoint is auth-gated, or when one probe asserts several properties — rendered
# `-`, indistinguishable from a service that has no endpoint at all. Both arms
# are asserted here: the URL case must not regress, and the script case must work.
EPWD="$ROOT/epsvc"; mkdir -p "$EPWD/.deploy"

# (a) the pre-fix state, preserved where there is genuinely nothing to show.
[[ "$(svc_endpoint './tools/healthcheck.sh' "$EPWD")" == '-' ]] \
    && pass "endpoint: script healthcheck with NO declaration still shows '-'" \
    || fail "endpoint script-nodecl: [$(svc_endpoint './tools/healthcheck.sh' "$EPWD")]"

# (b) the fix: the service declares its own endpoint and the script probe keeps it.
printf 'https://example.org:8443/app/\n' > "$EPWD/.deploy/endpoint"
ep=$(svc_endpoint './tools/healthcheck.sh' "$EPWD")
[[ "$ep" == 'https://example.org:8443/app/' ]] \
    && pass "endpoint: script healthcheck reads <workdir>/.deploy/endpoint" \
    || fail "endpoint declared: [$ep]"

# (c) NO REGRESSION. A healthcheck that already names a URL still wins, so every
#     cell that rendered correctly before this change is byte-identical after it.
ep=$(svc_endpoint 'curl -fsS http://localhost:8765/' "$EPWD")
[[ "$ep" == 'http://localhost:8765/' ]] \
    && pass "endpoint: a healthcheck URL still wins over the declaration" \
    || fail "endpoint precedence: [$ep]"

# (d) the declaration goes through the SAME external-bind rewrite, or the cell is
#     not copy-pasteable — which is the only reason the cell is worth anything.
printf 'http://localhost:8767/ui\n' > "$EPWD/.deploy/endpoint"
printf 'LISTEN 0 4096 0.0.0.0:8767 0.0.0.0:*\n' > "$ROOT/ss.out"
SVC_LISTEN_FRESH=0
ep=$(svc_endpoint './tools/healthcheck.sh' "$EPWD")
[[ "$ep" == 'http://host.example.org:8767/ui' ]] \
    && pass "endpoint: a declared endpoint gets the external-bind FQDN rewrite" \
    || fail "endpoint declared-rewrite: [$ep]"
rm -f "$ROOT/ss.out"; SVC_LISTEN_FRESH=0

# (e) SHAPE, not non-emptiness. These bytes come from a file outside this repo
#     and land in a terminal render; an emptiness check would pass ANSI escapes.
bad_ok=1
for bad in "$(printf '\033[31mEVIL\033[0m')" 'ftp://example.org/x' 'not a url' '' '   '; do
    printf '%s\n' "$bad" > "$EPWD/.deploy/endpoint"
    [[ "$(svc_endpoint './tools/healthcheck.sh' "$EPWD")" == '-' ]] || { bad_ok=0; break; }
done
(( bad_ok )) \
    && pass "endpoint: a declaration that is not URL-shaped is REFUSED, not printed" \
    || fail "endpoint bad-declaration accepted: [$bad]"

# (f) read from the SERVICE's workdir, never the cockpit's cwd — a future
#     refactor that reaches for \$PWD would render one service's URL for another.
printf 'https://wrong.example.org/\n' > "$ROOT/.deploy-cwd-decoy"
mkdir -p "$ROOT/.deploy" && printf 'https://cwd.example.org/\n' > "$ROOT/.deploy/endpoint"
( cd "$ROOT" && [[ "$(svc_endpoint './tools/healthcheck.sh' "$EPWD")" == '-' ]] ) \
    && pass "endpoint: the declaration is the SERVICE's, not the cockpit's cwd" \
    || fail "endpoint cwd-leak: cockpit cwd .deploy/endpoint was used"
rm -rf "$ROOT/.deploy" "$ROOT/.deploy-cwd-decoy"
rm -f "$EPWD/.deploy/endpoint"

# (g) the one-argument call form still behaves exactly as it did — the workdir
#     parameter is additive, so nothing that calls svc_endpoint the old way moves.
[[ "$(svc_endpoint 'curl -fsS http://localhost:8765/')" == 'http://localhost:8765/' ]] \
 && [[ "$(svc_endpoint 'test -f x')" == '-' ]] \
    && pass "endpoint: the 1-arg call form is unchanged (workdir is additive)" \
    || fail "endpoint 1-arg regression"

[[ "$(svc_supervisor ghost 'echo x')" == '-' ]] \
    && pass "supervisor: no pidfile -> '-'" \
    || fail "supervisor no-pidfile: $(svc_supervisor ghost 'echo x')"
sleep 300 &
HELPER_PID=$!
echo "$HELPER_PID" > "$(svc_pidfile sleeper)"
# Wait for the child to actually exec `sleep`: between bash's fork and
# the execve, /proc/PID/cmdline still shows the forking bash, so an
# immediate svc_supervisor call reads a cmdline without "sleep" and
# reports `stale` (~4% of immediate reads under parallel-suite load).
# Poll-until with a hard deadline; 15 s is orders of magnitude beyond
# any observed fork-to-exec latency, so a timeout means a real bug.
_exec_deadline=$(( SECONDS + 15 ))
until [[ "$(tr '\0' ' ' < "/proc/$HELPER_PID/cmdline" 2>/dev/null)" == *sleep* ]]; do
    (( SECONDS >= _exec_deadline )) && break
    sleep 0.05
done
sup=$(svc_supervisor sleeper 'sleep 300')
[[ "$sup" == "pid:$HELPER_PID" ]] \
    && pass "supervisor: live + cmdline-matched -> pid:N" \
    || fail "supervisor live: [$sup]"
kill "$HELPER_PID" 2>/dev/null; wait "$HELPER_PID" 2>/dev/null
sleep 0.2
sup=$(svc_supervisor sleeper 'sleep 300')
[[ "$sup" == 'stale' ]] \
    && pass "supervisor: dead pid -> stale" \
    || fail "supervisor stale: [$sup]"
# Health-aware cell: the SAME dead record must read `orphan` when the
# healthcheck passes (the daemon outlived its supervisor) and `stale` only
# when the service is DOWN too — never a word that contradicts STATUS.
sup=$(svc_supervisor sleeper 'sleep 300' UP)
[[ "$sup" == 'orphan' ]] \
    && pass "supervisor: dead pid + healthy -> orphan" \
    || fail "supervisor orphan: [$sup]"
sup=$(svc_supervisor sleeper 'sleep 300' DOWN)
[[ "$sup" == 'stale' ]] \
    && pass "supervisor: dead pid + DOWN -> stale" \
    || fail "supervisor stale/down: [$sup]"
# An absent record is never an orphan, whatever the health verdict says.
[[ "$(svc_supervisor ghost 'echo x' UP)" == '-' ]] \
    && pass "supervisor: no pidfile stays '-' even when healthy" \
    || fail "supervisor absent/UP: $(svc_supervisor ghost 'echo x' UP)"
# The underlying primitive distinguishes absent from stale — the split the
# watcher's inconsistency detector depends on.
[[ "$(_recover_supervisor_state ghost 'echo x')" == 'absent' ]] \
    && pass "primitive: no pidfile -> absent" \
    || fail "primitive absent: $(_recover_supervisor_state ghost 'echo x')"
[[ "$(_recover_supervisor_state sleeper 'sleep 300')" == stale:* ]] \
    && pass "primitive: dead pid -> stale:<pid>" \
    || fail "primitive stale: $(_recover_supervisor_state sleeper 'sleep 300')"
# The sleeper is dead and reaped; clear the var so cleanup_case can't
# re-signal a recycled PID.
HELPER_PID=""
unset NEXUS_ROOT
cleanup_case

# --- Case 5: status verb ------------------------------------------------------
echo '=== case 5: status — pinned core rows + registry rows, plain when piped ==='
build_case status
seed_healthy_watcher
echo orchestrator >> "$WINDOWS"
touch "$ROOT/monitor/.state/orchestrator-heartbeat"
mkdir -p "$ROOT/wd-up" "$ROOT/wd-down"
reg_line svc-up   "$ROOT/wd-up"   './w.sh' 'true'  >  "$REG"
reg_line svc-down "$ROOT/wd-down" './w.sh' 'false' >> "$REG"
run_svc status
[[ $RC == 0 ]] && pass "status exits 0" || fail "status rc=$RC"
grep -qE '^ 0  watcher .*UP' "$ROOT/out" \
    && pass "watcher pinned as row 0, UP" \
    || fail "watcher row missing/not UP: $(grep watcher "$ROOT/out")"
grep -qE '^ -  orchestrator .*UP .*watcher' "$ROOT/out" \
    && pass "orchestrator pinned, UP, supervised-by-watcher" \
    || fail "orchestrator row: $(grep orchestrator "$ROOT/out")"
# your-org/nexus-code#1548 row E: a FRESH expiry row turns the orchestrator row
# LOGGED-OUT with the remedy in the detail; a STALE row (the watcher stopped
# looking) does not — the same staleness the liveness gate applies.
_now=$(date +%s)
printf '%s\t%s\n' "$(( _now - 3000 ))" "$_now" > "$ROOT/monitor/.state/auth-expired.tsv"
run_svc status
grep -qE '^ -  orchestrator .*LOGGED-OUT .*run /login' "$ROOT/out" \
    && pass "a fresh auth-expired row renders LOGGED-OUT with the remedy (was: green UP for 7 h on 2026-09-17)" \
    || fail "logged-out row: $(grep orchestrator "$ROOT/out")"
printf '%s\t%s\n' "$(( _now - 3000 ))" "$(( _now - 1200 ))" > "$ROOT/monitor/.state/auth-expired.tsv"
run_svc status
grep -qE '^ -  orchestrator .*UP .*watcher' "$ROOT/out" \
    && pass "a STALE auth-expired row (last observed 1200 s ago > 600 s) does not paint LOGGED-OUT" \
    || fail "stale row: $(grep orchestrator "$ROOT/out")"
rm -f "$ROOT/monitor/.state/auth-expired.tsv"
grep -qE 'svc-up .*UP' "$ROOT/out" && grep -qE 'svc-down .*DOWN' "$ROOT/out" \
    && pass "registry rows show UP/DOWN per healthcheck" \
    || fail "service rows: $(cat "$ROOT/out")"
if grep -q $'\033' "$ROOT/out"; then
    fail "piped status contains ANSI escapes"
else
    pass "piped status is plain (no ANSI escapes)"
fi
cleanup_case

# --- Cases 6+7: start / stop lifecycle -----------------------------------------
echo '=== cases 6+7: start launches headless once; stop kills the group ==='
build_case lifecycle
mkdir -p "$ROOT/wd-s"
make_fake_wrapper "$ROOT/wd-s" wrapper.sh "$ROOT/wd-s/marker"
# Healthcheck = "the wrapper's recorded pid is alive": fails before the
# first start (no marker) and goes down WITH the process group, so a
# clean stop exits 0.
hc="kill -0 \$(awk '{print \$2}' marker 2>/dev/null)"
reg_line5 svc-s "$ROOT/wd-s" './wrapper.sh' "$hc" "$ROOT/wd-s/s.log" > "$REG"

run_svc start svc-s
[[ $RC == 0 ]] && pass "start: rc 0" || fail "start rc=$RC err=$(cat "$ROOT/err")"
sleep 1
[[ -f "$ROOT/wd-s/marker" ]] \
    && pass "start: wrapper really ran (marker)" || fail "start: no marker"
pf=$(svc_pidfile svc-s)
[[ -f "$pf" ]] && read -r spid < "$pf" || spid=''
[[ "$spid" =~ ^[0-9]+$ ]] && kill -0 "$spid" 2>/dev/null \
    && pass "start: live supervisor pidfile ($spid)" \
    || fail "start: pidfile/pid bad: [$spid]"
grep -q 'relaunched' "$ROOT/err" \
    && pass "start: outcome reported" || fail "start: $(cat "$ROOT/err")"

run_svc start svc-s
grep -qE 'healthy|supervisor-alive' "$ROOT/err" \
    && pass "start twice: idempotent (no double-launch)" \
    || fail "second start: $(cat "$ROOT/err")"
read -r spid2 < "$pf"
[[ "$spid2" == "$spid" ]] \
    && pass "start twice: pidfile unchanged" \
    || fail "pidfile changed: $spid -> $spid2"

run_svc stop svc-s
[[ $RC == 0 ]] && pass "stop: rc 0" || fail "stop rc=$RC err=$(cat "$ROOT/err")"
sleep 0.3
kill -0 "$spid" 2>/dev/null \
    && fail "stop: supervisor $spid still alive" \
    || pass "stop: supervisor process gone"
[[ -f "$pf" ]] && fail "stop: pidfile not removed" || pass "stop: pidfile removed"

grep -q 'WARNING' "$ROOT/err" \
    && fail "stop: spurious daemonized-child WARNING on a clean stop" \
    || pass "stop: clean (healthcheck went down with the group)"

run_svc stop svc-s
[[ $RC == 0 ]] && grep -q 'nothing to stop' "$ROOT/err" \
    && pass "stop twice: benign no-op" \
    || fail "second stop: rc=$RC err=$(cat "$ROOT/err")"

# Warning path: a healthcheck that survives the group kill (here a
# leftover marker file standing in for a daemonized child) must be
# flagged loudly and exit nonzero.
mkdir -p "$ROOT/wd-w"
make_fake_wrapper "$ROOT/wd-w" wrapper.sh "$ROOT/wd-w/marker"
reg_line5 svc-w "$ROOT/wd-w" './wrapper.sh' "test -f '$ROOT/wd-w/marker'" "$ROOT/wd-w/w.log" >> "$REG"
run_svc start svc-w
sleep 1
run_svc stop svc-w
[[ $RC == 1 ]] && grep -q 'WARNING' "$ROOT/err" \
    && pass "stop: persistent healthcheck -> WARNING + rc 1" \
    || fail "warning path: rc=$RC err=$(cat "$ROOT/err")"
cleanup_case

# --- Case 8: watcher verbs delegate to launcher.sh -----------------------------
echo '=== case 8: start/restart watcher -> launcher.sh (bare / --replace) ==='
build_case watcherverbs
run_svc start watcher
[[ $RC == 0 ]] && [[ -f "$LAUNCHER_CALLS" ]] \
    && pass "start watcher: launcher invoked" \
    || fail "start watcher: rc=$RC calls=$(cat "$LAUNCHER_CALLS" 2>/dev/null)"
: > "$LAUNCHER_CALLS"
run_svc restart watcher
grep -q -- '--replace' "$LAUNCHER_CALLS" \
    && pass "restart watcher: launcher --replace" \
    || fail "restart watcher: $(cat "$LAUNCHER_CALLS" 2>/dev/null)"
cleanup_case

# --- Case 9: up delegates to bootstrap-recover ----------------------------------
echo '=== case 9: up — dead watcher => launcher invoked, status table follows ==='
build_case up
# No heartbeat at all -> watcher unhealthy -> recover_watcher fires the
# launcher stub. Empty registry -> services half degrades gracefully.
run_svc up
[[ $RC == 0 ]] && pass "up: rc 0" || fail "up rc=$RC err=$(cat "$ROOT/err")"
[[ -f "$LAUNCHER_CALLS" ]] \
    && pass "up: dead watcher relaunched via launcher" \
    || fail "up: launcher never invoked"
grep -qE '^ 0  watcher' "$ROOT/out" \
    && pass "up: ends with the status table" \
    || fail "up: no status table: $(cat "$ROOT/out")"
cleanup_case

# --- Case 9b: up --no-services — core only, zero services; bad combo fails ----
echo '=== case 9b: up --no-services — core only + bad-combo propagation ==='
build_case upns
mkdir -p "$ROOT/svcA"
# An unhealthy registered service that a FULL up would relaunch.
cat > "$ROOT/svcA/run.sh" <<'EOF'
#!/usr/bin/env bash
echo up > started
while true; do sleep 1; done
EOF
chmod +x "$ROOT/svcA/run.sh"
reg_line svcA "$ROOT/svcA" './run.sh' 'false' > "$REG"
run_svc up --no-services
[[ $RC == 0 ]] && pass "up --no-services: rc 0" \
    || fail "up --no-services rc=$RC err=$(cat "$ROOT/err")"
[[ -f "$LAUNCHER_CALLS" ]] \
    && pass "up --no-services: dead watcher still relaunched (core)" \
    || fail "up --no-services: launcher never invoked"
if [[ ! -f "$ROOT/monitor/.state/services/svcA.pid" && ! -f "$ROOT/svcA/started" ]]; then
    pass "up --no-services: registered service NOT launched"
else
    fail "up --no-services launched svcA: $(ls "$ROOT/monitor/.state/services" 2>/dev/null)"
fi
run_svc up --no-services --services-only
[[ $RC == 1 ]] && grep -q 'bootstrap-recover.sh failed' "$ROOT/err" \
    && pass "up: conflicting flags propagate as a hard failure" \
    || fail "bad combo: rc=$RC err=$(cat "$ROOT/err")"
cleanup_case

# --- Case 10: refusals ----------------------------------------------------------
echo '=== case 10: unknown service + orchestrator verbs refuse with guidance ==='
build_case refusals
reg_line svcA "$ROOT" 'echo a' 'true' > "$REG"
run_svc start nope
[[ $RC == 1 ]] && grep -q "unknown service 'nope'" "$ROOT/err" \
    && pass "start unknown: rc 1 + names the registry" \
    || fail "start unknown: rc=$RC err=$(cat "$ROOT/err")"
run_svc stop orchestrator
[[ $RC == 1 ]] && grep -q 'watcher-managed' "$ROOT/err" \
    && pass "stop orchestrator: redirected to the watcher" \
    || fail "stop orchestrator: rc=$RC err=$(cat "$ROOT/err")"
run_svc logs
[[ $RC == 1 ]] && grep -q 'usage' "$ROOT/err" \
    && pass "logs without name: usage error" \
    || fail "bare logs: rc=$RC err=$(cat "$ROOT/err")"
cleanup_case

# --- Case 11: logs tails the resolved logfile ------------------------------------
echo '=== case 11: logs — tails the registry-resolved logfile ==='
build_case logs
mkdir -p "$ROOT/wd-l"
printf 'hello-from-the-log\n' > "$ROOT/wd-l/custom.log"
reg_line5 svc-l "$ROOT/wd-l" './w.sh' 'true' 'custom.log' > "$REG"
PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    timeout 2 bash "$SVC" logs svc-l >"$ROOT/out" 2>"$ROOT/err"
rc=$?
grep -q 'hello-from-the-log' "$ROOT/out" && [[ $rc == 124 ]] \
    && pass "logs: tail -F on the relative-resolved 5th-field logfile" \
    || fail "logs: rc=$rc out=$(cat "$ROOT/out") err=$(cat "$ROOT/err")"
run_svc logs watcher
[[ $RC == 1 ]] && grep -q 'logfile not found' "$ROOT/err" \
    && pass "logs watcher: generic missing-logfile error (no migration special-casing)" \
    || fail "logs watcher: rc=$RC err=$(cat "$ROOT/err")"
# Watcher dual-tail: at scheduler handoff the live activity lands in
# watcher-scheduler.jsonl, not watcher.log — `logs watcher` must tail
# BOTH so a frozen startup log never reads as a dead watcher.
printf 'startup-sweep-line\n' > "$ROOT/monitor/.state/watcher.log"
printf '{"ts":"now","task":"heartbeat","rc":0}\n' \
    > "$ROOT/monitor/.state/watcher-scheduler.jsonl"
PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    timeout 2 bash "$SVC" logs watcher >"$ROOT/out" 2>"$ROOT/err"
if grep -q 'startup-sweep-line' "$ROOT/out" \
   && grep -q '"task":"heartbeat"' "$ROOT/out"; then
    pass "logs watcher: scheduler jsonl tailed alongside the startup log"
else
    fail "watcher dual-tail: out=$(cat "$ROOT/out") err=$(cat "$ROOT/err")"
fi
# A labsh service's workdir carries the server's own log — `logs` must
# tail it alongside the wrapper log (that's where the tokened URL is).
mkdir -p "$ROOT/wd-l/.jupyter"
printf 'hello-from-the-server-log\n' > "$ROOT/wd-l/.jupyter/labsh.bg.log"
PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    timeout 2 bash "$SVC" logs svc-l >"$ROOT/out" 2>"$ROOT/err"
if grep -q 'hello-from-the-log' "$ROOT/out" \
   && grep -q 'hello-from-the-server-log' "$ROOT/out"; then
    pass "logs: jupyter server log tailed alongside the wrapper log"
else
    fail "logs dual-tail: out=$(cat "$ROOT/out") err=$(cat "$ROOT/err")"
fi
cleanup_case

# --- Case 12: advertised jupyterlab (virtual row) --------------------------
echo '=== case 12: advertised jupyterlab — DOWN row, labsh-aware hint, live-row-wins, never recovered ==='
build_case advertise
mkdir -p "$ROOT/wd-x"
reg_line svc-x "$ROOT/wd-x" './w.sh' 'true' > "$REG"

# (a) labsh present (stub in $BIN guarantees it regardless of host):
#     advertised DOWN row + activate hint.
printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/labsh"; chmod +x "$BIN/labsh"
run_svc status
[[ $RC == 0 ]] && grep -qE '^ -  jupyterlab +DOWN' "$ROOT/out" \
    && pass "advertise: virtual DOWN row shown when no registry row exists" \
    || fail "advertise row: rc=$RC $(grep jupyter "$ROOT/out")"
grep -q 'jupyter-up.sh --root' "$ROOT/out" \
    && pass "advertise: labsh present -> activate hint" \
    || fail "activate hint missing: $(cat "$ROOT/out")"

# (b) labsh absent: minimal PATH (fixture bin + system dirs) excludes
#     any user-installed labsh. The row must still render (display-only,
#     never executes labsh) and the hint must point at the installer.
rm -f "$BIN/labsh"
PATH="$(th_hermetic_path "$BIN:/usr/bin:/bin" "$ROOT")" NEXUS_ROOT="$ROOT" \
    bash "$SVC" status >"$ROOT/out" 2>"$ROOT/err"
rc=$?
[[ $rc == 0 ]] && grep -qE '^ -  jupyterlab +DOWN' "$ROOT/out" \
    && pass "advertise: renders without labsh on PATH (display-only)" \
    || fail "labsh-absent render: rc=$rc err=$(cat "$ROOT/err")"
if grep -q 'install-labsh.sh' "$ROOT/out" && ! grep -q 'jupyter-up.sh --root' "$ROOT/out"; then
    pass "advertise: labsh absent -> install hint, not activate"
else
    fail "install hint: $(cat "$ROOT/out")"
fi

# (c) live row wins: a real jupyterlab registry row suppresses the
#     advertisement — exactly one jupyterlab line, showing UP.
reg_line jupyterlab "$ROOT/wd-x" './w.sh' 'true' >> "$REG"
run_svc status
n=$(grep -c 'jupyterlab' "$ROOT/out")
if grep -qE 'jupyterlab +UP' "$ROOT/out" && [[ "$n" == 1 ]]; then
    pass "advertise: real registry row wins — single UP row, no virtual duplicate"
else
    fail "suppression: count=$n rows=$(grep jupyter "$ROOT/out")"
fi

# (d) no auto-start: with the jupyter row gone again, recovery iterates
#     ONLY real registry rows — it never sees the advertised entry and
#     never launches or pidfiles it.
reg_line svc-x "$ROOT/wd-x" './w.sh' 'true' > "$REG"
PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    bash "$ROOT/monitor/bootstrap-recover.sh" --services-only >"$ROOT/rout" 2>&1
grep -q 'services: 1 registered' "$ROOT/rout" \
    && pass "recover: counts only the real registry row" \
    || fail "recover count: $(cat "$ROOT/rout")"
if ! grep -q 'jupyterlab' "$ROOT/rout" \
   && [[ ! -f "$(svc_pidfile jupyterlab)" ]]; then
    pass "recover: advertised row invisible to recovery — no auto-start, no pidfile"
else
    fail "recovery touched the advertised row: $(cat "$ROOT/rout")"
fi

# (e) verbs on the dormant capability redirect to activation, not
#     "unknown service".
run_svc start jupyterlab
[[ $RC == 1 ]] && grep -q 'jupyter-up.sh --root' "$ROOT/err" \
    && pass "start jupyterlab (unregistered): redirects to activation" \
    || fail "start redirect: rc=$RC err=$(cat "$ROOT/err")"
cleanup_case

# --- Case 13: DETAIL — tokened jupyter URL when UP, fallbacks, no WINDOW ---------
echo '=== case 13: DETAIL — tokened URL for UP labsh services; WINDOW column gone ==='
build_case detail
# Deterministic sockets/hostname (same scheme as cases 1-4): ss replays
# $ROOT/ss.out, hostname is fixed — run_svc puts $BIN first on PATH.
printf '#!/usr/bin/env bash\ncat "%s" 2>/dev/null\nexit 0\n' "$ROOT/ss.out" > "$BIN/ss"
printf '#!/usr/bin/env bash\necho host.example.org\n' > "$BIN/hostname"
chmod +x "$BIN/ss" "$BIN/hostname"
mkdir -p "$ROOT/wd-j/.jupyter"
printf 'PORT=9755\nSCHEME=http\n' > "$ROOT/wd-j/.jupyter/labsh-service.env"
printf 'sekrit-token\n' > "$ROOT/wd-j/.jupyter/token"
printf 'LISTEN 0 4096 0.0.0.0:9755 0.0.0.0:*\n' > "$ROOT/ss.out"
reg_line jupyterlab "$ROOT/wd-j" './w.sh' 'true' > "$REG"

run_svc status
# The token itself is NEVER rendered (2026-10-12: it was copied into every
# agent transcript that ran status); the cell names the 0600 file that keeps
# the full URL. test-svc-url-redact.sh owns that contract in depth.
grep -qE 'jupyterlab +UP .*http://host\.example\.org:9755/lab\?token=<redacted: see .*/services/jupyterlab\.url>$' "$ROOT/out" \
    && ! grep -q 'sekrit-token' "$ROOT/out" "$ROOT/err" \
    && grep -qF 'http://host.example.org:9755/lab?token=sekrit-token' "$ROOT/monitor/.state/services/jupyterlab.url" \
    && pass "detail: UP labsh service shows the FQDN URL, token redacted to its 0600 file" \
    || fail "tokened detail: $(grep jupyterlab "$ROOT/out")"
grep -q 'WINDOW' "$ROOT/out" \
    && fail "WINDOW column still rendered" \
    || pass "detail: WINDOW column removed"
grep -q 'DETAIL' "$ROOT/out" \
    && pass "detail: DETAIL header still present" \
    || fail "DETAIL header missing: $(head -4 "$ROOT/out")"

# Loopback-only bind keeps localhost in the URL (token still shown).
printf 'LISTEN 0 4096 127.0.0.1:9755 0.0.0.0:*\n' > "$ROOT/ss.out"
run_svc status
grep -q 'http://localhost:9755/lab?token=<redacted: see ' "$ROOT/out" \
    && pass "detail: loopback bind keeps localhost host" \
    || fail "loopback detail: $(grep jupyterlab "$ROOT/out")"

# No token resolvable -> bare URL, never an error.
rm -f "$ROOT/wd-j/.jupyter/token"
printf 'LISTEN 0 4096 0.0.0.0:9755 0.0.0.0:*\n' > "$ROOT/ss.out"
run_svc status
[[ $RC == 0 ]] && grep -qE 'jupyterlab +UP .*http://host\.example\.org:9755/lab$' "$ROOT/out" \
    && pass "detail: missing token degrades to the bare URL" \
    || fail "bare-url fallback: rc=$RC $(grep jupyterlab "$ROOT/out")"

# DOWN service -> generic endpoint fallback, no URL leak.
printf 'sekrit-token\n' > "$ROOT/wd-j/.jupyter/token"
reg_line jupyterlab "$ROOT/wd-j" './w.sh' 'false' > "$REG"
run_svc status
if grep -qE 'jupyterlab +DOWN' "$ROOT/out" && ! grep -q 'token=' "$ROOT/out"; then
    pass "detail: DOWN service falls back (no stale URL/token shown)"
else
    fail "down fallback: $(grep jupyterlab "$ROOT/out")"
fi

# Malformed env file (no numeric port) -> fallback, exit 0.
printf 'PORT=bogus\n' > "$ROOT/wd-j/.jupyter/labsh-service.env"
reg_line jupyterlab "$ROOT/wd-j" './w.sh' 'true' > "$REG"
run_svc status
[[ $RC == 0 ]] && ! grep -q 'token=' "$ROOT/out" \
    && pass "detail: unparsable port never errors the cockpit" \
    || fail "malformed env: rc=$RC $(grep jupyterlab "$ROOT/out")"
cleanup_case

# --- Case 14: height-aware priority rendering + paging ----------------------
echo '=== case 14: height budget — core+DOWN always visible, healthy rows page, status verb unbudgeted ==='
build_case overflow
PATH="$BIN:$PATH"
export NEXUS_ROOT="$ROOT"
mkdir -p "$ROOT/wd"
# 30 rows, two DOWN (05/17), plus a real jupyterlab row whose tokened
# URL (~113 chars) wraps at 100 cols — the wrap must be priced in.
{
    for i in $(seq -w 1 30); do
        hc=true; [[ "$i" == 05 || "$i" == 17 ]] && hc=false
        reg_line "svc$i" "$ROOT/wd" 'echo noop' "$hc"
    done
    reg_line jupyterlab "$ROOT/wd-jl" 'echo noop' 'true'
} > "$REG"
mkdir -p "$ROOT/wd-jl/.jupyter"
printf 'PORT=58888\nSCHEME=http\n' > "$ROOT/wd-jl/.jupyter/labsh-service.env"
printf 'a%.0s' $(seq 64) > "$ROOT/wd-jl/.jupyter/token"
# Deterministic sockets/hostname (same scheme as cases 1-4/13): the
# REAL host may have 58888 bound externally, which would rewrite the
# URL's host and break the token assertion below.
printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/ss"
printf '#!/usr/bin/env bash\necho host.example.org\n' > "$BIN/hostname"
chmod +x "$BIN/ss" "$BIN/hostname"
# shellcheck source=/dev/null
source "$SVC"   # re-source against this fixture's NEXUS_ROOT
# Colour off regardless of how the test itself is run: a TTY-attached
# run would colorize the sourced renderer and break the row regexes.
C_G='' C_R='' C_Y='' C_DIM='' C_B='' C_0=''

# line_cost unit: wrap pricing at the budget's width.
TERM_COLS=100
line_cost "$(printf 'x%.0s' $(seq 113))"
[[ "$COST" == 2 ]] \
    && pass "line_cost: 113 chars at 100 cols -> 2 physical lines" \
    || fail "line_cost wrap: COST=$COST"
line_cost 'short line'
[[ "$COST" == 1 ]] \
    && pass "line_cost: short line -> 1" || fail "line_cost short: COST=$COST"

# Budgeted dashboard frame: 25x100 pane. render_status output captured
# in a subshell, so page state is asserted via the rendered text.
load_services
INPLACE=1 SVC_ROWS=25 SVC_COLS=100
frame=$(render_status)
grep -qE ' 0  watcher .*DOWN' <<<"$frame" \
    && pass "budget: watcher core row visible on page 1" \
    || fail "watcher row hidden: $frame"
grep -qE ' -  orchestrator .*DOWN' <<<"$frame" \
    && pass "budget: orchestrator core row visible on page 1" \
    || fail "orchestrator row hidden"
if grep -qE 'svc05 +DOWN' <<<"$frame" && grep -qE 'svc17 +DOWN' <<<"$frame"; then
    pass "budget: BOTH unhealthy rows pinned on page 1"
else
    fail "DOWN rows not pinned: $(grep -E 'svc(05|17)' <<<"$frame")"
fi
grep -qE '\+[0-9]+ more UP — page 1/[0-9]+ \(n next, p prev\)' <<<"$frame" \
    && pass "budget: explicit +N more / page X/Y indicator" \
    || fail "indicator missing: $(tail -3 <<<"$frame")"
# Frame height honors the pane: physical lines (logical + wraps at 100
# cols) must leave PROMPT_RESERVE rows free.
phys=0
while IFS= read -r ln; do
    w=${#ln}; (( w <= 100 )) && phys=$(( phys + 1 )) \
        || phys=$(( phys + (w + 99) / 100 ))
done <<<"$frame"
(( phys <= 23 )) \
    && pass "budget: frame is $phys physical lines <= 23 (25-row pane minus prompt reserve)" \
    || fail "frame overflows the pane: $phys physical lines"

# Page 2 swaps the healthy slice but keeps every problem row pinned.
SVC_PAGE=2
frame2=$(render_status)
if grep -qE 'svc05 +DOWN' <<<"$frame2" && grep -qE 'svc17 +DOWN' <<<"$frame2" \
   && grep -qE ' 0  watcher .*DOWN' <<<"$frame2"; then
    pass "paging: core + DOWN rows still visible on page 2"
else
    fail "page 2 dropped a problem row"
fi
grep -q 'page 2/' <<<"$frame2" \
    && pass "paging: indicator shows page 2" \
    || fail "page 2 indicator: $(tail -3 <<<"$frame2")"
p1=$(grep -oE 'svc[0-9]+ +UP' <<<"$frame" | head -1)
p2=$(grep -oE 'svc[0-9]+ +UP' <<<"$frame2" | head -1)
[[ -n "$p1" && -n "$p2" && "$p1" != "$p2" ]] \
    && pass "paging: page 2 shows a different healthy slice ($p1 -> $p2)" \
    || fail "healthy slice unchanged across pages: [$p1] [$p2]"

# Out-of-range page clamps to the last page instead of erroring.
SVC_PAGE=99
frame3=$(render_status)
last=$(grep -oE 'page [0-9]+/[0-9]+' <<<"$frame3" | head -1)
[[ "$last" =~ ^page\ ([0-9]+)/([0-9]+)$ && "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]] \
    && pass "paging: SVC_PAGE=99 clamps to the last page ($last)" \
    || fail "clamp: [$last]"
# The tokened URL lives on the last page, full and untruncated.
grep -q 'token=' <<<"$frame3" \
    && grep -qF "http://localhost:58888/lab?token=<redacted: see $STATE_DIR/services/jupyterlab.url>" <<<"$frame3" \
    && ! grep -qF "$(cat "$ROOT/wd-jl/.jupyter/token")" <<<"$frame3" \
    && pass "paging: full tokened URL untruncated on its page" \
    || fail "tokened URL truncated/missing on last page"

# Loud mode: unhealthy alone overflow a tiny pane -> red-channel
# indicator names the hidden unhealthy count (never silent).
SVC_PAGE=1 SVC_ROWS=12
{
    for i in $(seq -w 1 20); do
        reg_line "down$i" "$ROOT/wd" 'echo noop' 'false'
    done
} > "$REG"
load_services
frame4=$(render_status)
grep -qE '! [0-9]+ unhealthy \+ [0-9]+ healthy hidden — page 1/[0-9]+' <<<"$frame4" \
    && pass "loud mode: hidden unhealthy rows announced explicitly" \
    || fail "loud indicator missing: $(tail -3 <<<"$frame4")"
grep -qE 'down01 +DOWN' <<<"$frame4" \
    && pass "loud mode: unhealthy rows page from page 1 (first DOWN visible)" \
    || fail "loud mode page 1: $frame4"
INPLACE=0; unset SVC_ROWS SVC_COLS; SVC_PAGE=1

# Non-TTY `status` (scripts/agents) stays unbudgeted: full table, no
# pagination markers, even against the 31-row registry.
{
    for i in $(seq -w 1 30); do
        hc=true; [[ "$i" == 05 || "$i" == 17 ]] && hc=false
        reg_line "svc$i" "$ROOT/wd" 'echo noop' "$hc"
    done
    reg_line jupyterlab "$ROOT/wd-jl" 'echo noop' 'true'
} > "$REG"
run_svc status
# 31 registry rows (svc01-30 + jupyterlab) + 3 pinned core rows (watcher,
# watcher-sup, orchestrator) = 34. The watcher-sup row is the
# watcher-supervision core row (its name matches the `watcher` alternative).
n_rows=$(grep -cE '^ [0-9-]+ +(svc|jupyterlab|watcher|orchestrator)' "$ROOT/out")
[[ $RC == 0 && "$n_rows" == 34 ]] \
    && pass "status verb: all 34 rows printed, no height budget" \
    || fail "status rows: rc=$RC n=$n_rows"
if grep -qE 'page [0-9]+/|more UP|hidden' "$ROOT/out"; then
    fail "status verb: pagination markers leaked into non-TTY output"
else
    pass "status verb: no pagination markers when piped"
fi
unset NEXUS_ROOT
cleanup_case

# --- Case 15: wrong-launch guard + empty-arg footgun (issue #203 revision) -------
#
# (a) `svc.sh ""` (an empty variable expanding into the verb slot) must
#     die loudly instead of silently starting the cockpit.
# (b) Cockpit invoked from a pane inside the window named
#     monitor.target_window → renamed off + refused (exit 4).
# (c) Cockpit refused when a live peer cockpit pane exists (exit 4).
# (d) Legitimate first cockpit (no peer, own window not the target, or
#     indeterminate probes) proceeds — piped no-arg renders once, rc 0.
echo
echo '=== case 15: wrong-launch guard + empty-arg footgun ==='
build_case guard

# Richer tmux stub: display-message serves pane→window mapping from
# files; list-panes -a serves a canned pane table; list-panes -t <win>
# serves a per-window table; rename-window is recorded.
PANES_ALL="$ROOT/panes-all.txt"        # pane_id|pane_pid|win_id|win_name
PANES_OWN="$ROOT/panes-own.txt"        # pane pids of the own window
OWN_PANE_PID_FILE="$ROOT/own-pane-pid"
# "<win_id>|<win_name>" — ONE source of truth for both single-field queries
# below. _nexus_self_pane_window asks for '#{window_id}' and '#{window_name}'
# separately (your-org/nexus-code#701 item A: a single multi-field format is
# what a non-UTF-8 locale mangles), so the stub must answer each on its own.
# Deriving both from this one file rather than hardcoding a parallel copy is
# deliberate — a stub that hardcodes what it claims to serve is the same
# defect class as the code under test.
OWN_WINDOW_FILE="$ROOT/own-window"
TMUX_GUARD_LOG="$ROOT/tmux-guard.log"
cat > "$BIN/tmux" <<TM
#!/usr/bin/env bash
echo "tmux \$*" >> "$TMUX_GUARD_LOG"
case "\$1" in
  list-windows) cat "$WINDOWS" 2>/dev/null ;;
  has-session)  exit 0 ;;
  display|display-message)
      fmt=""
      shift
      while (( \$# > 0 )); do
          case "\$1" in
              -p) shift ;;
              -t) shift 2 ;;
              *)  fmt="\$1"; shift ;;
          esac
      done
      _ow=\$(cat "$OWN_WINDOW_FILE" 2>/dev/null)
      case "\$fmt" in
          '#{pane_pid}')    cat "$OWN_PANE_PID_FILE" 2>/dev/null ;;
          '#{window_id}')   printf '%s\n' "\${_ow%%|*}" ;;
          '#{window_name}') printf '%s\n' "\${_ow#*|}" ;;
          *)                printf '%s\n' "\$_ow" ;;
      esac
      ;;
  list-panes)
      if [[ "\$2" == "-a" ]]; then cat "$PANES_ALL" 2>/dev/null
      else cat "$PANES_OWN" 2>/dev/null; fi
      ;;
  *) : ;;
esac
exit 0
TM
chmod +x "$BIN/tmux"

# (a) explicit empty argument dies loudly, never reaches the cockpit.
run_svc ""
[[ $RC == 1 ]] && grep -q "empty argument" "$ROOT/err" \
    && pass "empty-arg verb dies loudly (rc=1), no cockpit" \
    || fail "empty-arg: rc=$RC err=$(cat "$ROOT/err")"

# (b) own window is the target window → rename off + exit 4. The pane
# must HOST the process: pane_pid is this test shell ($$), an ancestor
# of the run_svc child.
printf '%s\n' "$$" > "$OWN_PANE_PID_FILE"
printf '@9|orchestrator\n' > "$OWN_WINDOW_FILE"
: > "$PANES_OWN"          # no orchestrator process in the window
: > "$TMUX_GUARD_LOG"
TMUX=/tmp/fake,1,1 TMUX_PANE=%0 PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    bash "$SVC" >"$ROOT/out" 2>"$ROOT/err"; RC=$?
if [[ $RC == 4 ]] && grep -q "REFUSING to run the cockpit inside the 'orchestrator' window" "$ROOT/err" \
   && grep -q "rename-window -t @9 services-misplaced" "$TMUX_GUARD_LOG"; then
    pass "cockpit in target window: renamed off + refused (rc=4)"
else
    fail "target-window guard: rc=$RC err=$(head -2 "$ROOT/err") log=$(grep rename "$TMUX_GUARD_LOG" || true)"
fi

# (b2) same, but a live orchestrator shares the window → still refused,
# but the name is the orchestrator's — NO rename.
#
# THE PRECONDITION MUST BE THE PROPERTY, NOT A PROXY (#675).
#
# This case used to be `sleep 0.1` then `[[ -r /proc/<pid>/environ ]]`,
# and it failed intermittently in CI on `dev` and on unrelated branches,
# on a different cell each time, never reproducibly in a local run:
#
#     FAIL: live-orch rename protection: rc=4 renames=1
#
# `rc=4 renames=1` says the guard REFUSED correctly but renamed anyway —
# so what broke was live-orchestrator DETECTION, not the refusal.
#
# The mechanism, measured rather than guessed. `VAR=1 sleep 30 &` forks
# first and `execve`s second, and `/proc/<pid>/environ` is materialised
# from the process image at EXEC. In the window between the two it is a
# perfectly readable snapshot of the forked *bash* — which does not
# carry the marker. So `-r` answers YES while the content answers NO.
# With no sleep at all, that window is open 258 times in 300 on this
# host (86%); `sleep 0.1` merely narrows it, and under CI load 0.1s is
# sometimes not enough. The production probe
# (`_nexus_pid_tree_has_env_marker`) requires the marker to be PRESENT,
# so it correctly reports "no orchestrator in this window", the rename
# proceeds, and the assertion fails — on whichever cell loses the race.
#
# A fixed sleep used as a synchronisation primitive is the shape that
# passes locally and fails under load. So: poll the ACTUAL property,
# with the SAME predicate production uses, bounded — and keep the
# pre-existing skip when it never becomes true, since an environ that
# is unreadable (or a kernel without /proc) is a legitimate skip and
# never a failure.
#
# Ruled OUT while diagnosing, recorded so it is not re-investigated:
# the `tr … | grep -qxF` in the production probe runs under svc.sh's
# `pipefail`, which is `#622`'s inversion shape — but a real environ is
# ~6 KB, well inside the 64 KB pipe buffer, so `tr` completes its write
# before `grep -q` exits and there is no SIGPIPE. Measured 0 inversions
# in 400 runs. `#622` is real; this site is not one of its victims.
# THE EXEC MUST HAVE LANDED (#680 skeptic F3). `/proc/<pid>/environ` is
# pre-exec a COW snapshot of the PARENT bash's initial-stack environment.
# `_respawn.sh:581` does `export NEXUS_IS_ORCHESTRATOR=1`, so when this
# suite is run BY an agent under a live orchestrator — the one context
# the operator actually runs it in — every bash it spawns already
# carries the marker, and a naive content check answers YES off the
# parent's env 35% of the time, before the child has exec'd at all.
# That would make "poll the actual property" vacuous exactly where it
# matters, replacing one proxy with another.
#
# `/proc/<pid>/comm` discriminates cleanly: immediately after fork it
# reads `bash` (pre-exec) and after exec it reads the target program.
# Requiring BOTH — comm has flipped AND the marker is present — is the
# property this case actually depends on. Capture-then-match rather
# than `tr | grep -q`, per #622 (see _lib.sh).
_orch_marker_visible() {
    local pid="$1" comm="" data=""
    [[ -r "/proc/$pid/environ" ]] || return 1
    read -r comm < "/proc/$pid/comm" 2>/dev/null || return 1
    [[ "$comm" == "sleep" ]] || return 1
    data=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null) || return 1
    [[ -n "$data" ]] || return 1
    grep -qxF 'NEXUS_IS_ORCHESTRATOR=1' <<<"$data"
}

NEXUS_IS_ORCHESTRATOR=1 sleep 30 &
GUARD_ORCH_PID=$!
# Bounded wait for the exec to land: ~5s at 0.05s granularity. Two
# orders of magnitude more headroom than the old fixed 0.1s, and it
# exits the instant the property holds, so the fast path stays fast.
_orch_wait=0
while (( _orch_wait < 100 )) && ! _orch_marker_visible "$GUARD_ORCH_PID"; do
    sleep 0.05
    _orch_wait=$(( _orch_wait + 1 ))
done
if _orch_marker_visible "$GUARD_ORCH_PID"; then
    printf '%s\n' "$GUARD_ORCH_PID" > "$PANES_OWN"
    : > "$TMUX_GUARD_LOG"
    TMUX=/tmp/fake,1,1 TMUX_PANE=%0 PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
        bash "$SVC" >"$ROOT/out" 2>"$ROOT/err"; RC=$?
    if [[ $RC == 4 ]] && ! grep -q "rename-window" "$TMUX_GUARD_LOG"; then
        pass "cockpit in target window with live orchestrator: refused, name untouched"
    else
        # The precondition held when we checked it (the marker was
        # visible), so a failure here is no longer the #675 race —
        # report the marker's state at failure time so the next reader
        # can tell a real regression from a precondition that lapsed.
        fail "live-orch rename protection: rc=$RC renames=$(grep -c rename-window "$TMUX_GUARD_LOG") marker_still_visible=$(_orch_marker_visible "$GUARD_ORCH_PID" && echo yes || echo no)"
    fi
elif [[ ! -r "/proc/$GUARD_ORCH_PID/environ" ]]; then
    # The ONLY legitimate skip: no /proc to read (a platform without it,
    # or a permissions regime that hides it). Asserts nothing about the
    # guard, and never could.
    pass "(b2) skipped: /proc environ unreadable"
else
    # TIMEOUT IS A FAILURE, NOT A SKIP (#680 skeptic F2). The first
    # version of this bounded wait fell through to `pass` when the
    # 5s budget expired — so a change that made the precondition never
    # hold would have shown up as a green suite with the case silently
    # not running, which is the same "silence read as health" defect
    # this whole PR is about, reintroduced by the fix for it.
    #
    # /proc IS readable here, so the environment is capable of
    # answering; the marker simply never became visible in 5s. That is
    # either a real regression in how the marker is set, or a bound
    # that has become too tight — both want a human, neither is a pass.
    fail "(b2) precondition never held: /proc readable but NEXUS_IS_ORCHESTRATOR absent from $GUARD_ORCH_PID after 5s (comm=$(cat "/proc/$GUARD_ORCH_PID/comm" 2>/dev/null || echo '?'))"
fi
kill "$GUARD_ORCH_PID" 2>/dev/null; wait "$GUARD_ORCH_PID" 2>/dev/null

# (c) live peer cockpit elsewhere → refused (exit 4), peer untouched.
printf '@1|mywindow\n' > "$OWN_WINDOW_FILE"   # own window NOT the target
mkdir -p "$ROOT/fakecockpit"
printf '#!/usr/bin/env bash\nsleep 60\n' > "$ROOT/fakecockpit/svc.sh"
bash "$ROOT/fakecockpit/svc.sh" &
PEER_PID=$!
sleep 0.2
printf '%%7|%s|@0|services\n' "$PEER_PID" > "$PANES_ALL"
: > "$TMUX_GUARD_LOG"
TMUX=/tmp/fake,1,1 TMUX_PANE=%0 PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
    bash "$SVC" >"$ROOT/out" 2>"$ROOT/err"; RC=$?
if [[ $RC == 4 ]] && grep -q "already running" "$ROOT/err" \
   && ! grep -qE "kill|rename" "$TMUX_GUARD_LOG"; then
    pass "peer cockpit alive: second cockpit refused (rc=4), peer untouched"
else
    fail "peer guard: rc=$RC err=$(head -2 "$ROOT/err")"
fi
kill "$PEER_PID" 2>/dev/null; wait "$PEER_PID" 2>/dev/null

# (d) legitimate first cockpit: no peer, own window not the target →
# piped no-arg renders once and exits 0.
: > "$PANES_ALL"
run_svc
[[ $RC == 0 ]] \
    && pass "legit first cockpit proceeds (piped render-once, rc=0)" \
    || fail "legit cockpit refused: rc=$RC err=$(head -3 "$ROOT/err")"

cleanup_case

# --- Case 16: a dead pid record NEVER renders as bare `stale` beside UP -----
# The nexus-remote-ssh shape: the daemon outlives its supervisor, so the
# healthcheck stays green while the pidfile rots. `UP stale` is a
# self-contradicting cell; the cockpit must say `orphan` and explain it.
echo '=== case 16: healthy + dead pid record renders `orphan`, not `stale` ==='
build_case orphan
PATH="$BIN:$PATH"
export NEXUS_ROOT="$ROOT"
mkdir -p "$ROOT/wd"
{
    reg_line svcorph "$ROOT/wd" 'echo noop' 'true'    # healthy
    reg_line svcdead "$ROOT/wd" 'echo noop' 'false'   # unhealthy
} > "$REG"
# One reaped PID, recorded for both. Provably not a live `echo noop`.
bash -c 'exit 0' & GHOST=$!; wait "$GHOST" 2>/dev/null
echo "$GHOST" > "$ROOT/monitor/.state/services/svcorph.pid"
echo "$GHOST" > "$ROOT/monitor/.state/services/svcdead.pid"

run_svc status
[[ $RC == 0 ]] && pass "orphan: status verb still exits 0" || fail "status rc=$RC"
grep -qE 'svcorph +DEGRADED +orphan' "$ROOT/out" \
    && pass "orphan: healthy + dead pid record renders DEGRADED/orphan" \
    || fail "orphan cell: $(grep svcorph "$ROOT/out")"
# The load-bearing assertion: a supervisor-less daemon must NEVER be reported
# as a plain healthy UP — that display masked a dying service for ~19h.
grep -qE 'svcorph +UP ' "$ROOT/out" \
    && fail "orphan: still reports a supervisor-less service as healthy UP" \
    || pass "orphan: a supervisor-less service is never reported plain UP"
grep -qE 'svcdead +DOWN +stale' "$ROOT/out" \
    && pass "orphan: DOWN + dead record keeps the honest 'stale'" \
    || fail "stale cell: $(grep svcdead "$ROOT/out")"
grep -q 'DEGRADED/orphan' "$ROOT/out" \
    && pass "orphan: the word is never shown without a legend" \
    || fail "no orphan legend: $(tail -5 "$ROOT/out")"
grep -q 'supervisor is DEAD' "$ROOT/out" \
    && pass "orphan: legend states the supervisor is dead" \
    || fail "legend does not explain orphan"
grep -q 'svc.sh restart <name>' "$ROOT/out" \
    && pass "orphan: legend names the reconcile action" \
    || fail "legend has no action"
unset NEXUS_ROOT
cleanup_case

# --- Case 16b: a healthcheck that does not finish renders UNKNOWN ------------
# your-org/nexus-code#1601: `tmpfs-guard.sh --check` walking a 15k-entry /tmp
# made `svc.sh status` print ZERO lines in 180 s. The readout is now bounded
# per row and says it does not know. `exit 124` is the negative control: a
# callee's OWN 124 inside the bound is a failing check (DOWN), not a timeout.
echo '=== case 16b: a hung healthcheck renders UNKNOWN within the bound, never nothing ==='
build_case hungcheck
mkdir -p "$ROOT/wd"
{
    reg_line svchung "$ROOT/wd" 'echo noop' 'sleep 30'   # never finishes in time
    reg_line svc124  "$ROOT/wd" 'echo noop' 'exit 124'   # fast, says 124 itself
    reg_line svcok   "$ROOT/wd" 'echo noop' 'true'
} > "$REG"
# _hto=4 is CHOSEN, not measured-optimal (your-org/nexus-code#1738 item 4).
# svc.sh decides "timed out" by `rc==124 && SECONDS - t0 >= bound`, and bash's
# SECONDS is whole-second wall time: at a bound of 1 the svc124 control reads
# UNKNOWN whenever its fork+exec merely CROSSES a second boundary, which a
# CPU-stalled runner made happen (run 37245333580, bash 4.4 band, 76.88%
# CPU-stall PSI). At 4 the control is misread only if `exit 124` takes > 3 s of
# real time. Detection is preserved: svchung sleeps 30 s, so an unenforced
# timeout still blows the elapsed ceiling below (bound + 14 s kill-grace/load
# headroom = 18 s, the same 14 s headroom the 1 s bound had) and never renders
# UNKNOWN. Keep `sleep` well above the ceiling if either number moves.
_hto=4
_t0=$SECONDS
SVC_STATUS_HEALTH_TIMEOUT=$_hto run_svc status
_el=$(( SECONDS - _t0 ))
(( _el < _hto + 14 )) \
    && pass "hung check: status returned within the bound (${_hto}s + kill grace), not after the 30 s check" \
    || fail "hung check: status took ${_el}s — the row is not bounded"
grep -qE "svchung +UNKNOWN .*did not finish within ${_hto}s" "$ROOT/out" \
    && pass "hung check: row renders UNKNOWN and names the bound" \
    || fail "hung row: $(grep svchung "$ROOT/out")"
grep -qE 'svc124 +DOWN' "$ROOT/out" \
    && pass "a check's OWN rc 124 inside the bound stays DOWN (the clock, not the code, decides timeout)" \
    || fail "svc124 row: $(grep svc124 "$ROOT/out")"
grep -qE 'svcok +UP' "$ROOT/out" \
    && pass "hung check: a healthy row beside it still renders UP" \
    || fail "svcok row: $(grep svcok "$ROOT/out")"
cleanup_case

# --- Case 17: `stop` on an orphan must NOT read as an all-clear -------------
# Deleting a stale pidfile does not stop an orphaned daemon and is not
# supervision. `stop` removed the RECORD, not the process; if it says nothing,
# the operator believes the service is stopped while it keeps serving,
# unsupervised and now unrecorded (skeptic finding B on PR #460).
echo '=== case 17: stop on an orphan warns loudly; the daemon is still serving ==='
build_case stoporphan
PATH="$BIN:$PATH"
export NEXUS_ROOT="$ROOT"
mkdir -p "$ROOT/wd"
reg_line svcorph "$ROOT/wd" 'echo noop' 'true' > "$REG"      # healthcheck always passes
bash -c 'exit 0' & GHOST=$!; wait "$GHOST" 2>/dev/null
echo "$GHOST" > "$ROOT/monitor/.state/services/svcorph.pid"   # dead record => orphan

run_svc stop svcorph
# CONTRACT CHANGED (your-org/nexus-code#606). `stop` used to exit 0 and delete
# the record here, which read as "service stopped" while the daemon kept
# serving — and threw away the record of the supervisor that died. It now
# refuses and fails loudly. These assertions previously pinned the defect.
[[ $RC != 0 ]] && pass "stop-orphan: exits NON-ZERO (it could not stop the daemon)" \
    || fail "stop-orphan: exited 0 though nothing was stopped"
grep -q 'REFUSING to drop the pid record' "$ROOT/err" \
    && pass "stop-orphan: refuses to destroy the record, and says so" \
    || fail "no refusal line: $(cat "$ROOT/err")"
[[ -f "$ROOT/monitor/.state/services/svcorph.pid" ]] \
    && pass "stop-orphan: the record is PRESERVED as evidence" \
    || fail "pidfile destroyed on an orphan"
# The load-bearing assertion: a still-passing healthcheck after `stop` means an
# orphaned daemon is serving. Silence here is the false all-clear.
grep -q 'SERVING UNSUPERVISED' "$ROOT/err" \
    && pass "stop-orphan: WARNS that the daemon is still serving" \
    || fail "stop-orphan: silent all-clear! err=$(cat "$ROOT/err")"
grep -q 'cannot stop what it does not track' "$ROOT/err" \
    && pass "stop-orphan: distinguishes the record from the daemon" \
    || fail "no record-vs-daemon warning"
grep -q "svc.sh restart svcorph" "$ROOT/err" \
    && pass "stop-orphan: names the reconcile action" \
    || fail "no reconcile guidance"

# A genuinely-down service with a dead record must stay quiet: nothing survives,
# so there is nothing to warn about — and the consistent litter IS cleaned up.
reg_line svcdown "$ROOT/wd" 'echo noop' 'false' > "$REG"
echo "$GHOST" > "$ROOT/monitor/.state/services/svcdown.pid"
run_svc stop svcdown
grep -qE 'SERVING UNSUPERVISED|REFUSING' "$ROOT/err" \
    && fail "stop-orphan: warned about a genuinely DOWN service" \
    || pass "stop-orphan: a truly down service triggers no orphan warning"
[[ $RC == 0 ]] \
    && pass "stop-orphan: a truly down service exits 0" \
    || fail "stop-orphan: down service exited $RC"
[[ ! -f "$ROOT/monitor/.state/services/svcdown.pid" ]] \
    && pass "stop-orphan: a down service's stale record IS removed" \
    || fail "stop-orphan: stale record kept for a down service"
unset NEXUS_ROOT
cleanup_case

# --- Case 18: stop records operator intent (your-org/nexus-code#1827) -----------
# `stop` used to leave no trace of WHY a service was down, so the watcher's
# service-health auto-restart read the dead supervisor as an outage and brought
# the service back within minutes. The sentinel is the record; every automatic
# start path honours it and only an explicit start/restart withdraws it.
echo '=== case 18: stop writes a stop request; automation honours it; start/restart clear it ==='
build_case stopreq
mkdir -p "$ROOT/wd-s"
make_fake_wrapper "$ROOT/wd-s" wrapper.sh "$ROOT/wd-s/marker"
hc="kill -0 \$(awk '{print \$2}' marker 2>/dev/null)"
reg_line5 svc-s "$ROOT/wd-s" './wrapper.sh' "$hc" "$ROOT/wd-s/s.log" > "$REG"
SENT="$ROOT/monitor/.state/services/svc-s.stop-requested"
pf=$(svc_pidfile svc-s)
sup_live() { local p; [[ -f "$pf" ]] && read -r p < "$pf" && [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; }

run_svc start svc-s; sleep 1
sup_live && pass "stopreq: PRECONDITION service running" || fail "stopreq: start failed: $(cat "$ROOT/err")"
NEXUS_WORKER_WINDOW=w1 run_svc stop svc-s
[[ $RC == 0 ]] && pass "stopreq: stop rc 0" || fail "stopreq: stop rc=$RC err=$(cat "$ROOT/err")"
[[ -f "$SENT" ]] && pass "stopreq: stop wrote the sentinel beside the pidfile" \
    || fail "stopreq: no sentinel at $SENT"
grep -q '^at=[0-9]' "$SENT" 2>/dev/null && grep -q '^iso=.' "$SENT" && grep -qx 'by=w1' "$SENT" \
    && pass "stopreq: sentinel records at/iso/by" || fail "stopreq: sentinel body: $(cat "$SENT" 2>/dev/null)"

run_svc status
grep -E '^ *[0-9]+ +svc-s +STOPPED' "$ROOT/out" >/dev/null \
    && pass "stopreq: status row reads STOPPED, not DOWN" \
    || fail "stopreq: status row: $(grep svc-s "$ROOT/out")"
grep -q 'stopped by request since ' "$ROOT/out" \
    && pass "stopreq: status says 'stopped by request since <ts>'" \
    || fail "stopreq: no stopped-by-request detail: $(grep svc-s "$ROOT/out")"

SVC_RESTART_ACTOR=watcher run_svc restart svc-s; sleep 0.5
[[ $RC == 76 ]] && pass "stopreq: an automated restart is REFUSED (rc 76)" \
    || fail "stopreq: watcher restart rc=$RC err=$(cat "$ROOT/err")"
sup_live && fail "stopreq: the refused restart relaunched the service" \
    || pass "stopreq: the service stays down"
[[ -f "$SENT" ]] && pass "stopreq: the refusal leaves the request standing" \
    || fail "stopreq: an automated restart cleared the request"

run_svc up --no-workers; sleep 0.5
sup_live && fail "stopreq: the recovery sweep relaunched a stopped service" \
    || pass "stopreq: the recovery sweep (up) leaves it down"
grep -q "svc-s': stopped by request" "$ROOT/err" \
    && pass "stopreq: the sweep says why it skipped" \
    || fail "stopreq: sweep silent: $(grep svc-s "$ROOT/err")"

run_svc start svc-s; sleep 1
[[ ! -e "$SENT" ]] && pass "stopreq: an explicit start clears the request" \
    || fail "stopreq: start left the sentinel"
sup_live && pass "stopreq: …and the service runs again" || fail "stopreq: start did not relaunch: $(cat "$ROOT/err")"

run_svc stop svc-s
[[ -f "$SENT" ]] || fail "stopreq: PRECONDITION second stop wrote no sentinel"
run_svc restart svc-s; sleep 1
[[ ! -e "$SENT" ]] && pass "stopreq: an explicit restart clears the request" \
    || fail "stopreq: restart left the sentinel"
sup_live && pass "stopreq: …and the service runs again" || fail "stopreq: restart did not relaunch: $(cat "$ROOT/err")"

run_svc restart svc-s; sleep 1
[[ ! -e "$SENT" ]] && pass "stopreq: a restart of a running service leaves no request behind" \
    || fail "stopreq: restart's internal stop wrote a sentinel"
SVC_RESTART_ACTOR=watcher run_svc restart svc-s; sleep 1
[[ $RC == 0 ]] && sup_live && pass "stopreq: CONTROL — an automated restart with no request proceeds" \
    || fail "stopreq: automated restart without a request: rc=$RC err=$(cat "$ROOT/err")"
cleanup_case

# --- Case hold-1: an operator HOLD (your-org/nexus-code#1938) ------------------
# A hold stops nothing and keeps every automatic path from starting or
# restarting the service; an operator start/restart needs --force; only
# `release` ends it. The controls are the same verbs once released.
echo '=== case hold-1: hold keeps a running service as it is; automation and plain start/restart refuse ==='
build_case hold
mkdir -p "$ROOT/wd-h"
make_fake_wrapper "$ROOT/wd-h" wrapper.sh "$ROOT/wd-h/marker"
hc="kill -0 \$(awk '{print \$2}' marker 2>/dev/null)"
reg_line5 svc-h "$ROOT/wd-h" './wrapper.sh' "$hc" "$ROOT/wd-h/h.log" > "$REG"
HOLDF="$ROOT/monitor/.state/services/svc-h.hold"
pf=$(svc_pidfile svc-h)
sup_pid() { local p=''; [[ -f "$pf" ]] && read -r p < "$pf"; [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null && printf '%s' "$p"; }

run_svc start svc-h; sleep 1
p0=$(sup_pid); [[ -n "$p0" ]] && pass "hold: PRECONDITION service running (pid $p0)" || fail "hold: start failed: $(cat "$ROOT/err")"
run_svc hold svc-h
[[ $RC != 0 && ! -e "$HOLDF" ]] && grep -q 'a --reason is required' "$ROOT/err" \
    && pass "hold: refused without a --reason, nothing recorded" \
    || fail "hold without reason: rc=$RC file=$([[ -e "$HOLDF" ]] && echo yes) err=$(cat "$ROOT/err")"
NEXUS_WORKER_WINDOW=w1 run_svc hold svc-h --reason "step-12 window"
[[ $RC == 0 ]] && grep -qx 'reason=step-12 window' "$HOLDF" && grep -qx 'by=w1' "$HOLDF" && grep -q '^iso=.' "$HOLDF" \
    && pass "hold: recorded with reason, actor and time" \
    || fail "hold: rc=$RC body=$(cat "$HOLDF" 2>/dev/null) err=$(cat "$ROOT/err")"
[[ "$(sup_pid)" == "$p0" ]] && pass "hold: stops nothing — the same supervisor still runs" \
    || fail "hold: the supervisor changed or died"

run_svc status
grep -E '^ *[0-9]+ +svc-h +UP .*HELD since .* by w1: step-12 window' "$ROOT/out" >/dev/null \
    && pass "hold: status keeps UP and leads DETAIL with the hold" \
    || fail "hold: status row: $(grep svc-h "$ROOT/out")"

SVC_RESTART_ACTOR=watcher run_svc restart svc-h; sleep 0.5
[[ $RC == 77 && "$(sup_pid)" == "$p0" ]] \
    && pass "hold: an automated restart is REFUSED (rc 77) and the service is untouched" \
    || fail "hold: watcher restart rc=$RC pid=$(sup_pid) err=$(cat "$ROOT/err")"
run_svc restart svc-h; sleep 0.5
[[ $RC == 77 && "$(sup_pid)" == "$p0" ]] && grep -q -- "--force restart svc-h" "$ROOT/err" \
    && pass "hold: a plain operator restart is refused too, and names --force and release" \
    || fail "hold: operator restart rc=$RC pid=$(sup_pid) err=$(cat "$ROOT/err")"

# Down + held: recovery leaves it down. The stop sentinel is removed so the
# HOLD is the only thing that can be keeping it down.
run_svc stop svc-h; sleep 0.5
rm -f "$ROOT/monitor/.state/services/svc-h.stop-requested"
[[ -z "$(sup_pid)" ]] || fail "hold: PRECONDITION stop did not stop it"
run_svc status
grep -E '^ *[0-9]+ +svc-h +HELD ' "$ROOT/out" >/dev/null \
    && pass "hold: a held DOWN row reads HELD, not DOWN" \
    || fail "hold: down row: $(grep svc-h "$ROOT/out")"
run_svc up --no-workers; sleep 0.5
[[ -z "$(sup_pid)" ]] && grep -q "svc-h': HELD (since" "$ROOT/err" \
    && pass "hold: the recovery sweep (up) leaves a held service down and says why" \
    || fail "hold: sweep: pid=$(sup_pid) $(grep svc-h "$ROOT/err")"
run_svc start svc-h; sleep 0.5
[[ $RC == 77 && -z "$(sup_pid)" ]] \
    && pass "hold: a plain operator start is refused (rc 77)" \
    || fail "hold: operator start rc=$RC pid=$(sup_pid)"
run_svc --force start svc-h; sleep 1
[[ $RC == 0 && -n "$(sup_pid)" && -e "$HOLDF" ]] \
    && pass "hold: --force start runs it once and keeps the hold" \
    || fail "hold: forced start rc=$RC pid=$(sup_pid) hold=$([[ -e "$HOLDF" ]] && echo yes) err=$(cat "$ROOT/err")"

run_svc release svc-h
[[ $RC == 0 && ! -e "$HOLDF" ]] && grep -q 'released the hold' "$ROOT/err" \
    && pass "hold: release removes it" || fail "hold: release rc=$RC err=$(cat "$ROOT/err")"
p1=$(sup_pid)
SVC_RESTART_ACTOR=watcher run_svc restart svc-h; sleep 1
[[ $RC == 0 && -n "$(sup_pid)" && "$(sup_pid)" != "$p1" ]] \
    && pass "hold: CONTROL — released, the same automated restart proceeds" \
    || fail "hold: control restart rc=$RC pid=$(sup_pid) was=$p1 err=$(cat "$ROOT/err")"
run_svc hold watcher --reason x
[[ $RC != 0 ]] && pass "hold: the nexus core cannot be held" || fail "hold watcher accepted"
cleanup_case

# --- Case lint-1: relative paths in a registry row (your-org/nexus-code#1938) --
echo '=== case lint-1: svc.sh lint flags relative workdir/logfile/launch; absolute rows pass ==='
build_case lint
mkdir -p "$ROOT/wd"
{
    reg_line5 good "$ROOT/wd" "$ROOT/wd/run.sh --flag" 'true' "$ROOT/wd/x.log"
    reg_line5 viaroot '$NEXUS_ROOT/wd' '$NEXUS_ROOT/wd/run.sh' 'true' ''
    reg_line  pathcmd "$ROOT/wd" 'python3 -m http.server' 'true'
} > "$REG"
run_svc lint
[[ $RC == 0 && ! -s "$ROOT/out" ]] \
    && pass "lint: absolute rows (incl. \$NEXUS_ROOT-relative, PATH commands) are clean" \
    || fail "lint clean: rc=$RC out=$(cat "$ROOT/out")"
{
    reg_line5 relwd 'wd' "$ROOT/wd/run.sh" 'true' "$ROOT/x.log"
    reg_line5 rellog "$ROOT/wd" "$ROOT/wd/run.sh" 'true' 'logs/x.log'
    reg_line  rellaunch "$ROOT/wd" './run.sh' 'true'
} >> "$REG"
run_svc lint
[[ $RC == 1 ]] && grep -q "^relwd: workdir 'wd' is relative" "$ROOT/out" \
    && grep -q "^rellog: logfile 'logs/x.log' is relative" "$ROOT/out" \
    && grep -q "^rellaunch: launch './run.sh' is a relative path" "$ROOT/out" \
    && [[ "$(wc -l < "$ROOT/out")" == 3 ]] \
    && pass "lint: exactly the three relative rows flagged, rc 1" \
    || fail "lint dirty: rc=$RC out=$(cat "$ROOT/out")"
cleanup_case

# --- Case mnt-s: one slow probe never holds the others (your-org/nexus-code#1938)
# Measured 2026-10-23: one serial render, 82.7 s at load ~91. `status` now
# probes in parallel under ONE total deadline. The potency control runs the
# SAME registry with one probe slot: the fast rows behind the hung one then
# never finish either, so the fast-row assertion is a measurement of the
# parallelism, not of the fixture.
echo '=== case mnt-s: a hung probe costs its own row only; status honours its total deadline ==='
build_case slowprobe
mkdir -p "$ROOT/wd"
{
    reg_line svcslow "$ROOT/wd" 'echo noop' 'sleep 40'
    reg_line svcf1   "$ROOT/wd" 'echo noop' 'true'
    reg_line svcf2   "$ROOT/wd" 'echo noop' 'true'
    reg_line svcf3   "$ROOT/wd" 'echo noop' 'false'
} > "$REG"
_t0=$SECONDS
SVC_STATUS_HEALTH_TIMEOUT=30 SVC_STATUS_DEADLINE=6 run_svc status
_el=$(( SECONDS - _t0 ))
(( _el < 6 + 10 )) \
    && pass "slow probe: status returned at its deadline (${_el}s), not after the 30 s check" \
    || fail "slow probe: status took ${_el}s"
grep -qE 'svcslow +UNKNOWN .*did not finish within the 6s status deadline' "$ROOT/out" \
    && pass "slow probe: the hung row is UNKNOWN and names the deadline, never DOWN" \
    || fail "slow row: $(grep svcslow "$ROOT/out")"
grep -qE 'svcf1 +UP' "$ROOT/out" && grep -qE 'svcf2 +UP' "$ROOT/out" && grep -qE 'svcf3 +DOWN' "$ROOT/out" \
    && pass "slow probe: every other row has its real verdict" \
    || fail "fast rows: $(grep -E 'svcf' "$ROOT/out")"
SVC_STATUS_HEALTH_TIMEOUT=30 SVC_STATUS_DEADLINE=6 SVC_PROBE_JOBS=1 run_svc status
grep -qE 'svcf1 +UNKNOWN .*status deadline' "$ROOT/out" \
    && pass "slow probe: CONTROL — with ONE probe slot the rows behind the hung one do not finish" \
    || fail "control: one slot still finished the fast rows — the main assertion does not measure parallelism: $(grep svcf1 "$ROOT/out")"
cleanup_case

# --- Case mnt-st: a record past its bound is never shown as current -----------
echo '=== case mnt-st: the cockpit renders an old record as STALE with its last verdict ==='
build_case stale
mkdir -p "$ROOT/wd" "$ROOT/cache"
reg_line svcold "$ROOT/wd" 'echo noop' 'true' > "$REG"
export NEXUS_ROOT="$ROOT"
PATH="$BIN:$PATH"
# shellcheck source=/dev/null
source "$SVC"
C_G='' C_R='' C_Y='' C_DIM='' C_B='' C_0=''
load_services
now=$(date +%s)
printf '%s\nUP\x1fpid:4242\x1f-\x1fhttp://localhost:1/\n' "$(( now - 500 ))" > "$ROOT/cache/res.row-svcold"
printf '%s\nR\x1f\x1f\x1ffs\x1f\x1fOK\x1f\x1f\x1fwritable\nV\x1fSVC_FS_OK\x1f1\n' "$(( now - 500 ))" > "$ROOT/cache/res.fs"
SVC_CACHE="$ROOT/cache" SVC_CACHE_MODE=live SVC_RESULT_STALE_SECONDS=80 SVC_CORE_STALE_SECONDS=30
frame=$(render_status)
grep -qE 'svcold +STALE .*result is 8m old \(bound 80s\), no probe running — last: UP \| http://localhost:1/' <<<"$frame" \
    && pass "stale: a 500 s old record reads STALE, with its age, the bound and the last verdict" \
    || fail "stale row: $(grep svcold <<<"$frame")"
grep -qE '^ *fs +STALE .*last: OK' <<<"$frame" \
    && pass "stale: an old fs record reads STALE too" \
    || fail "stale fs: $(grep -E ' fs ' <<<"$frame")"
grep -qE '0 +watcher +PENDING .*first watcher/orchestrator probe in flight' <<<"$frame" \
    && pass "stale: no core record yet reads PENDING, never DOWN" \
    || fail "pending core: $(grep watcher <<<"$frame")"
SVC_RESULT_STALE_SECONDS=1000
frame=$(render_status)
grep -qE 'svcold +UP +pid:4242 +http://localhost:1/' <<<"$frame" \
    && pass "stale: CONTROL — the same record inside its bound renders as current UP" \
    || fail "stale control: $(grep svcold <<<"$frame")"
printf '%s\nUP\x1fpid:4242\x1f-\x1fhttp://localhost:1/\n' "$now" > "$ROOT/cache/res.row-svcold"
SVC_RESULT_STALE_SECONDS=80
frame=$(render_status)
grep -qE 'svcold +UP ' <<<"$frame" \
    && pass "stale: a fresh record renders UP at the default bound" \
    || fail "fresh row: $(grep svcold <<<"$frame")"
SVC_CACHE='' SVC_CACHE_MODE=''
unset NEXUS_ROOT
cleanup_case

# --- Case starve: a hung probe stops holding a slot (your-org/nexus-code#1947 item 3)
# With every slot held by a hung probe, every other row stopped being probed and
# went STALE. A probe past SVC_PROBE_HUNG_SECONDS no longer holds a slot (its
# own key is still never probed twice). One slot, a hung row first, a fast row
# behind it: the fast row must get a record long before the hung check's bound.
echo '=== case starve: a hung probe does not starve the other rows of the only slot (#1947 item 3) ==='
build_case starve
mkdir -p "$ROOT/wd" "$ROOT/cache"
{
    reg_line svchung "$ROOT/wd" 'echo noop' 'sleep 60'
    reg_line svcfast "$ROOT/wd" 'echo noop' 'true'
} > "$REG"
export NEXUS_ROOT="$ROOT"
PATH="$BIN:$PATH"
# shellcheck source=/dev/null
source "$SVC"
SVC_PROBE_JOBS=1 SVC_PROBE_HUNG_SECONDS=3 SVC_STATUS_HEALTH_TIMEOUT=40 REFRESH=1 SVC_PROBE_INTERVAL=300
( _svc_prober "$ROOT/cache" "$$" ) & PROBER=$!
got=''
for _ in $(seq 1 25); do
    [[ -s "$ROOT/cache/res.row-svcfast" ]] && { got=1; break; }
    sleep 1
done
th_kill_own_child "$PROBER"
[[ -n "$got" ]] \
    && pass "starve: the fast row was probed while the hung one still ran (within 25 s; the hung check's bound is 40 s)" \
    || fail "starve: no record for the fast row in 25 s: $(ls "$ROOT/cache")"
[[ -e "$ROOT/cache/run.row-svchung" && ! -s "$ROOT/cache/res.row-svchung" ]] \
    && pass "starve: the hung row is still in flight and was not probed twice" \
    || fail "starve: hung row state: $(ls "$ROOT/cache")"
sleep 1
unset NEXUS_ROOT
cleanup_case

# --- Case mnt-c: the live cockpit, under a real pty ---------------------------
# Three properties of #1938 B, end to end: (1) a key is answered while a probe
# hangs (the old loop read one key per RENDER, and a render waited for every
# probe); (2) the cockpit and its prober do not keep a cwd on the tree: the
# directory it was started from is deleted, the stand-in for a detached
# mount (getcwd fails on both; the stand-in does not reproduce the
# still-serving old mount, which is irrelevant to where the cwd points);
# (3) the prober does not outlive its cockpit, even when the cockpit is
# SIGKILLed.
echo '=== case mnt-c: cockpit answers q while a probe hangs; cwd is /; no prober outlives it ==='
build_case cockpitpty
mkdir -p "$ROOT/wd" "$ROOT/startdir"
# Records must live OFF the tree, so svc.sh refuses a TMPDIR under NEXUS_ROOT:
# the fixture's TMPDIR is a sibling of $ROOT, removed with it below.
CTMP=$(mktemp -d -t nexus-svc-cockpit-tmp-XXXXXX)
th_trap_exit '[ -z "$CTMP" ] || rm -rf -- "$CTMP"'   # a timed-out q must not leak .tmp.row-* (#2027)
{
    reg_line svchang "$ROOT/wd" 'echo noop' 'sleep 60'
    reg_line svcok   "$ROOT/wd" 'echo noop' 'true'
} > "$REG"
# One cockpit, by pid; every process here is this test's own descendant.
_cockpit_pid() {   # <script-pid> -> the bash running svc.sh under it
    local q=("$1") p c a1 cf
    while (( ${#q[@]} )); do
        p=${q[0]}; q=("${q[@]:1}")
        a1=$( { tr '\0' '\n' < "/proc/$p/cmdline"; } 2>/dev/null | sed -n 2p)
        [[ "$a1" == "$SVC" ]] && { printf '%s' "$p"; return 0; }
        for cf in /proc/"$p"/task/*/children; do
            [[ -r "$cf" ]] || continue
            for c in $(< "$cf"); do q+=("$c"); done
        done 2>/dev/null
    done
    return 1
}
# _reap_script: end the `script` pty wrapper ($SCRIPT_PID, our own child) and
# reap it, bounded. Under Slurm (no tty) a TERMed `script` whose cockpit was
# SIGKILLed can stay alive, and a bare wait then blocks forever (#2141).
_reap_script() {
    th_kill_own_child "$SCRIPT_PID" 2>/dev/null
    for _ in $(seq 50); do kill -0 "$SCRIPT_PID" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$SCRIPT_PID" 2>/dev/null && th_kill_own_child "$SCRIPT_PID" KILL
    wait "$SCRIPT_PID" 2>/dev/null
}
_launch_cockpit() {
    mkfifo "$ROOT/keys.$1"
    ( cd "$ROOT/startdir" && exec env -u TMUX -u TMUX_PANE -u XDG_RUNTIME_DIR \
        TMPDIR="$CTMP" TERM=dumb SHELL=/bin/bash PATH="$BIN:$PATH" NEXUS_ROOT="$ROOT" \
        SVC_STATUS_HEALTH_TIMEOUT=50 SVC_REFRESH=1 "${@:2}" \
        script -qfec "bash $SVC" "$ROOT/typescript.$1" < "$ROOT/keys.$1" >/dev/null 2>&1 ) &
    SCRIPT_PID=$!
    exec {KEYS}>"$ROOT/keys.$1"
    COCKPIT=''; PROBER=''
    for _ in $(seq 150); do
        [[ -z "$COCKPIT" ]] && COCKPIT=$(_cockpit_pid "$SCRIPT_PID")
        for _pf in "$CTMP"/svc-cockpit.*/prober.pid; do
            [[ -r "$_pf" ]] && read -r PROBER < "$_pf"
        done
        [[ -n "$COCKPIT" && -n "$PROBER" ]] && break
        sleep 0.1
    done
}
_launch_cockpit 1
[[ -n "$COCKPIT" && -n "$PROBER" ]] \
    && pass "cockpit: PRECONDITION running under a pty (cockpit $COCKPIT, prober $PROBER)" \
    || fail "cockpit did not start: cockpit=$COCKPIT prober=$PROBER ts=$(tail -c 400 "$ROOT/typescript.1" 2>/dev/null)"
rmdir "$ROOT/startdir"
[[ "$(readlink "/proc/$COCKPIT/cwd")" == / && "$(readlink "/proc/$PROBER/cwd")" == / ]] \
    && pass "cockpit: its cwd and its prober's are / — deleting where it was started strands nothing" \
    || fail "cockpit cwd: $(readlink "/proc/$COCKPIT/cwd") prober cwd: $(readlink "/proc/$PROBER/cwd")"
sleep 3
grep -aqE 'svcok +UP' "$ROOT/typescript.1" && grep -aqE 'svchang +PENDING' "$ROOT/typescript.1" \
    && pass "cockpit: the fast row shows UP while the hung row is PENDING" \
    || fail "cockpit frame: $(grep -aoE '(svcok|svchang) +[A-Z]+' "$ROOT/typescript.1" | sort -u | tr '\n' ' ')"
_t0=$(date +%s.%N)
printf q >&"$KEYS"
for _ in $(seq 150); do kill -0 "$SCRIPT_PID" 2>/dev/null || break; sleep 0.1; done
_el=$(echo "$(date +%s.%N) - $_t0" | bc)
if kill -0 "$SCRIPT_PID" 2>/dev/null; then
    # your-org/nexus-code#1980: one CI miss (PSI 76.9%), NOT reproduced under an
    # induced single-core stall (q answered in 1.18 s). Record what is needed to
    # attribute the next one BEFORE the kill destroys it: which layer is still
    # alive (the cockpit that should have read q, or only the `script` wrapper
    # after the cockpit returned), the cockpit's run state and wait channel,
    # and the CPU stall at the moment of failure.
    _q_st=$( { read -r -a _q_a && printf '%s' "${_q_a[2]:-?}"; } 2>/dev/null < "/proc/$COCKPIT/stat") || _q_st=gone
    _q_wc=$(cat "/proc/$COCKPIT/wchan" 2>/dev/null) || _q_wc=-
    fail "cockpit: q not answered within 15 s while a probe hangs [cockpit=$COCKPIT alive=$(kill -0 "$COCKPIT" 2>/dev/null && echo yes || echo no) state=${_q_st:-gone} wchan=${_q_wc:--} cpu-stall%=$(th_cpu_pressure) prober-alive=$(kill -0 "$PROBER" 2>/dev/null && echo yes || echo no) typescript-tail=$(tail -c 200 "$ROOT/typescript.1" 2>/dev/null | tr -c '[:print:]' '.')]"
    th_kill_own_child "$SCRIPT_PID"
else
    (( $(echo "$_el < 5" | bc) )) \
        && pass "cockpit: q answered in ${_el}s while a probe hangs (bound 5 s; the probe waits 50 s)" \
        || fail "cockpit: q took ${_el}s"
fi
exec {KEYS}>&-
for _ in $(seq 40); do kill -0 "$PROBER" 2>/dev/null || break; sleep 0.1; done
[[ -n "$PROBER" ]] && ! kill -0 "$PROBER" 2>/dev/null && ! ls -d "$CTMP"/svc-cockpit.* >/dev/null 2>&1 \
    && pass "cockpit: on quit the prober is gone and its record directory removed" \
    || fail "cockpit quit: prober alive=$(kill -0 "$PROBER" 2>/dev/null && echo yes) dirs=$(ls -d "$CTMP"/svc-cockpit.* 2>/dev/null)"

mkdir -p "$ROOT/startdir"
_launch_cockpit 2
[[ -n "$COCKPIT" && -n "$PROBER" ]] || fail "cockpit 2 did not start"
kill -KILL "$COCKPIT" 2>/dev/null
for _ in $(seq 60); do kill -0 "$PROBER" 2>/dev/null || break; sleep 0.1; done
[[ -n "$PROBER" ]] && ! kill -0 "$PROBER" 2>/dev/null \
    && pass "cockpit: a SIGKILLed cockpit's prober exits on its own" \
    || { fail "cockpit: prober [$PROBER] outlived a SIGKILLed cockpit, or never started"; [[ -n "$PROBER" ]] && th_kill_own_child "$PROBER"; }
exec {KEYS}>&-
_reap_script
# The exiting prober removes its directory after it is gone: poll up to 5 s.
for _ in $(seq 50); do compgen -G "$CTMP/svc-cockpit.*" >/dev/null || break; sleep 0.1; done
[[ -n "$PROBER" ]] && ! ls -d "$CTMP"/svc-cockpit.* >/dev/null 2>&1 \
    && pass "cockpit: a SIGKILLed cockpit's record directory is removed by its exiting prober" \
    || fail "cockpit: record directory leaked after SIGKILL: $(ls -d "$CTMP"/svc-cockpit.* 2>/dev/null)"

# your-org/nexus-code#1959: a probe job that publishes between the quit path's
# rm scan and its rmdir leaks the record directory (1 run in 40 on dev). rm's
# window is microseconds, so a shim WIDENS it: for the record directory only it
# does what `rm -rf` does (unlink the entries it sees, then rmdir) with a 4 s
# gap between the two steps. Every other rm passes through to the real one.
# A row whose healthcheck takes 2 s is re-probed every second, and q is sent
# the moment a FRESH job starts, so that job publishes inside the gap on every
# run. Before the fix the quit path removed once and leaked; it must retry.
mkdir -p "$ROOT/startdir" "$ROOT/rmshim"
_real_rm=$(command -v rm)
cat > "$ROOT/rmshim/rm" <<SHIM
#!/bin/bash
if [[ \$# -eq 3 && "\$1" == -rf && "\$2" == -- && "\$3" == */svc-cockpit.* ]]; then
    find "\$3" -mindepth 1 -delete 2>/dev/null
    printf 'x\n' >> "$ROOT/rmshim.calls"
    sleep 4
    rmdir -- "\$3" 2>/dev/null
    exit
fi
exec "$_real_rm" "\$@"
SHIM
chmod +x "$ROOT/rmshim/rm"
reg_line svcslow "$ROOT/wd" 'echo noop' 'sleep 2' > "$REG"
_launch_cockpit 3 SVC_PROBE_INTERVAL=1 PATH="$ROOT/rmshim:$BIN:$PATH"
[[ -n "$COCKPIT" && -n "$PROBER" ]] || fail "cockpit 3 did not start"
# compgen -G, not a bare `ls` glob: under nullglob a vanished glob lists `.`.
_rec=$(compgen -G "$CTMP/svc-cockpit.*")
_m0='' _m=''
for _ in $(seq 200); do
    _m=$(cat "$_rec/run.row-svcslow" 2>/dev/null)
    if [[ -z "$_m0" ]]; then _m0=$_m
    elif [[ -n "$_m" && "$_m" != "$_m0" ]]; then break
    fi
    sleep 0.05
done
[[ -n "$_m" && "$_m" != "$_m0" ]] \
    && pass "cockpit: PRECONDITION a fresh 2 s probe job is in flight at quit" \
    || fail "cockpit 3: no fresh probe job seen (first=[$_m0] last=[$_m])"
printf q >&"$KEYS"
for _ in $(seq 300); do kill -0 "$SCRIPT_PID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$SCRIPT_PID" 2>/dev/null && fail "cockpit 3: q not answered within 30 s"
exec {KEYS}>&-
_reap_script
[[ -s "$ROOT/rmshim.calls" ]] \
    && pass "cockpit: PRECONDITION the quit path reached the widened rm ($(wc -l < "$ROOT/rmshim.calls") pass(es))" \
    || fail "cockpit 3: the rm shim was never called on the record directory"
! compgen -G "$CTMP/svc-cockpit.*" >/dev/null \
    && pass "cockpit: a probe publishing inside rm's scan-to-rmdir window does not leak the record directory (#1959)" \
    || fail "cockpit quit (#1959): record directory leaked: $(ls -A "$CTMP"/svc-cockpit.* 2>/dev/null | tr '\n' ' ')"
rm -rf -- "${CTMP:?}"
cleanup_case

# --- Cases sess-*/orphan-abs/walk: the service is the supervisor's SESSION ----
# your-org/nexus-code#1926 and #1947 items 1-2. A supervisor is setsid'd by
# recovery, so it leads a session; a child that leaves its PROCESS GROUP stays
# in that session. These wrappers start such a child (python3 os.setpgid, the
# portable way to leave a group without leaving the session, or setsid to leave
# both) and record its pid; the healthcheck is "that child is alive".
stage_cwd_heal() { cp "$_real_test_dir/../_cwd_heal.sh" "$ROOT/monitor/_cwd_heal.sh"; }
make_escaping_wrapper() {   # <workdir> <script> <mode: group|session>
    local esc
    case "$3" in
        group)   esc="python3 -c 'import os,sys; os.setpgid(0,0); os.execvp(\"sleep\", [\"sleep\",\"300\"])' &" ;;
        session) esc="setsid sleep 300 &" ;;
    esac
    cat > "$1/$2" <<WRAP
#!/usr/bin/env bash
$esc
echo \$! > "$1/child.pid"
while true; do sleep 1; done
WRAP
    chmod +x "$1/$2"
}
child_alive() { local c=''; [[ -s "$1/child.pid" ]] && read -r c < "$1/child.pid"; [[ "$c" =~ ^[0-9]+$ ]] && kill -0 "$c" 2>/dev/null; }

echo '=== case sess-1: restart stops a child that left the GROUP but not the SESSION, and re-supervises (#1926) ==='
build_case sess1
stage_cwd_heal
mkdir -p "$ROOT/wd-e"
make_escaping_wrapper "$ROOT/wd-e" run.sh group
hc="kill -0 \$(cat child.pid 2>/dev/null) 2>/dev/null"
reg_line5 svc-e "$ROOT/wd-e" "$ROOT/wd-e/run.sh" "$hc" "$ROOT/wd-e/e.log" > "$REG"
pf=$(svc_pidfile svc-e)
run_svc start svc-e; sleep 1.5
old_child='' old_sup=''
read -r old_child < "$ROOT/wd-e/child.pid" 2>/dev/null
read -r old_sup < "$pf" 2>/dev/null
[[ "$old_child" =~ ^[0-9]+$ ]] && kill -0 "$old_child" 2>/dev/null \
    && [[ "$(ps -o pgid= -p "$old_child" | tr -d ' ')" != "$old_sup" && "$(ps -o sid= -p "$old_child" | tr -d ' ')" == "$old_sup" ]] \
    && pass "sess-1: PRECONDITION the child left the supervisor's group but is in its session" \
    || fail "sess-1: precondition: child=$old_child sup=$old_sup pgid=$(ps -o pgid= -p "$old_child") sid=$(ps -o sid= -p "$old_child")"
run_svc restart svc-e; sleep 1.5
new_sup=''; read -r new_sup < "$pf" 2>/dev/null
[[ $RC == 0 ]] && ! kill -0 "$old_child" 2>/dev/null && grep -q "outlived the supervisor in its session" "$ROOT/err" \
    && pass "sess-1: restart stopped the escaped child (rc 0) and said so" \
    || fail "sess-1: rc=$RC old child alive=$(kill -0 "$old_child" 2>/dev/null && echo yes) err=$(cat "$ROOT/err")"
[[ "$new_sup" =~ ^[0-9]+$ && "$new_sup" != "$old_sup" ]] && kill -0 "$new_sup" 2>/dev/null && child_alive "$ROOT/wd-e" \
    && pass "sess-1: a NEW supervisor runs (and its child): the service is supervised again" \
    || fail "sess-1: new supervisor=$new_sup old=$old_sup"
run_svc status
grep -qE "svc-e +UP +pid:$new_sup" "$ROOT/out" \
    && pass "sess-1: status reads UP under the new supervisor pid" \
    || fail "sess-1: status: $(grep svc-e "$ROOT/out")"
run_svc stop svc-e; sleep 0.5
cleanup_case

echo '=== case sess-2: a child that left the SESSION too → restart says UNSUPERVISED (rc 1); status DEGRADED (#1926) ==='
build_case sess2
stage_cwd_heal
mkdir -p "$ROOT/wd-s"
make_escaping_wrapper "$ROOT/wd-s" run.sh session
hc="kill -0 \$(cat child.pid 2>/dev/null) 2>/dev/null"
reg_line5 svc-u "$ROOT/wd-s" "$ROOT/wd-s/run.sh" "$hc" "$ROOT/wd-s/u.log" > "$REG"
run_svc start svc-u; sleep 1.5
esc_child=''; read -r esc_child < "$ROOT/wd-s/child.pid" 2>/dev/null
run_svc restart svc-u; sleep 0.5
[[ $RC != 0 ]] && grep -q "UNSUPERVISED" "$ROOT/err" && ! grep -qE "svc-u: (healthy|relaunched)$" "$ROOT/err" \
    && pass "sess-2: restart refuses to call it healthy: UNSUPERVISED, rc $RC, remedy named" \
    || fail "sess-2: rc=$RC err=$(cat "$ROOT/err")"
run_svc status
grep -qE "svc-u +DEGRADED +none .*NO supervisor record although it had one" "$ROOT/out" \
    && pass "sess-2: status reads DEGRADED / none (it had a supervisor), not UP with '-'" \
    || fail "sess-2: status: $(grep svc-u "$ROOT/out")"
[[ "$esc_child" =~ ^[0-9]+$ ]] && th_kill_fixture_pid "$esc_child" "$ROOT"
cleanup_case

echo '=== case orphan-abs: an orphan at cwd / with an ABSOLUTE launch path is located and reconciled (#1947 item 1) ==='
build_case orphanabs
stage_cwd_heal
mkdir -p "$ROOT/wd-o"
make_fake_wrapper "$ROOT/wd-o" run.sh "$ROOT/wd-o/marker"
hc="kill -0 \$(awk '{print \$2}' marker 2>/dev/null) 2>/dev/null"
reg_line5 svc-o "$ROOT/wd-o" "$ROOT/wd-o/run.sh" "$hc" "$ROOT/wd-o/o.log" > "$REG"
# The orphan: a supervisor running at cwd `/` (as every migrated row does),
# with its pid record stale, so the row reads healthy-but-unsupervised.
( cd / && setsid bash "$ROOT/wd-o/run.sh" >/dev/null 2>&1 & ); sleep 1
orph=''; read -r _ orph < "$ROOT/wd-o/marker" 2>/dev/null
bash -c 'exit 0' & GHOST=$!; wait "$GHOST" 2>/dev/null
echo "$GHOST" > "$(svc_pidfile svc-o)"
[[ "$(readlink "/proc/$orph/cwd")" == / ]] && pass "orphan-abs: PRECONDITION orphan supervisor $orph runs at cwd /" \
    || fail "orphan-abs: precondition: orphan=$orph cwd=$(readlink "/proc/$orph/cwd")"
run_svc restart svc-o; sleep 1
[[ $RC == 0 ]] && grep -q "reconciled" "$ROOT/err" && ! kill -0 "$orph" 2>/dev/null \
    && pass "orphan-abs: located by its absolute argv path, bounced, reconciled (rc 0)" \
    || fail "orphan-abs: rc=$RC orphan alive=$(kill -0 "$orph" 2>/dev/null && echo yes) err=$(cat "$ROOT/err")"
run_svc stop svc-o; sleep 0.5
[[ "$orph" =~ ^[0-9]+$ ]] && th_kill_fixture_pid "$orph" "$ROOT"
cleanup_case

echo '=== case walk: a REPARENTED session member on a deleted cwd makes the row DEGRADED (#1947 item 2) ==='
build_case walk
stage_cwd_heal
mkdir -p "$ROOT/wd-w" "$ROOT/wd-w/inner"
cat > "$ROOT/wd-w/run.sh" <<WRAP
#!/usr/bin/env bash
# DOUBLE FORK: the outer subshell exits at once, so the child is reparented out
# of this supervisor's tree, but stays in its session (a daemonized server).
( ( cd "$ROOT/wd-w/inner" && exec sleep 300 ) & echo \$! > "$ROOT/wd-w/child.pid" )
while true; do sleep 1; done
WRAP
chmod +x "$ROOT/wd-w/run.sh"
hc="kill -0 \$(cat child.pid 2>/dev/null) 2>/dev/null"
reg_line5 svc-w "$ROOT/wd-w" "$ROOT/wd-w/run.sh" "$hc" "$ROOT/wd-w/w.log" > "$REG"
run_svc start svc-w; sleep 1.5
wchild='' wsup=''
read -r wchild < "$ROOT/wd-w/child.pid" 2>/dev/null
read -r wsup < "$(svc_pidfile svc-w)" 2>/dev/null
_ppid=$(ps -o ppid= -p "$wchild" 2>/dev/null | tr -d ' ')
_sid=$(ps -o sid= -p "$wchild" 2>/dev/null | tr -d ' ')
[[ "$_ppid" != "$wsup" && "$_sid" == "$wsup" ]] \
    && pass "walk: PRECONDITION the member is reparented (ppid $_ppid) yet in the supervisor's session" \
    || fail "walk: precondition: child=$wchild ppid=$_ppid sid=$_sid sup=$wsup"
rm -rf "$ROOT/wd-w/inner"   # the stand-in for a detached cwd: getcwd now fails for it
run_svc status
grep -qE "svc-w +DEGRADED .*cwd deleted.*session member pid $wchild" "$ROOT/out" \
    && pass "walk: DEGRADED for the reparented member's deleted cwd, named as a session member" \
    || fail "walk: status: $(grep svc-w "$ROOT/out")"
run_svc stop svc-w; sleep 0.5
[[ "$wchild" =~ ^[0-9]+$ ]] && th_kill_fixture_pid "$wchild" "$ROOT"
cleanup_case

# --- Case ident: the session sweep signals only a pid it can still identify ----
# your-org/nexus-code#1952 F4. A member that exits between the listing and the
# signal frees its pid for reuse. The identity filter is driven directly over a
# planted stat root (SVC_PROCFS), then the sweep itself with `kill` and the
# session listing stubbed, so no real process is ever signalled.
echo '=== case ident: the session sweep signals a pid only while its start time matches (#1952 F4) ==='
build_case ident
stage_cwd_heal
export NEXUS_ROOT="$ROOT"
PATH="$BIN:$PATH"
# shellcheck source=/dev/null
source "$SVC"
FP="$ROOT/fakeproc"
plant_stat() {   # <pid> <starttime> [<session>]: a stat line whose comm holds ") " and spaces
    mkdir -p "$FP/$1"
    printf '%s (a) b (c) S 1 %s %s 0 -1 4194560 0 0 0 0 0 0 0 0 20 0 1 0 %s 1000 10\n' "$1" "$1" "${3:-4000}" "$2" > "$FP/$1/stat"
}
plant_stat 4242 777001
plant_stat 4343 777002
plant_stat 4545 777003 4999   # a REUSED pid: alive, readable, but in another session
got=$(SVC_PROCFS="$FP" _svc_starttime 4242)
[[ "$got" == 777001 ]] && pass "ident: field 22 read after the LAST ') ' of a comm holding parens and spaces" \
    || fail "ident: starttime parse got [$got]"
got=$(printf '4242 777001\n' | SVC_PROCFS="$FP" _svc_identity_confirmed)
[[ "$got" == 4242 ]] && pass "ident (a): a pid whose start time matches its snapshot is KEPT" \
    || fail "ident (a): got [$got]"
# (b) and (c) each ride beside a matching pair: an empty answer would also
# "drop" them, so the kept 4242 is what makes the drop a measurement.
got=$(printf '4343 777001\n4242 777001\n' | SVC_PROCFS="$FP" _svc_identity_confirmed)
[[ "$got" == 4242 ]] && pass "ident (b): a start-time MISMATCH (the pid was reused) is DROPPED, the match beside it kept" \
    || fail "ident (b): got [$got]"
got=$(printf '4444 777001\n4242 777001\n' | SVC_PROCFS="$FP" _svc_identity_confirmed)
[[ "$got" == 4242 ]] && pass "ident (c): an UNREADABLE stat (exited, or /proc unreadable) is DROPPED, the match beside it kept" \
    || fail "ident (c): got [$got]"
got=$(printf '4242\n4444\n' | SVC_PROCFS="$FP" _svc_identity_snapshot)
[[ "$got" == '4242 777001' ]] && pass "ident: the snapshot keeps only pids whose start time it can read" \
    || fail "ident: snapshot got [$got]"
# #1953 F3: with the swept sid, the session is read in the SAME stat read and
# must match. 4545 is readable but sits in session 4999, i.e. the listed member
# exited and its pid now belongs to a stranger. 4242 beside it is what makes the
# drop a measurement; without the sid both are kept (the control).
got=$(printf '4545\n4242\n' | SVC_PROCFS="$FP" _svc_identity_snapshot 4000)
[[ "$got" == '4242 777001' ]] && pass "ident (d): a pid no longer in the swept session is DROPPED at the snapshot, the member beside it kept" \
    || fail "ident (d): snapshot with sid got [$got]"
got=$(printf '4545\n4242\n' | SVC_PROCFS="$FP" _svc_identity_snapshot | tr '\n' ' ')
[[ "$got" == '4545 777003 4242 777001 ' ]] && pass "ident (d) control: without a sid the same two pids are both kept" \
    || fail "ident (d) control: got [$got]"
# The sweep end to end: the session lists 4242 (identifiable) and 4444 (no
# stat). Only 4242 may be signalled, and the dropped one is SAID.
out=$(
    SVC_PROCFS="$FP"
    _nexus_session_members() {
        if [[ ! -e "$ROOT/listed" ]]; then : > "$ROOT/listed"; printf '4242\n4444\n4545\n'; fi
    }
    kill() { printf 'kill %s\n' "$*" >> "$ROOT/kills"; }
    _svc_stop_session_survivors svc-i 4000 2>&1
)
kills=$(cat "$ROOT/kills" 2>/dev/null)
[[ "$kills" == 'kill -TERM 4242' ]] && pass "ident: the sweep TERMs the identified member only (got: $kills)" \
    || fail "ident: sweep signalled [$kills]"
grep -q '2 of 3 session 4000 member(s) have no readable start time, or are no longer in session 4000 — NOT signalled' <<<"$out" \
    && pass "ident: the unidentifiable member and the reused pid are named as NOT signalled" \
    || fail "ident: sweep output: $out"
unset NEXUS_ROOT
cleanup_case

# --- summary ---------------------------------------------------------------------
echo
echo "passed: $PASS  failed: $FAIL"
if (( FAIL == 0 )); then
    echo 'ALL TESTS PASSED'
    exit 0
else
    echo 'TESTS FAILED'
    exit 1
fi
