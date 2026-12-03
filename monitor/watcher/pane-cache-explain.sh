#!/usr/bin/env bash
# pane-cache-explain.sh — READ-ONLY replay of the compose-time prelude's
# pane-cache decision, one row per worker window (your-org/nexus-code#1698).
#
# For every window `_idle_list_worker_windows` would hand to the prelude, it
# reproduces `_pane_cache_read <index> <name>` under
# MONITOR_PANE_CACHE_SWEEP_REUSE=1 and prints the FIRST condition that
# refuses the recording, or `hit`. It writes nothing: no cache entry, no
# engagement row, no rotation offset, no deferral sink, and it forks no
# pane-state.sh.
#
# Usage: pane-cache-explain.sh [--state-dir DIR]
# Output: TSV  name  index  verdict  reason  age  detail
#   verdict ∈ hit | miss
#   reason  ∈ hit-ttl | hit-sweep | disabled | no-entry | bad-mtime |
#             negative-age | stale-no-sweep-reuse | sweep-cap | sweep-no-file |
#             sweep-bad-file | sweep-entry-predates-sweep | sweep-recorder-stale |
#             no-state-token | hb-missing | hb-unparsable | hb-class-changed |
#             name-mismatch
# A summary line `#counts reason=n ...` ends the output.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
NEXUS_ROOT="${NEXUS_ROOT:-$(cd "$here/../.." && pwd)}"
STATE_DIR="${STATE_DIR:-$NEXUS_ROOT/monitor/.state}"
while (( $# )); do
    case "$1" in
        --state-dir) STATE_DIR="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "pane-cache-explain: unknown arg $1" >&2; exit 2 ;;
    esac
done
export STATE_DIR NEXUS_ROOT
# shellcheck source=/dev/null
source "$here/_pane_cache.sh"
# The lister lives in _idle_probe.sh; sourcing that file defines functions
# only. A test may predefine the lister (and TARGET) to avoid tmux.
if ! declare -F _idle_list_worker_windows >/dev/null; then
    [[ -f "$here/_config.sh" ]] && source "$here/_config.sh" >/dev/null 2>&1
    source "$here/_idle_probe.sh" >/dev/null 2>&1
fi

# _explain <target> <expected_name> — set REASON, AGE, DETAIL. Mirrors
# _pane_cache_read + _pane_cache_sweep_covers + _pane_cache_heartbeat_agrees
# branch for branch; a drift between the two is caught by
# test-pane-cache-explain.sh, which runs both on the same fixtures.
_explain() {
    local target="$1" expected_name="$2" f mtime now start end cap line
    REASON="" AGE="-" DETAIL=""
    _pane_cache_enabled || { REASON=disabled; return; }
    f="$(_pane_cache_dir)/$(_pane_cache_key "$target").line"
    [[ -f "$f" ]] || { REASON=no-entry; return; }
    mtime=$(stat -c %Y "$f" 2>/dev/null)
    [[ "$mtime" =~ ^[0-9]+$ ]] || { REASON=bad-mtime; return; }
    now=$(date +%s); AGE=$(( now - mtime ))
    (( AGE >= 0 )) || { REASON=negative-age; return; }
    local served=hit-ttl
    if (( AGE > MONITOR_PANE_CACHE_TTL_SECONDS )); then
        [[ -n "$expected_name" ]] || { REASON=stale-no-sweep-reuse; return; }
        cap="${MONITOR_PANE_CACHE_SWEEP_MAX_AGE_SECONDS:-300}"
        [[ "$cap" =~ ^[0-9]+$ ]] || cap=300
        (( AGE <= cap )) || { REASON=sweep-cap; DETAIL="cap=$cap"; return; }
        local sf; sf=$(_pane_cache_sweep_path)
        [[ -r "$sf" ]] || { REASON=sweep-no-file; return; }
        IFS=$'\t' read -r start end < "$sf" 2>/dev/null || { REASON=sweep-bad-file; return; }
        [[ "$start" =~ ^[0-9]+$ && "$end" =~ ^[0-9]+$ ]] || { REASON=sweep-bad-file; return; }
        DETAIL="sweep=$start-$end(dur=$(( end - start ))s,ended=$(( now - end ))s-ago) entry_vs_start=$(( mtime - start ))s"
        (( end >= start && mtime >= start )) || { REASON=sweep-entry-predates-sweep; return; }
        (( now - end <= (end - start) + MONITOR_PANE_CACHE_TTL_SECONDS )) || { REASON=sweep-recorder-stale; return; }
        served=hit-sweep
    fi
    line=$(head -n1 "$f" 2>/dev/null)
    [[ "$line" == *state=* ]] || { REASON=no-state-token; return; }
    if [[ -n "$expected_name" ]]; then
        local hb="$STATE_DIR/heartbeat/${expected_name}.json" hb_line="" hbs rcs hc rc
        [[ -r "$hb" ]] || { REASON=hb-missing; return; }
        if [[ "$hb" -nt "$f" ]]; then
            IFS= read -r hb_line < "$hb" 2>/dev/null || [[ -n "$hb_line" ]] || { REASON=hb-unparsable; return; }
            [[ "$hb_line" =~ \"state\":\"([a-z_]+)\" ]] || { REASON=hb-unparsable; return; }
            hbs="${BASH_REMATCH[1]}"
            [[ "$line" =~ (^|[[:space:]])state=([a-z-]+) ]] || { REASON=hb-unparsable; return; }
            rcs="${BASH_REMATCH[2]}"
            _pane_cache_pane_class rc "$rcs"; _pane_cache_hb_class hc "$hbs"
            [[ "$rc" == "$hc" ]] || { REASON=hb-class-changed; DETAIL="pane=$rcs($rc) hb=$hbs($hc)"; return; }
        fi
        if [[ "$line" == *name=* ]]; then
            local rn; rn=$(printf '%s' "$line" | sed -n 's/.*name=\([^ ]*\).*/\1/p')
            [[ "$rn" == "$expected_name" ]] || { REASON=name-mismatch; DETAIL="recorded=$rn"; return; }
        fi
    fi
    REASON="$served"
}

declare -A COUNT=()
while IFS=$'\t' read -r name _act idx; do
    [[ -n "$name" ]] || continue
    _explain "${idx:-$name}" "$name"
    case "$REASON" in hit-*) v=hit ;; *) v=miss ;; esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "${idx:--}" "$v" "$REASON" "$AGE" "$DETAIL"
    COUNT[$REASON]=$(( ${COUNT[$REASON]:-0} + 1 ))
done < <(MONITOR_PANE_CACHE_SWEEP_REUSE=1 _idle_list_worker_windows)
printf '#counts'
for k in "${!COUNT[@]}"; do printf ' %s=%s' "$k" "${COUNT[$k]}"; done
printf '\n'
