#!/usr/bin/env bash
# monitor/hooks/read-allowlist-guard.sh — per-window READ ALLOW-LIST fence.
#
# Claude Code PreToolUse hook for Read, Grep, Glob, Bash and Monitor (reads), and
# Edit, Write and NotebookEdit (ONLY to protect the fence's own files).
# Motivation: your-org/your-nexus#557 — a worker must not see held-out
# samples, and every worker otherwise runs in bypassPermissions with no deny
# list. This is a MECHANICAL FENCE against ACCIDENTAL reads. It is not a
# security boundary against a worker that is trying to get out (see
# "KNOWN UNDETECTED" below).
#
# OFF BY DEFAULT. The hook does anything only when $NEXUS_READ_ALLOWLIST is
# set in the hook's environment. spawn-worker.sh exports it into the launcher
# of a window spawned with `--read-allowlist <file>` (and re-exports it on
# `--resume`, from monitor/.state/read-allowlist/<window>). For every other
# window the variable is unset and this script drains stdin and exits 0 on its
# first statement.
#
# THE LIST FILE: one absolute path prefix per line, `#` comments and blank
# lines ignored. Each prefix is resolved (symlinks, `..`) BEFORE comparison, and
# so is every path the hook examines. A path is allowed when it equals a
# prefix or lies below one.
#
# BLAST RADIUS: this hook is registered for every worker, so the unfenced path is
# the first statement below (env var unset: drain stdin, exit 0) and touches
# neither python, the checker file, the state directory nor the list.
#
# TAMPER-EVIDENCE: spawn pins the list's sha256 (NEXUS_READ_ALLOWLIST_SHA256);
# a changed list refuses EVERY call. Edit/Write/NotebookEdit and Bash writes
# (redirections, tee/cp/mv/rm/sed -i/...) to the list, its record, the refusal
# log, the hook and worker-settings.json are refused. Every refusal is appended
# to <state>/read-allowlist-refusals/<window>.log (unreadable to the window).
#
# FAIL-CLOSED once fenced: an unreadable/empty list, a missing python3 or a
# payload the hook cannot parse REFUSES the call (exit 2) rather than letting
# it through.
#
# IMPLICIT ALLOWS (so a session can function), each found by test:
#   * the list file itself          (so the refusal message can be followed)
#   * $NEXUS_READ_ALLOWLIST_WORKDIR  the worker's launch directory (-c)
#   * $NEXUS_ROOT/{monitor,skills}   tools, skills; NEVER monitor/.state (a
#                                    list entry under it is the only way in)
#   * OPT-IN at spawn (#2101): $TMPDIR (--read-allow-tmp, NEXUS_READ_ALLOW_TMP=1)
#     and $NEXUS_ROOT/locals (--read-allow-locals, NEXUS_READ_ALLOW_LOCALS=1)
#   * $HOME/.linuxbrew               brew toolchain
#   * system: /usr /bin /sbin /lib /lib64 /etc /dev
#             and /proc/{meminfo,cpuinfo,loadavg,version}
#   * <claude config dir>/projects/<slug>/<this session id>/tool-results/**
#     (the session's OWN spilled tool output; any session's if the payload
#     carries no session_id)
# Everything else, including the rest of $NEXUS_ROOT and $HOME, needs a list
# entry.
#
# TOOLS AND FIELDS:
#   Read  .tool_input.file_path
#   Grep  .tool_input.path (default: the payload cwd)
#   Glob  .tool_input.path (default: cwd) AND the literal directory prefix of
#         .tool_input.pattern when the pattern is absolute or climbs with `..`
#   Bash, Monitor  .tool_input.command — BEST EFFORT, see below.
#
# BASH IS BEST EFFORT. The hook does NOT parse shell. It splits the command
# into segments (`; && || | &`, newlines, `$(...)`, backticks, `( )`),
# tokenises each with shlex, follows `cd`, and checks every word that looks
# like a path after expanding ~ and $HOME/$NEXUS_ROOT/$TMPDIR, $PWD (the
# TRACKED cwd, not the hook's own) and variables assigned literally earlier in
# the same command.
#   CATCHES: literal absolute paths (`cat /data/proj-x/f`), `cd <path>` then
#   a relative read, `../` climbs resolved against the tracked cwd, `git -C
#   <path>`, `--opt=/path`, attached option values (`-c"open('/x')"`, `-rf/x`),
#   `:`/`,` path lists, literal `file:///x`, `env -C`/`--chdir`/`sudo -D <dir>`
#   followed like `cd` (a computed `cd`/chdir target refuses), `<` redirections, globs whose literal prefix is
#   outside (`cat /data/proj-*/f`), `ls ~`, `find /`, commands inside
#   `$(...)`/backticks/`bash -c '...'`/`eval`/`xargs <cmd>`, a symlink whose
#   target is fenced-off (resolved), and absolute paths written inside a quoted
#   interpreter argument (`python -c "open('/data/proj-x/f')"`).
#   CANNOT CATCH: computed paths (`p=$(echo /da""ta); cat $p/f` is flagged only
#   where the variable is unresolvable AND used by a known reader), paths built
#   by here-docs/printf/base64, interpreters running a script file whose
#   CONTENT reads a fenced path, paths arriving on stdin (`xargs`, `read`,
#   `while read f`), anything inside a binary/compiled program, symlinks that
#   sit INSIDE an allowed tree and point out (Grep/Glob recursion follows
#   them), and tools other than the five above (Edit, NotebookEdit, LSP,
#   WebFetch file://), HARD LINKS (a second name for a fenced inode has no
#   path to resolve), nested agents started by a method that drops the hook's
#   environment (a command that NAMES NEXUS_READ_ALLOWLIST is refused, but a
#   re-exec that clears the environment without naming it is not), a resume
#   record deleted TOGETHER with its `.fenced` tombstone (spawn-worker --resume
#   then respawns unfenced; a record gone with the tombstone present, or an
#   unreadable record, is refused, exit 32), and wrapper options outside the
#   fixed table in the checker (_WRAP_VALUED; `env -S '<cmd>'` is checked as a
#   word, not analysed as a command). Payloads that are malformed,
#   empty, without tool_name or over 1 MiB are REFUSED once fenced.
#   ALSO UNDETECTED (#2088, #2127): bare interpreter calls (`python3 -c`,
#   `R`, `node`, venv launchers) run unjudged, and a path built inside an
#   interpreter is invisible; shell-state cwd moves the tracked cwd does not
#   follow (`cd ~-`, `cd ~+`, `pushd +N`/`-N`, `popd`, CDPATH lookups).
#   ALSO NOT COVERED (skeptic verdict, your-org/nexus-code#2079): the implicit
#   allows are broad (/dev incl. /dev/shm, /etc);
#   a hook that exceeds Claude Code's default hook timeout proceeds (a
#   non-blocking error; no timeout is configured); a payload with no
#   session_id makes every session's tool-results readable; hand-rolled
#   `claude --resume` or watcher/boot recovery that bypasses spawn-worker comes
#   back unfenced (the env lives only in the launcher); `file://` forms are
#   caught only as literal `file:///path`; a child agent started without the
#   hook's environment is unfenced; the refusal log can be deleted by a writer
#   the hook does not see (append-by-convention, not tamper-evident).
#   A worker that edits this hook, the list file or its
#   own settings can lift the fence (the fence stops accidents, not intent).
# The full catalogue is in the PR that added this hook and in
# monitor/watcher/test-read-allowlist-guard.sh.
#
# Sub-agents: see the PR (hooks fire for in-process sub-agent tool calls,
# established by a real-binary run).
#
# Exit 0 = allow; exit 2 + stderr message = REFUSE (Claude Code feeds the
# stderr text back to the model).

[ -n "${NEXUS_READ_ALLOWLIST:-}" ] || { cat >/dev/null 2>&1; exit 0; }   # drain: an early exit would EPIPE the writer

set -u
_here=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

_payload=$(head -c 1048577 2>/dev/null || true)
if [ "${#_payload}" -gt 1048576 ]; then
    printf 'read-allowlist-guard: REFUSED (fail-closed): the hook payload is larger than 1 MiB and cannot be examined whole. List file: %s\n' "$NEXUS_READ_ALLOWLIST" >&2
    exit 2
fi
command -v jq >/dev/null 2>&1 || { printf 'read-allowlist-guard: REFUSED (fail-closed): jq is not available, so the call cannot be examined. List file: %s\n' "$NEXUS_READ_ALLOWLIST" >&2; exit 2; }
_tool=$(printf '%s' "$_payload" | jq -r '.tool_name // empty' 2>/dev/null) || _tool=""
# Tools this hook guards. A tool the matcher routes here that is not in this
# case is never consulted (test-hook-matcher-body-coherence.sh).
case "$_tool" in
    Read|Grep|Glob|Bash|Monitor|Edit|Write|NotebookEdit) : ;;
    "") printf 'read-allowlist-guard: REFUSED (fail-closed): the hook payload has no tool_name (malformed or empty), so the call cannot be examined. List file: %s\n' "$NEXUS_READ_ALLOWLIST" >&2; exit 2 ;;
    *) exit 0 ;;
esac

_py=$(command -v python3 2>/dev/null || true)
if [ -z "$_py" ]; then
    printf 'read-allowlist-guard: REFUSED (fail-closed): python3 is not available, so the call cannot be examined. List file: %s\n' "$NEXUS_READ_ALLOWLIST" >&2
    exit 2
fi
printf '%s' "$_payload" | "$_py" -I -B "$_here/read-allowlist-guard.py"
_rc=$?
[ "$_rc" -eq 0 ] && exit 0
# Anything but a clean allow refuses: a crashed checker is not a clearance.
[ "$_rc" -eq 2 ] || printf 'read-allowlist-guard: REFUSED (fail-closed): checker exited %s. List file: %s\n' "$_rc" "$NEXUS_READ_ALLOWLIST" >&2
exit 2
