#!/usr/bin/env bash
# _agent-proc.sh — "does an AGENT run in this tmux pane?" (your-org/nexus-code#2016).
#
# ONE definition, sourced by monitor/send.sh (the `ng send` agent gate, #1962)
# and monitor/paste-followup.sh (the pre-paste refusal, #2016), so the two
# gates cannot drift into disagreeing about what an agent is.
#
# WHY A PASTE NEEDS IT. A paste is typed into whatever program owns the pane.
# On 2026-11-11 `paste-followup.sh services --file <772 chars>` pasted into the
# svc.sh cockpit, which read the prose as ~770 single-key commands and opened
# log splits across the operator's windows; paste-followup then reported
# `unconfirmed`, which was true and too late. A shell would have been worse: it
# would have run each line of the message as a command.
#
# THE IDENTITY TEST is the one pane-state.sh's `_pid_runs_claude` uses: the
# kernel's exe path first (raw readlink, ` (deleted)` stripped, so a binary
# upgraded in place still matches, #908), `comm` only when the exe link will
# not answer. A cmdline substring is NOT used: every sibling agent's argv
# holds its prompt, and a `tail -F ~/.claude/...` would match `*claude*`.
#
# Pure functions plus NEXUS_PANE_AGENT_* result variables; no side effects.
[[ -n "${_AGENT_PROC_SH_LOADED:-}" ]] && return 0
_AGENT_PROC_SH_LOADED=1

# nexus_pid_is_agent <pid> -> 0 claude/codex | 1 not
nexus_pid_is_agent() {
    local pid="$1" raw exe comm
    raw=$(readlink "/proc/$pid/exe" 2>/dev/null); exe="${raw% (deleted)}"
    case "$exe" in
        */@anthropic-ai/claude-code/*|*/@openai/codex*/bin/codex) return 0 ;;
    esac
    case "${exe##*/}" in claude|claude-code|claude.exe|codex) return 0 ;; esac
    if [[ -z "$exe" ]]; then
        comm=$(ps -o comm= -p "$pid" 2>/dev/null | tr -d '[:space:]')
        case "$comm" in claude|claude-code|claude.exe|codex) return 0 ;; esac
    fi
    return 1
}

# nexus_agent_proc_in_tree <pid> <depth> -> 0 found | 1 not found | 2 could not walk
# Depth 6 covers every shape on this board: the orchestrator's pane IS claude
# (depth 0); a worker is -zsh -> launcher -> claude (depth 2); Codex is
# node wrapper -> native codex (depth 1 below the launcher).
nexus_agent_proc_in_tree() {
    local pid="$1" depth="$2" kids kid rc unknown=0
    nexus_pid_is_agent "$pid" && return 0
    (( depth > 0 )) || return 1
    kids=$(pgrep -P "$pid" 2>/dev/null); rc=$?
    # pgrep: 0 matched, 1 no children, anything else (missing, failed fork)
    # means the walk saw NOTHING below here — not the same as "no agent".
    (( rc > 1 )) && return 2
    for kid in $kids; do
        nexus_agent_proc_in_tree "$kid" $(( depth - 1 )); rc=$?
        (( rc == 0 )) && return 0
        (( rc == 2 )) && unknown=1
    done
    (( unknown )) && return 2
    return 1
}

# nexus_pane_agent_verdict <tmux-target>
#   Asks about the pane a `paste-buffer -t <target>` would hit: for a window
#   target, its ACTIVE pane. Prints exactly one word and sets:
#     NEXUS_PANE_AGENT_PANE  %id     NEXUS_PANE_AGENT_PID   pane pid
#     NEXUS_PANE_AGENT_CMD   tmux's pane_current_command (display only)
#     NEXUS_PANE_AGENT_WHY   one line, for a refusal message
#   agent      a claude/codex process is in the pane's tree
#   not-agent  ESTABLISHED: the tree was walked and holds neither
#   dead       tmux reports pane_dead=1 (the caller's #745 guard words that)
#   unknown    tmux, /proc or pgrep did not answer; NOT a finding either way
nexus_pane_agent_verdict() {
    local tgt="$1" row id pid dead cmd rc
    NEXUS_PANE_AGENT_PANE=''; NEXUS_PANE_AGENT_PID=''; NEXUS_PANE_AGENT_CMD=''; NEXUS_PANE_AGENT_WHY=''
    row=$(tmux display-message -p -t "$tgt" '#{pane_id}|#{pane_pid}|#{pane_dead}|#{pane_current_command}' 2>/dev/null); rc=$?
    if (( rc != 0 )); then
        NEXUS_PANE_AGENT_WHY="tmux display-message failed for $tgt (rc $rc)"
        printf 'unknown'; return 0
    fi
    IFS='|' read -r id pid dead cmd <<<"$row"
    NEXUS_PANE_AGENT_PANE="$id"; NEXUS_PANE_AGENT_PID="$pid"; NEXUS_PANE_AGENT_CMD="$cmd"
    if [[ ! "$id" =~ ^%[0-9]+$ || ! "$pid" =~ ^[0-9]+$ ]]; then
        NEXUS_PANE_AGENT_WHY="tmux answered no pane id/pid for $tgt (got '${row:0:80}')"
        printf 'unknown'; return 0
    fi
    if [[ "$dead" == 1 ]]; then
        NEXUS_PANE_AGENT_WHY="pane $id is dead"
        printf 'dead'; return 0
    fi
    if [[ ! -r "/proc/$pid/stat" ]]; then
        NEXUS_PANE_AGENT_WHY="pane $id pid $pid is not visible in /proc"
        printf 'unknown'; return 0
    fi
    nexus_agent_proc_in_tree "$pid" 6; rc=$?
    case $rc in
        0) NEXUS_PANE_AGENT_WHY="pane $id (pid $pid) hosts a claude/codex process"
           printf 'agent' ;;
        1) NEXUS_PANE_AGENT_WHY="pane $id runs '${cmd:-?}' (pid $pid) and no claude/codex process is in its tree (depth 6)"
           printf 'not-agent' ;;
        *) NEXUS_PANE_AGENT_WHY="pane $id (pid $pid): the process walk could not complete (pgrep failed)"
           printf 'unknown' ;;
    esac
    return 0
}
