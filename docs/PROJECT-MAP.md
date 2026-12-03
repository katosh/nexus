# Project map

One page that says what nexus-code is for, why its main mechanisms exist,
what was learned building them, how the parts fit, and where each topic is
documented in detail. It links; it does not restate. Read it before you
change the project, and update it in the same PR when a row stops being true.

Written from the simplification review of 2026-11-19 (<your-org>/<your-nexus>#559,
PR <your-org>/nexus-code#2098). File and line references were checked at that
PR's head; treat them as of that date.

## Purpose

A utility to run several Claude Code agents in parallel in one tmux session
and manage them as a team: spawn a worker per task, watch its state, route
follow-ups, and retire it when done. The operator reads and replies on GitHub.

The three stated goals (`README.md`, [home page](index.md)):

1. **Minimal distraction for workers.** A worker sees its task and a short
   floor of rules, nothing about the orchestration.
2. **Long, multi-step tasks** that run for hours or days without
   micromanagement.
3. **GitHub as the communications hub.** No bespoke UI.

## Principles

Purpose, qualities and how to change the project: [Principles](PRINCIPLES.md).
Where the operational rules are stated:

| Rule | Where it is stated |
|---|---|
| Do the task that was asked, not the adjacent one | `CLAUDE.md` "Stay on task" |
| Every GitHub write is the bot's, minted explicitly, then verified | `CLAUDE.md` "GitHub writes" |
| The orchestrator coordinates; it does not do worker-shaped work | `monitor/docs/orchestrator-guide.md` |
| One clone or worktree per worker; never switch branches on the primary clone while the watcher runs | [Architecture](reference/architecture.md#clone-isolation-and-watcher-touching-work) |
| A check must test the property, not a proxy for it | [Design guidelines](contributing/design-guidelines.md) |
| Cheapest durable fix first | `skills/nexus.self-fix/SKILL.md` |

## Architecture

Diagram, components and data flows in full: [Architecture](reference/architecture.md).

### Components

| Component | Entry point | Started or called by | Job |
|---|---|---|---|
| Watcher | `monitor/watcher/main.sh` via `launcher.sh` | `svc.sh`, `bootstrap-recover.sh` | One scheduler loop (`_scheduler.sh`): poll GitHub, compose emits, paste them to the orchestrator, classify idle windows, hold and wake on limits, keep the orchestrator alive |
| Orchestrator | the `orchestrator` tmux window, prompt `monitor/agent-prompt.md` | the watcher (respawn), the operator | Reads emits, decides, spawns and retires workers, answers on GitHub |
| Worker | one tmux window per task | `monitor/spawn-worker.sh` | Does one task in its own clone or worktree; ends with a report and `ng wrap-up` |
| Worker floor | `skills/nexus.worker-defaults/SKILL.md` "Worker floor" | injected by `spawn-worker.sh` into every prompt | The rules every worker follows; the rest is on demand |
| Hooks | `monitor/hooks/*` (wired in `monitor/worker-settings.json`, `orchestrator-settings.json`) | Claude Code, at tool calls and turn ends | Structured state (heartbeat, over-limit, turn failure) and just-in-time reminders (`bash-footgun-guard.sh`, `gh-write-guard.sh`) |
| Pane state | `monitor/pane-state.sh` | watcher, `retire-preflight.sh`, `ng`, long-job tools | The one reader of what a pane is doing (`state=`, `input=`) |
| Pane-state sources | `monitor/_hook_view.sh`, `monitor/pane-state-shadow-report.sh`, [pane-state-sources](reference/pane-state-sources.md) | `pane-state.sh`, operators | The state from hook records alone, logged next to the screen read; which questions stay screen reads |
| Delivery | `monitor/_paste-deliver.sh` (primitive), `monitor/paste-followup.sh`, `monitor/send.sh` (`ng send`) | watcher, orchestrator, agents | The single confirmed-paste path into a pane, stamped so machine input is never read as the operator's |
| `ng` | `monitor/ng` | everyone | The CLI: GitHub writes as the bot, reports, wrap-up, skeptic, jobs, long-job watches |
| Reports and wrap-up | `ng report-init`, `ng report-check`, `ng wrap-up` | workers | One report per task, uploaded and linked on the thread |
| Skeptic | `monitor/skeptic-channel.sh`, `ng` skeptic verbs | `spawn-worker.sh`, `ng wrap-up` | Independent review of a worker's result before it counts as done |
| Retire | `monitor/retire-preflight.sh` | the orchestrator, before any window kill | Live re-check that nothing is owed and the operator is not in the window |
| Bot identity | `monitor/mint-token.sh`, `monitor/assert-bot-author.sh` | workers, orchestrator, `ng` | A GitHub App token and the check that a write carries it |
| Services | `monitor/svc.sh`, `monitor/services.registry` | the operator, the watcher's health task | Permanent services with health checks |
| Recovery | `monitor/bootstrap-recover.sh` | session start, `svc.sh`, the watcher | Rebuild the session (watcher, orchestrator, workers) after a restart |
| Optional | remote channel, public mirror, `ng lit`, job tooling (`ng job-new`, `ng job-precheck`), Jupyter, `cc-auto-update`, Codex harness | on request | Not needed for spawn, watch, report |

### Data flow

1. The operator comments on a GitHub issue or PR.
2. The watcher sees it (webhook deliveries, a GraphQL snapshot as backstop,
   a cross-repo mention search), filters for eligibility and de-duplicates.
3. The watcher pastes one emit into the orchestrator pane (`_paste-deliver.sh`).
4. The orchestrator acknowledges (`ng process`, eyes reaction) and decides.
5. It spawns a worker: `spawn-worker.sh` writes the prompt with the floor and
   opens a window. Hooks start writing the window's heartbeat.
6. Follow-ups reach the worker through `paste-followup.sh`, which stamps
   `machine-input.tsv` first.
7. The worker reports and runs `ng wrap-up`: report uploaded, bot comment
   posted, the window marked wrapped and retained.
8. The idle probe classifies the window each cycle. When it is wrapped and
   idle and nothing is owed, the orchestrator runs `retire-preflight.sh` and
   closes it.

### State on disk (`.state/`)

| File or directory | Writer | Meaning |
|---|---|---|
| `heartbeat/<window>.json`, `user-prompt/<window>` | hooks | Busy or idle, last prompt submit |
| `pane-state-shadow/<day>.tsv` | `pane-state.sh` | Hook view next to screen view, per verdict (14 days kept) |
| `machine-input.tsv` | `paste-followup.sh`, `send.sh`, the watcher's unstick | "This input was a machine's, not the operator's" |
| `operator-engaged.tsv` | idle probe | The operator is driving this window |
| `idle-state.tsv`, `engagement-log.tsv` | idle probe | Last classification and last activity per window |
| `over-limit-state.tsv`, `over-limit/` | watcher, hook | Who is rate-limited and when to wake them |
| `windows/<window>.json`, `spawn-prompts/` | `spawn-worker.sh` | What each window was spawned for |
| `skeptic/`, `obligations/` | `ng`, `skeptic-channel.sh` | Reviews owed |
| `action-log.jsonl` | `ng` | What agents did (wrap-up, retain, merge) |
| `diffs/`, `last-snapshot.txt`, `processed-comments.txt` | watcher | What was emitted and what was already handled |

The full table is in [Agent state machine](https://github.com/<your-org>/nexus-code/blob/dev/monitor/docs/agent-state-machine.md)
and [Files](reference/files.md). The `.state/` table in Files is incomplete
(it lacks, among others, `machine-input.tsv` and `operator-engaged.tsv`).

## Intentions behind the main mechanisms

**Operator engagement, idle and retire.** Two aims pull against each other
and both are kept. A window the operator types into is theirs: it is marked
`operator-engaged`, idle nags and cleanup stop, and the mark survives a
wrap-up so follow-up questions land in a live window. Against that, windows
must not pile up: a mark expires by itself when the pane stops changing
(600 s), a wrapped worker ends it with `ng engaged-done`, and while the
operator stays away (no submit for 30 minutes) the orchestrator gets a
"consider closing" reminder once per day. Wrapped windows that nobody engages are
retired by policy after their retention period. Thresholds and the lifecycle
graph: `monitor/docs/agent-state-machine.md`; policy:
`skills/nexus.window-cleanup/SKILL.md`; code: `monitor/watcher/_idle_probe.sh`
(`_openg_*`).

**Hooks over prose.** A rule a worker needs once in fifty tasks should
arrive at the tool call that needs it, not sit in every prompt. Reminders
state the action and the exit codes of the tool they recommend; the story
lives in [Agent traps](reference/agent-traps.md).

**One paste path.** Every paste into a pane goes through one primitive that
confirms delivery, so "delivered" has one meaning.

**Mutual liveness.** The watcher revives a dead orchestrator; a supervisor
revives a dead watcher. Details: [Orchestrator liveness](reference/orchestrator-liveness.md).

**Report as the hand-off.** A task ends with one report in a fixed shape so
a successor, the orchestrator and the operator read the same thing.

**Skeptic.** A second agent checks a result the first has reason to believe.
Scale it with risk.

## Lessons that shaped them

Issue numbers are on <your-org>/nexus-code unless marked.

| Mechanism | Lesson | Reference |
|---|---|---|
| Stamped pastes | An orchestrator paste looked like operator typing and muted the stall nag for a day | #196, #201 as cited in `monitor/watcher/_idle_probe.sh` header; `monitor/paste-followup.sh` |
| Retire preflight | A window was killed 9 s after an operator prompt on a 60 s old snapshot; a review still owed was lost on retire | #845; `monitor/retire-preflight.sh` header |
| One paste primitive | Four paste sites held three ideas of "delivered" | #1591; `monitor/_paste-deliver.sh` |
| Over-limit hold | A stored "limited until" row is a prediction; a stale one cut the operator's channel | #592; `monitor/watcher/_over_limit.sh` |
| Bot identity check | Writes under the operator's identity succeed and notify nobody | #497, #474; `monitor/assert-bot-author.sh` |
| Clone drift | The primary clone ran five days behind `dev` unnoticed | #614; `monitor/watcher/_clone_drift.sh` |
| Read-only filesystem | The watcher must stay alive and honest when the project tree goes read-only | #473; `monitor/watcher/_fs_guard.sh` |
| Test runner accounting | Suites that skipped everything were counted as passing | #1277; `monitor/watcher/test-run-tests-false-pass.sh` |
| Proxy checks | In a sample of 59 defects, most were covered by no check, and many checks tested a proxy | #1264; [Design guidelines](contributing/design-guidelines.md) |
| Claude Code version pin | Pane scraping breaks on a TUI change, so the version is pinned and advanced deliberately | #226; `monitor/_cc-version.sh` |
| Accretion | 93% of issues were filed by the bot; tests grew to 61% of the code; every earlier simplification added lines except the cut of `CLAUDE.md` | <your-org>/<your-nexus>#559 |
| Always-loaded text | Cutting `CLAUDE.md` from about 1,400 to about 200 lines held; growth then moved into skills | PR #1956; <your-org>/<your-nexus>#559 |

## Known weak points

From the review; each is a proposal, not a decision. What to do about
each, ranked: [plan for the weak points](plans/weak-points.md). Measurements:
the description of PR #2098.

- The worker's exit (`ng wrap-up` and the skeptic step) is the heaviest and
  least predictable contract.
- 85 suites read documentation, so improving a sentence can break CI.
- The watcher is one process with about thirty tasks; four hold modules each
  keep their own state and paste on their own timers.
- Pane state is still scraped from the TUI although hooks already write most
  of it.
- `ng guards-for-diff` is too slow to run in a session.
- About half of each large script is incident narrative in comments.

## Where each topic lives

| Topic | Document |
|---|---|
| Rules for every agent | `CLAUDE.md`; the worker floor in `skills/nexus.worker-defaults/SKILL.md` |
| Vocabulary | [Concepts](getting-started/concepts.md) |
| Components, data flows, security boundary | [Architecture](reference/architecture.md) |
| Watcher cycle, emits, unstick cases | [Watcher protocol](reference/watcher-protocol.md); operating it: [Watcher](operating/watcher.md) |
| Window states, engagement, thresholds | `monitor/docs/agent-state-machine.md`; [Worker states](reference/worker-states.md) |
| Orchestrator's commands and discipline | `monitor/docs/orchestrator-guide.md`; `monitor/agent-prompt.md` |
| Spawning | [Spawning workers](operating/spawning-workers.md); `skills/nexus.tmux-spawn/SKILL.md` |
| Reports and wrap-up | [Reports](operating/reports.md); `skills/nexus.report/SKILL.md` |
| Review of results | `skills/nexus.skeptic/SKILL.md` |
| Closing windows | `skills/nexus.window-cleanup/SKILL.md` |
| `ng` verbs | [ng CLI](reference/ng-cli.md) |
| Config keys | [Config](reference/config.md) |
| Files and state | [Files](reference/files.md) |
| Shell and tool traps, with their incidents | [Agent traps](reference/agent-traps.md) |
| Writing a check or a guard | [Design guidelines](contributing/design-guidelines.md); [Tests](contributing/tests.md) |
| Changing the nexus itself | `skills/nexus.self-fix/SKILL.md`; [Development](contributing/development.md) |
| Everything else, legacy and long | `monitor/README.md` (2,967 lines; prefer the pages above and move content out of it when you touch it) |
