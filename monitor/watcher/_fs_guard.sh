#!/usr/bin/env bash
# _fs_guard.sh — keep the watcher ALIVE and HONEST when the project
# filesystem goes read-only (your-org/nexus-code#473).
#
# Sourced by monitor/watcher/main.sh after _lib.sh. Side-effect-free:
# function definitions plus in-memory incident state, nothing else — so
# tests can source it, drive it against a 0555 fixture, and observe every
# transition without a real read-only mount.
#
# Depends (at CALL time, not source time) on:
#   _nexus_dir_writable, _nexus_critical_alarm, _nexus_rofs_alarm_text,
#   _nexus_github_incident_escalate, _nexus_fs_incident_record,
#   _nexus_fs_incident_close_comment   (all monitor/watcher/_lib.sh)
#   log, STATE_DIR, NEXUS_ROOT, TARGET (main.sh)
#   _idle_list_worker_windows (monitor/watcher/_idle_probe.sh; the worker
#   broadcast, your-org/nexus-code#1724 — skipped and logged when absent)
#
# THE POINT. On 2026-06-29 and again on 2026-07-09 the project tree went
# read-only and the watcher did not degrade — it vanished. Both incidents
# run the same script: `version_check` sees drifted sources, fires
# `launcher.sh --replace`, the launcher SIGTERMs the incumbent, and the
# successor dies in `>>"$LOGFILE"` — a FRESH open() — before `main.sh`
# executes one line. The incumbent it replaced was fine: it held its log
# fd from before the remount and had been logging normally throughout.
#
# So the guard has two halves, and both matter:
#   * do not die   — degrade, keep looping, keep something alive that can
#                    observe the condition and notice recovery;
#   * do not lie   — probe with a fresh open() every cycle, never through
#                    a held fd, which would report healthy mid-outage.

# Incident state, held IN MEMORY, deliberately. There is nowhere to write a
# rate-limit cursor during the incident — that is the whole condition — and
# the process dies with the incident anyway, so a file would buy nothing and
# cost a write we cannot make. FS_ESCALATED is what makes the alert fire
# exactly once: an alert that repeats every cycle is an alert that gets muted.
#
# `:=` so a test (or a re-source) may seed them without being clobbered.
: "${FS_DEGRADED:=0}"         # 1 while the project FS is not writable
: "${FS_ONSET:=0}"            # epoch of the first cycle whose probe FAILED
: "${FS_LAST_OK:=0}"          # epoch of the last cycle whose probe SUCCEEDED
: "${FS_ESCALATED:=0}"        # 1 once this incident has been escalated
: "${FS_CHANNELS:=}"          # escalation channels that actually delivered
: "${FS_DEGRADED_CYCLES:=0}"
# The repeating DEGRADED note (your-org/nexus-code#1724), in memory like the
# rest: the next epoch a note is due, the current gap, and how many went out.
: "${FS_NOTE_NEXT:=0}"
: "${FS_NOTE_GAP:=0}"
: "${FS_NOTE_COUNT:=0}"
# The worker broadcast's carry-over queue (skeptic F4 on #1799): pane names,
# newline-separated, still owed the current broadcast; see _fs_broadcast_drain.
# FS_BC_STOPPED = a STOP was broadcast this incident (so a heal owes RESUME).
: "${FS_BC_QUEUE:=}"
: "${FS_BC_KIND:=}"
: "${FS_BC_TEXT:=}"
: "${FS_BC_N:=0}"
: "${FS_BC_OK:=0}"
: "${FS_BC_STOPPED:=0}"
# Blips and remounts (your-org/nexus-code#1905). FS_BLIP_TIMES: epochs of the
# probe-seen blips inside the flap window. FS_FLAP_NOTED: when the flap note
# last went out. FS_SENTINEL_*: the held directory fd on NEXUS_ROOT and the
# path it read when opened. FS_RETRY_CURSOR: bytes of the writers' retry
# ledger already reported. FS_BC_RESTORED / FS_BC_INHERITED_STOP: the
# broadcast state a previous watcher left (#1906).
: "${FS_BLIP_TIMES:=}"
: "${FS_FLAP_NOTED:=0}"
: "${FS_SENTINEL_FD:=}"
: "${FS_SENTINEL_BASE:=}"
: "${FS_RETRY_CURSOR:=}"
: "${FS_BC_RESTORED:=0}"
: "${FS_BC_INHERITED_STOP:=0}"
: "${FS_BC_RESUME_OWED:=0}"   # panes still STOPPED by an earlier outage whose RESUME was dropped
_FS_GUARD_MONITOR_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)

# ---------------------------------------------------------------------------
# THE DEGRADED NOTE — the watcher keeps TALKING while it cannot operate
# (your-org/nexus-code#1724). The one-shot escalation below fires at onset;
# an 18 h incident then went silent for 18 h. Every degraded cycle now asks
# whether a short note is due, on a DOUBLING backoff (first after
# MONITOR_FS_DEGRADED_NOTE_BASE_SECONDS, default 300; capped at
# MONITOR_FS_DEGRADED_NOTE_MAX_SECONDS, default 3600), so it never stops while
# the condition holds and never floods (the #1713 lesson).
#
# WHERE IT GOES, and what it must never do. It is delivered through the SAME
# paste path as every emit (`paste_to_target`): the typed/undecidable-input
# refusal (an operator draft is never typed over), the overlay and dead-pane
# refusals, the Enter handling and the submit receipt all apply. That path's
# only writes (its per-target lock and the deferral counter) live under
# $STATE_DIR, which is the very directory that failed, so for this one call
# STATE_DIR points at a private run dir outside the tree. When the pane
# refuses, NOTHING is typed: the note survives in the watcher log (a held fd)
# and in the status file `ng degraded status` reads. There is no raw
# `send-keys` fallback, on purpose.
#
# The status file lives in the degraded run dir (mode 0700), resolved by
# monitor/_degraded-rundir.sh from the session-managed $TMPDIR, never a
# hardcoded path (operator, 2026-10-10, #1724): small state only, and the
# scratch tree is never the detached mount. A sandbox restart wiping it loses
# only a live status, never a record. NEXUS_DEGRADED_RUNDIR overrides.
# shellcheck source=../_degraded-rundir.sh
. "$_FS_GUARD_MONITOR_DIR/_degraded-rundir.sh"
_fs_rundir_path() {   # -> the run dir's path, or rc 1 (no managed place); creates nothing
    nexus_degraded_rundir
}
_fs_status_path() {   # <state_dir> -> its status file's path, or rc 1; creates nothing
    local d; d=$(_fs_rundir_path) || return 1
    printf '%s/%s.status' "$d" "$(printf '%s' "${1:?}" | tr -c 'A-Za-z0-9._-' '_')"
}
_fs_rundir() {   # -> the run dir (created 0700), or rc 1
    local d; d=$(_fs_rundir_path) || return 1
    ( umask 077; mkdir -p "$d" ) 2>/dev/null
    [[ -d "$d" && -w "$d" ]] || return 1
    printf '%s' "$d"
}
_fs_status_file() {   # <state_dir> -> path of its status file (run dir created)
    _fs_rundir >/dev/null || return 1
    _fs_status_path "$1"
}

# _fs_note_due <now> — 0 when a note is due now; advances the backoff.
_fs_note_due() {
    local now="${1:?now}" base="${MONITOR_FS_DEGRADED_NOTE_BASE_SECONDS:-300}" cap="${MONITOR_FS_DEGRADED_NOTE_MAX_SECONDS:-3600}"
    [[ "$base" =~ ^[0-9]+$ ]] && (( base > 0 )) || base=300
    [[ "$cap" =~ ^[0-9]+$ ]] && (( cap >= base )) || cap=$(( base > 3600 ? base : 3600 ))
    if (( FS_NOTE_NEXT == 0 )); then
        FS_NOTE_GAP=$base; FS_NOTE_NEXT=$(( FS_ONSET + base ))
    fi
    (( now >= FS_NOTE_NEXT )) || return 1
    FS_NOTE_GAP=$(( FS_NOTE_GAP * 2 )); (( FS_NOTE_GAP > cap )) && FS_NOTE_GAP=$cap
    FS_NOTE_NEXT=$(( now + FS_NOTE_GAP ))
    return 0
}

# _fs_probe_detail — "<VERDICT> <detail>" for $STATE_DIR from degraded-probe.sh
# (EROFS / ENOSPC / EACCES / HANG / …), bounded; "UNKNOWN probe unavailable"
# when the probe itself cannot run.
_fs_probe_detail() {
    local probe="$_FS_GUARD_MONITOR_DIR/degraded-probe.sh" row v d
    [[ -r "$probe" ]] || { printf 'UNKNOWN degraded-probe.sh unavailable'; return 0; }
    # CAPTURE, THEN MATCH: no early-exit reader on the producer's pipe (#682).
    local raw line
    raw=$(bash "$probe" --timeout "${MONITOR_FS_DEGRADED_PROBE_TIMEOUT:-3}" \
            --surface "state=$STATE_DIR" 2>/dev/null)
    row=""
    while IFS= read -r line; do
        [[ "$line" == "surface=state "* ]] && { row="$line"; break; }
    done <<<"$raw"
    v=$(sed -n 's/.* verdict=\([A-Z]*\).*/\1/p' <<<"$row")
    d=$(sed -n 's/.* detail=//p' <<<"$row")
    printf '%s %s' "${v:-UNKNOWN}" "${d:-no detail}"
}

# _fs_status_write <key=value>... — rewrite the status file (best-effort).
_fs_status_write() {
    local f; f=$(_fs_status_file "$STATE_DIR") || return 1
    { printf '%s\n' "$@"; printf 'updated=%s\n' "$(date +%s 2>/dev/null)"; } > "$f.tmp" 2>/dev/null \
        && mv -f "$f.tmp" "$f" 2>/dev/null
}

# _fs_note_deliver <text> — paste the note through paste_to_target with a
# private STATE_DIR. Prints the delivery word; never types anything itself.
_fs_note_deliver() {   # <text> [target, default $TARGET]
    local text="$1" target="${2:-${TARGET:-}}" fn="${FS_NOTE_PASTE_FN:-paste_to_target}" rd body rc=0
    declare -F "$fn" >/dev/null 2>&1 || { printf 'not-delivered (no paste path loaded)'; return 0; }
    [[ -n "$target" ]] || { printf 'not-delivered (no target)'; return 0; }
    rd=$(_fs_rundir) || { printf 'not-delivered (no writable run dir)'; return 0; }
    mkdir -p "$rd/paste-state" 2>/dev/null
    body="$rd/note.$$.${RANDOM}.md"
    { printf '%s\n' "$text"; printf -- '--- nexus-emit-sig %s %s ---\n' "$(date -Is)" "fsnote$$${RANDOM}"; } > "$body" 2>/dev/null \
        || { printf 'not-delivered (cannot stage the body)'; return 0; }
    # Writes go to the private dir; the session-id lookup reads the REAL one
    # (heartbeats are readable on a read-only tree). your-org/nexus-code#1906.
    PASTE_SID_STATE_DIR="$STATE_DIR" STATE_DIR="$rd/paste-state" "$fn" "$target" "$body" no-liveness-stamp; rc=$?
    rm -f "$body" 2>/dev/null
    case "$rc" in
        0) printf 'delivered' ;;
        7) printf 'refused (input box holds typed or undecidable text, or an overlay is up; nothing typed)' ;;
        6) printf 'not-submitted (left for the operator; not re-pasted)' ;;
        2) printf 'not-delivered (target window absent)' ;;
        5) printf 'not-delivered (target is a dead pane)' ;;
        4) printf 'unconfirmed (pasted and Enter sent; no receipt; not re-pasted)' ;;
        *) printf 'not-delivered (paste rc %s; retried at the next note)' "$rc" ;;
    esac
}

# _fs_degraded_note_tick <now> — called once per degraded cycle.
_fs_degraded_note_tick() {
    local now="${1:-$(date +%s)}" dur pd verdict detail text delivery
    dur=$(( now - FS_ONSET )); (( dur < 0 )) && dur=0
    _fs_note_due "$now" || return 0
    FS_NOTE_COUNT=$(( FS_NOTE_COUNT + 1 ))
    pd=$(_fs_probe_detail); verdict="${pd%% *}"; detail="${pd#* }"
    text="[nexus watcher] DEGRADED for ${dur}s: cannot write ${STATE_DIR} (${verdict}: ${detail}). The loop is alive; the scheduler is suspended. Next note in ${FS_NOTE_GAP}s. Details: monitor/ng degraded status"
    delivery=$(_fs_note_deliver "$text")
    log "fs-guard: DEGRADED note #${FS_NOTE_COUNT} (${verdict}) — ${delivery}"
    _fs_status_write mode=degraded "state_dir=$STATE_DIR" "onset=$FS_ONSET" \
        "verdict=$verdict" "detail=$detail" "notes=$FS_NOTE_COUNT" "last_note=$now" \
        "next_note=$FS_NOTE_NEXT" "delivery=$delivery" || true
}

# _fs_broadcast_workers <stop|resume> <seconds> — tell every live WORKER
# pane, once per transition, that the tree went read-only (stop and wait) or
# healed (resume). your-org/nexus-code#1724, operator 2026-10-09: "The workers
# may be informed to stop and wait for restart before commencing their work,
# so they don't all have to find out the hard way." Before this, each worker
# discovered the outage by its own failing write, and `ng send` could not
# broadcast for the orchestrator (its ledger is on the same tree).
#
# Same delivery path as the DEGRADED note (_fs_note_deliver: the draft,
# overlay and dead-pane refusals all apply, writes go to the private run dir),
# so a worker with an operator draft in its box gets NOTHING typed. These
# pastes carry no ledger stamp (the ledger is what failed), so a worker's
# submit of one can read as operator input until the tree heals. Set
# MONITOR_FS_DEGRADED_BROADCAST=0 to turn the broadcast off.
#
# RESUME IS NOT GUARANTEED, and the STOP text says so (skeptic F2 on
# your-org/nexus-code#1799): all 18 RO onsets in this nexus's watcher.log
# (2026-09-28..10-10) ended in a sandbox restart, never an in-process heal,
# and a restarted watcher starts with FS_DEGRADED=0 and a wiped run dir. So a
# session resumed after a restart must read that as RESUME.
# _fs_relocation_in_force -> the pointer path, rc 0, when `ng degraded enter`
# (#1724) is still in force for $STATE_DIR; rc 1 otherwise (or no resolver).
# A heal does NOT undo a relocation: the ledger and inbox stay in the run dir,
# a tmpfs a sandbox restart wipes, until someone runs `ng degraded exit`, and
# nothing else prompts that (skeptic on #1830). So the heal says it.
_fs_relocation_in_force() {
    declare -F nexus_degraded_pointer_path >/dev/null 2>&1 || return 1
    local p
    p=$(nexus_degraded_pointer_path "$STATE_DIR" 2>/dev/null) || return 1
    [[ -n "$p" && -f "$p" ]] || return 1
    printf '%s' "$p"
}
FS_RELOC_PTR=""

# _fs_relocation_lost_check — ONCE per watcher process, on a writable cycle: a
# loss marker with no pointer means `ng degraded enter` was never exited and a
# sandbox restart wiped the run dir (skeptic F1 on #1830). A restarted watcher
# starts with FS_DEGRADED=0 and never sees a heal, so the heal path cannot
# report this; its first writable cycle can. Read through
# nexus_degraded_lost_records (the one reader), which also returns the losses
# a later `enter` appended to the lost record: those are reported even while
# a NEW relocation is in force (the #1724 residual).
FS_LOSS_CHECKED=0
_fs_relocation_lost_check() {
    (( FS_LOSS_CHECKED )) && return 0
    FS_LOSS_CHECKED=1
    declare -F nexus_degraded_lost_records >/dev/null 2>&1 || return 0
    local recs n p first now=""
    recs=$(nexus_degraded_lost_records "$STATE_DIR" 2>/dev/null) || return 0
    n=$(grep -c . <<<"$recs")
    (( n > 0 )) || return 0
    p=$(nexus_degraded_pointer_path "$STATE_DIR" 2>/dev/null) || p=""
    [[ -n "$p" && -f "$p" ]] && now=" A newer relocation is in force now: run monitor/ng degraded exit to bring it home first; the loss is listed again after."
    if (( n == 1 )); then
        first="a degraded relocation (ng degraded enter) was never exited, and the run dir that held it was wiped"
    else
        first="${n} degraded relocations (ng degraded enter) were never exited, and the run dirs that held them were wiped"
    fi
    log "fs-guard: LOST — ${n} degraded relocation(s) never exited, run dir gone (marker/lost record under ${CLAUDE_CONFIG_DIR:-?}/nexus-degraded); their staged ledger rows and requests did not reach the tree"
    _fs_note_deliver "[nexus watcher] LOST: ${first}, almost certainly by a sandbox restart. Ledger rows and requests written while in force are gone. Run monitor/ng degraded exit for what and since when, then --ack-loss.${now}" \
        || log "fs-guard: WARN the LOST note did not reach ${TARGET:-the orchestrator}"
}

_fs_broadcast_workers() {
    local kind="$1" secs="${2:-0}" text name _a _i
    [[ "${MONITOR_FS_DEGRADED_BROADCAST:-1}" == 0 ]] && return 0
    declare -F "${FS_WORKER_LIST_FN:-_idle_list_worker_windows}" >/dev/null 2>&1 || {
        log "fs-guard: worker broadcast ($kind) skipped — no worker lister loaded"; return 0; }
    if [[ "$kind" == stop ]]; then
        text="[nexus watcher] The project tree is READ-ONLY (cannot write ${STATE_DIR}). Writes, commits, pushes, ng send, ng longjob and test runs in the tree will fail until the sandbox is restarted from outside. STOP starting new work that writes there: record your resume point in your context, do not retry failing writes in a loop, and WAIT. Continue when EITHER a RESUME note arrives OR your session is resumed after a sandbox restart (the usual end of an outage: a restarted watcher cannot send RESUME). Reach the orchestrator with SendMessage. Details: monitor/ng degraded status"
    else
        local _for="after ${secs}s read-only"
        [[ "$secs" =~ ^[0-9]+$ ]] || _for="after a read-only outage that outlived a watcher restart"
        text="[nexus watcher] RESUME: the project tree is writable again ${_for}. Re-run any write that failed during the outage (reports, commits, ledger rows), check that files you staged elsewhere are copied back, then continue your task."
        [[ -n "$FS_RELOC_PTR" ]] && text="$text A degraded relocation (ng degraded enter) is still in force, so the ledger and inbox are still written outside the tree; the orchestrator owes monitor/ng degraded exit."
    fi
    # A transition supersedes whatever the previous one left queued: a STOP
    # still owed when the tree heals is moot (they all get RESUME), and vice
    # versa. Said out loud, so a short tally is never mistaken for refusals.
    if [[ -n "$FS_BC_QUEUE" ]]; then
        log "fs-guard: worker broadcast (${FS_BC_KIND}) superseded by ($kind) — $(printf '%s\n' "$FS_BC_QUEUE" | grep -c .) undelivered pane(s) dropped"
    fi
    FS_BC_QUEUE=""
    while IFS=$'\t' read -r name _a _i; do
        [[ -n "$name" ]] || continue
        FS_BC_QUEUE+="$name"$'\n'
    done < <("${FS_WORKER_LIST_FN:-_idle_list_worker_windows}" 2>/dev/null)
    FS_BC_KIND="$kind"; FS_BC_TEXT="$text"; FS_BC_N=0; FS_BC_OK=0
    _fs_bc_save
    _fs_broadcast_drain
    return 0
}

# _fs_broadcast_drain — deliver the queued broadcast for at most
# MONITOR_FS_BROADCAST_BUDGET_SECONDS (default 30) of this tick, at least one
# pane per call, and CARRY the rest to the next tick (skeptic F4 on
# your-org/nexus-code#1799). Each pane is one full paste_to_target — lock,
# paste, submit confirmation, Enter — measured at ~3.0 s per pane through the
# real chain on a throwaway tmux server (plain panes, no session id); the
# primitive's documented worst case is ~9 s plus a 3 s render re-look, under
# a 20 s lock wait. Serial and unbounded, a 20-pane board stalled the tick
# for a minute or more, and at HEAL that stall is the scheduler's first tick.
# Kept in-process rather than in a background child on purpose: the queue is
# what keeps STOP and RESUME to one pane in order, and what lets a heal drop
# the STOPs not yet sent. Called from _fs_guard_tick every cycle; a no-op
# when nothing is queued.
_fs_broadcast_drain() {
    [[ -n "$FS_BC_QUEUE" ]] || return 0
    local budget="${MONITOR_FS_BROADCAST_BUDGET_SECONDS:-30}" t0=$SECONDS name d left
    [[ "$budget" =~ ^[0-9]+$ ]] || budget=30
    # A RESUME gets its own, larger budget (your-org/nexus-code#1906): it runs
    # on a writable tree, nothing else is waiting on it, and every pane left
    # queued waits a whole scheduler tick (minutes) for the next drain.
    # CHOSEN default 120: about 20 panes at the measured ~3-5 s per pane once
    # the session id is found (it was not, which made each pane 26-60 s).
    if [[ "$FS_BC_KIND" == resume ]]; then
        budget="${MONITOR_FS_RESUME_BUDGET_SECONDS:-120}"
        [[ "$budget" =~ ^[0-9]+$ ]] || budget=120
    fi
    while [[ -n "$FS_BC_QUEUE" ]]; do
        name="${FS_BC_QUEUE%%$'\n'*}"; FS_BC_QUEUE="${FS_BC_QUEUE#*$'\n'}"
        [[ -n "$name" ]] || continue
        FS_BC_N=$(( FS_BC_N + 1 ))
        d=$(_fs_note_deliver "$FS_BC_TEXT" "$name")
        [[ "$d" == delivered ]] && FS_BC_OK=$(( FS_BC_OK + 1 ))
        log "fs-guard: worker broadcast (${FS_BC_KIND}) to ${name} — ${d}"
        _fs_bc_save
        if [[ -n "$FS_BC_QUEUE" ]] && (( SECONDS - t0 >= budget )); then
            left=$(printf '%s' "$FS_BC_QUEUE" | grep -c .)
            log "fs-guard: worker broadcast (${FS_BC_KIND}): ${budget}s tick budget spent after ${FS_BC_N} pane(s); ${left} carried to the next tick"
            return 0
        fi
    done
    log "fs-guard: worker broadcast (${FS_BC_KIND}): ${FS_BC_OK} of ${FS_BC_N} worker pane(s) delivered"
    FS_BC_KIND=""; FS_BC_TEXT=""
    _fs_bc_save
    return 0
}

# ---------------------------------------------------------------------------
# THE PAGE — Pushover → ntfy → SMTP via monitor/notify.sh (RO7, 2026-10-12).
# A 4 h 45 m read-only incident (03:42–08:28) escalated via
# [sandbox-notify,github-issue,tmux-display] and NEVER PAGED the operator: no
# leg of this escalation called notify.sh, the one channel that reaches a phone
# at 03:42. notify.sh itself needs nothing writable in the tree (measured: rc 0
# and the push delivered from a chmod a-w copy), so the page is DELIVERED FIRST
# and the only state it keeps — a rate stamp — is written AFTER, outside the
# tree (the degraded run dir), and best-effort: no state write can suppress it.
#
# THE BOUND. The fire-once latch resets on every recovery, so a tree that
# flaps RO/RW would page per flap. A page is therefore suppressed while the
# LAST page is younger than MONITOR_FS_PUSH_MIN_INTERVAL_SECONDS (default 1800,
# chosen: RO8 recurred 4 h 52 m after RO7's onset and must page; a flap every
# few seconds pages at most twice an hour). "Last" is the MAX of this process's
# memory and the stamp, so an unwritable run dir still bounds the one process
# that escalates; a stamp that cannot be READ never suppresses (send is the
# safe direction). Emergency priority, so the email leg fires too.
# Knobs: MONITOR_OPERATOR_ALERT_PUSH_ENABLED (the operator's one push switch),
# NEXUS_FS_PUSH_CMD (default $NEXUS_ROOT/monitor/notify.sh; tests stub it),
# MONITOR_FS_PUSH_TIMEOUT_SECONDS (default 45). NEXUS_NOTIFY_QUIET=1 skips it.
: "${FS_PUSH_LAST:=0}"
_fs_push_stamp_path() {
    local d; d=$(_fs_rundir_path) || return 1
    printf '%s/%s.push' "$d" "$(printf '%s' "${STATE_DIR:-.}" | tr -c 'A-Za-z0-9._-' '_')"
}
# _fs_push_page <text> — rc 0 iff a notify.sh backend accepted the page. Sets
# FS_PUSH_VERDICT (delivered|throttled|skipped:<why>|failed:rc=<n>) rather than
# printing it: a command-substitution caller would run it in a SUBSHELL and lose FS_PUSH_LAST.
_fs_push_page() {
    local text="$1" cmd tmo iv now last st sf rc
    cmd="${NEXUS_FS_PUSH_CMD:-${NEXUS_ROOT:-}/monitor/notify.sh}"
    case "${MONITOR_OPERATOR_ALERT_PUSH_ENABLED:-true}" in
        false|0|no|off|FALSE|NO|OFF) FS_PUSH_VERDICT='skipped:disabled'; return 1 ;;
    esac
    [[ "${NEXUS_NOTIFY_QUIET:-0}" == 1 ]] && { FS_PUSH_VERDICT='skipped:NEXUS_NOTIFY_QUIET'; return 1; }
    [[ -x "$cmd" ]] || { FS_PUSH_VERDICT='skipped:no-notify-cmd'; return 1; }
    command -v timeout >/dev/null 2>&1 || { FS_PUSH_VERDICT='skipped:no-timeout-on-PATH'; return 1; }
    iv="${MONITOR_FS_PUSH_MIN_INTERVAL_SECONDS:-1800}"; [[ "$iv" =~ ^[0-9]+$ ]] || iv=1800
    tmo="${MONITOR_FS_PUSH_TIMEOUT_SECONDS:-45}";      [[ "$tmo" =~ ^[0-9]+$ ]] && (( tmo > 0 )) || tmo=45
    now=$(date +%s 2>/dev/null || echo 0)
    last=$FS_PUSH_LAST; [[ "$last" =~ ^[0-9]+$ ]] || last=0
    sf=$(_fs_push_stamp_path 2>/dev/null) || sf=''
    st=''; [[ -n "$sf" ]] && { IFS= read -r st < "$sf"; } 2>/dev/null
    [[ "$st" =~ ^[0-9]+$ ]] && (( st > last )) && last=$st
    if (( last > 0 && now >= last && now - last < iv )); then
        FS_PUSH_VERDICT='throttled'; return 1
    fi
    # DELIVERY FIRST. No --email-status-file: that is a write, and the only
    # place a caller usually points it is the tree that just died.
    timeout "$tmo" "$cmd" "nexus: project FS READ-ONLY — restart the sandbox" "$text" \
        --priority emergency --require-delivery --quiet >/dev/null 2>&1
    rc=$?
    (( rc == 0 )) || { FS_PUSH_VERDICT="failed:rc=$rc"; return 1; }
    # State AFTER delivery, best-effort, never in the tree.
    FS_PUSH_LAST=$now
    if [[ -n "$sf" ]] && _fs_rundir >/dev/null 2>&1; then
        { printf '%s\n' "$now" > "$sf"; } 2>/dev/null || true
    fi
    FS_PUSH_VERDICT=delivered
    return 0
}

# Escalate the read-only condition exactly ONCE per incident, over channels
# that survive a read-only project FS, in preference order:
#   1. sandbox-notify  — pure PATH resolution + exec; no temp file, no cache
#   1b. a push PAGE    — monitor/notify.sh (Pushover/ntfy/email); see above
#   2. a GitHub issue  — mint-token.sh caches under $HOME/.claude, a
#                        DIFFERENT mount; a warm cache serves read-only
#   3. a tmux paste    — last resort, only if 1, 1b and 2 all failed
_fs_escalate_once() {
    (( FS_ESCALATED )) && return 0
    FS_ESCALATED=1
    local chans='' oob='' text
    text=$(_nexus_rofs_alarm_text "$STATE_DIR" "watcher main.sh")

    # `_nexus_critical_alarm` returns 0 whenever it RANG, but stderr is its
    # floor — it "rings" even on a host with no `sandbox-notify` binary, where
    # stderr goes to a log on the filesystem that just died. So track the
    # channels that actually reached a HUMAN OUT-OF-BAND (`oob`) separately
    # from what we report (`chans`). Only an empty `oob` justifies interrupting
    # the orchestrator's pane. Crediting stderr as delivery would leave a
    # notify-less host silently unescalated.
    if _nexus_critical_alarm "watcher-rofs" \
        "${MONITOR_ROFS_ALARM_THROTTLE_SECONDS:-120}" "$text"; then
        if command -v sandbox-notify >/dev/null 2>&1; then
            chans='sandbox-notify'; oob='sandbox-notify'
        else
            chans='stderr'   # logged, NOT delivered — deliberately not `oob`
        fi
    fi

    # The PAGE (RO7): the only leg that reaches a phone. Before GitHub, whose
    # mint + list + create can take far longer than a push.
    FS_PUSH_VERDICT=''
    if _fs_push_page "$text"; then
        chans="${chans:+$chans,}push"; oob="${oob:+$oob,}push"
    fi
    log "fs-guard: push page — ${FS_PUSH_VERDICT:-unknown}"

    if _nexus_github_incident_escalate "$NEXUS_ROOT" "$STATE_DIR" \
        "watcher main.sh (degraded)" \
        "watcher ALIVE in read-only degraded mode; no project-tree writes possible"; then
        chans="${chans:+$chans,}github-issue"
        oob="${oob:+$oob,}github-issue"
    fi

    # A status-line notice costs nothing and writes nothing. It is visible
    # only to someone already looking at the terminal, so it is not `oob`.
    if command -v tmux >/dev/null 2>&1; then
        tmux display-message "nexus: project FS READ-ONLY — restart the sandbox" \
            >/dev/null 2>&1 && chans="${chans:+$chans,}tmux-display"
    fi

    # Only if EVERY out-of-band channel failed do we interrupt the
    # orchestrator's pane — and through the SAME paste path as every emit,
    # with its writes redirected off the read-only tree (_fs_note_deliver,
    # your-org/nexus-code#1724). This used to be a raw `send-keys -l` + Enter,
    # which typed over an operator draft and submitted it. A refusal now types
    # nothing; the log line and `ng degraded status` carry the text.
    if [[ -z "$oob" ]]; then
        local _d; _d=$(_fs_note_deliver "$text")
        [[ "$_d" == delivered ]] && chans="${chans:+$chans,}tmux-paste"
        log "fs-guard: last-resort pane notice — ${_d}"
    fi

    FS_CHANNELS="${chans:-none}"
    log "fs-guard: escalated once via [${FS_CHANNELS}]"
    return 0
}


# ---------------------------------------------------------------------------
# THE BROADCAST SURVIVES A WATCHER RESTART (your-org/nexus-code#1906). On
# 2026-10-21 the supervisor restarted the watcher two panes into a 20-pane
# RESUME; the queue lived only in memory, and 18 workers never heard RESUME.
# The owed state (a STOP was sent, and what is still queued) is written to the
# degraded run dir after every change, and read back ONCE by a fresh watcher.
# The run dir is the session $TMPDIR: it survives a watcher restart and is
# wiped by a sandbox restart, which is right, because a sandbox restart
# resumes every session and the STOP text already says to read that as RESUME.
_fs_bc_state_path() {
    local d; d=$(_fs_rundir_path) || return 1
    printf '%s/%s.broadcast' "$d" "$(printf '%s' "${STATE_DIR:-.}" | tr -c 'A-Za-z0-9._-' '_')"
}
_fs_bc_save() {
    local f; f=$(_fs_bc_state_path) || return 0
    if (( ! FS_BC_STOPPED && ! FS_BC_INHERITED_STOP && ! FS_BC_RESUME_OWED )) && [[ -z "$FS_BC_QUEUE" ]]; then
        rm -f "$f" 2>/dev/null; return 0
    fi
    _fs_rundir >/dev/null 2>&1 || return 0
    { printf 'saved=%s\nstopped=%s\nresume_owed=%s\nkind=%s\n' "$(date +%s 2>/dev/null)" "$(( FS_BC_STOPPED || FS_BC_INHERITED_STOP ))" "$(( FS_BC_RESUME_OWED ))" "$FS_BC_KIND"
      printf 'text=%s\n' "${FS_BC_TEXT//$'\n'/ }"
      printf 'queue=%s\n' "$(printf '%s' "$FS_BC_QUEUE" | tr '\n' ' ')"
    } > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null
    return 0
}
# _fs_bc_restore — once per process. A queued RESUME is taken over as-is; a
# STOP with no RESUME is remembered (FS_BC_INHERITED_STOP), so the RESUME is
# owed on the first writable tick, or at the heal of an outage still running.
# A record older than MONITOR_FS_BC_RESTORE_MAX_AGE_SECONDS (default 172800,
# chosen: two days, longer than any outage recorded here) is dropped.
_fs_bc_restore() {
    (( FS_BC_RESTORED )) && return 0
    FS_BC_RESTORED=1
    local f line k v saved="" stopped=0 owed=0 kind="" text="" queue="" now max n
    f=$(_fs_bc_state_path) || return 0
    [[ -f "$f" ]] || return 0
    while IFS= read -r line; do
        k=${line%%=*}; v=${line#*=}
        case "$k" in saved) saved=$v ;; stopped) stopped=$v ;; resume_owed) owed=$v ;; kind) kind=$v ;; text) text=$v ;; queue) queue=$v ;; esac
    done < "$f"
    now=$(date +%s 2>/dev/null || echo 0)
    max="${MONITOR_FS_BC_RESTORE_MAX_AGE_SECONDS:-172800}"; [[ "$max" =~ ^[0-9]+$ ]] || max=172800
    if [[ ! "$saved" =~ ^[0-9]+$ ]] || (( now - saved > max )); then
        log "fs-guard: dropped a stale broadcast record ($f, saved ${saved:-?})"
        rm -f "$f" 2>/dev/null; return 0
    fi
    [[ "$stopped" == 1 ]] && FS_BC_INHERITED_STOP=1
    [[ "$owed" == 1 ]] && FS_BC_RESUME_OWED=1
    if [[ "$kind" == resume && -n "${queue// /}" ]]; then
        # The RESUME that answers the STOP is already under way: finish IT,
        # never start a second one to every pane.
        FS_BC_INHERITED_STOP=0; FS_BC_RESUME_OWED=0
        FS_BC_KIND=resume; FS_BC_TEXT="$text"; FS_BC_N=0; FS_BC_OK=0
        FS_BC_QUEUE=$(printf '%s' "$queue" | tr -s ' ' '\n' | grep -v '^$')$'\n'
        n=$(printf '%s' "$FS_BC_QUEUE" | grep -c .)
        log "fs-guard: taking over a RESUME broadcast a previous watcher left unfinished — ${n} pane(s) still owed"
    elif [[ "$kind" == stop && -n "${queue// /}" ]]; then
        # A STOP the previous watcher had not finished sending (skeptic S1 on
        # #1913): take its queue over the way a RESUME is taken over, so every
        # pane still owed STOP gets it. FS_BC_INHERITED_STOP stays 1, so the new
        # watcher does not start a second STOP to the panes already told.
        FS_BC_KIND=stop; FS_BC_TEXT="$text"; FS_BC_N=0; FS_BC_OK=0
        FS_BC_QUEUE=$(printf '%s' "$queue" | tr -s ' ' '\n' | grep -v '^$')$'\n'
        n=$(printf '%s' "$FS_BC_QUEUE" | grep -c .)
        log "fs-guard: taking over a STOP broadcast a previous watcher left unfinished — ${n} pane(s) still owed"
    elif (( FS_BC_INHERITED_STOP || FS_BC_RESUME_OWED )); then
        log "fs-guard: a previous watcher broadcast STOP and no RESUME — RESUME is owed once the tree is writable"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# DURABLE INCIDENT ROWS, EVEN WHILE THE TREE IS READ-ONLY (#1905). A row goes
# to $STATE_DIR/fs-incidents.jsonl when it can; otherwise it is buffered in a
# PENDING state dir OUTSIDE the tree that survives a sandbox restart
# (${CLAUDE_CONFIG_DIR:-$HOME/.claude}/nexus-degraded/<key>.pending.d), and
# flushed on the next writable tick. Before this, an outage the watcher did not
# live through (or never probed) left no trace at all.
# NEXUS_FS_INCIDENT_PENDING_DIR overrides (tests).
_fs_incident_pending_dir() {
    if [[ -n "${NEXUS_FS_INCIDENT_PENDING_DIR:-}" ]]; then printf '%s' "$NEXUS_FS_INCIDENT_PENDING_DIR"; return 0; fi
    local base="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"
    [[ -n "$base" && "$base" != /.claude ]] || return 1
    printf '%s/nexus-degraded/%s.pending.d' "$base" "$(printf '%s' "${STATE_DIR:-.}" | tr -c 'A-Za-z0-9._-' '_')"
}
_fs_incident_append() {   # <json-line>
    local line="$1" pd
    if { printf '%s\n' "$line" >> "$STATE_DIR/fs-incidents.jsonl"; } 2>/dev/null; then return 0; fi
    pd=$(_fs_incident_pending_dir) || return 1
    { mkdir -p "$pd" && printf '%s\n' "$line" >> "$pd/fs-incidents.jsonl"; } 2>/dev/null
}
_fs_incident_flush() {
    local pd p n
    pd=$(_fs_incident_pending_dir) || return 0
    p="$pd/fs-incidents.jsonl"
    [[ -s "$p" ]] || return 0
    mv -f "$p" "$p.flushing" 2>/dev/null || return 0
    n=$(wc -l 2>/dev/null < "$p.flushing"); n=$(( ${n:-0} + 0 ))
    if { cat "$p.flushing" >> "$STATE_DIR/fs-incidents.jsonl"; } 2>/dev/null; then
        rm -f "$p.flushing" 2>/dev/null
        log "fs-guard: flushed ${n} incident row(s) buffered outside the tree while it was read-only"
    else
        { cat "$p.flushing" >> "$p"; } 2>/dev/null && rm -f "$p.flushing" 2>/dev/null
    fi
    return 0
}
# THE OUTAGE MARKER (skeptic F3 on your-org/nexus-code#1911): while an outage
# is DECLARED, monitor/_ro_retry.sh tries a write under this root once instead
# of waiting out its budget. Off-tree, one root per line; set at outage entry,
# cleared at the heal and on any writable tick (a watcher that died mid-outage
# leaves it behind; that only disables the retry).
_fs_outage_marker_path() {
    printf '%s' "${NEXUS_FS_OUTAGE_MARKER:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/nexus-degraded/outage.roots}"
}
_fs_outage_mark() {   # set|clear
    local f r="${NEXUS_ROOT:-}" tmp
    [[ -n "$r" ]] || return 0
    f=$(_fs_outage_marker_path)
    case "$1" in
        set)
            grep -qxF -- "$r" "$f" 2>/dev/null && return 0
            { mkdir -p "${f%/*}" && printf '%s\n' "$r" >> "$f"; } 2>/dev/null || true ;;
        clear)
            [[ -s "$f" ]] && grep -qxF -- "$r" "$f" 2>/dev/null || return 0
            tmp="$f.$$.tmp"
            { grep -vxF -- "$r" "$f" > "$tmp"; mv -f "$tmp" "$f"; } 2>/dev/null || rm -f "$tmp" 2>/dev/null ;;
    esac
    return 0
}

# THE DEGRADED-ALIVE STAMP (skeptic S2 on #1913). The heartbeat ticker beats
# independently of the main loop, so when the mount returns it can write a fresh
# heartbeat BEFORE the heal tick re-anchors the cycle marker, and the supervisor
# then sees a live pid beside an outage-old cycle of the SAME pid: WEDGED. The
# degraded loop therefore stamps this off-tree file every degraded tick and the
# heal removes it; `_watcher_wedged` (_lib.sh) skips its cycle branch while the
# stamp is FRESH (MONITOR_WATCHER_DEGRADED_FRESH_SECONDS, default 120), so a dead
# watcher's leftover stamp cannot mask a real wedge for long. Same directory as
# the outage marker, which every process of this uid can see.
_fs_degraded_alive_path() {
    local d="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/nexus-degraded"
    printf '%s/%s.degraded-alive' "${NEXUS_FS_DEGRADED_ALIVE_DIR:-$d}" "$(printf '%s' "${STATE_DIR:-.}" | tr -c 'A-Za-z0-9._-' '_')"
}
_fs_degraded_alive() {   # set|clear
    local f; f=$(_fs_degraded_alive_path)
    case "$1" in
        set)   { mkdir -p "${f%/*}" && printf '%s\n' "$(date +%s)" > "$f"; } 2>/dev/null || true ;;
        clear) rm -f "$f" 2>/dev/null || true ;;
    esac
    return 0
}

_fs_json_row() {   # <event> [key=value ...]  (numeric values bare, others quoted)
    local ev="$1" kv k v out; shift
    out=$(printf '{"event":"%s","context":"watcher main.sh"' "$ev")
    for kv in "$@"; do
        k=${kv%%=*}; v=${kv#*=}
        if [[ "$v" =~ ^[0-9]+$ ]]; then out+=$(printf ',"%s":%s' "$k" "$v")
        else v=${v//\\/\\\\}; v=${v//\"/\\\"}; out+=$(printf ',"%s":"%s"' "$k" "$v"); fi
    done
    printf '%s,"host":"%s"}' "$out" "$(hostname 2>/dev/null || echo unknown)"
}

# ---------------------------------------------------------------------------
# BLIP VS OUTAGE (your-org/nexus-code#1905; operator, 2026-10-21: blips "will
# become common … things should not break if it gets fixed immediately").
# The sandbox mount guard repairs a lost project bind within about one guard
# interval (5 s). A failed probe is therefore re-probed for up to
# MONITOR_FS_BLIP_SECONDS (default 10, chosen: two guard intervals) before it
# is an outage. Cleared inside the window = a BLIP: one quiet log line and one
# incident row; no page, no GitHub issue, no STOP. Still failing = an OUTAGE:
# exactly the path below, declared at most ~10 s later than before.
# THE DANGEROUS DIRECTION is an outage read as a blip. That needs a SUCCESSFUL
# fresh create+unlink inside the window, i.e. a tree that was writable again;
# writers ride such a blip on their own retry (monitor/_ro_retry.sh).
# A tree that blips MONITOR_FS_BLIP_FLAP_COUNT times (default 3) inside
# MONITOR_FS_BLIP_FLAP_WINDOW_SECONDS (default 600) is REPORTED as unstable:
# one note to the orchestrator per window. Not a STOP: the tree is writable.
_fs_blip_wait() {   # -> 0 when the probe succeeds within the blip window
    local w="${MONITOR_FS_BLIP_SECONDS:-10}" step="${MONITOR_FS_BLIP_POLL_SECONDS:-1}" t0=$SECONDS
    [[ "$w" =~ ^[0-9]+$ ]] || w=10
    [[ "$step" =~ ^[0-9]+(\.[0-9]+)?$ ]] || step=1
    (( w > 0 )) || return 1
    while (( SECONDS - t0 < w )); do
        sleep "$step"
        _nexus_dir_writable "$STATE_DIR" && return 0
    done
    return 1
}
_fs_record_blip() {   # <seen_by> <onset> <recovered>
    local by="$1" on="$2" rec="$3" dur win cnt t keep="" n
    dur=$(( rec - on )); (( dur < 0 )) && dur=0
    log "fs-guard: read-only BLIP (${by}) cleared after ${dur}s — no STOP; writes retry through these"
    _fs_incident_append "$(_fs_json_row fs-readonly-blip "seen_by=$by" "onset=$on" "recovered=$rec" "duration_seconds=$dur")" \
        || log "fs-guard: WARN could not record the blip anywhere"
    [[ "$by" == probe ]] || return 0
    win="${MONITOR_FS_BLIP_FLAP_WINDOW_SECONDS:-600}"; [[ "$win" =~ ^[0-9]+$ ]] || win=600
    cnt="${MONITOR_FS_BLIP_FLAP_COUNT:-3}";        [[ "$cnt" =~ ^[0-9]+$ ]] && (( cnt > 0 )) || cnt=3
    for t in $FS_BLIP_TIMES $rec; do (( rec - t < win )) && keep+="$t "; done
    FS_BLIP_TIMES=$keep
    n=$(wc -w <<<"$keep")
    if (( n >= cnt )) && (( rec - FS_FLAP_NOTED >= win )); then
        FS_FLAP_NOTED=$rec
        log "fs-guard: WARNING the project tree has blipped read-only ${n} times in ${win}s — the mount is unstable"
        _fs_incident_append "$(_fs_json_row fs-readonly-flapping "blips=$n" "window_seconds=$win")" || true
        _fs_note_deliver "[nexus watcher] The project tree went read-only ${n} times in the last ${win}s, each time for a few seconds. Writes retry through these, so nothing needs doing now; it means the mount is unstable, and a longer outage would get a STOP. Incidents: monitor/.state/fs-incidents.jsonl" >/dev/null \
            || true
    fi
    return 0
}

# THE REMOUNT SENTINEL — blips no probe saw (#1905). The probe runs once per
# loop iteration, minutes apart under load, so a 1 s blip almost never meets
# it. But a mount-guard repair leaves a trace: it re-creates the project bind
# as a NEW mount, and a directory fd held on the OLD one no longer reads as
# NEXUS_ROOT through /proc (measured 2026-10-21: a detached directory reads as
# a path relative to the detached mount, e.g. `/` or `/work/x`). So the watcher
# holds an fd on NEXUS_ROOT; when its path changes, a repair happened since
# the last tick. It is recorded (kind=remount), the fd is re-opened, and the
# service-health task is fired at once: every service on that tree now has a
# detached cwd (#1904). MONITOR_FS_REMOUNT_SENTINEL=0 disables it.
_fs_sentinel_link() {   # <fd> -> the fd's path (seam: FS_SENTINEL_LINK_FN)
    if [[ -n "${FS_SENTINEL_LINK_FN:-}" ]]; then "$FS_SENTINEL_LINK_FN" "$1"; return; fi
    readlink "/proc/$BASHPID/fd/$1" 2>/dev/null
}
_fs_sentinel_open() {
    local root="${NEXUS_ROOT:-}"
    [[ -n "$root" && -d "$root" ]] || return 1
    { exec {FS_SENTINEL_FD}<"$root"; } 2>/dev/null || { FS_SENTINEL_FD=""; return 1; }
    FS_SENTINEL_BASE=$(_fs_sentinel_link "$FS_SENTINEL_FD") || FS_SENTINEL_BASE=""
    [[ -n "$FS_SENTINEL_BASE" ]] || { { exec {FS_SENTINEL_FD}<&-; } 2>/dev/null; FS_SENTINEL_FD=""; return 1; }
    return 0
}
_fs_remount_check() {   # <now> -> 0 when a remount was detected (and recorded)
    [[ "${MONITOR_FS_REMOUNT_SENTINEL:-1}" == 0 ]] && return 1
    if [[ -z "$FS_SENTINEL_FD" ]]; then _fs_sentinel_open; return 1; fi
    local cur; cur=$(_fs_sentinel_link "$FS_SENTINEL_FD") || cur=""
    [[ -n "$cur" && "$cur" == "$FS_SENTINEL_BASE" ]] && return 1
    log "fs-guard: the project mount was REPLACED since the last tick (sentinel fd now reads '${cur:-<unreadable>}', was '${FS_SENTINEL_BASE}') — a read-only blip the probe did not see; processes started before it have a detached cwd"
    # `last_ok` brackets WHEN the blip fell: between the last tick that found the
    # tree writable and this one (your-org/nexus-code#1923).
    _fs_incident_append "$(_fs_json_row fs-remount "detected=$1" "last_ok=${FS_LAST_OK:-0}" "sentinel_was=$FS_SENTINEL_BASE" "sentinel_now=${cur:-unreadable}")" || true
    { exec {FS_SENTINEL_FD}<&-; } 2>/dev/null; FS_SENTINEL_FD=""
    _fs_sentinel_open || true
    if declare -F _schedule_fire_now >/dev/null 2>&1; then
        _schedule_fire_now service_health >/dev/null 2>&1 || true
    fi
    return 0
}

# THE WRITERS' RETRY LEDGER (#1905). monitor/_ro_retry.sh appends one row per
# state write that had to wait out a read-only blip. Each writable tick
# reports the new rows for THIS nexus in one line and one incident row: these
# are blips the writers saw, whether or not the probe did. The cursor starts
# at the ledger's size when the watcher starts (history is not re-reported).
_fs_retry_ledger_tick() {
    local f="${NEXUS_RO_RETRY_LOG:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/nexus-degraded/ro-retries.tsv}" sz new healed exhausted labels
    local LC_ALL=C   # ${#new} counts BYTES, so the cursor advances by what was read
    [[ -f "$f" ]] || { FS_RETRY_CURSOR=${FS_RETRY_CURSOR:-0}; return 0; }
    sz=$(stat -c %s "$f" 2>/dev/null) || return 0
    if [[ -z "$FS_RETRY_CURSOR" ]]; then FS_RETRY_CURSOR=$sz; return 0; fi
    (( sz < FS_RETRY_CURSOR )) && FS_RETRY_CURSOR=0      # rotated or truncated
    (( sz > FS_RETRY_CURSOR )) || return 0
    # No early-exit reader (early-exit-readers.manifest): read everything past
    # the cursor, and advance the cursor by exactly the bytes read, so a row
    # appended between the stat and the read is counted once, now.
    new=$(tail -c +"$(( FS_RETRY_CURSOR + 1 ))" "$f" 2>/dev/null; printf x)
    new=${new%x}
    FS_RETRY_CURSOR=$(( FS_RETRY_CURSOR + ${#new} ))
    new=$(awk -F'\t' -v r="${NEXUS_ROOT:-/nonexistent}" 'index($6, r) == 1' <<<"$new")
    [[ -n "$new" ]] || return 0
    healed=$(awk -F'\t' '$2 == "healed"' <<<"$new" | grep -c .)
    exhausted=$(awk -F'\t' '$2 == "exhausted"' <<<"$new" | grep -c .)
    labels=$(awk -F'\t' '{print $5}' <<<"$new" | sort | uniq -c | awk '{printf "%s%s×%s", (NR>1?", ":""), $2, $1}')
    log "fs-guard: ${healed} state write(s) rode out a read-only blip, ${exhausted} gave up after the retry budget (${labels})"
    _fs_incident_append "$(_fs_json_row fs-write-retries "healed=$healed" "exhausted=$exhausted" "labels=$labels")" || true
    return 0
}

# One probe per cycle. Returns 0 when the project FS is writable, 1 when it
# is not (the caller must then skip every project-tree write).
#
# The probe is a FRESH create+unlink (monitor/_fs_probe.sh). It must never
# become an append to a held fd: this very process holds `watcher.log` open,
# and that fd keeps working after the mount is detached — a probe through it
# would report HEALTHY during a total outage. That is the exact failure mode
# this guard exists to prevent.
_fs_guard_tick() {
    local now dur _bc_now=0 _bc_onset
    now=$(date +%s 2>/dev/null || echo 0)

    _fs_bc_restore
    if _nexus_dir_writable "$STATE_DIR"; then
        _fs_outage_mark clear
        # During a HEAL the stamp is cleared only after the cycle re-anchor
        # below (skeptic nit on #1914): cleared first, the supervisor could see
        # a fresh heartbeat, no stamp and the outage-old cycle in between.
        (( FS_DEGRADED )) || _fs_degraded_alive clear
        _fs_incident_flush
        _fs_remount_check "$now" || true
        _fs_retry_ledger_tick
        if (( FS_DEGRADED )); then
            dur=$(( now - FS_ONSET )); (( dur < 0 )) && dur=0
            log "fs-guard: project FS is WRITABLE again after ${dur}s (${FS_DEGRADED_CYCLES} degraded cycles) — resuming normal operation"
            # A DEGRADED PERIOD IS NOT A STALLED CYCLE (your-org/nexus-code#1907).
            # No compose cycle can run while the tree is read-only, so the cycle
            # marker is as old as the outage; the supervisor read that as WEDGED
            # the moment the heartbeat was fresh again and restarted the watcher
            # mid-RESUME. Re-anchor both markers now, before the RESUME drain.
            declare -F _cycle_reset >/dev/null 2>&1 && _cycle_reset
            declare -F _progress_bump >/dev/null 2>&1 && _progress_bump fs-heal
            _fs_degraded_alive clear
            # Durable trace: the 2026-06-29 incident left no record and was
            # re-diagnosed from scratch ten days later.
            if _nexus_fs_incident_record "$STATE_DIR" "$FS_ONSET" "$FS_LAST_OK" \
                "$now" "$FS_CHANNELS" "watcher main.sh"; then
                log "fs-guard: incident recorded in $STATE_DIR/fs-incidents.jsonl"
            else
                log "fs-guard: WARN could not append the incident trace to $STATE_DIR/fs-incidents.jsonl"
            fi
            if _nexus_fs_incident_close_comment "$NEXUS_ROOT" "$dur" \
                "$FS_CHANNELS" "watcher main.sh"; then
                log "fs-guard: posted the recovery comment on the open incident issue"
            else
                log "fs-guard: recovery comment not posted (best-effort; the local trace stands)"
            fi
            _fs_status_write mode=ok "state_dir=$STATE_DIR" "recovered=$now" \
                "last_incident_seconds=$dur" "notes=$FS_NOTE_COUNT" || true
            if FS_RELOC_PTR=$(_fs_relocation_in_force); then
                log "fs-guard: healed with a degraded relocation still in force ($FS_RELOC_PTR) — \`ng degraded exit\` is owed"
                _fs_note_deliver "[nexus watcher] The project tree is writable again, but a degraded RELOCATION is still in force (pointer $FS_RELOC_PTR). The delivery ledger and/or request inbox are still being written to the degraded run dir, a tmpfs that a sandbox restart wipes. Run monitor/ng degraded exit now to merge them home." \
                    || log "fs-guard: WARN the relocation-owed note did not reach ${TARGET:-the orchestrator}"
            else
                FS_RELOC_PTR=""
            fi
            if (( FS_BC_STOPPED || FS_BC_INHERITED_STOP || FS_BC_RESUME_OWED )); then
                FS_BC_STOPPED=0; FS_BC_INHERITED_STOP=0; FS_BC_RESUME_OWED=0
                _fs_broadcast_workers resume "$dur"; _bc_now=1
            else
                log "fs-guard: read-only for ${FS_DEGRADED_CYCLES} cycle(s) only — no STOP was broadcast, so no RESUME is owed"
            fi
            FS_BC_STOPPED=0; FS_RELOC_PTR=""
            FS_DEGRADED=0; FS_ESCALATED=0; FS_CHANNELS=''
            FS_DEGRADED_CYCLES=0; FS_ONSET=0
            FS_NOTE_NEXT=0; FS_NOTE_GAP=0; FS_NOTE_COUNT=0
            _fs_bc_save
        elif (( FS_BC_INHERITED_STOP || FS_BC_RESUME_OWED )); then
            # A previous watcher sent STOP, and the tree healed while no watcher
            # was looking: RESUME is owed now (#1906).
            FS_BC_INHERITED_STOP=0; FS_BC_RESUME_OWED=0
            log "fs-guard: the tree is writable and a previous watcher's STOP was never followed by RESUME — sending it now"
            _fs_broadcast_workers resume "?"; _bc_now=1
        fi
        (( _bc_now )) || _fs_broadcast_drain
        _fs_relocation_lost_check
        FS_LAST_OK=$now
        return 0
    fi

    if (( ! FS_DEGRADED )); then
        # A BLIP OR AN OUTAGE? Re-probe for the blip window first (#1905).
        if _fs_blip_wait; then
            local _bl_rec; _bl_rec=$(date +%s 2>/dev/null || echo "$now")
            _fs_record_blip probe "$now" "$_bl_rec"
            _fs_incident_flush
            FS_LAST_OK=$_bl_rec
            return 0
        fi
        FS_DEGRADED=1
        FS_ONSET=$now
        FS_DEGRADED_CYCLES=0
        FS_NOTE_NEXT=0; FS_NOTE_GAP=0; FS_NOTE_COUNT=0
        log "fs-guard: CRITICAL — the project FS is READ-ONLY (cannot write $STATE_DIR)."
        log "fs-guard: entering read-only DEGRADED mode. The loop stays alive; all project-tree writes are suspended."
        log "fs-guard: this cannot be repaired from inside the sandbox — it needs a restart from OUTSIDE. Never remount, bind, or unshare around it."
        # The onset is recorded NOW, off-tree if need be, so an outage this
        # watcher does not survive still leaves a durable trace (#1905).
        _fs_incident_append "$(_fs_json_row fs-readonly-onset "onset=$FS_ONSET" "blip_window_seconds=${MONITOR_FS_BLIP_SECONDS:-10}")" || true
        _fs_outage_mark set
        _fs_escalate_once
        # A STOP a previous watcher already sent is not sent again (#1906).
        FS_BC_STOPPED=$FS_BC_INHERITED_STOP; FS_BC_INHERITED_STOP=0
        # A RESUME still queued (in this process, or taken over from a previous
        # watcher) is not pasted onto a read-only tree (skeptic S3 on #1913),
        # but its panes are still STOPPED, so the RESUME stays OWED: the heal
        # reads FS_BC_INHERITED_STOP (the onset STOP does not), and _fs_bc_save
        # persists it across a restart. Without this, an outage that heals
        # before its own onset STOP logged "no RESUME is owed" and left the
        # dropped panes stopped for good (skeptic B1 on #1914).
        if [[ "$FS_BC_KIND" == resume && -n "$FS_BC_QUEUE" ]]; then
            log "fs-guard: a new outage was declared with a RESUME still queued — $(printf '%s' "$FS_BC_QUEUE" | grep -c .) pane(s) held; RESUME stays owed for the heal"
            FS_BC_QUEUE=""; FS_BC_KIND=""; FS_BC_TEXT=""
            FS_BC_RESUME_OWED=1   # NOT inherited_stop: this outage still owes its own STOP
        fi
    fi
    FS_DEGRADED_CYCLES=$(( FS_DEGRADED_CYCLES + 1 ))
    _fs_degraded_alive set
    # ONSET HYSTERESIS for the board-wide STOP (skeptic note on #1799): the
    # escalation above fires on the FIRST failed probe, but a paste into every
    # worker pane waits for MONITOR_FS_BROADCAST_ONSET_CYCLES consecutive
    # failed probes (default 2), so a one-probe transient pastes nobody. The
    # cost is one degraded poll (MONITOR_FS_DEGRADED_POLL_SECONDS, default
    # 15 s) of delay on a STOP for an incident that has, in every one of the
    # 18 recorded here, lasted until a sandbox restart.
    _bc_onset="${MONITOR_FS_BROADCAST_ONSET_CYCLES:-2}"
    [[ "$_bc_onset" =~ ^[0-9]+$ ]] && (( _bc_onset >= 1 )) || _bc_onset=2
    if (( ! FS_BC_STOPPED && FS_DEGRADED_CYCLES >= _bc_onset )); then
        FS_BC_STOPPED=1
        _fs_broadcast_workers stop 0; _bc_now=1
    fi
    _fs_bc_save
    (( _bc_now )) || _fs_broadcast_drain
    if (( FS_DEGRADED_CYCLES == 1 )); then
        _fs_status_write mode=degraded "state_dir=$STATE_DIR" "onset=$FS_ONSET" \
            "notes=0" "next_note=$(( FS_ONSET + ${MONITOR_FS_DEGRADED_NOTE_BASE_SECONDS:-300} ))" \
            "delivery=escalated once via [${FS_CHANNELS:-none}]" || true
    fi
    _fs_degraded_note_tick "$now"
    return 1
}

