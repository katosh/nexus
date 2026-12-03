# nexus agent shells — run every agent's Bash tool under bash (your-org/nexus-code#1949).
#
# Sourced (never executed) by the agent LAUNCHERS (spawn-worker.sh, the
# orchestrator respawn in watcher/_respawn.sh, bootstrap-install.sh), next to
# shellenv/tmpdir.sh. Not by locals-env.sh: services and helpers source that,
# and this choice belongs to agents. POSIX sh, silent on success.
#
# WHAT. Claude Code picks the Bash-tool shell from CLAUDE_CODE_SHELL (a bash or
# zsh path), else from $SHELL, else the first zsh then bash on PATH
# (code.claude.com/docs/en/env-vars). An operator whose login shell is zsh
# therefore gave every agent zsh, plus that operator's ~/.zshrc through the
# shell snapshot. This exports CLAUDE_CODE_SHELL=<first bash >= 4>, so every
# agent gets the same shell whoever runs the nexus.
#
# Precedence:
#   CLAUDE_CODE_SHELL already set  -> kept (an inherited value from a parent
#                                     agent, or the operator's own choice)
#   NEXUS_AGENT_SHELL=inherit      -> nothing exported; Claude Code's own
#                                     detection applies (the pre-#1949 behaviour)
#   NEXUS_AGENT_SHELL=<path>       -> tried first
#   otherwise                      -> bash on PATH, /bin/bash, /usr/bin/bash,
#                                     /usr/local/bin/bash
#
# bash >= 4 because 3.x (macOS /bin/bash) lacks mapfile and associative arrays.
# The version probe runs with BASH_ENV and ENV emptied, so it never sources the
# nexus prelude, and only when nothing is set yet, which is once per launcher.
# No usable bash means one stderr line and no export.
if [ -z "${CLAUDE_CODE_SHELL:-}" ] && [ "${NEXUS_AGENT_SHELL:-}" != inherit ]; then
    for _nas_c in "${NEXUS_AGENT_SHELL:-}" "$(command -v bash 2>/dev/null)" \
                  /bin/bash /usr/bin/bash /usr/local/bin/bash; do
        [ -n "$_nas_c" ] && [ -x "$_nas_c" ] || continue
        if BASH_ENV= ENV= "$_nas_c" -c '[ "${BASH_VERSINFO[0]:-0}" -ge 4 ]' 2>/dev/null; then
            export CLAUDE_CODE_SHELL="$_nas_c"
            break
        fi
    done
    if [ -z "${CLAUDE_CODE_SHELL:-}" ]; then
        echo "nexus agent-shell: no bash >= 4 found (NEXUS_AGENT_SHELL='${NEXUS_AGENT_SHELL:-}'); Claude Code will pick the shell from \$SHELL (${SHELL:-unset}). See your-org/nexus-code#1949." >&2
    fi
    unset _nas_c
fi

# SEARCH TOOLS. On Linux, Claude Code leaves the Grep and Glob tools out of the
# default tool set and shadows `grep`/`find` in the Bash tool with embedded
# ugrep/bfs (code.claude.com/docs/en/tools-reference, "Glob tool behavior").
# Their argument dialects differ from GNU's and fail as silent zeros (#618,
# #849, #1158, #1461). Naming either tool in --allowedTools at launch restores
# both AND returns the real /bin/grep and /usr/bin/find to the shell (measured
# 2.1.309, with and without --dangerously-skip-permissions). A settings allow
# rule does NOT do this, so it has to be a launch flag. The launchers append
# this variable to the `claude` command line; the `=` form keeps the variadic
# flag from swallowing a following prompt argument.
# NEXUS_AGENT_SEARCH_TOOLS=shell keeps the harness default.
if [ "${NEXUS_AGENT_SEARCH_TOOLS:-}" = shell ]; then
    export NEXUS_AGENT_TOOLS_ARG=''
else
    export NEXUS_AGENT_TOOLS_ARG='--allowedTools=Grep,Glob'
fi
