# Plan: the known weak points

Status: **partly implemented** (operator, PR 2098 comment 7020537205: "make
the new PR fixing the weak points"). Done in the weak-points PR: item 1 (parallel,
cached guard selection; the wrap-up pre-flight is opt-in), item 2 (the 33
doc-pinning suites deleted), item 3 step 1 (the skeptic decision is asked before
the slow steps), item 4c (one config load) and item 6 (the comment rule, in
`skills/nexus.self-fix/SKILL.md`). Open, waiting for the operator: item 3 step 2,
items 4a and 4b, item 5 (see "Decisions asked of the operator").

The weak points are the six listed in the [project map](../PROJECT-MAP.md#known-weak-points).
Rule applied throughout (operator, 2026-11-19): prefer a change of behaviour
or one sentence of instruction, or "the orchestrator handles it", over new
infrastructure; infrastructure serves the common path.

Line references were read at branch head `66045164`. Most were collected by
two read-only sub-agents; the ones this plan leans on were re-checked by grep.
"(S)" marks a figure taken from a sub-agent and not re-derived.

## Ranked

Ranked by gain per unit of risk. Size: S = under a day of agent work, one
small PR; M = a few PRs; L = a series.

| # | Weak point | Address? | How | Gain | Risk | Size |
|---|---|---|---|---|---|---|
| 1 | Guard selection is too slow (`ng guards-for-diff`), and it makes every wrap-up slow | Yes | Run the per-suite probes in parallel and cache each answer; stop running the selector inside `ng wrap-up` by default | Performance: wrap-up from over 5 minutes to seconds; a pre-push check that can run in a session | Low | S |
| 2 | Suites that pin documentation wording | Yes | Delete the 34 `test-claude-md-*` suites and the wording assertions; keep the few mechanical contracts | Maintainability: a sentence can be improved without a CI round; shorter CI | Low | S |
| 3 | The worker's exit is heavy and unpredictable | Yes | Ask for the skeptic decision before the slow steps; turn three refusal families into warnings | Reliability of the hand-off; less time lost at the end of every task | Medium (behaviour change) | M |
| 4 | Watcher: one loop, four hold modules, no shared paste gate | Yes, without splitting processes | One "may I paste into this pane" function; a time bound on the in-process tasks; one config load | Robustness: fewer races, no stall of the whole loop behind one task | Medium | M |
| 5 | Pane state scraped from the TUI | Partly | Hook-written state first for busy, idle, over-limit and turn failure; keep scraping only for dialogs and the input box | Robustness to Claude Code updates; removes most of the reason for `cc-auto-update` | Medium | M to L |
| 6 | Incident narrative in comments | Not as a project | An instruction: when you touch a function, move its history to the commit message and leave `# why: #N` | Maintainability, gradually | None | none (instruction) |

Recommended order: 1 and 2 together, then 3, then 4, then 5. Item 6 is one
sentence in `CLAUDE.md` and can go with any of them.

## 1. Guard selection

**What happens today.** `monitor/guards-for-diff.sh` lists the test suites
(593), keeps those that declare which files they read (174 (S)), and then
runs each of them, one after another, as `timeout 180 bash <suite>
--population` (`guards-for-diff.sh:543-548`). Every probe is a fresh shell
that walks the repository. The cost does not depend on the size of the diff:
a three-file diff pays for all 174 probes. There is no cache. Measured this
session: selection for three files did not finish in 280 s, twice.

`ng wrap-up` runs the same selector as an advisory pre-flight with a 600 s
bound (`monitor/ng:10922-10993`, the call at `:10935`). Its own comments record
80 s, 535 s and a 600 s timeout. Measured this session: each wrap-up run took
over 300 s, and the first run spent that time before saying that a skeptic
decision was missing.

**Plan.**

1. Instruction and default, no new code: make the wrap-up pre-flight opt-in
   (`--guards`), since it is advisory and CI runs the suites anyway. One
   default flips in `_wu_guards_applicable` (`monitor/ng:10901`).
2. Run the probes in parallel (bounded, for example 8 at a time).
3. Cache each suite's answer in the clone, keyed by the suite's blob id and
   the tree id of `HEAD`. A probe reruns only when the suite or the tree
   changed. Uncommitted files are checked against the cached populations
   directly.

**Not proposed:** a daemon or a prebuilt index maintained by the watcher.
The cache is a plain directory that can be deleted at any time.

**Risk.** A wrong cache key would hide a guard. The key above is exact for
committed state; the fallback on any doubt is to rerun the probe.

## 2. Suites that pin documentation

85 suites read instruction or doc files (S); 34 `test-claude-md-*` suites
(9,606 lines) each prove that one paragraph of `docs/reference/agent-traps.md`
behaves as its prose says. This session gave a direct example: a wording
change in three hook reminders turned two CI bands red through three
assertions on capital letters.

**Plan.** Delete the 34 suites and their marker manifest. In the remaining
51, keep assertions on a mechanical contract (the floor is injected into the
spawn prompt; a section the floor names exists; the skills catalog lists
every skill; a hook fires on its trigger) and delete assertions on wording.
From then on a wrong sentence is fixed when found.

**Risk.** Low. The page is advice to agents, not product behaviour. This is
question 1 of the six open questions in the PR description.

## 3. The worker's exit

`cmd_wrap_up` (`monitor/ng:11103-12386`) has eleven families of refusal (S):
argument errors, report schema, unsettled async waits, a disposition that
conflicts with the skeptic gate, a missing issue, an undeclared fan-out
count, strict guards, the skeptic step, partial failure after posting, and
two "nothing published" exits.

**Plan.**

1. Order: every cheap check, the skeptic decision included, runs before any
   slow step. A worker learns in seconds what is missing. (Today the skeptic
   prompt came after the five-minute selector.)
2. Keep as hard refusals: report schema, wrong target repository or issue,
   the skeptic gate. Turn into warnings printed in the output and quoted in
   the posted comment: fan-out count, unsettled async waits, disposition
   conflicts. The orchestrator reads the report anyway and can ask.
3. Later, and only if 1 and 2 are not enough: move the skeptic code out of
   `ng` into its own script with one store for "a review is owed".

**Risk.** Medium for step 2, because it changes what blocks a worker. This is
question 6 of the open questions. Step 1 changes no outcome, only the order.

## 4. The watcher

### Should the watcher be split into separate processes?

**Decided 2026-11-19: no split, with amendments to 4b.** See the
[decision record](watcher-architecture-decision.md), which supersedes the
recommendation below where they differ.

**No. I recommend against a split**, and for three smaller changes inside the
one supervised watcher.

**What the code is today.** The watcher is already a hybrid, not a single
serial loop:

- 30 scheduled tasks (`monitor/watcher/main.sh:6130-6260`). 11 run inside the
  main shell; 19 run as forked children whose only way back is files in a
  staging directory (`_scheduler.sh`, `_scheduler_fire_async`) (S).
- The forked tasks have a hang watchdog: a budget of four intervals with a
  300 s floor, then the child is killed and the run recorded as failed (S).
  The in-process tasks have none.
- Pastes from different tasks are already serialised by a file lock per
  target pane, with a 20 s wait (`main.sh:2641-2670`) (S).
- The heartbeat is already a separate process: a small `setsid` ticker
  (`main.sh:991-1013`), added after the watcher was wrongly judged DOWN under
  load (<your-org>/nexus-code#491).

So the isolation a split would buy for the slow work (GitHub polls, pane
scans, composing the emit) exists. What remains in the main shell is the
part that is hard to separate: the target-window check, orchestrator
liveness, the hold steps and the wake steps share variables in memory
(`_V2_LAST_TARGET_RC`, `missing_target_polls`, the read-only-filesystem
state, the task registry itself) (S).

**What a split would cost.**

- Liveness per process. Today one verdict (UP, BUSY, WEDGED, DOWN) comes from
  three files: `watcher-heartbeat`, `watcher-progress`, `watcher-cycle`
  (`monitor/watcher/_lib.sh:962`, `:1061`, `:1161`). N processes need N sets
  and N thresholds.
- Supervision. Nothing but the orchestrator restarts a dead watcher: it arms
  a probe (`monitor/arm-watcher-supervisor.sh`, `watcher-supervise-tick.sh`,
  `revive-watcher.sh`), and the watcher in turn revives the orchestrator.
  More processes mean more for the orchestrator to supervise, or a new
  supervisor daemon, which is new infrastructure.
- Two known failure modes multiply: a duplicate watcher after a partial kill,
  and a stale lock (`skills/nexus.watcher/SKILL.md:117-139`).
- Deployment. Each process sources the helper files once at start; after a
  pull all of them must restart together or they call each other with
  mismatched code (`monitor/watcher/_clone_drift.sh:19-24`).
- The earlier design review considered "background workers per cost class"
  and rejected it for signal handling and locking complexity
  (`docs/watcher-scheduling-refactor.md`, Option D).

The gain would be small, because the failure a split protects against (one
slow task stalls the rest) is already handled for 19 of 30 tasks and can be
handled for the other 11 with a time bound.

### The smaller alternative

Three changes, each its own PR, each leaving the watcher working.

**4a. One paste gate.** No function answers "may the watcher paste into this
pane now". `paste_with_retry` (`main.sh:2946`) checks only that the pane
exists and its input box is free. Whether a hold is active is asked by hand
in at least six places in `main.sh` (for example `:5411`:
`_over_limit_orchestrator_paused || _auth_hold_active || _api_hold_active`),
and each hold module has its own delivery check (`_api_hold.sh:626-650`,
`_orphan_async.sh:871-890`, `_over_limit.sh:1245-1422`) (S). Whether a wake
can be pasted into a pane that another hold covers is not established.

Plan: one function, `watcher_may_paste <pane> <kind>`, that reads the four
hold states and the pane verdict and answers yes, or no with the reason.
Every paste site calls it. The hold modules keep their state files and
timers. Characterisation tests first: record what each of the six places
decides today for each combination of holds, then replace them one by one.

**4b. A time bound on the in-process tasks.** Wrap each of the 11 in-process
tasks in the bound the forked tasks already have, and log a task that
exceeds it. The loop can then not hang behind one of them without the
verdict showing WEDGED and naming the task.

**4c. One config load.** Start-up forks `config/load.sh` once per setting;
the code's own comment says the block can exceed 15 s on a loaded filesystem
(`main.sh:354-372`). Load the file once and read the settings from the
result.

### If a split is wanted later

The only cut the code supports cleanly is in two, along the line that already
exists between forked and in-process tasks:

| | `watcher` (core) | `watcher-poll` |
|---|---|---|
| Owns | Everything that touches a pane: emit paste, holds and wakes, unstick, orchestrator liveness, target window | Everything that only reads the outside: webhook deliveries, GitHub snapshot, mention search, functional check, clone drift, version checks, service health |
| Writes | Panes; hold state; `machine-input.tsv` | Only its staging files and the comment queue |
| Heartbeat | `watcher-heartbeat`, `watcher-progress`, `watcher-cycle`, as today | Its own `watcher-poll-heartbeat` and a progress stamp per completed poll |
| Verdict | As today (`_watcher_liveness_verdict`) | UP: heartbeat fresh. BUSY: heartbeat stale, process alive, progress within the cutoff. WEDGED: alive, no completed poll within four intervals. DOWN: no process |
| Restarted by | The orchestrator's supervisor probe, as today | The core watcher, as one more scheduled task; never the orchestrator |
| Cockpit | The built-in core row (`monitor/svc.sh:970-986`) | A second built-in row, not a registry row, so it cannot be held or stopped apart from the watcher by mistake |
| Lock | `nexus-instance.lock`, as today | Its own pid file; it takes no pane lock because it never pastes |

Shared state would be files only, each with exactly one writer: the poller
writes staging files by rename, the core reads them. That is how the forked
tasks hand over results today, so no new locking is needed. Restart order on
a pull: stop the poller, restart the core, the core starts the poller.
Migration: (1) land 4a to 4c; (2) run the poll tasks under a second scheduler
loop inside the same process group, still started by the watcher; (3) only
then give it its own session and heartbeat. Each step can be reverted by
registering the tasks in the main loop again.

I would take this step only on evidence that the core loop is still delayed
by poll work after 4b, which the scheduler log would show.

## 5. Pane state

`monitor/pane-state.sh` (6,679 lines) reads two hook-written files (the
heartbeat and the over-limit stamp) and scrapes the rest from the last 25
lines of the pane: the blocked dialog, the login dialog, the over-limit
banner, queued input, busy, typed or suggested input (S). The hook files for
turn failure and pending tools exist and are not read by it (S). About 1,300
lines match TUI text (S), and a Claude Code update can break them, which is
why the version is pinned and `cc-auto-update` exists.

**Plan.**

1. Busy, idle, over-limit and turn failure come from hook files when one is
   present and fresh; scraping is the fallback, logged when used.
2. Scraping stays for what no hook reports: a dialog on screen, and whether
   the operator has typed into the input box. Those two gate every paste and
   must stay.
3. Reduce the reported states to those that drive an automatic action. A
   rare or odd state is reported as `unknown` and the orchestrator looks.
   That is the "ask the orchestrator" rule applied to the watcher.
4. Then decide whether `cc-auto-update` is still wanted (open question 2).

**Risk.** Medium. Step 1 runs old and new side by side and logs
disagreements for a week before the old path is removed.

**Status.** The side-by-side log and the named screen-only list are in
[`docs/reference/pane-state-sources.md`](../reference/pane-state-sources.md).

## 6. Narrative in comments

About half of each large script is incident history. A bulk move would touch
every file, and some suites grep comments; the gain per line is real but
small. Not a project.

**Plan.** One sentence (now in `skills/nexus.self-fix/SKILL.md`, where nexus-code
contributors read it, rather than the workspace-wide `CLAUDE.md`): a code comment says what the code
must do and why in one line (`# why: #N`); the incident goes in the commit
message. Applied when a function is touched. Suites that grep comment text
fall under item 2.

## What this plan leaves out

Moving optional subsystems to `extras/`, the CI shell matrix, the Codex
harness, `ng dashboard` and splitting `run-tests.sh` are in the review's
ranked table (the PR description, items 8, 15, 16 and questions 3 and 4).
They are not weak points in the sense of the project map and wait for the
operator's answers there.

## Decisions asked of the operator

1. Items 1 and 2 as the next PR: yes or no.
2. Item 3: may fan-out counts, async waits and disposition conflicts become
   warnings.
3. Item 4: accept "no split; 4a, 4b, 4c", or ask for the two-process cut.
4. Item 5: start with the side-by-side step, or leave pane state alone until
   the next Claude Code update breaks it.
