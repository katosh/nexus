---
description: "Orchestrator policy for closing worker windows: triggers, retention overrides, the mandatory `retire-preflight.sh`, kill mechanism. Also reading a pane's true state (`pane-state.sh`: `state=`, `input=`) before a kill or paste."
---

# nexus.window-cleanup — closing worker windows

TRIGGER when: orchestrator surveys the running-agents table at
the start of a wake; orchestrator notices the dashboard is
crowded with idle workers; orchestrator considers tearing down a
worker that has filed its final report; orchestrator needs to
decide whether a long-idle worker should be retained or closed.

## Why this policy exists

Moved to [reference/detail.md](reference/detail.md#why-this-policy-exists) (<your-org>/nexus-code#1949).

## Scope

This policy applies to **worker windows only**. The
`watcher` and `orchestrator` windows are governed
by the mutual-liveness contract in `monitor/README.md`
(`monitor.agent_dead_threshold`,
`monitor.agent_missing_respawn_delay`, the heartbeat
staleness path). Never close them under this policy.

## Trigger source: the watcher's `--- idle workers ---` section

The watcher emits an `--- idle workers ---` section on
transitions only (one line per worker whose state changed
since the prior poll). One classification per line — the table
below is the current set, and `monitor/watcher/_idle_probe.sh`
is what decides it, so read the emitted row rather than counting
this page — plus a `(N retained windows suppressed: …)` footer when the
orchestrator has logged a recent `window-retain` event for one
or more idle workers.

"Really idle" gates on engagement-anchored age ≥
`MONITOR_IDLE_THRESHOLD_SECONDS` (default 60). Age is
`now - engagement_epoch` when the worker has a row in
`monitor/.state/engagement-log.tsv`, otherwise the historical
`now - tmux #{window_activity}` (fallback for fresh workers
the watcher has never observed `busy` / `user-typing`). The
engagement-log anchor avoids the cursor-blink / autosuggest-
render / status-bar-tick false bumps that previously caused
retained workers to oscillate in and out of the idle pool
every minute or two and thrash the suppressed-set footer.
Independent of the bell flag (cleared when the user views the
window). The pane-state classifier (`monitor/pane-state.sh`)
then routes each gated window:

- `state ∈ {idle, autosuggest-only}` → wrap-up classification
  flow (`wrapped` | `wrapped-but-stub` | `no-wrap-up` |
  `idle-too-long`).
- `state ∈ {absent, blocked}` → `pane-absent` (inviolable;
  the inner Claude process is gone, or the pane is sitting on
  an overlay waiting for a human). **`empty` is NOT in this
  set** and has not been since the post-`#72` rethink —
  `pane-state.sh` distinguishes `empty` ("alive claude,
  transient render state") from `absent` ("no live claude in
  the pane"), and the probe SKIPS an `empty` window for the
  cycle instead of alarming on it. `unknown` is skipped the
  same way. (The one exception: an `empty` pane carrying a
  FRESH turn-failure marker falls through to `interrupted`.)
- `state = over-limit` → `over-limit` (inviolable; canonical
  "You've hit your limit · resets `<time>`" notice; worker is
  functionally suspended until the named reset). Short-circuits
  the spawn-grace AND the 60 s age gate so the suspension
  surfaces on the first poll.
- `state ∈ {busy, user-typing}` → no row emitted; the probe
  ALSO stamps `monitor/.state/engagement-log.tsv` with the
  current epoch so the retain-consume gate (below) reflects
  real engagement.

The classifier consults `monitor/.state/action-log.jsonl` for a
matching `wrap-up` event (project-slot or slug-slot rule, same
as "Matching reports to windows" below) AND runs
`monitor/ng report-check` on the cited report. The 24h hard-
close threshold (`MONITOR_IDLE_CLOSE_HOURS`, default 24,
config `monitor.idle_close_hours`) overrides the other
classifications once age exceeds it. The full lifecycle
state machine (every state, transition condition, threshold
constant, and reaction) is diagrammed in
`monitor/docs/agent-state-machine.md`.

| Class | Watcher line shape | Orchestrator action |
|---|---|---|
| `wrapped` | `<window> wrapped up (idle <age>; wrap-up logged)` | Proceed through trigger / retention / pre-close. The pre-close `wrap-up` grep stays as belt-and-suspenders. |
| `wrapped-but-stub` | `<window> wrapped-but-stub (<missing-fields>)` | Paste the **Finish-and-expand** follow-up (below) naming the specific missing sections / fields. Re-check next wake. If still stub after 30 min, escalate to long-idle. |
| `no-wrap-up` | `<window> idle <age> WITHOUT wrap-up — consider follow-up paste` | Paste the **Wrap-up missing** template (below). Re-check next wake. If 30 min pass without the row flipping to `wrapped`, escalate to long-idle. |
| `idle-too-long` | `<window> idle-too-long <age> (exceeds close threshold; consider close)` | **Strong default to close.** Retention overrides still apply (recent user engagement, loaded-kernel cost). Rank: this triggers closing **above** the long-idle-without-report path. |
| `pane-absent` | `absent` → `<window> pane-absent (claude process gone or unresponsive; relaunch or close)`; `blocked` → `<window> pane-absent (overlay awaiting the operator (blocked) — ANSWER it in the pane; do NOT relaunch or close)` | **One class, two OPPOSITE actions** (`#808`). `absent`: the inner Claude Code process has died (pane held open by `remain-on-exit`) — relaunch the worker via `monitor/spawn-worker.sh` (preserving the prior report's `How to Resume` brief) or close. `blocked`: the pane is ALIVE and rendering a modal it is waiting for a human to answer — ANSWER it; relaunching destroys live context and discards the question. Read the detail in the row, not the class name. `empty` is NOT in this class. Inviolable — never suppressed by `window-retain`. |
| `over-limit` | `<window> OVER-LIMIT (resets <reset_at>; <flavour> limit hit — schedule resume)`, or `<window> OVER-LIMIT (<flavour> limit hit; RESET TIME UNKNOWN — …)` when no reset time was extractable | The worker's claude session hit a usage limit and is functionally suspended. **`<flavour>` is the tier the PANE named** (`weekly Opus`, `weekly Fable`, …; an unreadable flavour renders as `usage`) — do not assume Opus, `#1488` records a Fable worker resumed against an Opus reset and refused again. **Do NOT close**, and **don't try to schedule the resume yourself** — the watcher owns the wake-loop (issue #87 amendment). The orchestrator may itself be over-limit on the same weekly budget, so the actor responsible for scheduling must be one with no claude-API consumption. The watcher stamps the pane in `monitor/.state/over-limit-state.tsv`, retries every `monitor.over_limit.initial_backoff_seconds` (default 60s, exponential up to `monitor.over_limit.max_backoff_seconds`, default 300s), and pastes a resume brief into the pane the moment `pane-state.sh` shows the suspension has cleared. At `monitor.over_limit.max_attempts` (**default 4**, ≈7 min of grace past the reset margin) it **FAILS OPEN** — it pastes the wake brief anyway and drops the row, rather than giving up silently. `reset_at` is informational on this row. Inviolable — never suppressed by `window-retain`. |
| `operator-engaged` | `<window> operator-engaged (src=<submit\|submit-after-wrap>; idle <age> — operator driving; idle/retire handling suppressed while engaged)` | **Do NOT close. Do NOT paste follow-ups.** The operator drives this window (issues #196, #201) — wrapped or never-wrapped. Seed: the worker's `UserPromptSubmit` hook stamped a prompt submit with no machine-input stamp covering it (no `paste-followup` event, no `machine-input.tsv` row, no spawn), AND that submit was corroborated by observed pane-content change within `monitor.operator_engaged_change_ttl_seconds` (default 600 — the <your-org>/<your-nexus>#205 follow-up replaced a fragile one-frame bright-text read with sustained transcript change). The hook is a deterministic contract event from Claude Code itself. Every orchestrator follow-up MUST still go through `monitor/paste-followup.sh`: an unstamped raw `tmux paste-buffer` fires the worker's `UserPromptSubmit` hook and reads as operator input. One informational row per engagement episode; while valid, `idle_prompt` decision rows are withheld and the window is **not retire-eligible**. The mark is **self-expiring**: once the pane goes static past the change TTL it lapses and the window becomes retire-eligible again — so it is never pinned open indefinitely on a stale or false mark. An `engaged-done` finished-signal, a newer spawn, or window close also ends it. A **wrap-up does NOT** (the <your-org>/<your-nexus>`#205` state-machine follow-up): an interactive session stays engaged across its own hand-off — the operator may have follow-up inquiries — and `ng wrap-up` prompts the agent to run `ng engaged-done` when it is genuinely finished; that signal drops the window back to the typical wrapped-window cleanup path. A post-wrap ORCHESTRATOR follow-up (stamped paste) instead regresses the window to busy: the engagement-log re-anchors at the submit, the standing retain is consumed, and the old wrap-up is superseded (the worker owes a fresh one — its idle row returns as `no-wrap-up`, not `wrapped`). |
| `parked-awaiting-skeptic` | `<window> parked-awaiting-skeptic (idle <age>; skeptic reviewing — exempt from idle/close until verdict; see skills/nexus.skeptic)` | **Do NOT close** (`#285`). The worker wrapped up in `require` / auto-`require` mode and is blocked in `monitor/skeptic-channel.sh await`, legitimately waiting for the reviewing skeptic — a live `skeptic-pending` marker (`monitor/.state/skeptic/pending/<window>`, mtime refreshed each poll within `monitor.skeptic.await_hang_seconds`, default 600 s) drives this row. The marker clears only when the skeptic returns a verdict, at which point the window becomes retire-eligible and the next idle cycle reclassifies it `wrapped`. `retire-preflight.sh` independently blocks the kill while the marker is live (Hard gate 0, check 1b), so even a stale snapshot cannot strand the review. A *stale* marker (the `await` died, or the worker never entered the loop) lapses the exemption and the window resurfaces under normal idle classification. One informational row per park; not an action item. Protocol: [`skills/nexus.skeptic`](../nexus.skeptic/SKILL.md). |
| `paste-unconfirmed` | `<window> paste-unconfirmed (paste <age>s ago; no UserPromptSubmit fired — the nudge silently failed; re-paste via monitor/paste-followup.sh)` | A `paste-followup` older than `monitor.paste_confirm_grace_seconds` (default 180; env `MONITOR_PASTE_CONFIRM_GRACE_SECONDS`) never fired the worker's `UserPromptSubmit` hook even though the window's hooks are demonstrably live (heartbeat present) — the Enter was swallowed (VI mode, an overlay, a redraw race) and the worker never received the prompt. **VERIFY CONSUMPTION FIRST, then re-paste only if needed.** This class has FALSE POSITIVES (<your-org>/nexus-code#568 A9): `machine-submit/<window>` is stamped only by the watcher's `UserPromptSubmit` path, so a paste delivered via `paste-followup.sh`'s RETRY-ENTER path is fully consumed and still leaves the stamp unchanged — and because the worker then goes idle, the row never self-heals. Acting on it blindly re-delivers an already-executed instruction (duplicate comments/commits). Read the pane or transcript for evidence the pasted content was acted on; re-paste via `monitor/paste-followup.sh` only if it demonstrably was not. A confirmed re-paste clears the row. Never suppressed by `window-retain`; `idle-too-long` still overrides it. `--no-enter` pastes and hook-less windows are exempt by design. |
| `engaged-close-reminder` | `<window> operator-engaged but operator away <age> (src=<seed>) — consider closing this window; reminder re-fires once per period until the operator returns or it closes` | The away phase's only surface (issue #201): fires once the operator has stopped driving for `monitor.operator_engaged_close_reminder_seconds` (default 86400 = 24 h; env `MONITOR_OPERATOR_ENGAGED_CLOSE_REMINDER_SECONDS`), then at most once per period. **Still do NOT auto-close** — the window belongs to the operator; relay the reminder (overview routing one-liner or dashboard) so the operator decides. The operator returning re-marks the window engaged and resets the cadence. |
| `idle-awaiting-job` | `<window> idle-awaiting-job (idle <age>; <n> child(ren) … — exempt under long-timeout backoff)` | **Do NOT close.** (<your-org>/nexus-code#455 refine, case a.) The worker is idle but the AUTHORITATIVE process tree shows ≥1 live background-shell child whose CPU has frozen — the signature of a blocking wait on a long job (e.g. `sbatch --wait` on a Slurm job). It is exempt from reap under an exponentially-backing-off long timeout. Informational, one row per episode; not an action item. It flips to `idle-children-clarify` when the next backoff nudge is due, and surfaces as a retire candidate (`idle-too-long`) at the **absolute** hard ceiling (`monitor.background_children_grace_ceiling_seconds`, default 48 h) — which no health declaration and no CPU-advancing child can postpone. |
| `idle-children-clarify` | `<window> idle-children-clarify (idle <age>; … — paste the worker-health clarification prompt; …)` | **Paste the Background-child clarification template (below).** (Case a.) A clarification nudge is due: the child CPU has stayed frozen past the current backoff step, or the worker declared `stuck`/`done`. The worker answers via `monitor/worker-health.sh` → `monitor/.state/worker-health/<window>.json`; the watcher reads it next cycle to **extend** the grace (a declared-runtime job still running), **reap** (stuck / done-with-leftover-children), or keep asking on the backing-off schedule. Never auto-close — ask first. |
| `wrapped-with-children` | `<window> wrapped-with-children (idle <age>; … [child: <comm>:<cmd>] — inconsistency: …)` | **Inconsistency — clarify or close, do NOT auto-reap.** (Case b.) The worker ran `ng wrap-up`, has **no skeptic pending**, but STILL has ≥1 live background-shell child that is **not** a nexus protocol wait: either leftover/stale children, or a premature wrap while a job runs (strongest when the child CPU is still advancing). The emit **names** the offending child (`[child: zsh:sbatch_--mem_64G_run_pipeline.sh]`), so triage starts from what the process actually is rather than from a bare count (<your-org>/nexus-code#590). Paste the Background-child clarification template (below); the worker answers via `monitor/worker-health.sh`. If it declares `done` the children are leftover and the window is safe to close; if `running` it wrapped prematurely (extend or close); if `stuck` it needs help. **Not** emitted for a skeptic-parked worker (see `parked-awaiting-skeptic`), nor when every live child is a **protocol wait loop** (see the note below), nor when every live child STARTED after the latest wrap-up: that is new work on a retained window (a skeptic's follow-up potency run), classified as a not-wrapped window with children (<your-org>/nexus-code#1961). |
| `parked-awaiting-skeptic` | `<window> parked-awaiting-skeptic (… skeptic reviewing — exempt from idle/close)` | **Do NOT close.** Wrapped-with-children is the *expected* shape here, not an inconsistency: `ng wrap-up` is what writes the skeptic-pending marker, and the worker then holds its `skeptic-channel await` re-check loop in a background shell. The park is authoritative on the marker `monitor/.state/skeptic/pending/<window>`, not on the pane. A STALE marker (the await loop died past the hang threshold) lapses the exemption and the window resurfaces as `wrapped-with-children`, so the park can never mute a window forever. |
| Suppressed (footer) | `(N retained windows suppressed: <w1> (<reason1>), <w2> (<reason2>), …)` | None — the orchestrator already decided to retain these. The footer is auditability so retention remains visible without re-triaging. |

**Protocol wait loops are not an inconsistency (<your-org>/nexus-code#590).**
`wrapped-with-children` used to fire on essentially every skeptic-gated
worker. The sequence: `ng wrap-up` tells the worker to hold a
`skeptic-channel await` re-check loop in a background shell → the skeptic
returns a verdict, which **clears** the pending marker → the
`parked-awaiting-skeptic` exemption lapses while that prescribed child is
still polling (up to its own await timeout). Both emits observed on
2026-07-29 were exactly this, 11–14 minutes after the clearing verdict.

An alarm that fires routinely trains the operator to dismiss it, and then
the genuine case — a real orphaned `sbatch`/`nohup` — arrives looking like
the twenty false ones before it. So `pane-state.sh` now reports
`bg_infra=<n>` (how many live background-shell roots are nexus protocol
waits — `skeptic`/`request` `await`, matched on the nexus's OWN command
surface, never on third-party package names) plus `bg_cmd=<comm>:<cmd>`
naming one representative child. When **every** live child is a protocol
wait, no inconsistency is emitted; the window falls through to ordinary
wrapped handling and is retire-eligible (the loop dies with the window).
In the cumulative **full-state** snapshot — whose job is to account for
every window, so silence there would be a gap rather than a fix — the same
window is listed as `wrapped-awaiting-protocol (<n> protocol wait
child(ren) [child: …] — prescribed by wrap-up; retire-eligible)`. No
action; it is there so the window is not unexplained.
The exemption is bounded by the same absolute ceiling as case (a), so a
worker that wraps `await` in an `until` loop still surfaces eventually —
with the loop named.

Worth knowing when reading old reports: this was first attributed to the
worker's **zotero MCP server**. That was wrong, and structurally so — an
MCP stdio server is spawned by claude as `uvx`/`uv`/`node`/`python`, never
through a shell, so it has never contributed to the background-shell count
at all (`uvx` is an ELF binary; verified against the live process tree,
where the zotero server appears as `comm=uv` and counts 0).

The watcher dedupes against its prior cycle's idle set on
`(window, class)`, so a row only appears the cycle it
transitions — no recurring noise for a stable worker. The
retained footer is deduped against the prior cycle's
suppressed set, so it re-emits only when a window enters or
leaves suppression.

### Retain-as-mute: how `window-retain` suppresses rows

Moved to [reference/detail.md](reference/detail.md#retain-as-mute-how-window-retain-suppresses-rows) (<your-org>/nexus-code#1949).

## The wake-time survey

At the start of each wake, after `monitor/watcher/bootstrap.sh`
and before processing the watcher diff, run:

```bash
tmux list-windows                         # names + indexes
monitor/pane-state.sh --all               # per-window state
ls -t reports/*.md | head -40             # recent reports
```

Match each non-{`watcher`,`orchestrator`} window against the rules
below. Most surveys produce an empty close list — that's the
common case, and the survey is cheap (a handful of stat calls
plus one tmux query). The watcher's `--- idle workers ---`
section narrows the survey when it's present: only windows it
flagged need triage; the rest are confirmed busy or untracked.

- For every idle window ask "standing service or one-shot task?" Only the
  standing set (`services`, `orchestrator`) idles by design. A one-shot
  window spawned without a tracking issue never emits a wrap-up, so only
  the orchestrator will notice it (a finished restart watchdog sat ~20 h
  narrated as "idle, as usual"). Check its report, then `ng retire-window`.
- Idle contexts are not storage. When work blocks on an external gate,
  write a ledger to the issue (branch, measured head sha, CI verdict with
  its sha, skeptic disposition, report, what remains) and retire the
  windows; `spawn-worker.sh --resume` is the fallback and needs transcript
  retention (`cleanupPeriodDays`) pinned.

### Don't misread a busy worker as idle (three signals that lie)

Moved to [reference/detail.md](reference/detail.md#dont-misread-a-busy-worker-as-idle-three-signals-that-lie) (<your-org>/nexus-code#1949).

## Triggers — when to consider closing

A window is a **close candidate** when any of the following
matches. Active panes (`state=busy` or `state=user-typing`)
are never close candidates regardless of elapsed time — the
worker has work in flight.

1. **Idle-too-long (24h+ hard close).** Watcher's
   `--- idle workers ---` section flags a row as
   `idle-too-long` (age ≥ `MONITOR_IDLE_CLOSE_HOURS`, default
   24h, config `monitor.idle_close_hours`). **Strong default
   to close.** Retention overrides still apply (recent user
   engagement, loaded-kernel cost, cross-issue spillover) —
   the watcher's strong recommendation isn't a forced action.
   Ranked above the long-idle-without-report path: an
   idle-too-long worker without a report goes through this
   trigger, not (2).
2. **Wrapped + idle.** A matching `reports/*.md` exists (see
   "Matching reports to windows" below), AND `pane-state.sh`
   reports `idle | autosuggest-only` (**not** `empty` — see the
   `empty` note above; it is a "don't know", and the preflight
   will refuse the kill on it), AND the
   worker's session jsonl
   (`~/.claude/projects/<slug>/<session>.jsonl`) has not
   been modified for **≥ 30 min**. The clean case — the
   worker filed its report and stopped.
3. **Long-idle without report.** Pane is `idle | autosuggest-
   only` for **≥ 90 min** AND no matching report. (`empty` does
   not qualify — it asserts nothing about liveness.)
   Don't close yet — paste the finish-and-report follow-up
   (template below) and re-check on the next wake. Close
   after a further **30 min** if the report hasn't landed.
4. **Stuck after auto-unstick.** Pane is `blocked` AND
   `monitor/.state/watcher-unstick.log` shows the unstick
   library has logged exhausted attempts for cases A, B, and
   C on this window without recovery. Paste the stuck
   follow-up template; close after the long-idle-without-
   report timeout if the report still doesn't land.
5. **Pane absent.** Watcher's `--- idle workers ---` flags
   the row as `pane-absent` (`pane-state.sh` reports
   `state ∈ {absent, blocked}` — **not** `empty`, which is a
   "don't know yet" and is skipped for the cycle). The `name=` field on
   the emit always carries the live tmux window name in this
   surface; direct `pane-state.sh <idx>` callers now exit 3
   with stderr on non-existent indexes (issue #140), so a
   `state=absent` row from the script always denotes a real
   window with dead claude. Two sub-cases:
   - **Window vanished from tmux** — already handled by tmux
     housekeeping. Drop the row from the dashboard and log a
     `window-close` with `reason=tmux-already-gone`. Don't
     try to kill an absent window.
   - **Window still in tmux but Claude died inside it**
     (`state=absent`) — the worker had loaded context and may
     have work in flight. Read its last report (if any) to
     decide: relaunch via the spawn-worker pattern preserving
     the prior `How to Resume` brief, or log `window-close`
     with `reason=pane-absent-no-recovery`.
   - **Window still in tmux and the pane is on an overlay**
     (`state=blocked`) — the agent is ALIVE and waiting on a
     human. **ANSWER the overlay in the pane; do not relaunch
     and do not close** (`#808`). The row's own detail says
     which of the two you have; read it rather than the class
     name. `pane-absent` is inviolable; `window-retain` does
     not suppress it.
6. **Over-limit.** Watcher's `--- idle workers ---` flags
   the row as `over-limit` (`pane-state.sh` reports
   `state=over-limit`; the canonical "You've hit your limit
   · resets `<time>`" notice replaced the input box). The
   pane is functionally suspended: ignores input, no
   spinner, can't progress. **Do NOT close** — closing
   forfeits loaded context and the pending in-flight work.
   **Do NOT schedule the resume yourself, either.** The
   watcher owns this wake-loop. Architectural rationale:
   when a pane hits a usage limit, every claude
   session on the same account/budget is at risk of the same
   suspension — including the orchestrator. Scheduling the
   resume from the orchestrator's own loop would create a
   pure-claude actor responsible for waking itself, which
   cannot work when both sides share the budget. The watcher
   is pure shell, has no claude-API consumption, and is
   already polling pane state every cycle — it is the right
   actor.

   What the watcher does (no operator action required):
   - On the cycle that first observes `state=over-limit`,
     stamps a row in `monitor/.state/over-limit-state.tsv`
     with the parsed `reset_at`, a target wake epoch, and
     an attempt counter. The row is keyed
     `_orchestrator` when the suspended pane is the watcher
     `TARGET`, otherwise by window name.
   - At `reset_at + monitor.over_limit.wake_margin_seconds`
     (default 300s) the wake-loop re-probes the pane. If
     still suspended → exponential backoff (60s → 120s →
     240s, capped at `monitor.over_limit.max_backoff_seconds`,
     default 300s) for `monitor.over_limit.max_attempts`
     attempts (**default 4**), after which it **fails OPEN**:
     it pastes the wake brief anyway and drops the row. If
     transitioned out → pastes a resume brief into
     the pane (the orchestrator pane gets a richer brief
     including the names of any still-suspended workers; a
     worker pane gets a terse "weekly limit reset; resume
     your work") and drops the row.
   - While an `_orchestrator` row exists in the state file,
     the watcher suppresses routine emits to the
     orchestrator pane (they'd queue uselessly in an inert
     input box). Emits are still archived to
     `monitor/.state/diffs/`; only the paste-to-TARGET step
     is paused. Resumption restores normal paste flow.

   The operator's role on `over-limit` rows is therefore
   passive: read the row to know which workers are
   suspended, intervene manually if the watcher hits its
   `max_attempts` cap (logged as `over-limit: max wake
   attempts (<n>) reached for '<window>' (key=<key>,
   state=<state>); failing OPEN — pasting wake brief and
   dropping stamp`), and otherwise let the wake-loop run. `over-limit` is
   inviolable; `window-retain` does not suppress it.

### Matching reports to windows

A worker's report can land under either slot of the report
filename: `<project>_<date>_<time>_<slug>.md`. Match by either:

- **Project slot** — `reports/<window-name>_*.md` (worker
  whose `work/<project>` matches the window name, e.g.
  `proj-density`, `agent-sandbox-doc`,
  `proj-alpha-series`).
- **Slug slot** — `reports/<project>_*<window-name>*.md`
  (workspace-level worker that uses `nexus` as project; the
  window name appears inside the slug, e.g.
  `nexus_2026-05-07_185302_merge-watcher-prs.md`,
  `nexus_2026-05-07_184017_watcher-continue-fix.md`).

If neither pattern matches and no comparable basename appears
within the last day's reports, treat as no report.

## Retention — when to *keep* a flagged window past the trigger

A trigger fires; retention overrides it. The window stays
alive when any of the following holds:

- **Wrap-up auto-retain (new default).** `ng wrap-up`
  auto-logs a `window-retain` event on every successful
  hand-off (unless `--no-retain` was passed). The retain TTL
  is `monitor.retain_ttl_seconds` (default 24 h). A worker
  that just wrapped therefore stays around by default so the
  orchestrator can `claude --continue` against a follow-up
  user comment instead of paying spawn + ramp-up cost. See
  **Continue-vs-spawn** below for the decision flow.
- **Recent user engagement.** A user comment on the worker's
  tracking issue (or any issue tagged with the worker's
  project) within the last hour. Resets the idle timer.
- **Loaded-context cost.** The worker holds non-trivial
  in-process state — a large dataset in a kernel, a
  partially-trained model, a long-running Slurm job
  referenced in its last report. Re-engagement cost is
  high. Retain unless idle ≥ 24 h.
- **Open-ended scope.** Long-running research threads the
  user routinely re-engages (`proj-fig*`,
  `proj-alpha-series`, `proj-density`-style worker windows
  whose tracking issue is still open). Close only on
  explicit user directive, not on idle alone.
- **Cross-issue spillover.** The worker's tracking issue is
  closed but a related issue may route follow-ups to the
  same agent. Retain through one full wake-and-survey cycle
  after the parent issue closes.

When retention applies, log it once so the next wake doesn't
re-evaluate from scratch AND so the watcher's `--- idle
workers ---` section stops re-emitting per-row noise for the
retained window:

```bash
monitor/ng log-action monitor \
    --event window-retain \
    --extra window=<name> \
    --extra reason=<short>
```

The classifier honours this entry: a `wrapped` or
`no-wrap-up` row for the named window is collated into a
`(N retained windows suppressed: …)` footer instead of
firing as a per-row "consider close" / "WITHOUT wrap-up"
line. See the "Retain-as-mute" subsection under
"Trigger source" for the full conditions, including the TTL
and activity-consumes-retain rules. `wrapped-but-stub` and
`idle-too-long` ignore retain — they always surface.

The note's effect expires when the underlying reason no
longer holds — the next idle window past the 24-h
kernel-cost clock, the next wake after a closed parent
issue cycle, etc. Retention is not a permanent pin; it's a
"don't close this round" decision the orchestrator
re-evaluates at each wake.

### Activity-aware retention pressure

Moved to [reference/detail.md](reference/detail.md#activity-aware-retention-pressure) (<your-org>/nexus-code#1949).

## Continue-vs-spawn — what to do when the user follows up

Moved to [reference/continue-vs-spawn.md](reference/continue-vs-spawn.md#continue-vs-spawn--what-to-do-when-the-user-follows-up) (<your-org>/nexus-code#1949).

## Pre-close requirements

`monitor/ng wrap-up-check <window>` collapses checks 1 + 2 + a
piece of check 4 into one verb and is the recommended pre-flight
when an orchestrator script automates close. Exit 0 means
`status=ok` (safe to close); exit 1 names the missing obligation
(`wrap_up=missing` / `report_check=fail` / `rocket=missing`).
Mirror the manual list below when the verb is unavailable.

### Hard gate 0 — the synchronous pre-kill preflight (MANDATORY, inviolable)

**Before ANY `tmux kill-window` on a worker window, the
orchestrator MUST run `monitor/retire-preflight.sh <window>`
(alias `ng retire-preflight <window>`) and
ABORT the kill unless it exits 0 with `safe=1`.** This is the
safety floor for an irreversible action; there is no exception
and no override. The other pre-close checks below assume the
worker is genuinely quiet — this gate is what makes that
assumption safe at the instant of the kill.

```bash
if pf=$(monitor/retire-preflight.sh "$WIN"); then
    : # safe=1 exit 0 — proceed to the checks below, then kill
else
    # safe=0 / exit 2 / exit 3 — treat the window as operator-driven.
    # Do NOT kill. Leave it, surface to the operator, re-evaluate next
    # wake. The reason= field says why (fresh operator submit, pane
    # user-typing/busy, valid engaged mark, or pane unverifiable).
    echo "retire aborted: $pf"
fi
```

Why this gate exists — the **2026-06-15 incident**: the orchestrator
killed worker window `pr277-liveness-review` **9 seconds after the
operator submitted a directive into it**, destroying an in-flight
interaction (recovered only because the session jsonl was resumable).
The operator's prompt landed at 13:38:20; the orchestrator ran
`tmux kill-window` at 13:38:29 from a 13:37:47 poll snapshot that
predated the submit. Engagement attribution is poll-driven (~60 s
lag) and **no poll ran in the 9 s gap**, so `operator-engaged.tsv`
never marked the window and every snapshot-based check read it as a
retire-eligible `wrapped + idle` window.

`retire-preflight.sh` closes that gap because it reads **LIVE** state
synchronously, not the stale poll snapshot: the authoritative live
pane-state (`user-typing` / `busy` / `working-*` / `blocked` /
unreadable → no-go), the **raw** `UserPromptSubmit` stamp
(`monitor/.state/user-prompt/<window>`, attributed against machine
input exactly as the watcher does — so a just-arrived operator
submit counts *before* the poll attributes it), a live
**`skeptic-pending` marker** (check 1b, `#285`: a required skeptic
that has not yet returned a verdict — the task is not done, so the
window cannot retire; see [`skills/nexus.skeptic`](../nexus.skeptic/SKILL.md)),
a live **obligation** on which this window is the DEBTOR (check 1d,
`#845` — see below),
and a valid `operator-engaged` mark. It is cheap, side-effect-free, and
**conservative — any doubt is a no-go** (a deferred retire costs one
wake cycle and is fully recoverable; a wrong kill destroys live
operator context). Treat exit `1` (no-go), `2` (bad usage), and `3`
(window absent from tmux) all as "do not kill"; only `safe=1` /
exit 0 authorizes the kill. This gate sits **above** every retention
and wrap-up consideration — it is the last synchronous re-check
between the decision and the irreversible action.

#### Check 1d — "does this window still OWE somebody?" (`#845`)

Every other gate asks a question **about this window**: is its pane busy,
did the operator just type into it, does its own report ask for another
pass. All of them were satisfied for `sk911` on 2026-08-14 — `safe=1` —
and it was retired **while it still owed `papercuts` a delta re-run**.
`papercuts` then pushed its fix to a reviewer that no longer existed, and
its own pending marker kept ITS retirement blocked too. One bad retirement
stranded two windows.

A `window-retain` **had** been logged for `sk911`. It did not help and
could not have: a retain is a **note about one window**, an obligation is
a **relation between two**, and only the second answers "is somebody still
waiting on this".

So check 1d reads the obligation ledger (`monitor/_obligations.sh`),
written by `spawn-worker.sh --skeptic-role` at the instant the reviewer
exists — not by anyone remembering. Default-deny over the edge state:
`live` and `unknown` refuse; only `settled`, `void-pairing-closed`,
`void-superseded` and `void-creditor-absent` — each a *positive* assertion
that this reviewer is no longer the one its target depends on — release it.

**A filed verdict is NOT one of them.** A verdict discharges one *round*; the
edge tracks the *pairing*. Keying the release on the verdict (the first
version) closed the edge 105 seconds before `sk911` was retired, and the
recorded timeline replayed through it still returned `safe=1`.

```bash
ng obligation list --debtor "$WIN"   # what it owes, and in what state
ng obligation pairs                  # every live dependency on the board
# Discharge on the record when the owed work landed elsewhere:
ng obligation settle --debtor "$WIN" --reason "<where it landed, or why it is no longer owed>"
```

`ng skeptic resolve <target> --reviewer <w>` also ends it. It settles that ONE
reviewer's edge, and naming the reviewer is required while any edge is live
(`<your-org>/nexus-code#1848`). `--all-reviewers` discharges every reviewer of
the window on purpose, which is the pre-#1848 default
(`<your-org>/nexus-code#926` F5).

**The normal ending is `ng skeptic close <target>`** — the step the skeptic
protocol has always specified for the final reviewer, which also releases the
target's `await` loop (exit 10). Supersession by a later reviewer of the SAME
review and the creditor leaving tmux release automatically. A later reviewer
is a handover only when both edges carry the same `--skeptic-subject`, or when
it was pinned after this reviewer filed a verdict. A CONCURRENT review of
something else releases nothing (`<your-org>/nexus-code#1849`). Reach for `settle` only when the
pairing ended some other way — and note that the
symmetric case (a target owed a verdict) is check 1b's, not this one's.

### Prefer `ng retire-window` — it is the COUPLED verb

Moved to [reference/detail.md](reference/detail.md#prefer-ng-retire-window--it-is-the-coupled-verb) (<your-org>/nexus-code#1949).

### Follow-up message templates

Moved to [reference/detail.md](reference/detail.md#follow-up-message-templates) (<your-org>/nexus-code#1949).

## Mechanism

Moved to [reference/detail.md](reference/detail.md#mechanism) (<your-org>/nexus-code#1949).

## Cadence

Cleanup is **opportunistic, not scheduled**. The survey runs
once per wake (after `bootstrap.sh`, before processing the
watcher diff); most surveys produce an empty close list. The
orchestrator's existing wake cadence — driven by the
watcher's poll interval — is exactly the right frequency for
checking whether retention reasons still apply. When the
High-pressure total-count condition (`busy + idle + retained
> 10`) holds, escalate the survey to **propose + name
candidates** every wake, not just inventory — the goal is to
walk the workspace back under the threshold. A separate
cron would either fire too often (fighting the retention
overrides on every minute) or too rarely (letting the
running-agents table balloon between cron firings).

The watcher's idle-worker probe (`_idle_probe.sh`) **detects**
idle + wrap-up state but does **not** decide close. Detection
is cheap, deterministic, and load-bearing for the orchestrator's
wake survey; the close decision still depends on retention
overrides the watcher can't see (recent user engagement, loaded
kernel cost, cross-issue spillover). Do **not** push retention
or close logic into `monitor/watcher/*`, and do **not** add a
`monitor/ng prune-windows` verb — both would convert a
judgement surface into a clock-driven mechanism that closes
windows the user wanted kept.

## Tombstone rule — every resurfaced `idle_prompt` decision MUST be acked

The watcher's `render_pending_decisions` re-emits every
`monitor/.state/decisions/<window>.<fp>.json` each cooldown period
(default 300 s) **until** a sibling
`monitor/.state/decisions/<window>.<fp>.handled.json` exists. There is
no other durable suppressor — `window-retain` does not stop decision
re-emits, and the `operator-engaged` mark only suppresses `idle_prompt`
kinds while the mark is valid.

**Every resurfaced `idle_prompt` decision MUST receive a recorded
disposition. Never ignore one as "noise."** The orchestrator's choices:

| Window kind / situation | Action |
|---|---|
| Finished task worker | Close the window (existing retire flow). The close removes the decision file via its retire steps. |
| Operator-manual window (no provenance record) | Tombstone with `reason: user-owned-idle`. DO NOT manage the window. |
| Interactive window the operator still wants open | Tombstone with `reason: interactive-kept`. Optionally log a `window-retain` event too. |
| Interactive window ready to retire | Run the interactive auto-retire flow (see below) — tombstone is written as the last step with `reason: interactive-auto-retired`. |

**Tombstoning the decision signal is NOT "managing the window"** — it
does not kill, paste into, or inspect the pane. It records the
orchestrator's judgment and stops the re-emit flood.

### Why the periodic re-emit happens

Moved to [reference/detail.md](reference/detail.md#why-the-periodic-re-emit-happens) (<your-org>/nexus-code#1949).

### Tombstone recipe

```bash
monitor/ng decision-ack '<window>' '<12-hex-fp>' \
    --reason '<user-owned-idle | interactive-kept | interactive-auto-retired>'

# The emit row cites this verbatim on its `ack=` line, and the row's
# `file=` path is accepted directly:
#   monitor/ng decision-ack "$NEXUS_ROOT/monitor/.state/decisions/<w>.<fp>.json"
# Every un-acked decision for one window: monitor/ng decision-ack <w> --all
```

> **The hand-rolled version this replaces was broken** (`#790`). It was
>
> ```bash
> jq -n … > "$DECISIONS_DIR/${WIN}.${FP}.handled.json"   # WRONG
> ```
>
> — it *created* the tombstone and left `${WIN}.${FP}.json` in place. The
> hook honoured that (no further writes), but `render_pending_decisions`
> skipped only the tombstone FILE, never a live `.json` standing next to
> one. So the row kept re-emitting every cooldown and the operator who
> followed this recipe exactly got no suppression at all — the defect
> living inside its own remedy. Both halves are fixed: the reader now
> honours a tombstone sibling (so tombstones written by hand under the
> old recipe became real retroactively), and `ng decision-ack` *renames*
> rather than copies, so it cannot produce that shape. Use the verb.

The watcher skips any `*.handled.json` file on the next cycle; the
decision disappears from the pending-decisions section. The original
`<window>.<fp>.json` may optionally be left in place (it acts as an
audit record) or removed — the watcher only reads it when no
`.handled.json` sibling exists.

## Interactive-window auto-retire lifecycle

Moved to [reference/interactive-windows.md](reference/interactive-windows.md#interactive-window-auto-retire-lifecycle) (<your-org>/nexus-code#1949).

## Out of scope

Moved to [reference/detail.md](reference/detail.md#out-of-scope) (<your-org>/nexus-code#1949).

## Reading a pane before you kill or paste into it

Two questions, two fields, and the second is the one agents get wrong.

**"Is the worker still doing something?" — `state=`.** Never eyeball
`tmux capture-pane`: Claude Code's autosuggest renders identically to typed
user input in PLAIN text. Use `monitor/pane-state.sh <window-key>` (alias
`ng pane-state`), and make the kill decision with
`monitor/_bookkeeping.sh:bk_pane_kill_authorized` rather than by matching the
state yourself — the vocabulary is `monitor/pane-state.sh --states`, and a
hand-copied list is how a live worker gets retired.

**"Is that text at the prompt an operator DRAFT?" — `input=`, never the
rendering.** Autosuggest does NOT render identically in SGR, which is what the
helper reads. `pane-state.sh` emits `input=<typed|ghost|blank|?>`: typed input
carries bright white (`38;5;231`), a ghost carries faint (SGR 2).

Before that field existed, **nineteen ghost panes at once all read
`state=empty`**, and the fallback heuristic — `-- INSERT --` plus a non-blank
row implies a draft — is **unsound**: it stalled the board for thirty minutes
on ghosts (`<your-org>/nexus-code#626`). Do not re-derive it.

`input=?` means a non-blank row matching NEITHER marker: genuinely undecidable
from bytes. **Treat it as a draft** — the failure directions are not
symmetric, since waiting on a ghost costs minutes and pasting over a
half-typed operator instruction costs the instruction.

`queued=1` is a separate signal and it gates PASTING, not killing: input is
already waiting behind a running turn, so do not paste again, and never read a
missing `UserPromptSubmit` as a lost paste while one is in flight (`#607`).

**A Claude Code pane has no scrollback.** The TUI runs on the alternate
screen, so `#{history_size}` is 0 and `capture-pane -S -6000` returns only
the visible screen: a grep that "verifies" a paste while it is on screen
returns 0 after, indistinguishable from a lost paste. For a
`paste-unconfirmed` emit check, in order: an `input=typed` row (never
paste, never Enter); a turn in flight (queued, it flushes); visible
behaviour on the asked thing; only then re-issue. Likewise any overlay
(agent list, dialog) covers the rows a status-line grep reads: a mode
banner read "off" where it was on, and since the mode is a TOGGLE, acting
on that false negative switches it off.

**The dangerous ghost completes the condition a worker is waiting for**
("CI executed a job — go ahead and close …", every claim false). Announce
such state changes with a verifiable figure (a sha, `steps_total=N`), and
say "the line at your prompt is a ghost". An idle worker with a plausible
ghost is probably waiting on you.

## See Also

- `monitor/retire-preflight.sh` — Hard gate 0, the MANDATORY
  synchronous go/no-go run immediately before every
  `tmux kill-window`. Reads live pane-state + the raw
  `UserPromptSubmit` stamp + the operator-engaged mark; `safe=1`
  exit 0 authorizes the kill, anything else aborts it. Closes
  the 2026-06-15 retire-the-just-re-engaged-window race.
- `nexus.tmux-spawn` — the spawn lifecycle this policy pairs
  with. Window naming, paste-buffer follow-up pattern, and
  the VI-mode hazard live there.
- `nexus.report` — what counts as "the report exists":
  required sections, the slug convention, the
  Infrastructure Issues feedback loop.
- `monitor/README.md` — watcher / orchestrator mutual-
  liveness contract; the rules that govern the
  `watcher` and `orchestrator` windows themselves (out of scope
  for this skill).
- nexus root `CLAUDE.md` — workspace-level architecture,
  including the watcher-touching-work isolation rule that
  often dictates whether a closed worker's worktree should
  be pruned.
