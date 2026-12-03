# nexus.window-cleanup: detail

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## Why this policy exists

Spawning is half the worker lifecycle; closing is the other
half. Workers do not tear themselves down — the orchestrator
decides cleanup. Without an explicit policy, idle worker
windows accumulate to the point where the dashboard's
running-agents table is unscannable and `tmux list-windows`
output flips between current and stale state cycle to cycle.
At the same time, closing a worker the user might have
re-engaged loses loaded context (kernel, partial training
run, in-progress branch) that is expensive to rebuild.

The policy below is the contract the orchestrator follows on
every wake: a small set of trigger conditions, retention
overrides for context the user might still want, pre-close
checks that ensure a final report exists, and a
deterministic kill mechanism. **This policy is
orchestrator-exclusive — workers never close themselves and
never close siblings.**

### Retain-as-mute: how `window-retain` suppresses rows

A `wrapped` or `no-wrap-up` row is suppressed into the footer
when the orchestrator has recently logged a `window-retain`
event for that window:

```bash
monitor/ng log-action monitor \
    --event window-retain \
    --extra "window=<name>" \
    --extra "reason=<short>"
```

Suppression conditions (all must hold):

- The retain event's `ts` is within
  `monitor.retain_ttl_seconds` (default 86400 = 24 h; env
  `MONITOR_RETAIN_TTL_SECONDS`).
- The window has had no **engagement** since `retain.ts` —
  engagement = a `pane-state.sh` observation of `busy` or
  `user-typing`, stamped in `monitor/.state/engagement-log.tsv`
  by the probe on every cycle. The retain-consume gate
  compares the stored engagement epoch against `retain.ts`.
  Workers with no engagement-log row are treated as "never
  engaged" → retain holds. **Critically NOT consumed by
  `tmux #{window_activity}` alone** — autosuggest re-renders,
  cursor blinks, spinner glyphs, and status-bar token-counter
  ticks all bump `window_activity` without representing real
  engagement (issue #111: `proj-density` retain consumed
  inside 30 min while pane-state reliably reported idle /
  autosuggest-only).

`wrapped-but-stub`, `idle-too-long`, and `pane-absent` are
**inviolable** — they never convert to `retained`. A broken
report, a runaway 24h-idle window, or a crashed Claude
process must surface even if retention was logged: the
orchestrator must not be able to silently bury these.

Logging a retain is the canonical way to tell the watcher
"this idle is intentional." Without it, the worker keeps
producing `no-wrap-up` rows on every transition (since the
basic classifier has no theory of mind about why a window is
idle).

### Don't misread a busy worker as idle (three signals that lie)

Killing a worker that only *looks* idle is the expensive mistake this
survey exists to avoid.

**`state=empty` is NOT a liveness verdict, and no kill decision may rest
on it.** `pane-state.sh` documents it as *"the renderer is in an
ambiguous state … treat as don't know yet, try again next cycle"* — and
the escalation recipe here used to treat it as evidence the window was
finished. On 2026-07-29 window `0:7` read `state=empty` while showing a
turn 4m38s in flight, a `git fetch` running, and a message queued behind
it; following the documented guidance would have destroyed all three.
The state that positively asserts a dead agent is **`absent`** (renderer
empty **AND** no live `claude` in the pane's process tree) — that is the
correct gate, and `retire-preflight.sh` now enforces it: the kill gate is
an **allowlist** (`idle`, `autosuggest-only`, `absent`,
`idle-orphan-async`) with a default-**deny** arm, so `empty`,
`over-limit`, and any state added later refuse rather than fall through
(<your-org>/nexus-code#603). A pane holding a **queued message** reports
`busy queued=1` — never paste again into one; the input is already
waiting.

Three further misreads have each nearly killed active work:

- **`pane_current_command=bash` is NOT a claude-exit signal.** The
  launcher keeps `bash` as the pane's foreground process while claude
  (node) runs underneath, so `tmux list-panes -F '#{pane_current_command}'`
  reports `bash` even for a worker mid-computation (a heavy sbatch showed
  `fg=bash` for an hour). Never infer "claude exited → safe to kill" from
  `fg=bash`. Use `pane-state.sh <index>` `state=` **plus** the session
  jsonl mtime (`stat -c %Y ~/.claude/projects/<slug>/<session>.jsonl` —
  fresh age = alive + active).
- **A `· N shell` status-line indicator (or a live spinner verb with an
  elapsed timer) = BUSY.** `N shell` means a background shell/waiter is
  running — the worker is actively working even with an empty `❯` box and
  a momentarily-stale jsonl. Only paste a follow-up when the pane shows a
  bare idle prompt with NO spinner and NO `N shell`.
- **Before declaring an empty-pane worker "stalled", READ its last jsonl
  assistant message.** `pane=empty` + frozen jsonl mtime is *ambiguous* —
  equally "ended turn, stalled" and "ended turn, waiting on an armed
  `Monitor` / background job." mtime alone cannot disambiguate; a worker
  waiting on its own test suite or an sbatch states that intent in its
  last jsonl line (the in-process analogue of a `squeue` check). Read it
  before you nudge or reap.

Corollary: after `kill-window` + respawn under the **same** window name,
the killed worker's `monitor/.state/decisions/<name>.<fp>.json` lingers
with the DEAD session_id and re-emits as a pending decision — confirm the
decision's `session_id` matches the live worker (spawn output) before
treating it as a real prompt; if it's the killed worker's, ack it with
`monitor/ng decision-ack <window> <fp>`.

**Do not `rm` it** (`#790`). `rm` was the documented ack and it does not
stick: the fingerprint is `sha1(window | kind | message)` and
`idle_prompt`'s message is a constant, so for that kind it is a pure
function of the window — the next idle fire writes back the identical
filename. `ng decision-ack` writes the tombstone, which both the hook and
the watcher honour as terminal.

The window-reuse hazard above is also narrower now: the watcher reaps
decisions for windows absent from tmux (past
`MONITOR_PENDING_REAP_MIN_AGE_SECONDS`, default 900 s), so a stale file
survives a respawn only inside that grace. Check `session_id` anyway —
the grace is exactly when a fast respawn happens.

### Activity-aware retention pressure

Retention is not uniform across workspace load. At low
activity, keeping wrapped windows around is cheap and the
upside (skip ramp-up if the user re-engages) is real. At
high activity, every idle pane competes for the
running-agents table, the operator's glance budget, and —
if loaded contexts overlap — memory. The orchestrator
should let workspace pressure tilt the retention vs. close
decision.

The watcher's per-emit prelude line gives the orchestrator
the signal cheaply:

```
workspace: N busy | N idle | N retained | N idle-too-long | N pane-absent | N over-limit | N orphan-async | N interrupted | N parked-skeptic | N idle-children | N awaiting-input
```

(The field list is `render_idle_prelude`'s single `printf` in
`monitor/watcher/_idle_probe.sh` — read it there rather than from
this page. The line can also read `workspace: UNAVAILABLE …`,
`workspace: ^ PARTIAL …` or `workspace: ^ STALE …`; each of those
says the counts are incomplete or dated, and none of them means
"an empty workspace". A trailing `| N unprobed` means the render
reached its budget before it could probe N windows that had no
reusable recording (none, too old, a stalled recorder, or a hook
heartbeat that changed class); those are counted as neither busy nor
idle, so never read them as candidates to close. The other counts may
be the recorder's latest sweep, up to 300 s old.)

(`awaiting-input` counts workers whose `Notification` hook —
`permission_prompt`, MCP elicitation; not `idle_prompt` — fired
since the previous prelude render. A non-zero value means
those workers want orchestrator attention right now and
short-circuits the close vs. retain debate for those
windows: respond first, then re-evaluate.)

Three tiers, evaluated at each wake (no hard knob — the
orchestrator internalises the thresholds):

- **Low pressure** (≤ 3 busy + ≤ 5 retained, roughly).
  Default to retain. Closing wrapped+retained windows
  saves nothing the operator can feel; the next user
  follow-up benefits from the warm context. Don't close
  unless the worker is `idle-too-long` or
  `wrapped-but-stub`.
- **Moderate pressure** (4–6 busy, or 6–10 retained).
  Tilt toward closing wrapped+retained windows that have
  been idle past, say, 4–6 h *and* whose tracking issue
  is closed (no obvious re-engagement path). Loaded-
  context cost still pins workers with kernels / Slurm
  jobs / partial training runs.
- **High pressure** (≥ 7 busy, ≥ 10 retained, total
  active workers `busy + idle + retained > 10`, or the
  running-agents table is unscannable in one screen).
  Close wrapped+retained windows aggressively. Retain
  only those with explicit loaded-context cost OR a
  reasonable expectation of user re-engagement within
  the next hour (recent comment thread, in-flight PR
  review). The retain-by-default policy from
  `ng wrap-up` is a *default*, not a permanent lease —
  override it freely under pressure.

The total-count condition (`busy + idle + retained > 10`)
catches two distributions the per-axis floors miss: (a)
many `idle` workers that haven't been logged as
`retained` — the retain-mark suppresses the idle-pool row
but the window still exists, costing operator glance
budget; (b) a skewed mix where one axis sits near its
tier floor and another well below, so neither individual
axis tips into High but the sum is unmanageable. When the
total-count condition fires, treat each wake as a prompt
to **survey + propose** closures even without a user ask:
surface a close list naming the candidates and their
tracker status (PR merged, issue closed, no recent
comment thread) and let the user ack or override. The
goal is to keep the running-agents table at a size a
human can take in at a glance.

The fuzziness is intentional. Hard thresholds wired into
the watcher would close windows the user wanted kept on
the wrong day; the orchestrator sees the prelude every
cycle and can apply judgement (the user's email signature
mid-thread, an upcoming meeting on the calendar, the time
of day) the watcher can't. Activity pressure is one more
lever in the retention decision, not a clock-driven
mechanism.

When closing under pressure, log a richer close reason so
post-hoc audit can distinguish pressure-driven closes from
the standard triggers:

```bash
monitor/ng log-action monitor \
    --event window-close \
    --extra window=<name> \
    --note "pressure-close: busy=<N> retained=<N>; <short rationale>"
```

The tier breakpoints above (≤ 3 / 4–6 / ≥ 7 busy and ≤ 5 /
6–10 / ≥ 10 retained) are provisional, calibrated by eyeball
at the time of writing. Recheck them against the workspace's
actual distribution every couple of weeks:

```bash
monitor/calibrate-pressure-thresholds.sh
```

It reads every `workspace: …` prelude line archived under
`monitor/.state/diffs/`, prints the per-axis distribution
(p25 / p50 / p75 / p90 / p95), and flags `REVISE` when any
tier boundary diverges from the observed percentile by ≥ 2.
If REVISE fires, edit the bullets above to match the new
floors and update the hardcoded `SKILL_*` constants in the
script so the next recalibration compares against the
revised baseline. See <your-org>/nexus-code#79 for the
calibration cadence and the deferred post-hoc audit.

### Prefer `ng retire-window` — it is the COUPLED verb

`tmux kill-window` removes the pane; `ng log-action … --event
window-close` tells the state layer it is gone. **Nothing couples
them**, so any kill that skips the log — a crash, a manual
`kill-window`, a cleanup path, an agent killed by something other
than this flow — strands state that then has no way to learn the
window ended. Measured (`<your-org>/nexus-code#1101`): `procmatch`
was killed without a logged close, and the watcher's orphan-async
probe re-emitted `could NOT probe 'procmatch' — holding the row`
70 times over 2h24m, crowding the channel a genuinely stalled
worker surfaces on. `fig4e`, retired through this flow an hour
later, carries its `window-close` rows and generated nothing.

`monitor/ng retire-window <window> [--reason <text>]` is that
coupling and already exists: it runs the preflight gate, kills the
window, prunes the state surfaces **named in
`BK_RETIRE_SURFACES`**, logs `window-close`, and verifies those
surfaces are clear. Reach for it first. Do **not** write a
`monitor/window-close.sh` — `<your-org>/nexus-code#928` records an
orchestrator invoking exactly that name, getting `closed 17`
printed for a kill that never happened (the script did not exist
and the pipeline returned `tail`'s status), and a second entry
point for an operation that already has a canonical one is the
drift `#905` and `#1085` are both instances of.

**Read "prunes the manifested surfaces" literally — an earlier
version of this section said "prunes every state surface … and
verifies no surface still references the window", and that was
FALSE** (`<your-org>/nexus-code#1101`). `bk_prune_window_state` and
`bk_state_refs_window` iterate the **same hand-maintained array**,
so the verification was blind to exactly what the pruning missed:
the verb printed `no state surface references it (18 surfaces
checked)` while state naming the window sat on disk.

Measured on `dev` @ `d8534d3` against
`/shared/your-lab-m/user/<operator>/nexus/monitor/.state` (12,379 entries,
47 top-level directories), five real windows: an independent scan
found **eight families the manifest did not name** —
`async-run/{w}`, `paste-verdicts/{w}.`, `pending-tool/{w}.json`,
`pending-decisions-emit-state.tsv`, `prompts/{w}.md`,
`orphan-async-state.tsv`,
`obligations/<debtor>__{w}__<kind>.rec`, and
`skeptic/pending/.{s}.ledger` / `.cleared-rationale`.
**The count carries its ref because it is a property of a tree**;
two of those entries are now in the manifest, so re-derive rather
than quoting this number.

The last two were found only after the scan's own predicate was
widened from a prefix to a `.`/`_`-delimited token: the first
version reported the shapes it happened to key on and carried a
"lower bound" caveat drawn on that axis rather than on the state
dir. `skeptic/pending/.{s}.ledger` is the instructive one — it
sits directly beside `file:skeptic/pending/{s}`, which IS in the
manifest, so the family had a named sibling one character away.

The verb now runs a **manifest-independent scan** as a final step
and reports anything it finds under `NOT COVERED BY THIS VERB`,
without deleting it — pruning stays an explicit list because
deletion is irreversible, while verification must be independent
because a false negative costs the whole guarantee. Several of
those families have real audit value (`async-run/` holds retained
exit statuses, `paste-verdicts/` the delivery record, `prompts/`
the spawn brief), so whether each *should* be pruned is a
judgement the verb deliberately does not make.

`skeptic/pending/.{s}.ledger` is the clearest case: the verb
already refuses to prune it and says so — *"the obligation ledger
is NOT pruned — it is the durable account of what this window owed
and what was validated"* — so it is **deliberately retained**, and
before the scan's predicate was widened it was invisible, meaning
the verb announced a clean teardown over evidence it had chosen to
keep.

The count rides **stdout** as `unmanifested=<n>`, always present
and `0` on the clean branch, so a caller discriminates on a value
rather than on an absent clause. Pass `--strict` to turn an
unmanifested reference into a non-zero exit.

**So: the verb's green means "the surfaces someone enumerated are
clear", not "nothing references this window".** Quote it that way.

The watcher no longer holds an orphan-async row forever for a
window killed this way, but the terminating condition is
deliberately narrow — pane POSITIVELY absent **and** every declared
wait resolved `terminal`. A `died` or unresolvable wait still
holds the row, correctly. That is a backstop, not a licence to
skip the verb.

Before any `tmux kill-window` (after Hard gate 0 returns `safe=1`):

1. **Report exists and passes `report-check`.** A matching
   report is present and `monitor/ng report-check
   <path>` exits 0 — i.e. the frontmatter, the five sections
   (`Summary`, `What Was Done`, `Current State`,
   `What Remains`, `How to Resume`; `Infrastructure Issues`
   conditionally), and the body length (≥
   `monitor.report_min_chars`, default 500) all check out.
   When the watcher's idle-workers section already shows
   `wrapped-but-stub`, this step has effectively failed
   upstream — paste the finish-and-expand follow-up and
   re-check on the next wake. Don't close until either
   `report-check` passes or the long-idle-without-report
   hard timeout fires.
2. **Wrap-up event recorded.** The action log
   (`monitor/.state/action-log.jsonl`) carries an `event:
   "wrap-up"` entry whose `issue=` extra matches this
   window's tracking issue. The worker floor's final step
   is `monitor/ng wrap-up <issue> <report-path> ...`, which
   uploads the report, posts the link comment, rockets the
   trigger comment, and appends this log line. Verify with:

   ```bash
   grep '"event":"wrap-up"' monitor/.state/action-log.jsonl \
       | grep "\"issue\":\"$N\"" | tail -1
   ```

   - **Report present AND wrap-up event recorded** → proceed
     to step 3.
   - **Report present, wrap-up event missing** → paste the
     wrap-up-missing follow-up (below) and re-check on the
     next wake. Don't close: the issue thread still has no
     link comment, so the user can't follow the work to the
     report.
   - **Report missing AND wrap-up event missing** → fall
     through to the existing long-idle-without-report path
     ("Long-idle without report" trigger above).
3. **Live state acknowledged.** If the worker's last report
   mentions a Slurm job ID, a notebook kernel, or a
   partially-merged branch, confirm `How to Resume`
   captures enough context for a successor (or the user) to
   pick it up. If not, paste a request for the missing
   details before closing.
4. **No newer activity.** Re-read `pane-state.sh` and the
   session jsonl mtime immediately before kill — a worker
   that resumed during your survey is no longer a close
   candidate. Skip and re-evaluate next wake. **Hard gate 0
   (`retire-preflight.sh`) automates this check synchronously
   and is the authoritative version** — it reads the raw
   `UserPromptSubmit` stamp, so it catches a just-submitted
   operator prompt the poll snapshot has not yet attributed.
   This manual re-read remains as belt-and-suspenders.
5. **Not operator-engaged.** A live `operator-engaged`
   classification in the idle section vetoes the close. Trust
   that emitted class, not the bare presence of a row in
   `monitor/.state/operator-engaged.tsv`: since the
   <your-org>/<your-nexus>#205 follow-up the mark is **self-expiring**
   — `_openg_marked` holds it only while the pane has changed
   within `monitor.operator_engaged_change_ttl_seconds` (default
   600), so a row can persist on disk while its mark has already
   lapsed (pane static past the TTL → the window is back to its
   normal class and IS retire-eligible). The
   `engaged-close-reminder` row is a relay-to-operator advisory,
   NOT close authorization. The operator owns an engaged window;
   closing it mid-conversation destroys loaded context the user
   is actively using (issue #196 — exactly this mistake prompted
   the rule). Close only on the operator's explicit say-so, after
   the mark self-expires (the window re-surfaces under its normal
   class), or after a newer wrap-up/spawn has invalidated it.
   Skip and
   re-evaluate next wake.

### Follow-up message templates

Paste each via `monitor/paste-followup.sh <window> --file
<template>` (see `nexus.tmux-spawn` "Sending follow-up
messages") — the helper stamps the machine-input ledger so
the watcher doesn't misread the resulting busy turn as
operator engagement (issue #201), and handles the VI-mode
insert guard itself.

**Finish-and-report** (long-idle without report):

```
You appear idle. Please write your final report at
<reports-dir>/<project>_<YYYY-MM-DD>_<HHMMSS>_<slug>.md
(sections: What Was Done / Current State / What Remains /
How to Resume; Infrastructure Issues if applicable) and
end your turn. The orchestrator will close this window
after the report lands.
```

**Finish-and-expand** (stub report):

```
Your report at <path> is missing required sections. Please
expand it to include What Was Done / Current State /
What Remains / How to Resume and end your turn. The
orchestrator will close this window after the file is
substantive.
```

**Wrap-up missing** (report present, but no `wrap-up` action-log
entry):

```
Your report at <path> is on disk but no `wrap-up` event landed
in monitor/.state/action-log.jsonl — the issue thread doesn't
have your link comment yet. Please run:

    monitor/ng wrap-up <issue> <path> \
        --trigger-comment <id> --repo <owner>/<repo>

and end your turn. The orchestrator will close this window
after the log entry appears.
```

**Stuck** (case A / B / C unstick exhausted):

```
This window appears stuck and the unstick library has
exhausted its retries. Please write your final report
capturing what was attempted and why the work blocked,
then end the turn — the orchestrator will close the window.
```

**Background-child clarification** (`idle-children-clarify` /
`wrapped-with-children`, <your-org>/nexus-code#455 refine): the
worker is idle (or wrapped) but still has ≥1 live background-shell
child. Ask it to declare the job's health + expected runtime via
the health FILE — the watcher reads the file, not the pane text, so
a prose reply in the pane does nothing.

```
You are idle but still have a live background child process (a job
you launched with run_in_background / & disown). The watcher can't
tell whether you are legitimately waiting on a long job (e.g. a
Slurm job) or the child is stale/leftover. Tell it by running ONE
of these — do NOT just answer in the chat, the watcher reads the
FILE:

  # still waiting on a live job — declare the remaining runtime so
  # the watcher stays quiet until it should reasonably be done:
  monitor/worker-health.sh --health running --kind slurm \
      --job-id <id> --runtime <seconds> --note "<what it is>"

  # the job finished; the child is leftover and this window is done:
  monitor/worker-health.sh --health done --note "<context>"

  # your wait is wedged and you need help:
  monitor/worker-health.sh --health stuck --note "<what is stuck>"

Then continue waiting (running) or end your turn (done/stuck).
```

Paste it the same way as the others (`monitor/paste-followup.sh
<window> --file <template>`). For a `wrapped-with-children` window
the same template applies — a `done` answer confirms the children
are leftover and the window is safe to close.

## Mechanism

For each window cleared by triggers + retention + pre-close.
**Capture the workdir and the session jsonl uuid BEFORE the
`tmux kill-window`** — both vanish at kill time and the
`window-close` log entry is the only way to reconstruct them
later (see "Optional resumption" below; usually a fresh worker
referencing the prior report is preferred, but the recording
makes resume-from-the-same-session viable as a last resort).

```bash
WIN='<window>'

# 0. MANDATORY synchronous pre-kill gate (Hard gate 0 above). Reads
#    LIVE state — a fresh operator submit between the retire decision
#    and this kill aborts here even if no watcher poll has attributed
#    it yet (the 2026-06-15 incident). NEVER skip this; NEVER kill on
#    a non-zero exit.
if ! pf=$(monitor/retire-preflight.sh "$WIN"); then
    echo "retire-preflight veto — NOT killing $WIN: $pf" >&2
    # Leave the window for the operator; re-evaluate next wake.
    return 1 2>/dev/null || exit 1
fi

# 0b. Re-resolve the window NAME → its current @id and target every
#     tmux op below by id (#323). A dotted name (`cc-update-2.1.183`)
#     handed to `display -t name` / `kill-window -t name` dot-parses as
#     window.pane → `can't find pane …` → the kill silently no-ops and
#     the window leaks. The @id is per-server-lifetime, so we re-resolve
#     here (NAME is the durable key) rather than caching it across turns.
# `bash …`, not a bare exec. `_tmux-window.sh` ships mode 100644 by design —
# `ng` SOURCES it (<your-org>/nexus-code#650), and test-ng-tmux-helper-runnable.sh
# Test 4 asserts retire-window still completes with the helper `chmod a-x`ed.
# So the mode is deliberately irrelevant to the code path, and this doc must
# not be the one place that depends on it: `monitor/_tmux-window.sh id …`
# exits rc 126 here, today.
#
# THREE states, not two. `|| { … "already gone?" }` alone launders "I could not
# look" into "it is not there" — and this is the MANUAL fallback, i.e. what you
# run precisely when the automatic path is unavailable. As written it reported
# "already gone?" for a window that was live the whole time.
#
# The resolver now states the contract itself (<your-org>/nexus-code#699), so
# these arms are no longer a local convention this doc has to keep in step:
#   0  present            2  cannot ask (empty name)
#   1  looked, ABSENT     3  could NOT look (no tmux / list-windows failed)
# plus the shell's own 126 / 127 for "could not run" (#650). Hence the rule
# below: rc 0 is the only yes, rc 1 is the only no, everything else refuses.
WID=$(bash monitor/_tmux-window.sh id "$WIN"); _wid_rc=$?
if (( _wid_rc > 1 )); then
    # 2 = cannot ask, 3 = could not look, 126 = not executable, 127 = not
    # found, anything else = could not run. ABORT. Do not prune, do not kill:
    # a window you did not OBSERVE is NOT an absent window, and everything
    # downstream here is irreversible. The resolver printed why on stderr.
    echo "could not determine whether $WIN exists (rc $_wid_rc) — refusing. Re-run 'bash monitor/_tmux-window.sh id $WIN' and read its diagnostic; rc 126 means the file has lost its +x bit." >&2
    return 1 2>/dev/null || exit 1
fi
if (( _wid_rc != 0 )) || [[ -z "$WID" ]]; then
    echo "$WIN is genuinely absent from tmux — already gone; tmux list-windows to confirm" >&2
    return 1 2>/dev/null || exit 1
fi

# 1. Capture the workdir from the live pane BEFORE kill.
WORKDIR=$(tmux display -p -t "$WID" '#{pane_current_path}' 2>/dev/null || true)

# 2. Resolve the worker's session-id from RECORDED state
#    (<your-org>/nexus-code#647). Do NOT derive a project slug from the
#    workdir. The old form here sed-replaced only '/' with '-', and
#    Claude Code maps '_' to '-' as well, so on a host whose
#    paths contain `your-lab-m` that named a directory which does not
#    exist — for EVERY window, always. `ls` failed, `2>/dev/null` hid
#    it, SESSION_ID came out empty, and window-close logged
#    `session-id=unknown` — silently disabling `ng respawn`, the very
#    surface this capture exists to feed.
#
#    Adding '_' to the sed would work today and break on the next
#    character Claude Code maps. The session-id is recorded at spawn;
#    read it. `ng session-id` FAILS LOUD (exit 3) rather than emitting
#    a plausible `unknown`, and `--verify` additionally confirms a
#    transcript exists — located by glob on the id, so it is correct
#    for a worker in work/<clone> whose project dir differs from the
#    primary's.
if ! SESSION_ID=$(monitor/ng session-id "$WIN" --verify); then
    echo "no session-id for $WIN — respawn will NOT be possible; decide deliberately before killing" >&2
    SESSION_ID=""
fi

# 3. (Optional) post a brief closing message into the worker's
#    transcript. Forensically useful; the session log retains
#    it as the last user turn. Skip when the worker is stuck
#    or absent — the paste won't be processed and adds noise.
cat > /tmp/closing-$WIN.txt <<'EOF'
Closing this window — thanks for the work. If more context
is needed, the user will reach back on issue `#<n>`.
EOF
monitor/paste-followup.sh "$WIN" --file /tmp/closing-$WIN.txt \
    --note "closing notice"
rm -f /tmp/closing-$WIN.txt

# 4. Kill the window (by the @id resolved in step 0b — never `-t "$WIN"`,
#    which dot-parses a dotted name and silently leaves the window alive).
tmux kill-window -t "$WID"

# 5. Log the close. workdir + session-id feed `ng respawn
#    <window>` (the canonical resume surface) if the
#    fresh-spawn-with-report-reference path doesn't fit.
monitor/ng log-action monitor \
    --event window-close \
    --extra "window=$WIN" \
    --extra "report=<basename-or-none>" \
    --extra "workdir=${WORKDIR:-unknown}" \
    --extra "session-id=${SESSION_ID:-unknown}" \
    --note "<reason: wrapped-idle | long-idle-no-report | stuck-exhausted | tmux-absent>"

# 6. Prune EVERY state surface that names this window, then VERIFY.
#    `ng retire-window` (<your-org>/nexus-code#602) does the whole
#    teardown — preflight, kill, prune, verify — so prefer it to the
#    hand-run sequence above whenever the extra forensics of steps 1-3
#    are not needed. Its final step re-reads the surfaces and FAILS if
#    any still names the window: exit 0 asserts the property, not that
#    the `rm`s returned 0.
#
#    Do NOT maintain a hand-copied list of state directories here. That
#    is what this used to be, `idle-state.tsv` was never on it, and
#    every retirement of a wrapped worker therefore left a row that kept
#    the dead window in `--- idle workers ---` FOREVER. The list now
#    lives once, as data, in BK_RETIRE_SURFACES (monitor/_bookkeeping.sh),
#    read by both the teardown and the test that checks it.
monitor/ng retire-window "$WIN" --keep-window --reason wrapped-idle
# ...or, for the whole thing in one verb (gate + kill + prune + verify):
#   monitor/ng retire-window "$WIN" --reason wrapped-idle
#   monitor/ng retire-window "$WIN" --dry-run     # show what would go

# 7. (Optional) prune the worker's worktree if it had one
#    AND the branch is merged or abandoned. Conservative —
#    leave the worktree in place when the branch is unmerged.
git -C work/<project> worktree list
git -C work/<project> worktree remove ../<project>-<task>   # only if safe
```

### Optional resumption (last-resort, not the default)

The captured `workdir` + `session-id` make `claude --resume`
viable on a closed worker, but **the preferred path remains
spawn-a-fresh-worker-with-the-prior-report-as-context**. A
fresh worker reading the report gets a clean conversation
window and re-derives any in-progress decisions; resuming
re-attaches to a session whose conversation may carry stale
state (loaded data references, partial tool outputs, an old
TODO list). Use resume only when:

- The prior session held loaded context the report can't
  cheaply re-derive (large dataset in a kernel, partial
  training run, ipython namespace), AND
- The work that needs to continue is a direct extension of
  the prior turn, not a new direction.

When resume IS the right call, use the canonical respawn
surface — never a hand-rolled `tmux new-window … claude
--resume`:

```bash
monitor/ng respawn <window>
# equivalently: monitor/spawn-worker.sh --resume <window>
```

It resolves the session-id and workdir automatically (report
frontmatter → the `window-close` log entry recorded at kill
time → freshest project-dir jsonl) and recreates the window
with full spawn parity: the `NEXUS_ROOT` /
`NEXUS_WORKER_WINDOW` env exports every worker-settings hook
depends on, `--settings`, window options, cwd pin, and fresh
lifecycle anchors. A manual resume that loses the env exports
breaks heartbeat / async-launch / pending-tool / notification
hooks with `worker-heartbeat.sh: not found` on every tool use.
Workers that were BUSY at death get a continuation prompt
automatically (`claude --resume` alone does not restart an
interrupted turn). See `skills/nexus.tmux-spawn/SKILL.md`
"Resuming a closed worker" for variants (`--replace`,
`--nudge`/`--no-nudge`, `--dry-run`, explicit session-id /
workdir overrides).

If every source was logged as `unknown` (live pane was absent
at close time) and no report or transcript survives, resume is
not available and the fresh-spawn path is the only option —
`ng respawn` fails loud naming what it tried.

The dashboard's running-agents table updates on the next
`monitor/ng dashboard put`, folded into the next wake
naturally — no separate dashboard step needed (and none at all when
`status_surface.kind` is `external` in `config/nexus.yml`:
`skills/nexus.dashboard/SKILL.md` "Two modes").

### Why the periodic re-emit happens

`render_pending_decisions` in `monitor/watcher/_idle_probe.sh` emits
every active decision that has no `.handled.json` sibling, gated only
by the re-emit cooldown and a valid `operator-engaged` mark. Once the
`operator-engaged` mark self-expires (pane static past
`monitor.operator_engaged_change_ttl_seconds`, default 600 s), the
`idle_prompt` decision resurfaces again — and keeps doing so every
cooldown period for as long as the window lives. Without a tombstone, a
single ignored decision re-fires indefinitely.

Two later fixes narrowed this, and neither removes the obligation.
Dead-window rows are dropped from the emit, and since `#790` their files
are **reaped** once the window has been absent from tmux for
`MONITOR_PENDING_REAP_MIN_AGE_SECONDS` (default 900 s) — so "even after
the window closes", which this section used to claim, is no longer true.
And also since `#790` the row is withheld while the pane reads `busy` /
`working-background` / `working-self-paced` / `user-typing`, or carries
`queued=1`. Both are about *when the row is worth your attention*; only a
tombstone is an **ack**.

## Out of scope

- **Watcher / orchestrator window cleanup.** Governed by
  the mutual-liveness contract in `monitor/README.md`. Never
  close them under this policy. A `monitor/watcher/*` change
  landing on `main` normally needs no manual restart at all —
  the version-aware watcher self-restarts after the pull
  (`monitor/watcher/_version_restart.sh`, issue #186). If you
  do restart manually, **don't rely on `tmux kill-window -t
  watcher` to terminate the process** — `main.sh` detaches from
  the pane and survives as a PPID=1 orphan (issue #106). Use
  `monitor/watcher/launcher.sh --replace` (`--target` defaults to
  config `monitor.target_window` — never hard-code it),
  which SIGTERMs the recorded pid (escalates to SIGKILL after
  5s) and respawns; or `kill $(cat monitor/.state/watcher.pid)`
  manually before invoking the launcher.
- **Auto-close in the watcher.** See "Cadence" above — the
  watcher detects idle + wrap-up state and emits, but never
  pastes follow-ups or kills windows. Detection is shell-only
  and lean; close-decision lives in the orchestrator.
- **A `monitor/ng prune-windows` verb.** The four mechanism
  steps are trivial single-line invocations. Bundling them
  into a verb hides the per-window judgement the policy
  depends on.
- **Worker-driven cleanup.** Workers do not close
  themselves and do not close siblings — every close
  decision is the orchestrator's.
