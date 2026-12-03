#!/usr/bin/env bash
# pane-state-shadow-report.sh — count how often the hook view and the screen
# view of a worker window agree, from pane-state.sh's side-by-side log
# (your-nexus#559; the log's columns are documented in pane-state.sh above
# `_ps_shadow_record`, the decision it feeds in
# docs/reference/pane-state-sources.md).
#
# Usage:
#   pane-state-shadow-report.sh [--days N] [--window NAME] [--dir DIR]
#
#   --days N     the last N day files (default 7)
#   --window W   only rows for window W
#   --dir DIR    the log dir (default <state-dir>/pane-state-shadow)
#
# Prints three tables: agreement per hook state, the hook x screen matrix,
# and every disagreement kind with its count, distinct windows and how old
# the deciding hook event was (under 60 s, 60-299 s, 300 s and more). A ROW IS
# ONE PROBE, not one episode: a window that sits in one state is counted once
# per watcher cycle. The `windows` column is
# there so one stuck window cannot pass for a pattern.
#
# Exit: 0 printed, 2 bad usage, 3 no log rows found.

set -u
days=7 window="" dir=""
while (( $# )); do
    case "$1" in
        --days)   days="${2:-}"; shift 2 ;;
        --window) window="${2:-}"; shift 2 ;;
        --dir)    dir="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "pane-state-shadow-report.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ "$days" =~ ^[1-9][0-9]*$ ]] || { echo "pane-state-shadow-report.sh: --days needs a positive integer" >&2; exit 2; }
if [[ -z "$dir" ]]; then
    if [[ -n "${NEXUS_STATE_DIR:-}" ]]; then dir="$NEXUS_STATE_DIR/pane-state-shadow"
    elif [[ -n "${NEXUS_ROOT:-}" ]]; then dir="$NEXUS_ROOT/monitor/.state/pane-state-shadow"
    else echo "pane-state-shadow-report.sh: set NEXUS_ROOT or pass --dir" >&2; exit 2; fi
fi

files=()
for f in "$dir"/*.tsv; do [[ -f "$f" ]] && files+=("$f"); done
(( ${#files[@]} )) || { echo "no log files in $dir" >&2; exit 3; }
# Day files are named YYYY-MM-DD.tsv, so a lexical sort is a date sort.
mapfile -t files < <(printf '%s\n' "${files[@]}" | sort | tail -n "$days")

awk -F'\t' -v want="$window" '
$1 != "v1" { next }
want != "" && $3 != want { next }
{
    n++; if (min == "" || $2 < min) min = $2; if ($2 > max) max = $2
    hook = $6; scr = $10; ag = $13
    pair[hook SUBSEP scr]++; hooks[hook]; scrs[scr]
    tot[hook]++; win[hook SUBSEP $3]
    if (ag == "1") agree[hook]++
    if (ag == "1" || ag == "0") cmp[hook]++
    if (ag == "0") {
        k = hook " (" $7 ") vs screen " scr
        dis[k]++; dwin[k SUBSEP $3]
        a = $8 + 0; if (a < 60) b1[k]++; else if (a < 300) b2[k]++; else b3[k]++
    }
}
function nwin(map, key,   c, kk) { c = 0; for (kk in map) if (index(kk, key SUBSEP) == 1) c++; return c }
END {
    if (n == 0) { print "no rows"; exit 3 }
    printf "rows %d  from %s to %s (epoch)\n\n", n, min, max
    print "hook state     rows  comparable  agree%  windows"
    for (h in hooks) {
        pct = cmp[h] ? sprintf("%.1f", 100 * agree[h] / cmp[h]) : "-"
        printf "%-12s %6d  %10d  %6s  %7d\n", h, tot[h], cmp[h] + 0, pct, nwin(win, h)
    }
    printf "\nmatrix (rows: hook, columns: screen)\n%-12s", ""
    for (s in scrs) printf " %9s", s
    printf "\n"
    for (h in hooks) {
        printf "%-12s", h
        for (s in scrs) printf " %9d", pair[h SUBSEP s]
        printf "\n"
    }
    print "\ndisagreements (hook age: seconds since the deciding hook event)"
    print "kind                                              rows  windows  age<60  60-299  >=300"
    for (k in dis) printf "%-48s %6d  %7d  %6d  %6d  %5d\n", k, dis[k], nwin(dwin, k), b1[k], b2[k], b3[k]
}' "${files[@]}"
