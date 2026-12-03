# Decision: the watcher stays one process

Status: **decided, 2026-11-19. Nothing here is implemented.** An independent
skeptic review the same day returned "check": the decision holds, and its
three corrections (step 2 couplings, the step 6 cap, one count in E7) are
folded in below. This record
answers the operator's W3 on <your-org>/nexus-code#2098 ("have an expert decied
on the better design given the infrastructure stability and performance
demands", [answer set](https://github.com/<your-org>/nexus-code/pull/2098#issuecomment-7022316133)).
The two candidates are in [the weak-points plan, section 4](weak-points.md#4-the-watcher).

Code was read at `a8ce41b4`. Measurements cover the watcher's own records from
2026-11-07 11:51 to 2026-11-19 13:13 (scheduler timing) and from 2026-10-20
(watcher log). Figures marked **(S)** were measured by a sub-agent and not
re-derived; figures marked **(V)** I reproduced with the script in the
[appendix](#appendix-the-verification-script).

## The decision

**Candidate A: no split.** The two-process cut (B) is rejected for now.

A as the plan wrote it is not enough, though. Its middle item, "time bounds on
the 11 in-process tasks", does not reach the measured cause of the delay. The
decision is therefore **A, amended in four places**:

1. **Three in-process tasks move to the forked class** instead of getting a
   bound: `pending_decisions`, `requests_poll` and `bell_windows`. They already
   run as the left side of a pipe into a staging file, so they keep no state in
   the main shell and lose nothing by the move.
2. **The remaining eight get bounds on their external calls** (`tmux`,
   `pane-state.sh`), not a bound around the function. Two of them
   (`target_window`, `orchestrator_liveness`) mutate main-shell variables and
   cannot run in a subshell.
3. **Due tasks fire in priority order, not alphabetical order**, and the
   progress stamp names the task in flight.
4. **The scheduler measures its own overhead per pass.** About 40% of loop
   time is spent outside any task and is not logged today.

The paste gate (4a) and the single config load (4c) stand as planned, with the
corrections in the [outline](#implementation-outline).

## Reasons

**1. The polls are not what delays pane work.** Every GitHub, service-health
and version poll already runs as a forked child. The main shell spends 59% of
wall time inside its own in-process tasks (2,140 s per hour) **(S)**. One of
them, `pending_decisions`, accounts for 62% of that time **(V)** and for 47%
of all lateness of the 2-second `target_window` probe **(S)**. It is registered
as "cheap, every 10 s" and runs a median 14.8 s, up to 396 s **(V)**. B leaves
this task, and all the others like it, exactly where they are.

**2. B would move little.** The tasks that only read the outside world and
share nothing with the core are five: `deliveries_poll`, `github_poll`,
`cc_version_check`, `cc_auto_update`, `clone_drift`. They are 15.7% of forked
launches **(V)** and 0% of in-process time. The plan's poller also lists
`service_health`, `version_check` and `functional_check`, but those are not
separable as described:

- `service_health` reads the target-window verdict and the hold states, and
  the main shell force-fires it after a remount (`_fs_guard.sh:717`).
- `version_check` and `functional_check` restart the whole watcher.
- `deliveries_poll` and `github_poll` hand over through a post-tick hook that
  mutates the in-memory task registry (`main.sh:6274-6281`).

So "shared state would be files only, each with exactly one writer" does not
hold for the plan's poller. Making it hold is new design work, not a cut along
an existing line.

**3. The incident record does not ask for a split.** Of 64 watcher incidents
on nexus-code since 2026-05, a separate poller would have prevented or
contained 1 and partly helped in 3, all four being hung poll children, three
of them since fixed by a `timeout` **(S)**. The paste gate and time bounds
address 12 fully and 17 partly **(S)**. The largest classes (host load and
slow filesystem, wrong liveness verdicts, supervisor and lock faults) are
untouched by B, and several get worse with more long-lived processes.

**4. A second supervised process is the expensive kind of change here.** The
history is specific:

- Liveness was rebuilt twice (#317, then #491/#503) because a heartbeat that
  was decoupled from the loop hid a dead loop, and one coupled to the workload
  killed a healthy watcher. A poller needs its own answer to the same
  question.
- On 2026-10-21 the supervisor judged five successive new watchers WEDGED
  during start-up and killed four of them before its loop guard tripped
  **(S)**. "Restarted by the core" adds a second place where that can happen.
- Duplicate and orphaned process groups, inherited lock descriptors and PID
  exhaustion are recorded incidents (#43, #106, #491, #494, #1951, #449,
  #2081).
- The operator rejected a separate supervision service in #1635 and asked in
  <your-nexus>#559 for less machinery, not more.

**5. Migration cost.** B changes every site that assumes one watcher: the
pidfile and argv identity checks in `_lib.sh`, the launcher, bootstrap and
recovery scripts, the supervisor trio, the cockpit's core rows and verbs, the
version-restart source set, and 29 suites that extract text from `main.sh`
**(S)**. A's changes are local to the scheduler, the task table and the paste
path.

**What B is right about.** Failure isolation between a hung network call and
the pane loop is a real property, and the forked-task watchdog provides it
only one process level deep (`pkill -P`, `_scheduler.sh:611`). That gap is
cheaper to close in place (step 6 below) than by a second daemon.

## Evidence

Host context for every timing row: `load1` median 100, p90 145, never below 32
in the record **(S)**. This is a shared login node. Nothing here measures the
loop on a quiet host, and load and loop delay rise together, so correlation
alone cannot separate them.

| # | Finding | Value | Source |
|---|---|---|---|
| E1 | Pass period of the loop, as `target_window` start to start (nominal 2 s) | p50 29.8 s, p90 90.6 s, p99 208 s | (V) |
| E2 | `pending_decisions` run time, in-process (nominal interval 10 s) | p50 14.8 s, p90 52 s, p99 171 s, max 396 s; n = 15,092 | (V) |
| E3 | Share of in-process time taken by `pending_decisions` | 62% | (V) |
| E4 | Main shell inside in-process tasks, per wall-clock hour | mean 2,140 s; `pending_decisions` 1,310, `auth_hold` 209, `requests_poll` 200, `orchestrator_liveness` 157 | (S) |
| E5 | `target_window` lateness over 30 s: share explained by in-process task run time | 68%; `pending_decisions` alone 47% | (S) |
| E6 | Pass time outside any task record (launch, reap, `date` forks, post-tick hook) | 40% of wall time; p50 16 s per pass; fits 1.7 s per forked-task record; 8 s at load under 64, 28 s over 128 | (S) |
| E7 | Longest single in-process runs | `over_limit_wakes` 729 s (11-14); `pending_decisions` 354 to 396 s, 19 times, all on 11-16 (38 loop gaps over 300 s trace to this task) | (V) max; counts (S), the 19 re-derived by the skeptic |
| E8 | Forked launches that belong to outside-only tasks | 15.7%; 36.2% for the widest poller set including the straddlers | (V) |
| E9 | Forked tasks that overrun their own interval | 14 of 18; concurrent children p50 12, max 18; no global cap | (S) |
| E10 | Watchdog kills of forked tasks since 11-07 | 1,688; `idle_section` 801, `orphan_async_scan` 405, `over_limit_scan` 395 (all pane scans); `service_health` 6, `github_poll` 0 | (S) |
| E11 | `target_window` lateness by host load | p50 11 s at load 32 to 64; 19 s at 64 to 96; 63 s over 96 | (S) |
| E12 | Loop gaps over 180 s (143 in the record) explained by one in-process task | `pending_decisions` 132, `over_limit_wakes` 9; the 7 longest are restarts and read-only episodes | (S) |
| E13 | Supervisor revives since 2026-09-01 | 7 real: 1 kill by signal, 1 wedge of unknown stage, 5 false positives during start-up or a planned restart | (S) |
| E14 | A wedge caused by a GitHub, service-health or version poll in the log window | none found | (S) |
| E15 | Read-only filesystem episodes | 3 (10-21, 11-12, 11-13), 2.8 to 7.75 h each; the cause of every multi-hour outage in the record | (S) |
| E16 | Start-up: launch to `watcher up` (the config block) | p50 65 s, max 128 s, 28 of 28 over 15 s | (S) |
| E17 | Start-up: `watcher up` to `scheduler active` (the start-up sweep) | p50 339 s, p90 1,074 s | (S) |
| E18 | Config lookups at start-up, one `bash` + `python3` + YAML parse each | 171 in `_config.sh` (the comments say about 50); `config/load.sh --dump` exists | (V) count |
| E19 | Paste lock not acquired within 20 s | 30 in 30 days, all on the orchestrator pane; 2 respawn pastes went ahead without it | (S) |
| E20 | Pane writers that bypass the lock | `_unstick.sh:1051` (`pd_deliver`), raw `send-keys` in `_unstick.sh`, `_auth_hold.sh`, `_respawn.sh` | (S) |
| E21 | Incident census, 64 incidents | A: 12 yes, 17 partly. B: 1 yes, 3 partly | (S), classification is judgment |

Code facts the decision leans on, each read by me at `a8ce41b4`:

- Due tasks fire in name order (`_scheduler.sh:648`, `LC_ALL=C sort`), so
  `target_window` always waits behind `pending_decisions`.
- In-process tasks run inline with no bound (`_scheduler.sh:718`).
- The watchdog budget is `max(4 × interval, 300) << min(kill streak, 2)`
  (`_scheduler.sh:567-586`), and the kill reaches one level of children.
- Progress age is the youngest of four file mtimes and the youngest member of
  the process group (`_lib.sh:878-896`). A main shell blocked in an in-process
  task reads as advancing while any forked child is alive. The 729 s block in
  E7 was never WEDGED.
- A function-level bound already exists: `_run_bounded` (`main.sh:1342`),
  which forks the function and kills its process tree.

## What would change the decision

Take the two-process cut if, **after** steps 1 to 4 below have run for seven
days on this host, any of these holds:

1. The per-pass record (step 1) attributes 30% or more of pass time to
   launching and reaping the five outside-only tasks. Today the upper bound is
   their 15.7% share of launches.
2. `target_window` lateness is still above 15 s at p90 with host load under
   96, and the per-pass record shows the remainder is fork cost that a
   concurrency cap (step 6) does not remove.
3. An incident in which a poll child corrupts the core's state or takes the
   main shell down, as opposed to being slow.
4. The polls must run somewhere the pane loop cannot: another host, another
   identity, or a webhook receiver.
5. The watcher is rewritten outside bash. A process boundary with typed
   messages is cheap there; in bash it is files, signals and inherited
   descriptors.

Reconsider in the other direction (do less) if host load falls: at load 32 to
64 the same code already runs `target_window` at p50 11 s late (E11).

The thresholds 30%, 15 s and seven days are chosen, not derived.

## Implementation outline

Each step is one PR, leaves the watcher working, and is reverted by the knob
or the one-line change named. Order matters: step 1 gives the numbers that
judge the others. The operator's W1 ("one paste gate plus time bounds, as the
next PR") is steps 2, 3 and 5.

**Step 1. Measure the pass.** One jsonl row per scheduler pass: wall time,
sum of in-process task time, launches, reaps, post-tick hook time, sleep. No
behaviour change. Revert: delete the row. This closes the gap in E6.

**Step 2. Move three tasks to the forked class.** `pending_decisions`,
`requests_poll` and `bell_windows` in the task table (`main.sh:6136-6138`)
become `--async`. They already write staging files that `compose_emit` reads.
Expected, not measured: about 1,550 of the 2,140 in-process seconds per hour
leave the main shell (E4), 1,310 of them with `pending_decisions` alone, so
that task goes first and `requests_poll` only once its condition below is met.
Revert: remove the flag, per task.

Four couplings must be settled in the PR, not after it (the skeptic review
found the last three):

- `decision_surface` must not need `pending_decisions` output fresher than
  the forked cadence gives.
- **Urgent ordering.** `_compose_nudge.sh:163-167` fires `pending_decisions`
  before `compose_emit` so the urgent row is staged when the compose runs.
  With both forked, nothing orders them. The compose must wait for that
  render, bounded, or the nudge must chain the two.
- **Duplicate requests.** `compose_emit` truncates `requests_poll.out` after a
  delivery (`main.sh:5990-6003`), and request bodies bypass the dedup gate. A
  forked `requests_poll` that started before the truncation and lands after
  it re-stages delivered requests, which is a duplicate paste. The window
  exists today at about 3 s and widens when the task is forked. Close it
  (render from the claim state after the commit, or a generation stamp) before
  `requests_poll` moves; until then it stays in-process under step 3.
- **Watchdog.** A forked `pending_decisions` falls under the forked-task
  budget, `max(4 × 10, 300)` = 300 s, below its measured maximum of 396 s
  (E7). The move therefore adds kills and budget backoff on days like 11-16.
  Either accept that and say so in the PR, or give the task its own budget.

Implementation note: `_scheduler_fire_async` and
`_scheduler_stage_write_atomic` both name their temp file
`<name>.out.tmp.$$`, and `$$` is the same in the subshell
(`_scheduler.sh:408`, `:457`). A forked task should write to stdout and leave
the staging write to the scheduler.

Not answered here: why `render_pending_decisions` takes a median 14.8 s on a
"cheap, 10 s" schedule. Forking moves that cost off the main shell; it does
not remove it from a host at load 100. The cause deserves its own look.

**Step 3. Bound the external calls of the remaining eight.** A `timeout -k`
on every `tmux` call and every `pane-state.sh` fork reached from `auth_hold`,
`api_hold`, `over_limit_wakes`, `orphan_async_wakes`, `target_window`,
`orchestrator_liveness`, `selection_snapshot`; `prune_archive` under
`_run_bounded`. Chosen starting values: 10 s for a `tmux` call (measured
`target_window` p99 2.3 s, max 23.8 s), 20 s for a `pane-state.sh` fork. A
call that times out makes the task return non-zero and log the call; it does
not retry in the same pass. A timed-out `tmux` call (rc 124) must never read
as "target absent": `_target_window_present` fails closed today
(`_lib.sh:2475-2510`) and that invariant is kept. Revert: one config key per
bound, 0 disables.

**Step 4. Priority order and a named stage.** Fire due tasks by class and
then name, with `target_window`, `orchestrator_liveness` and the three hold
steps first. Before each in-process task, record the task name in
`watcher-progress` (`stage=task:<name>`), written with a shell builtin, no
fork and no rename. Revert: restore the sort; the stage field is additive.

**Step 5. One paste gate (4a).** `watcher_may_paste <pane> <kind>` answers
yes, or no with the reason, from the three hold states the emit ladders
consult today (over-limit, auth, API; the plan said four) and the pane
verdict. Characterisation tests first, as the plan says. Bring the bypassing
writers under the per-pane lock in the same series: `_unstick.sh:1051`, the
raw `send-keys` sites, and the respawn path that pastes after a lock timeout
(E19, E20). Roll out per site behind a shadow mode that logs where the gate
and the old hand-written check disagree. Revert: per-site flag.

**Step 6. Contain the forked class.** Two small changes that give most of
the isolation B promised: kill a timed-out child by process group, not one
level; and a global cap on concurrent children, with pane-touching tasks
admitted first. `compose_emit` is never queued by the cap: it writes
`watcher-cycle`, a liveness signal, and starving it makes a working watcher
read as dead (the failure recorded at `_scheduler.sh:560-566`). The cap is set
from the p90 of concurrency in the step-1 record, not below the median; today
that is 14 (median 10 to 12 by two methods, max 18), and step 2 adds up to
three. Revert: cap 0, old kill.

**Step 7. One config load (4c).** Replace the 171 lookups with one
`config/load.sh --dump` and shell-side defaults. `--dump` does not apply
defaults today, so the defaults table moves into `_config.sh`; a test compares
every key against the per-key path. Revert: an environment switch back to
per-key lookups for one release.

Not in this outline, recorded so they are not lost: the start-up sweep (E17)
is five times the config cost and is what the supervisor misjudged on
2026-10-21; `idle_section` is the largest source of watchdog kills (E10).
Both are pane-side work and unaffected by the A or B choice.

## Liveness contract

The contract stays one verdict from three files. Two things change.

| Signal | Writer | Means | Change |
|---|---|---|---|
| `watcher-heartbeat` | the `setsid` ticker, every 20 s | the process exists | none |
| `watcher-progress` | the main shell | the loop moves; `stage` says where | gains `stage=task:<name>` and the epoch at which that task started (step 4) |
| `watcher-cycle` | `compose_emit` at cycle end | a full compose cycle completed, with its period | none |

Verdicts, unchanged in name and exit code (`UP` 0, `BUSY` 1, `WEDGED` 4,
`DOWN` 2):

- **UP**: heartbeat fresh, pass and cycle within their fresh cutoffs.
- **BUSY**: process alive and the loop moving, but slower than nominal. Never
  restarted. The status line names the stage, for example
  `BUSY stage=task:auth_hold 14s`.
- **WEDGED**: no forward progress beyond the wedge cutoff,
  `max(4 × max(interval, period), 900 s)`. The status line names the task.
- **DOWN**: no live process.

New rule, in two phases so it cannot repeat the 2026-07-09 restart storm:

1. **Report only.** Once step 3 has landed, no in-process task can outlast
   the sum of its call bounds. `svc.sh status` and the supervisor tick print
   the main shell's own pass age (from `watcher-progress` alone) next to the
   verdict. Live forked children still count as progress for the verdict
   itself, as today.
2. **Enforce, after 14 days of step-1 records.** If the pass age has stayed
   under a threshold with margin (chosen rule: three times the observed p99.9
   pass time, floor 300 s), the verdict becomes WEDGED when the main shell's
   pass age exceeds it, whatever the children are doing. This closes the
   blind spot shown by the 729 s block in E7.

Supervision is unchanged: the orchestrator's probe revives, the loop guard
(5 per 600 s) and the stop sentinel stand, and `revive-watcher.sh` still
refuses when a live watcher is advancing. The start-up false positive (E13)
is a separate defect, addressed in #1913 and not reopened here.

## Test plan

- **Step 1.** Unit: a pass with two in-process tasks and one launch writes one
  row whose parts sum to the wall time within 50 ms under the injected clock.
- **Step 2.** The existing staging suites (`test-v2-staging-tasks.sh`,
  `test-compose-emit-nudge.sh`) with the three tasks forked. New: a
  `pending_decisions` stub that sleeps 60 s does not delay `target_window`.
  Live check: seven days of records, `target_window` lateness p50 and p90
  against E1, compared within the same load bins as E11.
- **Step 3.** A `tmux` call that times out in `target_window` yields "cannot
  tell", never "absent", and no respawn follows.
- **Step 3.** Per task, a stub `tmux` that hangs: the task returns within its
  bound, the log names the call, and the next pass runs. A stub that is slow
  but inside the bound changes nothing.
- **Step 4.** Order: with all tasks due, the fire order is the priority
  order. Stage: kill -STOP a stub task and read `stage=task:<name>` from the
  file.
- **Step 5.** The characterisation matrix (each paste site × each hold
  combination) recorded before the change and identical after it. A lock
  timeout on the respawn path no longer pastes. One week of shadow mode on
  the live watcher with zero unexplained disagreements before each old check
  is removed.
- **Step 2, couplings.** An urgent decision nudged while a `pending_decisions`
  render is in flight appears in the next compose. A `requests_poll` render
  that straddles a delivery does not re-stage the delivered request. A
  `pending_decisions` stub that runs 400 s is handled as the PR says (killed
  and logged, or within its own budget).
- **Step 6, cap.** With the cap reached, `compose_emit` still launches and
  `watcher-cycle` keeps advancing.
- **Step 6.** A forked task that spawns a grandchild and hangs leaves no
  process after the watchdog fires. With the cap at 2 and five tasks due, two
  run and the pane-touching ones are admitted first.
- **Step 7.** Every config key, with and without an environment override,
  yields the same value on both paths. Live check: launch to `watcher up`
  against E16.
- **Liveness.** Extend `test-watcher-liveness-trichotomy.sh`: a main shell
  held in a task with live children reads BUSY with the task named in phase
  1 and WEDGED past the threshold in phase 2; a slow but moving loop never
  reads WEDGED.

Suites longer than about a minute run as one Slurm job or in CI, not in a
session.

## Limits of this record

- Twelve days of timing records, all at high host load. The conclusion that
  in-process work dominates is robust across load bins; the size of the gain
  from step 2 is an estimate until step 1 measures it.
- The incident classification (E21) is one sub-agent's reading of about 75
  issues out of roughly 240 title matches.
- The stage at historical wedges is unknown, because the stage never named a
  task. Step 4 fixes that for the future.
- The sub-agents' scripts lived in session scratch and are not kept. The
  appendix script reproduces the rows marked (V).

## Appendix: the verification script

Run read-only against the state directory, under a memory cap and a timeout:
`( ulimit -v 4194304; timeout 280 python3 v.py <state-dir> )`. Python 3.6,
standard library. Output on 2026-11-19 13:40: the (V) rows above. The current
file keeps growing, so counts drift upward by a few rows per minute.

```python
import collections, json, sys
from datetime import datetime

S = sys.argv[1].rstrip("/") + "/"
FILES = ("watcher-scheduler.jsonl.1795024276", "watcher-scheduler.jsonl")
OUTSIDE = ("deliveries_poll", "github_poll", "cc_version_check",
           "cc_auto_update", "clone_drift")
WIDEST = OUTSIDE + ("service_health", "version_check", "functional_check",
                    "api_hold_probe", "reports_roll")

def epoch(ts):
    return datetime.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S").timestamp()

def q(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(p * len(values)))]

sync = collections.defaultdict(list)
starts = collections.Counter()
tw = []
for name in FILES:
    for line in open(S + name):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if r["phase"] == "sync":
            sync[r["task"]].append(r["elapsed_ms"])
            if r["task"] == "target_window":
                tw.append(epoch(r["ts"]) - r["elapsed_ms"] / 1000)
        elif r["phase"] == "async-start":
            starts[r["task"]] += 1

for task in ("pending_decisions", "target_window", "over_limit_wakes"):
    v = sync[task]
    print(task, len(v), q(v, .5), q(v, .9), q(v, .99), max(v))
d = [b - a for a, b in zip(tw, tw[1:]) if b - a < 900]  # drop restarts
print("pass period", q(d, .5), q(d, .9), q(d, .99))
total = sum(sum(v) for v in sync.values())
print("pending share of sync", sum(sync["pending_decisions"]) / total)
n = sum(starts.values())
print("outside-only", sum(starts[k] for k in OUTSIDE) / n,
      "widest", sum(starts[k] for k in WIDEST) / n)
```
