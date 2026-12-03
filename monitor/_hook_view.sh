# shellcheck shell=bash
# _hook_view.sh — a worker window's state read ONLY from Claude Code's own
# hook records (your-nexus#559, weak point 5 in docs/plans/weak-points.md).
#
# Sourced by monitor/pane-state.sh for the side-by-side ("shadow") log, and
# usable on its own. It reads files and nothing else: no tmux, no /proc.
#
# THE TURN MODEL. Every record carries the time of the event that wrote it;
# the NEWEST event decides. The records (all under <state-dir>, per window):
#
#   heartbeat/<w>.json      overwritten on UserPromptSubmit, PostToolUse,
#                           Notification, PermissionRequest and Stop
#                           (worker-heartbeat.sh): .state .event .last_activity
#   pending-tool/<w>.json   written on PreToolUse, removed on PostToolUse
#                           (hooks/pending-tool-record.sh): .ts, a tool is
#                           in flight
#   turn-failure/<w>.json   StopFailure other than a rate limit: .ts
#   over-limit/<w>.json     StopFailure on a rate limit: .ts
#
#   newest event                         hook view
#   ------------------------------------ ----------
#   UserPromptSubmit, PostToolUse        busy        (turn open)
#   PreToolUse (pending-tool newest)     busy        (a tool is running)
#   PermissionRequest / Notification     blocked
#     permission_prompt
#   Stop, Notification idle_prompt       idle
#   StopFailure, not a rate limit        failed      (turn died; input idle)
#   StopFailure, rate limit              over-limit
#   no record at all                     none
#   anything else                        unknown
#
# WHAT THIS CANNOT SEE, by construction (the list in
# docs/reference/pane-state-sources.md): an Esc interrupt (no Stop fires, so
# the view stays `busy` until the ~60 s idle_prompt Notification), a dialog
# drawn before any hook fires (workspace trust, login), queued input, and
# what the operator has typed into the input box. Those stay screen reads.
#
# Usage:
#   hook_view <state-dir> <window> <now-epoch>
# Sets (never prints):
#   HV_STATE  busy|idle|blocked|failed|over-limit|none|unknown
#   HV_EVENT  the deciding event, a short token (e.g. PostToolUse, Stop,
#             PreToolUse, StopFailure, Notification); `-` when none
#   HV_AGE    seconds since that event; `-` when none
#   HV_TOOL   1 when a tool is in flight (a pending-tool record newer than
#             the heartbeat), else 0
# Returns 0 always. Errors degrade to HV_STATE=unknown, never to a guess.

hook_view() {
    local sd="${1:-}" w="${2:-}" now="${3:-}"
    HV_STATE=none HV_EVENT=- HV_AGE=- HV_TOOL=0
    [[ -n "$sd" && -n "$w" && "$now" =~ ^[0-9]+$ ]] || { HV_STATE=unknown; return 0; }
    local hb="$sd/heartbeat/$w.json" pt="$sd/pending-tool/$w.json"
    local tf="$sd/turn-failure/$w.json" ol="$sd/over-limit/$w.json"
    local -a files=()
    local f
    for f in "$hb" "$pt" "$tf" "$ol"; do [[ -r "$f" ]] && files+=("$f"); done
    (( ${#files[@]} )) || return 0
    command -v jq >/dev/null 2>&1 || { HV_STATE=unknown; return 0; }

    # ONE jq process for every record. Each record is one line of JSON (every
    # writer uses `jq -c`/`-nc`), so the files are read as raw lines and each
    # line parsed on its own: a malformed record yields no row and is treated
    # as absent, without costing the rows of the others.
    # Each row: <file>\t<state>\t<event>\t<epoch>, `-` for an empty field (a
    # TAB is IFS whitespace to `read`, so an empty field would shift the rest).
    local rows
    rows=$(jq -R -r '(fromjson? // empty) | select(type == "object")
                   | [input_filename, (.state // "-"), (.event // .hook_event_name // "-"),
                      ((.last_activity // .ts // "-") | tostring | split(".")[0])]
                   | map(if . == "" then "-" else . end) | @tsv' \
           "${files[@]}" 2>/dev/null) || rows=""

    local hb_state="" hb_event="" hb_ts="" pt_ts="" tf_ts="" ol_ts=""
    local path st ev ts
    while IFS=$'\t' read -r path st ev ts; do
        [[ "$ts" =~ ^[0-9]+$ ]] || continue
        case "$path" in
            "$hb") hb_state="$st" hb_event="$ev" hb_ts="$ts"
                   [[ "$hb_event" == - ]] && hb_event="" ;;
            "$pt") pt_ts="$ts" ;;
            "$tf") tf_ts="$ts" ;;
            "$ol") ol_ts="$ts" ;;
        esac
    done <<<"$rows"

    # Pick the newest event. On a tie in whole seconds the order below wins:
    # a StopFailure stamp is written after the events of the turn it ends, and
    # a pending tool written in the same second as a heartbeat is the later
    # step of that turn. The heartbeat's Stop/idle beats an equal-second
    # pending-tool record left behind by an interrupted tool.
    local best=-1 kind=""
    [[ -n "$hb_ts" ]] && best=$hb_ts kind=hb
    if [[ -n "$pt_ts" ]]; then
        if (( pt_ts > best )); then
            best=$pt_ts kind=pt
        elif (( pt_ts == best )) && [[ "$hb_state" == busy || "$hb_state" == user_prompt ]]; then
            kind=pt
        fi
    fi
    [[ -n "$tf_ts" ]] && (( tf_ts >= best )) && best=$tf_ts kind=tf
    [[ -n "$ol_ts" ]] && (( ol_ts >= best )) && best=$ol_ts kind=ol
    [[ -n "$kind" ]] || { HV_STATE=unknown; return 0; }

    [[ -n "$pt_ts" && -n "$hb_ts" ]] && (( pt_ts >= hb_ts )) && HV_TOOL=1
    [[ -n "$pt_ts" && -z "$hb_ts" ]] && HV_TOOL=1
    HV_AGE=$(( now - best )); (( HV_AGE < 0 )) && HV_AGE=0

    case "$kind" in
        pt) HV_STATE=busy HV_EVENT=PreToolUse ;;
        tf) HV_STATE=failed HV_EVENT=StopFailure ;;
        ol) HV_STATE=over-limit HV_EVENT=StopFailure-limit ;;
        hb)
            HV_EVENT="${hb_event:--}"
            case "$hb_state" in
                busy|user_prompt)  HV_STATE=busy ;;
                permission_prompt) HV_STATE=blocked ;;
                idle_prompt)       HV_STATE=idle ;;
                *)                 HV_STATE=unknown ;;
            esac ;;
    esac
    return 0
}
