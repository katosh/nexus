#!/usr/bin/env bash
# scan-print.sh — count scan-rule matches in a file BEFORE printing any of it
# (your-org/nexus-code#2143). Reached as `ng scan-print`.
#
#   scan-print.sh [--check] [--normalised] <pattern-file> <file> [<first>[,<last>]]
#
# Count 0: print the range (whole file when none; `N` is line N only), exit 0.
# Count > 0: stdout empty, stderr `scan-print: N matching line(s) in <file>;
#   nothing printed`, exit 3. The whole file is scanned whatever the range.
# --check: count only, print nothing, same exit codes.
# --normalised: also count on a copy with ASCII letters upper-cased and each
#   `-`, space and U+2010..U+2015 mapped to `_`; either count above 0 refuses.
# Exit 2, nothing printed: usage, unreadable file, a pattern file with no
#   non-blank line or with a CR byte, a bad range, grep status >= 2.
# It never prints a pattern or matched text. grep, sed and tr only.
set -uo pipefail
export LC_ALL=C

check=0 norm=0
while [[ "${1:-}" == --* ]]; do
    case "$1" in
        --check) check=1 ;;
        --normalised) norm=1 ;;
        *) echo "scan-print: unknown flag (flags: --check, --normalised)" >&2; exit 2 ;;
    esac
    shift
done
if (( $# < 2 || $# > 3 )); then
    echo "usage: scan-print.sh [--check] [--normalised] <pattern-file> <file> [<first>[,<last>]]" >&2
    exit 2
fi
pats=$1 file=$2 range=${3:-}
[[ -f "$pats" && -r "$pats" ]] || { echo "scan-print: pattern file unreadable" >&2; exit 2; }
[[ -f "$file" && -r "$file" ]] || { echo "scan-print: file unreadable: $file" >&2; exit 2; }
grep -q -v -E '^[[:space:]]*$' -- "$pats" \
    || { echo "scan-print: pattern file has no non-blank line" >&2; exit 2; }
# A CR (CRLF line ends) would make every pattern require a trailing CR and so
# match nothing: a silent fail-open. Refuse instead.
! grep -q $'\r' -- "$pats" \
    || { echo "scan-print: pattern file has CR bytes (CRLF line ends); convert it to LF" >&2; exit 2; }
if [[ -n "$range" && ! "$range" =~ ^[1-9][0-9]*(,[1-9][0-9]*)?$ ]]; then
    echo "scan-print: range must be N or N,M" >&2; exit 2
fi

n=$(grep -a -c -i -E -f "$pats" -- "$file"); rc=$?
(( rc <= 1 )) || { echo "scan-print: grep failed (status $rc)" >&2; exit 2; }
if (( norm )); then
    n2=$(tr 'a-z' 'A-Z' <"$file" \
        | sed -e 's/[- ]/_/g' -e 's/\xe2\x80[\x90-\x95]/_/g' \
        | grep -a -c -i -E -f "$pats"; exit "${PIPESTATUS[2]}"); rc=$?
    (( rc <= 1 )) || { echo "scan-print: grep failed (status $rc)" >&2; exit 2; }
    (( n2 > n )) && n=$n2
fi
if (( n > 0 )); then
    echo "scan-print: $n matching line(s) in $file; nothing printed" >&2
    exit 3
fi
(( check )) && exit 0
if [[ -z "$range" ]]; then cat -- "$file"; else sed -n "${range}p" -- "$file"; fi
