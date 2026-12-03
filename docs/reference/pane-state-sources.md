# Pane state: hook records first, the screen only where hooks cannot see

`monitor/pane-state.sh` tells the watcher and the tools what a worker window
is doing. It has two sources: the records Claude Code's own hooks write, and
a read of the last 25 lines of the tmux pane. Hook records are a contract;
screen text changes with every Claude Code release. This page says which
source answers which question, and how a question moves from the screen to
the hooks.

Operator answer W4 on the simplification review (<your-org>/nexus-code#2098):
"Yes, with screen reads only in specifc cases." Plan: weak point 5 in
[`docs/plans/weak-points.md`](../plans/weak-points.md).

## The hook records

All under `monitor/.state/`, one per window, each one line of JSON written by
a temp file and a rename.

| Record | Written on | Says |
|---|---|---|
| `heartbeat/<w>.json` (`worker-heartbeat.sh`) | UserPromptSubmit, PostToolUse, Notification, PermissionRequest, Stop | the last event and its time |
| `pending-tool/<w>.json` (`hooks/pending-tool-record.sh`) | PreToolUse (removed on PostToolUse) | a Bash, Write, Edit or NotebookEdit call is running |
| `turn-failure/<w>.json` (`hooks/turn-failure-emit.sh`) | StopFailure, not a rate limit | the turn died to an API error |
| `over-limit/<w>.json` (`hooks/over-limit-emit.sh`) | StopFailure, rate limit | usage limit hit, with the reset time |
| `user-prompt/<w>` (`worker-heartbeat.sh`) | UserPromptSubmit | the last prompt submit (operator engagement) |

`monitor/_hook_view.sh` turns these into one state. The newest event decides:
a prompt or a tool event means `busy`, a running tool means `busy`, a
permission request means `blocked`, Stop or the idle Notification means
`idle`, a StopFailure means `failed` or `over-limit`.

## Where each answer comes from today

| Question | Primary source now | Notes |
|---|---|---|
| Is the agent alive? | process tree (`_pane_has_live_claude`) | neither hooks nor screen |
| Busy | heartbeat when its last event is under 30 s old, else the screen; a hook `busy` newer than the pane process start and at most 1800 s old (chosen bound) overrides a screen `idle` or `autosuggest-only` (`busy src=hook`; never on Codex) | hook-idle never overrides a screen `busy`; the Esc interrupt costs about 60 s of false busy |
| Waiting on a permission | heartbeat when fresh, else the screen overlay | |
| Idle | heartbeat Stop (under 30 min), CONFIRMED by the screen | any overlay, typed input, queue or spinner sends it to the screen route |
| Over limit | the StopFailure stamp, else the screen banner | the stamp is cleared by later activity |
| Turn failed | the StopFailure stamp (read by the idle probe) | |

## The screen-only list

Nothing on this list fires a hook, so it stays a screen read. Each one gates
a paste, a kill or a hold, so it stays even when every other state moves to
the hooks.

1. **A dialog drawn before any hook fires**: the workspace-trust dialog at
   startup, the bypass-permissions modal, the login screen. No session is
   live yet, so no hook runs (`spawn-worker.sh` respawns a window stuck on the
   trust dialog from this read).
2. **Select menus and overlays with no hook**: the rate-limit "What do you
   want to do?" menu, the auto-mode offer, model and other menus, the unnamed
   dialog catch-all (`_has_menu_dialog_frame`), and the AskUserQuestion
   overlay (a PreToolUse fires for it, but `pending-tool-record.sh` matches
   only Bash, Write, Edit and NotebookEdit). A paste into a menu picks an
   option, so `blocked` from the screen must always be honoured.
3. **What is in the input box** (`input=typed|ghost|blank|?`): the operator's
   draft, a paste chip, vim insert mode, or Claude Code's dim autosuggestion.
   Nothing fires until Enter. Every paste is gated on it.
4. **Queued input** (`queued=1`): text submitted while a turn runs waits in a
   queue; UserPromptSubmit fires only when the queue drains.
5. **The Esc interrupt**: Stop does not fire when the operator interrupts a
   turn, so the hook view stays `busy` until the idle Notification about 60 s
   later. Accepted: the hook `busy` wins over a screen `idle`.
6. **Busy sub-conditions** (`throttled=1`, `retrying=k/N`): spinner variants
   while Claude Code retries or waits for capacity; no hook.
7. **A session logged out mid-run** (`auth=expired`, `auth=login`): a 401 the
   harness renders while retrying, or a pane started logged out.

## The side-by-side log

Every verdict `pane-state.sh` prints is also written, with the hook view and
the screen view, to `monitor/.state/pane-state-shadow/<YYYY-MM-DD>.tsv` (a
detached child writes it, so no caller waits; nothing on stdout changes;
`NEXUS_PS_SHADOW=0` turns it off; files older than 14 days are pruned). The
columns are documented in `pane-state.sh` above `_ps_shadow_record`.

```
monitor/pane-state-shadow-report.sh [--days 7] [--window NAME]
```

prints agreement per hook state, the hook x screen matrix, and each kind of
disagreement with its count, the number of windows, and how old the deciding
hook event was.

## When a state switches to the hooks

Per state, after at least 7 days of rows (thresholds chosen for this rollout,
not measured):

- at least 500 comparable rows from at least 10 windows,
- agreement of at least 99%,
- every remaining disagreement kind is a case on the screen-only list above
  (for example `busy (PostToolUse) vs screen idle` clustered under 60 s is the
  Esc interrupt) or is explained in the switch PR.

The switch keeps the screen for the list above: a hook-primary `idle` still
checks the screen for an overlay, typed input and a queue before a paste.
`blocked` and `over-limit` are rare; each is reviewed case by case rather than
by percentage.
