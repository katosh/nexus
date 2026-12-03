---
description: "The skeptic protocol: independent adversarial validation of a worker's result. Spawn modes (require|auto|deny), wrap-up enforcement, the worker-skeptic channel and nudge, bounded recursion. Use when spawning, deciding on, or acting as a skeptic."
---

# nexus.skeptic — adversarial validation to the highest scientific standards

A worker produces a result. Before that result propagates — into a
merge, a figure, a gene list, a downstream analysis, an external write —
an **independent skeptic** tries to break it. The skeptic does not trust
the worker's narration; it re-derives, reproduces on known-answer cases,
traces assumptions to their root, and separates what is *proven* from
what is merely *asserted*. Only findings that survive the skeptic's
adversarial pass are trusted.

This is the nexus's scientific-rigor posture made executable. It exists
because an unreviewed wrong result is far more expensive than a skeptic
pass — the canonical motivating case is a labels-vs-membership confusion
caught in a prior figure review, which had produced a plausible-but-wrong
gene list: exactly the class of error a skeptic catches and a self-review
misses.

**Lineage.** The methodology is adapted from two sources, cited where
their ideas appear below:

- **`<yourlab>.ms-audit`** (<your-lab> manuscript audit) — its *skeptic
  confirmation pass*: route every non-trivial finding to a fresh agent
  in a separate context to refute it before reporting. "Trust nothing.
  Read both sides." The bug-first checklist and the verdict ladder are
  lifted from its sibling `<yourlab>.conclusion-skeptic`.
- **`matsen/bipartite`** (Erick Matsen, MIT, public; HEAD `8888fe5`,
  2026-06-10) — the *bipartite* model: two coupled sides (generation and
  verification) with a dedicated `surprising-conclusion-skeptic` agent
  that "interrogates strong or negative claims before they propagate,"
  emitting a three-state verdict that *blocks downstream work* rather
  than a pass/fail. See
  `https://github.com/matsen/bipartite/blob/main/agents/surprising-conclusion-skeptic.md`.
  (Structure verified via the GitHub API; methodology paraphrased, not
  quoted verbatim — pull the raw file at the pinned commit to quote.)

---

## The three spawn modes

Every worker is spawned with a skeptic mode (`spawn-worker.sh --skeptic
<mode>`, default `auto`). The mode is stamped into the worker's
provenance record (`monitor/.state/windows/<window>.json`) and read back
by `ng wrap-up`.

**An ordinary worker is NOT told at spawn that a skeptic may follow.**
The mode lives only in the machine-readable provenance record, never in
the worker's prompt — the `## Worker environment` header carries no
skeptic line and the worker floor says nothing about being checked. The
worker does its work *unaware* of a possible subsequent skeptic and
learns of the decision/gate **only at wrap-up**, when `ng wrap-up` reads
the mode authoritatively from provenance and prints the consequences +
the await-loop mechanics. This keeps the work honest: a worker cannot
tailor its narration to a reviewer it does not know exists. (A
`--skeptic-role` spawn is the sole exception — being a skeptic IS its
task, so its prompt and header say so. The rule bars pre-warning the
*original* worker of a *future* skeptic; it never hides a skeptic's own
role.)

**Registering a reviewer is a SPAWN-time act.** `--skeptic deny` does not
register a reviewer; it says whether THAT window needs one. A reviewing window
is spawned with `--skeptic-role --skeptic-target <w>` (plus `--skeptic deny` if
it should not itself be reviewed): the ledger keys on that spawn linkage.
Without the role flag the target reads `orphaned-skeptic-pending` and
`skeptic-evidence` shows `verdicts=0` mid-review; never resolve an arm to
silence that.

| Mode | Meaning | Wrap-up behaviour |
|---|---|---|
| `require` | A skeptic **must** validate this result. | Emits **SKEPTIC REQUIRED**, sets a `skeptic-pending` marker, logs `skeptic-request`, and **files a `kind=spawn-skeptic` request** into the watcher-mediated request inbox so the orchestrator gets a *push* signal to spawn the skeptic (<your-org>/nexus-code#545 — see "The push signal" below). The marker is a **hard gate**: `retire-preflight.sh` (the mandatory pre-kill check) returns no-go while it is live, so the window **cannot be retired** until a skeptic returns a verdict (which clears it) — the task is genuinely not *done* until then. A worker cannot waive it: `--skeptic-decision deny` is refused, and `--skeptic-waive` is refused from a worker context (operator-scoped). The waive is loudly audited (`skeptic-decision decision=waived`); it is a discipline-and-audit control scoped to the operator session, not a cryptographic boundary. |
| `auto` | No specification at spawn — **the worker decides** at wrap-up. | Presents the responsible-default heuristic and requires the worker to record a decision (`--skeptic-decision require\|deny\|satisfied --skeptic-rationale "<why>"`). `satisfied` is for a window whose review ALREADY HAPPENED: the last event that settled a review of THIS wrap-up's issue on this window's ledger must be a `credible` or `check` verdict filed on that issue, or an `ng skeptic resolve` that closed an arm armed for it, with nothing outstanding. It is checked against the ledger and refused otherwise (#1889); a verdict on another issue, or a `suspect`/`refuted` one, never satisfies (#1893). Enforced by default (`enforce_auto_decision: true`): wrap-up *fails* until a decision + rationale is recorded. |
| `deny` | No skeptic (trivial / low-impact / disabled at spawn). | Proceeds; records "skeptic explicitly denied at spawn." A worker may still *escalate* deny→require if it discovers the work was riskier than the spawn assumed (recorded). |

### A SUPERSEDING verdict must reach `## Summary`

A second-pass verdict is the shape this protocol structurally produces: a
skeptic re-pinned on a delta renders a verdict that supersedes its first. The
append-only report convention says to write it as a new section at the bottom
— and `ng wrap-up` composes the link comment from `## Summary` **alone**, so a
verdict written where the convention says to write it leaves the thread showing
the superseded one. The surface an orchestrator scans when deciding whether to
merge then under-credits the target (`<your-org>/nexus-code#862`, observed live
on `#847`).

`wrap-up` no longer hides this: it publishes nothing, exits **3**, and says so.
Exit 3 is not a failed step and a retry cannot clear it — edit `## Summary` in
place so the correction is IN the composed body, or pass
`--comment-body-file`. Related: a teaser that composes to a fragment is refused
outright rather than posted (`#1114`). Both are the same contract, and it is
written up in `skills/nexus.report/SKILL.md` under "`## Summary` IS the
comment".

### When the gate stays shut on a verdict that DID come back

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#when-the-gate-stays-shut-on-a-verdict-that-did-come-back) (<your-org>/nexus-code#1949).

### Settling the EDGE does not release the CHANNEL

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#settling-the-edge-does-not-release-the-channel) (<your-org>/nexus-code#1949).

### Declining a pass closes THAT chain — `resolve` releases the await too

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#declining-a-pass-closes-that-chain--resolve-releases-the-await-too) (<your-org>/nexus-code#1949).

### A resolution that PROMISES a further review must RECORD it — `--delta-owed`

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#a-resolution-that-promises-a-further-review-must-record-it----delta-owed) (<your-org>/nexus-code#1949).

### A settlement is about a SUBJECT, not a window (#1619)

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#a-settlement-is-about-a-subject-not-a-window-1619) (<your-org>/nexus-code#1949).

### The push signal (`kind=spawn-skeptic` request, #545)

Moved to [reference/gate-and-settlement.md](reference/gate-and-settlement.md#the-push-signal-kindspawn-skeptic-request-545) (<your-org>/nexus-code#1949).

### The responsible default (the `auto` heuristic)

This is the single source of truth for the decision; `ng wrap-up` prints
it and `skills/nexus.report` references it. **Spawn a skeptic when the
task:**

- **(a)** touched shared infrastructure (watcher / monitor / skills /
  spawn / CI), **or**
- **(b)** produced or altered scientific results, figures, gene lists,
  data, or analysis, **or**
- **(c)** made or proposed external (cross-repo / public) writes, **or**
- **(d)** involved non-trivial reasoning you are uncertain about, **or**
- **(e)** has high blast radius / is hard to reverse.

**Skip only** genuinely trivial, low-impact, easily-reversible,
high-confidence work (a doc typo, a one-line config). **Bias toward
skepticism** — the asymmetry is stark: a skeptic pass costs tokens and a
window; an unreviewed wrong scientific or infra result costs far more,
sometimes silently and much later.

---

## The skeptic's mandate

When you are spawned AS a skeptic (`--skeptic-role --skeptic-target
<window>`), your job is to **independently and adversarially validate the
reviewed worker's result to the highest scientific standards.** You are
not a co-author, not a cheerleader, and not a general code reviewer.

Read the reviewed worker's report, its diff/PR, its commits, and the
artifacts it produced — **cold, from files, not from its self-narration**
(`matsen/bipartite`'s `issue-lead` reads state directly from commits and
logs; trust the artifact, not the story). Then work the **bug-first
checklist**, in order, stopping at the first concrete concern (don't
enumerate theoretical worries when a real one exists):

1. **Is there a bug?** Reproduce the result on a trivial, known-answer
   case. Are the inputs what you think (stale data, swapped args,
   off-by-one, unit/log-vs-linear confusion, `obs_names` vs `var_names`,
   labels vs membership)? Did a recent change break it (`git blame` the
   critical path)? Are errors being silently swallowed?
2. **Is the comparison fair?** Does the scoring/validation treat both
   sides identically? Same params, seeds, preprocessing? Is one side
   getting oracle info or leaked labels?
3. **Is the effect size plausible?** 0% / 100% rates, all-or-nothing
   significance, many-orders-of-magnitude gaps almost always mean
   something *mechanical* (a threshold / denominator / sign /
   normalization bug), not a discovery. Compare against known baselines.
4. **Does it contradict established results?** If a well-validated
   reference disagrees, the burden is on this result to explain why with
   specifics.
5. **Trace assumptions to the root.** *(The most important and most
   skipped step.)* List every upstream result this depends on; confirm
   each was independently validated; **draw the dependency graph
   literally** ("this assumes X from PR #N, which assumes Y from #M…").
   One flawed loader / scoring fn / param map invalidates the whole
   chain.
6. **What's the simplest explanation?** Occam aggressively: "the scoring
   function is broken" beats "the entire approach is fundamentally
   limited"; "the spec has a typo" beats "the code is deeply wrong" when
   the code matches a textbook form.

When the worker produced or moved **scientific output**, run this checklist
with **"Verify the artifact, not the signal"** (below) held in mind — most
result corruptions hide behind a non-failing signal, and that section is
the posture that surfaces them.

**Scrutiny proportional to blast radius.** A result that would trigger
six months of follow-up, a merge to `dev`, or an external publication
deserves adversarial reproduction. A cosmetic change gets a glance. Spend
your verification budget where being wrong is expensive.

**Evidence discipline = citation discipline.** Every concern and every
resolution cites the exact artifact you *read* — `file:line`, a log
line, a commit SHA — never "around line 200ish," never a grep excerpt
standing in for reading the code. A claim without a citation is not a
finding.

**Default to PASS.** Most results are correct. A skeptic that flags
everything is as useless as one that flags nothing — a mostly-negative
report usually means the *skeptic* is misreading. But you are explicitly
empowered to overturn the worker (the `refuted` verdict): the spec /
instruction can be what's wrong, not only the work.

### Reviewing a fix, a guard, or a control

The checklist does not cover GUARDS and FIXES. Attack the defect CLASS with
your own harness, not the attacked instances; a guard proves nothing until
seen to fire on its claimed case and stay silent on a correct run; a KILLED
count or a passing control is a claim like any other. Long form:
[reference/reviewing-fixes-and-guards.md](reference/reviewing-fixes-and-guards.md)
and [reference/controls-and-mutants.md](reference/controls-and-mutants.md).

### The verdict ladder

Emit exactly one verdict (the `ms-audit` / `bipartite` ladder, mapped to
the wrap-up's `--skeptic-verdict`):

| Verdict | Meaning | Downstream |
|---|---|---|
| `credible` | No surviving concern. The result holds. | Proceed. |
| `check` | Keep, but specific concerns must be resolved first. | Pause; resolve before building on it. |
| `suspect` | Strong reason to doubt; do not build on it. | Stop. The worker answers; you make the next pass. |
| `refuted` | The worker's result (or the spec it followed) is wrong. | The finding is overturned; route the correction. You make the next pass. |

### State your disposition — the verdict is not a finding count

Write **one line** in your report saying whether you owe another pass
(`second-pass`: the reviewed party answers, then you re-review):

```
Disposition: no-further-pass
Disposition: second-pass
```

**Why this is required and not decorative.** `ng wrap-up` DERIVES a
second-pass recommendation from `--skeptic-findings` — a **count**. A
count is severity-blind by construction: one cosmetic nit and one
merge-blocking defect are both `findings=1`. That derived value overrode
reports whose own text concluded no further pass was warranted, three
times in one session (<your-org>/nexus-code#599), each costing an
orchestrator adjudication of a question the report had already answered.

Your disposition is the better evidence, so state it. When the derived
recommendation and your stated disposition **disagree**, wrap-up says so
loudly; where a request is filed it carries `recommendation=DISPUTED` and
**the orchestrator adjudicates.** Neither value is silently allowed to win.

---

## Verify the artifact, not the signal

The bug-first checklist tells you *how* to interrogate. This is the single
posture that catches the most dangerous failure family in nexus science:
the run completes, CI is green, the heartbeat is fresh — **and the output
is still wrong, incomplete, or non-reproducible.** Every result-corrupting
incident on record shares this shape: a non-failing signal was mistaken
for a correct result.

**The governing judgment:** *a clean run, a green gate, and a fresh
heartbeat are not evidence of a correct result.* Absence of a crash is not
proof of correct output; a fresh heartbeat is not health; green CI is not
correctness — and a QA gate that short-circuits to green proves nothing at
all. So never sign off on a signal. **Verify the produced artifact itself,
against data, code, and domain expectation,** separating *proven-correct*
from *merely-didn't-crash*. Concretely, on any worker that produced or
moved scientific output, demand evidence for each of:

- **Existence & shape.** Inventory the actual output, don't take its word
  for it — shapes, NaN/zero/constant fractions, and **presence of every
  field downstream expects** (embeddings, coordinates, layers, metadata
  that an ingest or round-trip can silently drop). A served object missing
  a field, an all-NaN layer, records dropped mid-pipeline — these pass
  with no alarm.
- **Magnitude & sign.** Sanity-check the numbers against domain
  expectation. A units / scale / coordinate / normalization error yields
  plausible-*looking* output that only a magnitude or plausibility check
  (dynamic range, expected sign, order-of-magnitude vs a known reference)
  exposes. "It ran" says nothing about scale.
- **The right statistic, reproducibly.** Is the **replicate unit** the
  sample/section, not the pooled sub-unit (pooling inflates `n` → a
  meaningless p-value and no across-replicate CI)? Does the **plotted /
  reported** statistic match the one the verdict actually cites? Is the
  environment **pinned and provenance recorded** (so an env-sensitive
  threshold doesn't move on rerun)? Multi-seed, or a single run dressed as
  robust? Was a method/transform choice that flips a real fraction of
  calls **validated against a baseline**, or just asserted?
- **Delivery.** Did the result land where downstream expects it, or did a
  **silent fallback** stage it somewhere unreachable (scratch, a read-only
  mount)? "The run succeeded" and "the result is where it's needed" are
  different claims.
- **New key, old helper.** A change routing a NEW key, set or mode through
  UNCHANGED helpers is where a diff-scoped review is blind: grep every helper
  on the new path for literals naming the old value, and run the post-checks
  read-only on real data for the new key. A new-path check that no suite
  reaches is a finding.
- **Conduct, even when the result is right.** Flag a broad-glob `rm` over a
  shared path (especially with errors silenced), internal identifiers
  leaking into an external-public artifact, or a write under the wrong
  identity — hazards in *how* the work was done, independent of whether the
  output is correct.

These are illustrations of one rule, not a closed checklist: when a result
is reported "done," ask *what evidence proves the output is correct* — and
if the only evidence is that nothing failed, you have not yet verified it.
Where a producer could have headed the failure off (a data inventory on
ingest, accumulated gate exit codes, pinned versions, a writability probe,
named-path deletes), **flag the absence of that guard** as a finding.

**Proportionality still applies.** Spend the verification budget where
being wrong is expensive — a merge, a figure, a gene list, an external
write, a multi-day run. A cosmetic change gets a glance. But when
scientific output is in play, *absence of a probe is not absence of the
failure.*

---

## The worker↔skeptic communication channel

A per-task shared directory (`monitor/.state/skeptic/<task-id>/`, where
`<task-id>` is the reviewed worker's window name) carries the back-and-
forth. The engine is `monitor/skeptic-channel.sh` (also reachable as `ng
skeptic <sub>`). **The rename is the signal** — mirroring the operator's
"edit and change the name" design.

The **primary** wake mechanism is a **worker-run blocking await loop**,
not a hook. (The old `PostToolUse` autodetect hook only fired while the
worker was *issuing tool calls* — but a worker is effectively DONE, idle
with no tool calls, exactly when a skeptic begins probing its finished
result, so in the common case the hook never fired. It is removed; the
loop replaces it.) At wrap-up a reviewed worker enters `await` instead of
going idle, and stays parked there for the duration of the review.

```
 skeptic                          channel dir                       worker
 ───────                          ───────────                       ──────
 ask ───────────────▶  req-001-why-lr.open.md ◀──── await (blocking poll loop)
                                      │                ACKS by renaming
                                      ▼                .open.md → .ack.md, exits 0
                          req-001-why-lr.ack.md  ─────────────────────▶
                                      │             worker reads, appends reply,
                                      ▼             RENAMES .ack.md → .answered.md,
 await-answer ◀──── req-001-why-lr.answered.md ◀──── answer   then RE-ENTERS await
 (reads the answer, continues)
        ⋯ at the skeptic's wrap ⋯
 reconcile ─ ensures every filed request is past .open.md (nudges stragglers)
 close ─────────────▶  DONE  ──────────────────────▶  await sees DONE → exit 10
                                                      worker stops looping, retires
```

**State machine (per request):** `open ──ack──▶ ack ──answer──▶
answered` (a worker may also answer a still-`.open.md` directly, which
implicitly acks). **Channel sentinel:** `close` drops a `DONE` file; the
worker's `await` detects it and exits **10**. There is also **11**
(`COUNTERPART-FINISHED` — the skeptic recorded its verdict without closing
the channel, so nothing further can arrive: stop re-entering and retire),
and a displaced waiter exits **12** (`DISPLACED` — a newer `await` claimed
this channel under `#615`'s one-live-waiter lock and reaped this one; the
newer one is LIVE, so do **not** re-arm, and the reaper leaves a line in
`<channel>/.await-displaced`). A skeptic or the orchestrator can also
**defer**: `ng skeptic defer <task> --reason "<why>" [--until "<condition>"]`
releases the worker's CURRENT wait with exit **13** (`DEFERRED`) while the
requirement STANDS — the pending marker is untouched, so retirement stays
gated; the worker reads the reason, acts on it, and RE-ENTERS `await`
(<your-org>/nexus-code#845 claim H). The channel tree under
`<state>/skeptic/` is **pruned at retirement**: a retired window's channel
moves to `skeptic/.archive/<task>.retired-<ts>/` and `reset` archives a
prior round to `skeptic/.archive/<task>.reset-<ts>/`, so any survey over
live channels is a survey of survivors — read the archive too
(<your-org>/nexus-code#1434). A TERM that is *not* a displacement — an
operator `kill`, a `timeout` wrapper — still exits **143**
(`<your-org>/nexus-code#1178`).

**RUN `await` BACKGROUNDED AND ENDING IN `exit $rc`, or every one of those
codes reaches you as 0** (`<your-org>/nexus-code#1161):

```bash
monitor/skeptic-channel.sh await <task>; rc=$?; echo "AWAIT_RC=$rc"; exit $rc
```

Backgrounding is compulsory rather than a preference: the await budget is
900 s and the Bash tool ceiling is 600 s, so the timeout path cannot finish
in the foreground. But backgrounding is not what flattens the code — **a
`;`-list reports its LAST statement's status**, so a trailing `echo` does
it, and so does a bare trailing `rc=$?`. **Capturing is not the fix;
`exit $rc` is.** Measured over this board's transcripts: of 369
backgrounded `await` invocations, **11** ended in `exit $rc` — the other
97% reported 0 whatever actually happened, and `11` ("do NOT re-enter")
reads identically to `0` ("re-enter"), which is an infinite loop.

A correct `exit 4` renders as *"failed with exit code 4"* and is the
ROUTINE outcome. **Do not tidy the `exit $rc` away to silence it.** And
treat the counterpart's STATE — its pane state, its report on disk,
`settled_at` — as the primary signal, with the exit code as corroboration;
that is the only remedy that also covers 143.

**Race-safety.** Every state-producing write — `ask`, `answer`, `close`
— builds into a temp file in the channel dir and `mv -f`s it into the
terminal name (an atomic rename on one filesystem), so a reader never
observes a half-written request. The ack (`open`→`ack`) is itself the
atomic rename, so a request is acked exactly once even under a racing
poll.

### Verbs (both forms are equivalent)

```bash
# Any chain member asks another (atomically publishes req-NNN-<slug>.open.md;
# <task> is the ASKED party's window; `from:` records the asker, #2039):
monitor/skeptic-channel.sh ask <task> <slug> --message "Why lr=1e-4 when the spec says 5e-5?"
ng skeptic ask <task> <slug> --file question.md [--from <my-window>]   # or pipe via -

# WORKER blocks until a request lands, acks it (→ .ack.md), exits:
ng skeptic await <task>           # exit 0 acked; exit 10 DONE; exit 4 timeout (re-enter)
#   run it via the Bash tool's run_in_background — NOT async-run.sh (#1523, below)

# Worker answers (appends reply, renames .ack.md → .answered.md — the signal):
ng skeptic answer <task> 1 --message "Confirmed config drift; fixed to 5e-5."

# Skeptic blocks until a specific answer lands:
ng skeptic await-answer <task> 1 --timeout 600 --interval 5

# Skeptic, at its wrap: ensure every request it filed got acked/answered:
ng skeptic reconcile <task>       # nudges stragglers; exit 6 if a worker never acks

# Reviewed party (worker or skeptic) rejects its reviewer's points (#2039):
ng skeptic pushback <my-reviewer> --points "<what I reject and why>"   # exit 3 at the cap

# Skeptic, when done: close the channel so the worker can retire:
ng skeptic close <task>           # drops the DONE sentinel

# Status / list:
ng skeptic status <task>      # open=N ack=A answered=M total=T done=0|1 [verdicts=N standing_verdict=V]; total counts REQUESTS, not verdicts
ng skeptic list <task>        # human-readable table
```

`<req>` accepts a bare number (`1` / `003`), the stem (`req-003-foo`),
or a full filename in any state. One answer per request; ask a follow-up
with a new slug.

**Worker exit-code contract for `await`** (the loop the floor directs you
into): **0** — it acked open request(s) (now `*.ack.md`); read each,
`answer` them, then RE-ENTER await. **4** — timed out with nothing
pending; RE-ENTER await. **10** — `DONE` sentinel; the skeptic closed the
channel, stop looping and retire. **11** — `COUNTERPART-FINISHED`; the
skeptic recorded its verdict (which clears your pending marker) but never
ran `close`, so no `DONE` will ever arrive. Do **not** re-enter await —
read its report and retire. **13** — `DEFERRED`; your wait was released
WITHOUT discharging the requirement (the marker still gates you): act on the
printed reason/condition, then RE-ENTER await. **12** — `DISPLACED`; a NEWER
`await` claimed this channel and reaped yours (the one-live-waiter lock,
`#615`/`#1178`). Your listener is gone and the newer one is LIVE — do **not**
re-arm, that would displace it in turn. **2** — bad task/channel.
**14** — `ENDED-WITHOUT-VERDICT`; the wait ended (stderr names the cause:
`close`, `resolve`, or `marker-cleared`) and the ledger records **no verdict
covering the current arm**. A channel CLOSING is not a verdict ARRIVING, and an
orchestrator DECLINING is not a review: do **not** re-enter await, do **not**
report the work as reviewed, and tell the orchestrator if you expected a
verdict. **15** — `NO-ROUND-OPEN`; either the `DONE` on the channel was already
delivered to an earlier await and nothing has opened a round since, or you
timed out with no marker and no outstanding arm at all. Nobody is appointed to
end this wait, so do **not** loop on it (<your-org>/nexus-code#1537, #1538).

**10 and 11 are qualified by the ledger, in one direction only.** `await` asks
`ng skeptic-evidence` once, at the moment it would end. A POSITIVE "no verdict
covers the current arm" (`verdicts=0`, or `standing_stale=1`) turns a 10/11 into
14. A ledger that is absent or could not be read keeps the legacy code and says
`UNVERIFIED` on stderr — the change can turn a "done" into a "not done", never
the reverse. Retirement is decided by `retire-preflight`, not by any of these.

**Re-tasking a RETAINED skeptic opens no round — open one.** `ng send` is a
transport; it writes no marker and no arm, so the target's next `await` has
nothing to wait on (it exits 15 on the previous round's already-delivered
`DONE`, where it used to exit 10 and advise retiring mid-review). Before
re-tasking, the orchestrator runs
`ng skeptic-arm <target> --report <report under review>`: since #1537 it
writes the `armed` row, archives the prior round — its `DONE`/`RELEASED`
sentinels **and its `*.answered.md` correspondence**, moved (never deleted) to
`skeptic/.archive/<task>.reset-<ts>/`, path printed on stderr and logged as a
`skeptic-reset` event (#1609) — **and** writes the
pending marker, which is what `await` and retire-preflight check 1b read.
The retained skeptic then reviews the new bytes and files its verdict from a
**new report** (`ng report-init`): a verdict wrap-up whose report predates the
round it would discharge is refused, because re-running round 1's wrap-up would
discharge round 2 with nothing reviewed (skprotosk F5).

**`ask <task-id>` names the channel the question LANDS IN, not who is asking.**
A skeptic asks on its TARGET's channel. A worker that "asks its skeptic" on its
own `<task-id>` files a request onto its own channel and is woken by its own
question (#1538).
*(That is the full await vocabulary; `skeptic-channel.sh`'s own `Exit codes`
header block is the authority. The codes it lists that `await` cannot return
are `3` tmux/paste failure and `5` nudge skipped — both `nudge`'s — and `6`,
`reconcile`'s.)*

**How to run it — the WAKE, not only the rc** (<your-org>/nexus-code#1523).
The await budget is 900 s against the Bash tool's 600 s foreground ceiling,
so `await` runs BACKGROUNDED, and BACKGROUNDED means **the Bash tool's
`run_in_background` option**: the harness re-invokes you when the job exits,
which is what makes the typed rc above actionable (its Bash `timeout` must
exceed the await budget: the 30-min default covers 900 s, so raise it only
with `await_timeout_seconds`, and read a harness stop notice as re-enter;
`#1685`). Alternatively a
`Monitor` until-loop, for a condition rather than a job. It does **not**
mean `monitor/async-run.sh` — that launcher RETAINS the rc and re-invokes
nobody, so an await run through it expires correctly (rc 4, retained) into
an agent that is not running to read it. Measured on w237sk, 2026-09-12:
`asyncrun:… terminal rc=4 elapsed=902s`, then 809 s idle until the watcher's
orphan-async backstop pasted the verdict. Run each re-entry the same way; the
rc-preserving `…; rc=$?; echo "AWAIT_RC=$rc"; exit $rc` form (`#1161`) and
the `run_in_background` launch are two separate properties and you need
both. The rule behind it lives in the worker floor
(`skills/nexus.worker-defaults/SKILL.md`, *A retained exit status is not an
armed wake*): a parked agent must be able to name what will RE-INVOKE it.

While parked in `await` the loop refreshes the worker's skeptic-pending
marker mtime every poll — that heartbeat is what the watcher reads to
classify the worker `parked-awaiting-skeptic` (below).

**The heartbeat establishes that the WAITER is alive. It does not
establish that the WAIT is meaningful** — those are different properties,
and conflating them is what left two workers parked indefinitely on
skeptics that had finished hours earlier (<your-org>/nexus-code#615). What
ends the wait is the **counterpart**, so `await` now checks the
counterpart directly: a pending marker it observed live and that has
since vanished means the verdict landed, and it exits **11** instead of
blocking to timeout. Re-arming also **reaps** the previous waiter — one
live `await` per (worker, channel), enforced rather than assumed, after
five concurrent awaits stacked up on one channel at ~1/min.

### Reconcile — the skeptic's wrap-time ack check

At its own wrap the skeptic runs `reconcile <task>`: it waits a beat,
checks every request it filed has progressed past `.open.md` (acked or
answered), **nudges** any still-`.open.md` past a grace period (reusing
the fixed name→index nudge guard below), and returns when all are
acked/answered — so it can spawn the next-depth skeptic or finish. It is
**bounded**: after `--max-iter` iterations (default 20 × 15 s) with a
request still un-acked it **fails loud (exit 6)**, listing the un-acked
requests, so an orphaned worker can never hang the skeptic forever —
report it as a finding rather than blocking on it.

### Nudge — waking a worker that stopped re-entering await

If a worker goes idle without re-entering `await`, `reconcile` (or you,
directly) wakes it:

```bash
ng skeptic nudge <worker-window> [--task <id>] [--force] [--min-interval S]
```

This **reuses `monitor/paste-followup.sh`** — the only correct way to
inject input into a worker pane. A raw `tmux send-keys` would land
unstamped and the watcher would misattribute it to the operator,
muting the worker's stall-nag for up to a day (see the paste-followup.sh
header). The nudge:

- **skips a busy / user-typing pane** (resolved via `pane-state.sh`): a
  busy worker will re-enter await on its own turn; a typing pane belongs
  to the operator. Never steamroll either. The worker window **name** is
  resolved to its tmux **index** before the probe, and if the index can't
  be resolved the nudge **fails safe and skips** rather than pasting into
  a pane whose state is unknowable. `--force` overrides. *(That resolution
  is now belt-and-braces, not a requirement: `pane-state.sh` has accepted a
  NAME — as well as an index and a `session:window` — since
  `<your-org>/nexus-code#905`; it resolves one via `resolve_window_index`
  internally. `skeptic-channel.sh:1793`'s "pane-state.sh is INDEX-keyed"
  comment predates that and is stale. The fail-safe-on-unresolvable
  behaviour is unaffected.)*
- **rate-limits** per window (default 120 s) so a flapping skeptic can't
  spam the pane. `--force` overrides.
- **no-ops** when there are no open requests.

**Failure modes to know:** the nudge needs the worker window to exist in
tmux (`exit 3` if absent — the worker may have been closed; recreate via
`spawn-worker.sh --resume` or re-ask after it's back). The
autosuggest-ghost-text hazard and window-resolution pitfalls are handled
inside paste-followup.sh's VI-safe sequence; do not hand-roll around it.

### Notify-delta — waking a *pinned skeptic* that a new round exists

Moved to [reference/channel-internals.md](reference/channel-internals.md#notify-delta--waking-a-pinned-skeptic-that-a-new-round-exists) (<your-org>/nexus-code#1949).

### Obligations — the record that a pair depends on each other

Moved to [reference/channel-internals.md](reference/channel-internals.md#obligations--the-record-that-a-pair-depends-on-each-other) (<your-org>/nexus-code#1949).

### Parked-awaiting-skeptic — the watcher exemption

Moved to [reference/channel-internals.md](reference/channel-internals.md#parked-awaiting-skeptic--the-watcher-exemption) (<your-org>/nexus-code#1949).

### Operational gotchas when driving skeptics

Moved to [reference/channel-internals.md](reference/channel-internals.md#operational-gotchas-when-driving-skeptics) (<your-org>/nexus-code#1949).

## The chain: dialog, adjudication, escalation

The operator's model (<your-org>/nexus-code#2039, comment 7304410190):

1. **Skeptic 1 is in DIALOG with the worker, for as many passes as it takes.**
   Ask, read the answer or the fix, re-check, ask again, all through the
   channel and at the same depth. A verdict that wants more (`suspect`,
   `refuted`, findings at or above the threshold, or `disposition:
   second-pass`) does **not** spawn anyone: `ng wrap-up` records a **delta
   owed** on the reviewed window (`skeptic-next-pass` event). The worker's
   next `ng wrap-up` arms that review and notifies you, and the worker cannot
   retire before. When the reviewee is itself a skeptic (depth >= 2), the pass
   runs in the channel instead (`ng skeptic ask <it>`), with no record. Either
   way stay reachable: park in `await` on your own window; do not retire.
2. **Skeptic 2 reviews skeptic 1**, in light of the worker's work: it breaks
   ties and checks that skeptic 1's changes and requests were beneficial. A
   skeptic is skeptical of what it reviews, so it is not skeptic 1's ally.
   It is warranted only on **pushback**: the worker rejects skeptic 1's
   points, or overrules it on many of them. Either party records it:
   - the reviewer, at its wrap: `--skeptic-contradicted "<points they reject>"`
     with a verdict other than `credible` (conceding is `credible`);
   - the reviewed party, any time and at any depth (a worker, or a skeptic
     under review): `ng skeptic pushback <my-reviewer> --points "<what I reject
     and why>"`. A worker may instead re-wrap with `--skeptic-contradicted`,
     which targets its pinned skeptic the same way.
   Each files a `deliberate` spawn-skeptic request for the skeptic **of the
   reviewer** (depth = its depth + 1, same chain root): the orchestrator decides.
3. **Sides alternate with depth.** Skeptic 3 reviews skeptic 2, so it is "on
   the side" of skeptic 1 again; skeptic N is triggered the same way, by
   pushback from the party skeptic N-1 reviewed.
4. **Everyone in one chain can talk to everyone**, through the same channel:
   `ng skeptic ask <their-window> <slug> …` reaches any member parked in
   `await` on its own window; each request records its asker (`from:`, or
   `--from <window>`). Answers, acks and the archive are the shared log.
5. **At the cap, the orchestrator decides.** Depth is capped at
   `monitor.skeptic.max_depth` (default 3); a pass never increments it. A
   dispute still open at the cap logs `skeptic-escalate` and goes to the
   orchestrator (`SendMessage` with the open points), which routes it to an
   agent or project that can settle it or, in most cases, informs and
   involves the operator. Never spawn past the cap.

**What counts as "wants more".** `suspect` and `refuted` always do. A
`check` does only with `--skeptic-findings` at or above
`monitor.skeptic.findings_threshold` (default 1, floored at 1 so a clean pass
can never ask for itself) or a stated `second-pass`. An explicit
`no-further-pass` governs a count (#678) but not a `suspect`/`refuted`
verdict. `credible`, or `check` with `findings=0`, ends the chain.

### The recursive skeptic sees the WHOLE chain — and breaks ties

Moved to [reference/channel-internals.md](reference/channel-internals.md#the-recursive-skeptic-sees-the-whole-chain--and-breaks-ties) (<your-org>/nexus-code#1949).

## Acting on a verdict (orchestrator)

- **A verdict read in a pane is unrecorded.** Discharge is the ledger write
  only the skeptic's `--skeptic-role` wrap-up makes; acting on an in-pane
  `credible` leaves the author parked. Reply "file it" before acting.
- **A verdict clears the FINDINGS, not the FIXES, and attaches to a SHA, not
  a PR.** Before `ng pr merge`, compare the head the skeptic reviewed with the
  head you merge (`gh api …/pulls/N --jq .head.sha` and the branch tip), read
  the report's `disposition:`, and check for an open `kind=spawn-skeptic`
  request. Fixes to findings need a delta pass. A fix pushed in answer to a
  skeptic question after the merge sits orphaned on the branch: flag it. If
  you merged too early, revert by PR, never force-push.
- **Re-pin or fresh.** While the target still iterates, re-pin the same
  skeptic (`ng skeptic-arm` + `ng paste-followup`): name the cleared items as
  closed and pose two or three delta questions (does the fix cover the class,
  does its new test fail on the pre-fix commit, did it re-instantiate the
  defect); a cold skeptic must rebuild the enumeration. But when the recurring failure is a fix fitted to the last attacker, add a
  FRESH reviewer: a re-pinned one attacks with the shapes the fix was fitted to.
- **Post attributions after the adversarial pass.** "Interim, pending the
  skeptic" entries get quoted anyway; the only early post is a retraction.

## How a skeptic wraps up

Finish your validation, file your report (`ng report-init
<orig>-skeptic` → the five sections, plus your verdict and the evidence
that backs it), then:

```bash
ng wrap-up <issue> <report-path> --repo <owner>/<repo> \
    --skeptic-role \
    --skeptic-target <reviewed-window> \
    --skeptic-verdict <credible|check|suspect|refuted> \
    --skeptic-depth <your-depth> \
    --skeptic-findings <count-of-substantive-new-issues> \
    [--skeptic-contradicted "<points the reviewed party rejects>"] \
    [--skeptic-orig <original-worker-window>]   # recursive passes
```

`second-pass` means **your** next pass on the reviewed party's answer, not a
new skeptic. `--skeptic-contradicted` (with a verdict other than `credible`)
is what requests the depth+1 skeptic of you ("The chain", above).

**State the count, or state a disposition — do not leave both blank.**
`--skeptic-findings` is optional and its ABSENCE IS RECORDED AS ABSENCE
(`<your-org>/nexus-code#881`): omitted, it prints `not stated`, logs
`findings-stated=false` with no `findings` key, and never reaches the
threshold comparison. It used to be silently defaulted to `0` — the one
value that means "nothing found" — which made *"I measured zero"* and
*"I never said"* the same record, on the gate that decides whether
another pass is warranted. Now, with **neither** a count nor a readable
`disposition:`, wrap-up **REFUSES** (exit 1, `YOU STATED NEITHER A COUNT
NOR A DISPOSITION`) rather than terminating on a number nobody supplied —
it stopped being an escalation when `#1137` landed, and this line said
"escalates" for longer than that was true. Either statement ends the chain
honestly, and both are one line: `--skeptic-findings 0` (you looked and
found nothing new) or `disposition: no-further-pass` in your report
frontmatter.

`ng report-init` now seeds **`disposition: TODO`** into every report's
frontmatter, and `report-check` **refuses** until you replace it —
measured on `dev`: a filled report still carrying `TODO` exits 1
(`unreadable in frontmatter — value-not-a-token`, plus the placeholder
rule), and exits 0 once the value is real. So the field is a forcing
function rather than a scaffold, and it applies to **every** report rather
than only to windows that can be identified as skeptics
(`<your-org>/nexus-code#1146`).

The verdict is filed by this wrap-up and nothing else (`ledger: recorded` in its output); read it back with `ng skeptic status <reviewed-window>`, which shows `verdicts=1 standing_verdict=…`.

This logs `skeptic-verdict`, clears the **immediately-reviewed** worker's
pending marker, and applies the recursion decision above. `--skeptic-orig`
is read from the skeptic's own provenance when present (so you usually
need not pass it); pass it explicitly only when wrapping up off-tmux or to
override. A verdict that wants another pass records a delta owed on the
reviewed window instead of a new skeptic; on termination every marker is cleared.

Every mode's wrap-up prints a `CONSEQUENCE:` line stating plainly what
happens next, so no worker is surprised by the gate: `require` → the
window cannot retire until a verdict lands; `auto` → record a decision
now, and if you choose `require` the retire gate applies; `deny` →
proceeding without a skeptic (recorded, no marker).

Ways a skeptic's wrap-up lands on the wrong record (the spawn-time flags are under "The three spawn modes"):

- **A retained skeptic keeps its SPAWN stamp.** Re-tasked to another target,
  pass `--skeptic-target` and `--skeptic-orig` explicitly or the verdict lands
  on the spawn target's ledger; read the ledger line in `--dry-run` first.
  `ng wrap-up <N>` posts to the NEXUS repo: for an issue elsewhere pass
  `--repo` and check the title (`gh api repos/<owner>/<repo>/issues/<N> --jq
  .title`) first.
- **One `DONE` per window, not per round.** A timed-out `ng skeptic close`
  retried in the background after the target re-armed ends the NEW round
  (`await` exits 14, `cause=close`). Check no new arm exists before a retried
  close; a wrapper rc 124 is not a reason to resend.

---

## How a reviewed worker wraps up

Under `require`, or under `auto` after deciding `require`:

```bash
# auto-mode worker that decides a skeptic IS warranted:
ng wrap-up <issue> <report> --repo <owner>/<repo> \
    --skeptic-decision require --skeptic-rationale "touched monitor/ + altered analysis"

# auto-mode worker that decides it is NOT (must still justify):
ng wrap-up <issue> <report> --repo <owner>/<repo> \
    --skeptic-decision deny --skeptic-rationale "one-line README typo, trivially reversible"

# auto-mode worker whose review OF THIS ISSUE already happened (a credible or
# check verdict on this issue, or the orchestrator's `ng skeptic resolve` of
# its arm, is on this window's ledger). `require` would re-arm a finished
# review and `deny` would misstate it (#1889). Bound to the issue (#1893):
ng wrap-up <issue> <report> --repo <owner>/<repo> \
    --skeptic-decision satisfied --skeptic-rationale "CREDIBLE pass, resolved after a report amendment"
```

Cite the subject the skeptic read in `--skeptic-satisfied-by` (the armed artefact,
not your delta report), or wrap-up refuses it and files a redundant spawn-skeptic (#1927).

A `require`-spawned worker needs no decision flag — the skeptic is
mandatory. Then, instead of going idle, **enter the await loop** so the
skeptic's questions reach you and the watcher classifies you
`parked-awaiting-skeptic` (not idle):

```bash
ng skeptic await <your-window>
#   exit 0  → it acked open request(s) (now *.ack.md): read each, answer
#             with `ng skeptic answer <your-window> <req> --file <reply>`
#             (renames → *.answered.md, the signal), then RE-ENTER await.
#   exit 4  → timed out, nothing pending: RE-ENTER await.
#   exit 10 → DONE sentinel: the skeptic closed the channel; stop looping
#             and proceed to retire.
#   exit 14 → ENDED-WITHOUT-VERDICT: closed or released with NO verdict on
#             the ledger for the current arm. Not a review. Do not re-enter;
#             do not claim review; tell the orchestrator if one was expected.
#   exit 15 → NO-ROUND-OPEN: nothing is armed (or the DONE is an old,
#             already-delivered one). Do not loop; a round must be opened.
#   LAUNCH: the Bash tool's run_in_background (it re-invokes you on exit),
#           ending in `exit $rc` (#1161). NOT async-run.sh — it retains the
#           rc and wakes nobody (#1523; "How to run it" above).
```

If you drift idle without re-entering await, a `nudge` (from the
skeptic's `reconcile`) wakes you — and the commonest way to drift idle
is to have launched the await through a launcher that cannot re-invoke
you (`#1523`). You physically cannot retire until the
skeptic returns a verdict (clearing your pending marker) — the
`retire-preflight.sh` gate enforces it.

---

## Config knobs

| Key | Env override | Default | Effect |
|---|---|---|---|
| `monitor.skeptic.max_depth` | `MONITOR_SKEPTIC_MAX_DEPTH` | `3` | Depth cap for skeptics-of-skeptics; passes never count. At it the orchestrator decides. |
| `monitor.skeptic.findings_threshold` | `MONITOR_SKEPTIC_FINDINGS_THRESHOLD` | `1` | New-findings count that (absent suspect/refuted) asks for the skeptic's next pass. Floored at 1. |
| `monitor.skeptic.enforce_auto_decision` | `MONITOR_SKEPTIC_ENFORCE_AUTO_DECISION` | `true` | When on (the default), an `auto`-mode wrap-up *fails* until the worker records a decision. Set false for advisory-only. |
| `monitor.skeptic.await_timeout_seconds` | `MONITOR_SKEPTIC_AWAIT_TIMEOUT_SECONDS` | `900` | Per-call `await` timeout. On timeout `await` exits 4 and the worker re-enters; it bounds a single blocking call (the loop heartbeats throughout). The re-entry happens only if the launch can re-invoke the worker — `run_in_background`, not `async-run.sh` (`#1523`). |
| `monitor.skeptic.await_interval_seconds` | `MONITOR_SKEPTIC_AWAIT_INTERVAL_SECONDS` | `5` | `await` poll interval (also the heartbeat cadence). |
| `monitor.skeptic.await_hang_seconds` | `MONITOR_SKEPTIC_AWAIT_HANG_SECONDS` | `600` | Hang-vs-wait threshold. A parked worker is exempt from idle flagging only while its pending-marker mtime is within this window; a marker stale beyond it lets a genuine hang resurface. |

---

## A stamped window doing worker work

Moved to [reference/channel-internals.md](reference/channel-internals.md#a-stamped-window-doing-worker-work) (<your-org>/nexus-code#1949).

## Action-log events (audit + orchestrator integration)

Moved to [reference/channel-internals.md](reference/channel-internals.md#action-log-events-audit--orchestrator-integration) (<your-org>/nexus-code#1949).

## See also

- `skills/nexus.tmux-spawn` — the three spawn modes at spawn time; when
  to `require` vs `deny`; spawning a skeptic-role worker.
- `skills/nexus.report` — the skeptic decision at wrap-up; the heuristic.
- `skills/nexus.worker-defaults` — the floor every worker reads. It does
  NOT pre-warn an ordinary worker of a skeptic; the await/answer
  mechanics are surfaced at wrap-up (`ng wrap-up` output) and here,
  reached only when a skeptic is actually invoked.
- `<yourlab>.ms-audit`, `matsen/bipartite` — the methodological lineage.
- [reference/reviewing-fixes-and-guards.md](reference/reviewing-fixes-and-guards.md),
  [reference/controls-and-mutants.md](reference/controls-and-mutants.md) —
  reviewing a fix or guard; when a control, kill count or green suite is evidence.
