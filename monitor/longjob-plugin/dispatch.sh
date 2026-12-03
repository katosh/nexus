#!/usr/bin/env bash
# monitor/longjob-plugin/dispatch.sh — the ONE command Claude Code arms at
# session start from this plugin's manifest. It never returns on purpose: a
# plugin-monitor command that exits is NOT relaunched for the rest of the
# session (measured, your-org/your-nexus#375 §S1), and its exit is delivered
# to the model as a "script failed" notice that costs a turn (measured
# 2026-09-15: ~16–21 s and ~$0.11 per session for a probe that exited at
# once). So even "nothing to do" is a loop, and a crash inside the dispatcher
# is caught by the supervisor loop in longjob-watch.sh rather than reaching
# the host.
#
# The dispatcher itself lives one directory up so it can be TESTED without a
# plugin — against a HERMETIC state dir (a private NEXUS_STATE_DIR), as
# monitor/watcher/test-longjob-watch.sh and test-longjob-watch-ledger.sh do.
#
# NEVER RUN `dispatch` BY HAND INSIDE A LIVE SESSION (bundle-2609sk3 F1,
# your-org/nexus-code#1541, #1544). The session ledger has ONE writer. That
# used to be an assumption nothing enforced: a second `longjob-watch.sh
# dispatch` started from a tool shell rewrote `sid-<session>/dispatcher.json`
# to name ITSELF, and pane-state.sh then excluded THAT process's root from the
# background-shell census — together with whatever real work shared the root.
# Measured: `idle` (kill-authorised) over a `sleep 600` started in the same
# Bash call.
#
# Both halves are now closed (#1544): `dispatch` REFUSES TO ARM while the
# ledger names a different live dispatcher with fresh polls (it stays alive,
# polls nothing, writes nothing, and arms only if that owner stops), and
# pane-state.sh excludes a root only when nothing but the dispatcher's own
# chain lives in it. The instruction stands regardless: a hand-run dispatcher
# that DOES arm — because the host's is dead — reports `armed` while its wake
# lines go to a tool shell that nobody reads. If a session is NOT ARMED, the
# fallback is `longjob-watch.sh await`, which writes no ledger.
# Re-resolve a cwd left on a DETACHED mount by a sandbox mount repair, before
# anything resolves a path (your-org/nexus-code#1904; monitor/_cwd_heal.sh).
# >>> nexus cwd heal (your-org/nexus-code#1904; monitor/_cwd_heal.sh) >>>
if [[ "${PWD:-}" == /* ]] && { exec {_nx_hfd}<.; } 2>/dev/null; then
    _nx_hp=$PWD _nx_hw=0 _nx_hos=${OLDPWD+x} _nx_ho=${OLDPWD-}
    [[ -w . ]] && _nx_hw=1
    builtin cd -- "$PWD" >/dev/null 2>&1
    [[ "$_nx_hw" == 1 && ! -w . ]] && builtin cd -- "/proc/self/fd/$_nx_hfd" >/dev/null 2>&1 && PWD=$_nx_hp
    if [[ -n "$_nx_hos" ]]; then OLDPWD=$_nx_ho; else unset OLDPWD; fi
    { exec {_nx_hfd}<&-; } 2>/dev/null
    unset _nx_hfd _nx_hp _nx_hw _nx_hos _nx_ho
fi
# <<< nexus cwd heal <<<
exec bash "$(cd "$(dirname "$0")/.." && pwd)/longjob-watch.sh" dispatch
