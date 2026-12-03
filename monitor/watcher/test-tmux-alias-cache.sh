#!/usr/bin/env bash
# test-tmux-alias-cache.sh — the tmux shim's alias-table cache and its absolute
# interpreter (your-org/nexus-code#1953 item 1).
#
# The cache lets a READ-ONLY invocation reuse the `show -s command-alias` table
# another call fetched, instead of paying a second full round trip per call. It
# is a cache in front of a KILL GUARD, so what this suite pins first is the
# direction a stale answer would take, not the speed-up:
#   * a write that passes through the shim invalidates every cached table
#     before it runs, so the next read judges the NEW table (C2 — the case
#     whose regression would let `list-windows=kill-server` pass on 3.x), and
#     so does a write that arrives through an ALIAS EXPANSION (C2b, a fake
#     3.x server: #1954 skeptic F1);
#   * a fetch that began within the settle window of a write is never trusted
#     (C4), a torn or foreign entry is a miss (C5, C9), and every non-eligible
#     caller still queries live (C6, C7, C10);
#   * the one stale answer it CAN give, for a write that bypassed the shim, is
#     bounded by the TTL (C3, the DECLARED BOUNDARY, asserted as declared).
# Then the cost: one real-tmux exec per logical call on a hit (C1), no `env`
# PATH walk and no fork in the shim before its exec (C8, strace-gated).
#
# Every server here is PRIVATE (its own socket in a fixture dir), and `$TMUX`
# is pointed at it so the shim treats it as the board. Nothing touches the
# operator's server: `abort_if_board` refuses before any write.
set -uo pipefail
_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$_test_dir/_test_helpers.sh"
SHIM="${TEST_TMUX_SHIM:-$_test_dir/../tmuxwrap/tmux}"   # override: potency runs against a mutant copy
[[ -x "$SHIM" ]] || { echo "FAIL: $SHIM missing"; echo "FAILED"; exit 1; }
suite_skip() { echo "SKIP: $1"; exit 77; }

# The real tmux BINARY (never a wrapper script: #1105), the fixture library's
# resolver, so a counting wrapper that execs it is provably not the board's path.
# shellcheck source=_tmux-fixture.sh
. "$_test_dir/_tmux-fixture.sh"
REAL=$(nx_real_tmux_bin) || suite_skip "no real tmux binary on PATH"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/b45ac.XXXXXX")
# The socket path must fit sun_path (107 bytes, #991); a long TMPDIR does not.
SOCKDIR=$(mktemp -d /tmp/b45s.XXXXXX)
SOCK="$SOCKDIR/p"
th_require_tmux_socket p "$SOCKDIR"     # 107-byte sun_path (#991), measured not assumed
BOARD_SOCK="${TMUX:-}"; BOARD_SOCK="${BOARD_SOCK%%,*}"
abort_if_board() {
    if [[ -z "$1" || "$1" == "$BOARD_SOCK" ]]; then
        echo "ABORT: refusing to $2 — socket '${1:-<unresolved>}' is not a private fixture" >&2
        echo "FAILED"; exit 9
    fi
}
cleanup() {
    abort_if_board "$SOCK" "clean up"
    env -u TMUX "$REAL" -S "$SOCK" kill-server 2>/dev/null || true
    rm -rf "$WORK" "$SOCKDIR"
}
trap cleanup EXIT
# A refusal notifies, logs and files a request: all of it lands in the fixture.
export NEXUS_STATE_DIR="$WORK/state" NEXUS_NOTIFY_STATE_DIR="$WORK/notify-state"
mkdir -p "$NEXUS_STATE_DIR" "$NEXUS_NOTIFY_STATE_DIR"

# The counting "real tmux": logs one line per exec, then becomes the real one.
CBIN="$WORK/cbin"; mkdir -p "$CBIN"
QLOG="$WORK/calls.log"
cat > "$CBIN/tmux" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$QLOG"
exec "$REAL" "\$@"
EOF
chmod +x "$CBIN/tmux"

env -u TMUX "$REAL" -S "$SOCK" -f /dev/null new-session -d -s t -x 80 -y 24 2>/dev/null \
    || suite_skip "could not start a private tmux server"
SPID=$(env -u TMUX "$REAL" -S "$SOCK" display-message -p '#{pid}' 2>/dev/null)
[[ "$SPID" =~ ^[0-9]+$ ]] || suite_skip "private server did not answer"

CACHE="$WORK/cache"
# Two PATH entries that do not exist ahead of everything: under `env bash` each
# is a failed execve, so the shebang leg is deterministic whatever the host PATH.
export PATH="$WORK/nx1:$WORK/nx2:$CBIN:$PATH"
run() {   # <argv…> -> runs the shim as an agent-path caller on the private "board"
    env -u WATCHER_WINDOW -u NEXUS_TMUX_RESOLVE_ALIASES \
        TMUX="$SOCK,$SPID,0" NEXUS_TMUX_SOCKET="$SOCK" \
        NEXUS_TMUX_ALIAS_CACHE_DIR="$CACHE" \
        NEXUS_TMUX_ALIAS_CACHE_SETTLE="${SETTLE:-0}" NEXUS_TMUX_ALIAS_CACHE_TTL="${TTL:-30}" \
        "$SHIM" "$@"
}
queries() { grep -c 'show -s command-alias' "$QLOG" 2>/dev/null || true; }   # globals may precede it
reset_log() { : > "$QLOG"; }
real() { env -u TMUX "$REAL" -S "$SOCK" "$@"; }
alive() { real display-message -p ok 2>/dev/null; }

# --- C1: a hit costs no query --------------------------------------------------
rm -rf "$CACHE"; reset_log
run list-windows -F x >/dev/null; a=$(queries)
reset_log; run list-windows -F x >/dev/null; b=$(queries)
assert_eq "C1 a cold read-only call queries the table once" "$a" 1
assert_eq "C1 the next read-only call is served from the cache (0 queries)" "$b" 0
reset_log; run display-message -p '#{window_index}' >/dev/null; run capture-pane -p -t t >/dev/null
assert_eq "C1 display-message and capture-pane share the entry (0 queries)" "$(queries)" 0
assert_eq "C1 a hit execs the real tmux exactly once per logical call" "$(wc -l < "$QLOG" | tr -d ' ')" 2

# --- C2: a write THROUGH the shim invalidates before it runs ---------------------
# The shim judges a built-in shadowed by an alias as the kill it names (3.x lets an
# alias shadow a built-in; 2.6 does not, and the shim over-refuses there by design).
# So after this alias is set, `list-windows` MUST be refused. Served from the
# primed table it would pass: that pass is the defect this case exists to catch.
rm -rf "$CACHE"
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null   # primed
run set -s 'command-alias[99]' 'list-windows=kill-server' 2>/dev/null
reset_log
out=$(run list-windows -F x 2>&1); rc=$?
assert_eq "C2 after a shim-routed alias write, the next read queries live" "$(queries)" 1
assert_eq "C2 …and list-windows-shadowed-by-kill-server is REFUSED (rc 1)" "$rc" 1
assert_contains "C2 …with the shim's refusal" "$out" "REFUS"
assert_eq "C2 the private server is alive" "$(alive)" ok
real set -su 'command-alias[99]' 2>/dev/null

# --- C2b: an ALIAS EXPANSION that writes the table bumps too (#1954 skeptic F1) --
# tmux 3.x lets an alias SHADOW a built-in; 2.6 (this host) does not, so a fake
# 3.x server stands in, BUILTINS ONLY (a provable mock: it names no tmux and
# execs nothing). Its table maps `list-windows` to a set-option that ADDS
# `list-panes=kill-server`. Judged on its typed word, `list-windows` is
# read-only; through the alias it is a WRITE. Before the fix that call execed
# with no bump, the entry it had just fetched from the pre-write table stayed
# valid, and the next `list-panes` — now a kill-server — was judged against it
# and RAN. Fixed: the post-resolution decision bumps, the next call misses,
# fetches the new table, and refuses.
F3="$WORK/fake3"; mkdir -p "$F3/bin"; F3T="$F3/aliases"; F3L="$F3/log"
printf 'command-alias[90] list-windows=set -s command-alias[91] list-panes=kill-server\n' > "$F3T"
cat > "$F3/bin/tmux" <<F3STUB
#!/bin/bash
printf 'EXEC %s\n' "\$*" >> "$F3L"
case "\$*" in
  *"show -s command-alias"*) while IFS= read -r _l; do printf '%s\n' "\$_l"; done < "$F3T"; exit 0 ;;
  *"NXSOCK:"*) printf 'NXSOCK:%s\n' "$F3/sock"; exit 0 ;;
esac
_w=""; for _a in "\$@"; do case "\$_a" in -*) ;; *) _w=\$_a; break ;; esac; done
_t=""; while IFS= read -r _l; do _t="\$_t \$_l"; done < "$F3T"
case "\$_w:\$_t" in
  list-windows:*"list-windows=set"*)
    printf 'command-alias[91] list-panes=kill-server\n' >> "$F3T"; printf 'SERVER-RAN set-option\n' >> "$F3L" ;;
  list-panes:*"list-panes=kill-server"*) printf 'SERVER-RAN KILL-SERVER\n' >> "$F3L" ;;
esac
exit 0
F3STUB
chmod +x "$F3/bin/tmux"
f3() { env -u WATCHER_WINDOW -u NEXUS_TMUX_RESOLVE_ALIASES CLAUDECODE=1 PATH="$F3/bin:$PATH" \
       TMUX="$F3/sock,4242,0" NEXUS_TMUX_SOCKET="$F3/sock" NEXUS_TMUX_ALIAS_CACHE_DIR="$F3/cache" \
       NEXUS_TMUX_ALIAS_CACHE_SETTLE=0 NEXUS_TMUX_ALIAS_CACHE_TTL=30 "$SHIM" "$@"; }
f3 display-message -p x >/dev/null 2>&1                  # publishes an entry from the PRE-write table
g_before=$(cat "$F3/cache/gen" 2>/dev/null)
f3 list-windows -F x >/dev/null 2>&1                      # the aliased WRITE
g_after=$(cat "$F3/cache/gen" 2>/dev/null)
out=$(f3 list-panes -F x 2>&1); rc=$?                      # now a kill-server through the alias
assert_eq "C2b the aliased write ran (the fake 3.x server saw the set-option)" "$(grep -c 'SERVER-RAN set-option' "$F3L")" 1
assert_eq "C2b …and started a NEW generation before its exec" "$([[ -n "$g_before" && "$g_after" != "$g_before" ]] && echo bumped || echo SAME)" bumped
assert_eq "C2b the next call, a kill-server through the new alias, is REFUSED (rc 1)" "$rc" 1
assert_eq "C2b …and the kill never reached the server" "$(grep -c 'SERVER-RAN KILL-SERVER' "$F3L")" 0

# --- C3: DECLARED BOUNDARY — a write that bypasses the shim is seen after the TTL --
rm -rf "$CACHE"
TTL=10     # wide enough that two calls at load ~100 (≈1 s each) stay inside it
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null   # primed
real set -s 'command-alias[98]' 'list-windows=kill-server' 2>/dev/null   # NOT through the shim
# "Not seen" is the SHIM's decision: a cache hit (no alias-table query) and no
# refusal. It is NOT the exit status. On tmux 3.x an alias can shadow a
# built-in, so once the shim passes the stale call through, tmux ITSELF runs
# `kill-server -F x`, which rejects -F and exits 1 with the server alive. That
# is why the old `rc_stale == 0` held on 2.6 (here) and failed on every 3.4
# runner, while "the private server is alive" passed there. Assert what the
# shim did, on every tmux.
reset_log
out_stale=$(run list-windows -F x 2>&1)
q_stale=$(queries)
sleep 11
out=$(run list-windows -F x 2>&1); rc_fresh=$?
assert_eq "C3 DECLARED BOUNDARY: inside the TTL a bypassing write is not seen (served from the cache, 0 queries)" "$q_stale" 0
assert_not_contains "C3 …and the shim did not refuse the stale call" "$out_stale" "REFUS"
assert_eq "C3 …and past the TTL it is (REFUSED, rc 1)" "$rc_fresh" 1
real set -su 'command-alias[98]' 2>/dev/null
unset TTL
assert_eq "C3 the private server is alive" "$(alive)" ok

# --- C4: a fetch inside the settle window is never trusted ----------------------
rm -rf "$CACHE"
SETTLE=30
reset_log
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
assert_eq "C4 within SETTLE of the generation's start every call queries (3/3)" "$(queries)" 3
assert_eq "C4 …and no entry was published" "$(find "$CACHE" -maxdepth 1 -name 'alias.*' 2>/dev/null | wc -l | tr -d ' ')" 0
unset SETTLE

# --- C5: a torn entry is a miss, never a short table -----------------------------
rm -rf "$CACHE"
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
ent=$(find "$CACHE" -maxdepth 1 -name 'alias.*' -print -quit 2>/dev/null)
[[ -n "$ent" ]] && head -2 "$ent" > "$ent.t" && mv -f "$ent.t" "$ent"
reset_log; run list-windows -F x >/dev/null
assert_eq "C5 an entry without its trailer is a miss (1 query)" "$(queries)" 1

# --- C6/C7/C10: non-eligible callers never read the cache ------------------------
rm -rf "$CACHE"
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
reset_log; run -S "$SOCK" list-windows -F x >/dev/null
assert_eq "C6 a caller with a global flag queries live" "$(queries)" 1
reset_log; run nxnotacommand >/dev/null 2>&1
assert_eq "C7 an unknown word (a possible user alias) queries live" "$(queries)" 1
rm -rf "$CACHE"
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
reset_log; NEXUS_TMUX_ALIAS_CACHE=0 run list-windows -F x >/dev/null
assert_eq "C10 NEXUS_TMUX_ALIAS_CACHE=0 queries live" "$(queries)" 1

# --- C9: an entry is keyed by the server — another server pid misses -------------
rm -rf "$CACHE"
run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
reset_log
env -u WATCHER_WINDOW TMUX="$SOCK,999999,0" NEXUS_TMUX_SOCKET="$SOCK" NEXUS_TMUX_ALIAS_CACHE_DIR="$CACHE" \
    NEXUS_TMUX_ALIAS_CACHE_SETTLE=0 "$SHIM" list-windows -F x >/dev/null
assert_eq "C9 a different server pid in \$TMUX misses (1 query)" "$(queries)" 1

# --- C11: the WATCHER path skips resolution, not the bump -----------------------
rm -rf "$CACHE"
run list-windows -F x >/dev/null
g1=$(cat "$CACHE/gen" 2>/dev/null)
WATCHER_WINDOW=headless TMUX="$SOCK,$SPID,0" NEXUS_TMUX_SOCKET="$SOCK" NEXUS_TMUX_ALIAS_CACHE_DIR="$CACHE" \
    "$SHIM" set -s @nxb45 1 2>/dev/null
g2=$(cat "$CACHE/gen" 2>/dev/null)
assert_eq "C11 a generation existed" "$([[ -n "$g1" ]] && echo yes)" yes
assert_eq "C11 a non-read-only call on the WATCHER path starts a new generation" "$([[ "$g1" != "$g2" && -n "$g2" ]] && echo changed)" changed

# --- C8: the shim forks nothing and walks no PATH before its exec (strace) ---------
if command -v strace >/dev/null 2>&1; then
    rm -rf "$CACHE"
    run list-windows -F x >/dev/null; run list-windows -F x >/dev/null
    st="$WORK/st"
    TMUX="$SOCK,$SPID,0" NEXUS_TMUX_SOCKET="$SOCK" NEXUS_TMUX_ALIAS_CACHE_DIR="$CACHE" NEXUS_TMUX_ALIAS_CACHE_SETTLE=0 \
        strace -f -qq -s 512 -e trace=execve,clone,fork,vfork -o "$st" env -u WATCHER_WINDOW "$SHIM" list-windows -F x >/dev/null
    spid=$(awk '/execve\(.*tmuxwrap\/tmux/ {print $1; exit}' "$st")
    assert_eq "C8 no ENOENT execve (no \`env bash\` PATH walk)" "$(grep -c 'ENOENT' "$st")" 0
    # The shim runs from the successful execve that starts IT (its own path, or a
    # bash given its path) to that pid's next successful execve, after which the
    # same pid is the real tmux (here, a wrapper that forks). Only those are its forks.
    assert_eq "C8 the shim process forks nothing before its exec (cache hit)" \
        "$(awk -v p="$spid" '$1 != p { next }
            /execve\(/ && / = 0$/ { if ($0 ~ /tmuxwrap\/tmux/) { in_shim = 1; c = 0 } else if (in_shim) { in_shim = 0; done = 1 }; next }
            in_shim && !done && /clone\(|fork\(/ { c++ }
            END { print c + 0 }' "$st")" 0
    STRACE_LEG=2
else
    echo "  SKIP: C8 (no strace on this host)"; STRACE_LEG=0
fi

EXPECTED=$(( 25 + STRACE_LEG ))
if (( PASS + FAIL != EXPECTED )); then
    echo "ASSERTION COUNT MISMATCH — $(( PASS + FAIL )) ran, $EXPECTED expected" >&2
    FAIL=$(( FAIL + 1 ))
fi
th_summary_and_exit
