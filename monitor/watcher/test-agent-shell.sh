#!/usr/bin/env bash
# test-agent-shell.sh — every agent's Bash tool runs bash, and Grep/Glob are
# named at launch (your-org/nexus-code#1949).
#
# monitor/shellenv/agent-shell.sh exports CLAUDE_CODE_SHELL (the first bash >= 4)
# and NEXUS_AGENT_TOOLS_ARG (--allowedTools=Grep,Glob). The agent launchers
# source it and append the variable to the `claude` command line.
#
# Pinned here:
#   1. the precedence: an inherited CLAUDE_CODE_SHELL is kept,
#      NEXUS_AGENT_SHELL=inherit exports nothing, NEXUS_AGENT_SHELL=<path> is
#      tried first, a bash < 4 is skipped, and NEXUS_AGENT_SEARCH_TOOLS=shell
#      empties the tools arg;
#   2. every agent launcher that starts `claude` sources agent-shell.sh and
#      carries the tools arg on its command line (spawn-worker fresh + resume,
#      the claude-loop wrapper, the orchestrator respawn, bootstrap).
# NOT pinned: what Claude Code does with the two values. That was measured with
# real `claude -p` sessions on 2.1.309 (recorded on #1949); a stub cannot.
#
# Hermetic: every shell runs under `env -i`, and the fake bash fixtures live
# under this suite's mktemp root.
#
# Run: bash monitor/watcher/test-agent-shell.sh

set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$_test_dir/../.." && pwd)
AS="$REPO_ROOT/monitor/shellenv/agent-shell.sh"
# shellcheck disable=SC1091
. "$_test_dir/../_guard_population.sh"
gp_population() {
    printf '%s\n' monitor/shellenv/agent-shell.sh monitor/spawn-worker.sh \
        monitor/watcher/_respawn.sh monitor/bootstrap-install.sh monitor/claude-loop.sh
}
gp_handle "$@"
. "$_test_dir/_test_helpers.sh"

PASS=0; FAIL=0; SKIP=0
ok()  { printf '  PASS: %s\n' "$1"; _th_pass; }
bad() { printf '  FAIL: %s\n' "$1" >&2; _th_fail; }

WORK=$(mktemp -d -t agent-shell-XXXXXX) || { echo "FAIL: mktemp" >&2; exit 1; }
th_trap_exit 'rm -rf "$WORK"'

REAL_BASH=$(command -v bash)
# A "bash" that reports major version 3: its -c probe fails.
mkdir -p "$WORK/old" "$WORK/new"
printf '#!/bin/sh\nexit 1\n' > "$WORK/old/bash"; chmod +x "$WORK/old/bash"
ln -s "$REAL_BASH" "$WORK/new/bash"

# probe [VAR=val …] — source agent-shell.sh in a clean sh; print SHELL|ARG.
probe() {
    env -i HOME="$WORK" PATH="${PROBE_PATH:-/usr/bin:/bin}" "$@" /bin/sh -c \
        '. "$1"; printf "%s|%s" "${CLAUDE_CODE_SHELL-<unset>}" "$NEXUS_AGENT_TOOLS_ARG"' _ "$AS" 2>"$WORK/err"
}

echo "1. precedence"
r=$(probe)
case "$r" in
    */bash\|--allowedTools=Grep,Glob) ok "default: a bash path and --allowedTools=Grep,Glob ($r)" ;;
    *) bad "default: got '$r'" ;;
esac
r=$(probe CLAUDE_CODE_SHELL=/some/zsh)
[[ "$r" == "/some/zsh|--allowedTools=Grep,Glob" ]] && ok "an inherited CLAUDE_CODE_SHELL is kept" \
    || bad "inherited value: got '$r'"
r=$(probe NEXUS_AGENT_SHELL=inherit)
[[ "$r" == "<unset>|--allowedTools=Grep,Glob" ]] && ok "NEXUS_AGENT_SHELL=inherit exports nothing" \
    || bad "inherit: got '$r'"
r=$(probe NEXUS_AGENT_SHELL="$WORK/new/bash")
[[ "$r" == "$WORK/new/bash|"* ]] && ok "NEXUS_AGENT_SHELL=<path> is tried first" \
    || bad "explicit path: got '$r'"
r=$(PROBE_PATH="$WORK/old:/usr/bin:/bin" probe)
if [[ "$r" != "$WORK/old/bash|"* && "$r" == */bash\|* ]]; then
    ok "a bash < 4 on PATH is skipped for the next candidate ($r)"   # the positive control (guard-positive-controls.manifest)
else
    bad "version floor: got '$r'"
fi
r=$(probe NEXUS_AGENT_SEARCH_TOOLS=shell)
[[ "$r" == *"|" ]] && ok "NEXUS_AGENT_SEARCH_TOOLS=shell empties the tools arg" \
    || bad "search-tools opt-out: got '$r'"
[[ ! -s "$WORK/err" ]] && ok "silent on success (no stderr)" || bad "stderr: $(cat "$WORK/err")"

echo "2. every claude launcher sources it and carries the arg"
# <file> <expected count of agent-shell.sh sourcing lines> <expected count of tools-arg uses>
check_site() {
    local f="$REPO_ROOT/$1" want_src="$2" want_arg="$3" n_src n_arg
    n_src=$(grep -cF 'shellenv/agent-shell.sh' "$f")
    n_arg=$(grep -cF 'NEXUS_AGENT_TOOLS_ARG' "$f")
    if [[ "$n_src" -ge "$want_src" && "$n_arg" -ge "$want_arg" ]]; then
        ok "$1: sources agent-shell.sh ($n_src) and uses NEXUS_AGENT_TOOLS_ARG ($n_arg)"
    else
        bad "$1: agent-shell.sh lines=$n_src (want >= $want_src), NEXUS_AGENT_TOOLS_ARG uses=$n_arg (want >= $want_arg)"
    fi
}
check_site monitor/spawn-worker.sh 3 2
check_site monitor/watcher/_respawn.sh 1 1
check_site monitor/bootstrap-install.sh 1 1
check_site monitor/claude-loop.sh 0 1
# Every `claude` exec line in the two big launchers carries the arg: a new
# launch line added without it fails here, not in a live session.
for f in monitor/spawn-worker.sh monitor/watcher/_respawn.sh; do
    missing=$(grep -nE '"\$CLAUDE_BIN" --dangerously-skip-permissions' "$REPO_ROOT/$f" \
        | grep -vE '^[0-9]+:\s*#' | grep -vF 'NEXUS_AGENT_TOOLS_ARG' || true)
    [[ -z "$missing" ]] && ok "$f: every claude launch line carries the tools arg" \
        || bad "$f: launch line(s) without NEXUS_AGENT_TOOLS_ARG: $missing"
done

EXPECTED=13
_total=$(( PASS + FAIL ))
if (( _total != EXPECTED )); then
    printf '  FAIL: ASSERTION COUNT MISMATCH — %d ran, %d expected. An assertion did not execute.\n' \
        "$_total" "$EXPECTED" >&2
    _th_fail
fi
th_summary_and_exit
