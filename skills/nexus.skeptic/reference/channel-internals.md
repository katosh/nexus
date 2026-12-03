# nexus.skeptic: channel internals

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

### Notify-delta — waking a *pinned skeptic* that a new round exists

`nudge` wakes a **target** that owes its reviewer an answer. The mirror
direction had nothing, and its absence is `<your-org>/nexus-code#845`:

> A worker that finishes a round parks awaiting its skeptic's verdict.
> Its skeptic — correctly **pinned across rounds** rather than retired —
> idles awaiting a delta **it has not been told exists**. Neither side can
> release the other, and nothing surfaces the pair as blocked.

Both windows are behaving correctly: a worker may not paste into a window
it did not create, and an idle pane observes nothing. Measured: **seven
pairs in one session**, the longest **4h 6m**; then **2h 18m** for
`tmuxwrap`/`sk897` on 2026-08-14, where the orchestrator had explicitly
promised to route the head and did not.

**You almost never run this by hand.** `ng wrap-up` fires it for you: when
a `require` re-arm finds a **live pinned skeptic** for the wrapping window,
it reopens the obligation edge and notifies that reviewer, printing a
`=== PINNED SKEPTIC NOTIFIED ===` block. The spawn-skeptic request is still
filed — this removes the orchestrator from the **critical path** of a pair
that already knows about each other, not from the decision.

```bash
ng skeptic notify-delta <skeptic-window> --target <window> [--round N] \
    [--detail "<what changed>"] [--force] [--min-interval S]
```

Same guards as `nudge`, from the same `_wake_gate` — one gate, two
directions, because a second transcription is how two copies of a rule
drift apart. A reviewer's pane is not more interruptible than a worker's.

**Why this is not "a worker pasting into a window it did not create":** it
is the *tooling* pasting, on the path `nudge` has crossed in the other
direction since it existed (a skeptic nudges a worker whose window it did
not create). The invariant is *no ad-hoc `tmux send-keys` between agents*,
and this honours it — same `paste-followup.sh`, same machine-input stamp,
same audit event. The message is a **notice**, not an instruction: it names
the delta and points at the record, and does not tell the reviewer what to
conclude.

**Failure modes:**

| Situation | What happens |
|---|---|
| No live skeptic | Nothing notified. The spawn request is the whole mechanism, as before. Silent. |
| Could not look (no tmux / no jq / malformed record) | Nothing notified, and it **says so** — `unknown` never collapses into "none" (`#771`). Route by hand. |
| Skeptic pane busy / typing / unresolvable | Deferred (rc 5) with a reason. **The obligation edge is still recorded**, so `retire-preflight` protects the pair even when the wake did not land. |

### Obligations — the record that a pair depends on each other

The notify above breaks the deadlock going forward. The other half of
`#845` is that **nothing could see the dependency at all** — which is how
`sk911` was retired while it still owed `papercuts` a delta re-run, at
`retire-preflight` `safe=1`, with a `window-retain` already logged. The
preflight answers *"is anyone typing"*, not *"does this window still owe
or is it owed something"*.

An **obligation** is a directed edge `DEBTOR owes(kind) CREDITOR` between
two windows. It is opened by the mechanism that already knows the linkage,
so nobody has to remember it:

| Opened by | Edge |
|---|---|
| `spawn-worker.sh --skeptic-role --skeptic-target T` | `<new skeptic>` owes `T` a verdict (and the chain root, when recursive) |
| `ng wrap-up` re-arming a `require` round with a live pinned skeptic | that skeptic owes the target the new round |

| Ended by | How |
|---|---|
| `ng skeptic close <target>` | the protocol's **own** end-of-pairing signal — it already means "the skeptic closed the channel; stop looping and retire", and it releases the target's `await` with exit 10 |
| a **later** reviewer pinned to the same target | supersession — the pairing was handed over, so the earlier reviewer is free |
| the creditor window leaving tmux | a window that does not exist depends on nobody |
| `ng skeptic resolve <target> --reviewer <w> --reason "…"` | an orchestrator adjudicating ONE review as done. It settles only `<w>`'s edge, and is **required** while any edge is live (rc 9 otherwise, `<your-org>/nexus-code#1848`). `--all-reviewers` discharges **every** reviewer of that window deliberately (the old default, `<your-org>/nexus-code#926` F5) |
| `ng obligation settle --debtor <w> --reason "…"` | the audited manual release (reason ≥ 20 chars, on the record). `--creditor <w>` discharges every reviewer of `w` instead |

**A FILED VERDICT DOES NOT END THE PAIRING**, and this is the correction that
`sk926` forced (`<your-org>/nexus-code#926`). The first version settled the edge
on the debtor's first verdict, *and* derived a release from the creditor's
pending marker going absent — which the same verdict clears. So the edge
existed only over `[spawn → first verdict]`, and **the hazard begins exactly
where that interval ends**. Replayed from the recorded action log:

```
08:58:04  skeptic-spawn   sk911 -> papercuts     edge opens
09:19:36  skeptic-verdict sk911 -> papercuts     edge CLOSED here
09:21:21  window-retain   sk911                  <- the retirement
10:41:37  skeptic-spawn   sk911b -> papercuts    a THIRD reviewer needed
```

`papercuts` was still being worked at 10:55. A verdict discharges **one
round**; a retained reviewer is the designated reviewer for the *next* round
too — that is why it is retained rather than retired — so it is owed again the
moment its target pushes a delta, and there is no instant in between at which
destroying it is safe. The verdict is *recorded* on the edge (`ng obligation
show`) and releases nothing.

`retire-preflight` **check 1d** refuses to retire a live debtor.
Default-deny over the edge state: `live` and `unknown` refuse; only the four
states that *positively* assert this reviewer is no longer the one its target
depends on release it.

**The DONE sentinel is matched by CONTENT + INODE**, never by timestamp. Both
`opened_at` and `stat -c %Y` are second-resolution, so a reopen and a close in
the same second are indistinguishable by time — and the readings that
ambiguity must separate are "closed after this round was armed" (release) and
"the previous round's sentinel" (`#469`, do **not** release). A bare `touch`
(a `find -exec touch`, a restore, a filesystem migration) would otherwise
manufacture a release and retire a live reviewer. `close` rewrites the
`closed:` line *and* republishes via `mktemp` + `mv -f`, so a genuine close
changes both; two closes inside one second are still caught by the inode, and
a recycled inode is still caught by the content.

```bash
ng obligation pairs                  # who is waiting on whom, right now
ng obligation list --debtor <w>      # what this window owes, and in what state
ng obligation gate  <w>              # the predicate check 1d asks
ng obligation settle --debtor <w> --reason "<why this reviewer is no longer owed>"
ng skeptic close <target>            # the ordinary ending — do this, not settle
```

**Retiring a reviewer now needs the pairing closed first.** That is a workflow
change and it is the intended one: the protocol has always told the final
skeptic to `close` the channel, nothing checked it, and the check is what makes
the instruction real — exactly as check 1b made `require` real.

**It stays silent on healthy pairs**, which is what keeps it from being
disabled by whoever is under time pressure. It fires only when somebody is
retiring a *debtor*; a parked target with a working skeptic never reaches
it, and every ordinary ending releases it automatically.

**A `window-retain` is not an obligation.** A retain is a note about one
window; an obligation is a relation between two. `retire-preflight` reads
the second and not the first, deliberately — that is why the retain logged
for `sk911` did not save it.

### Parked-awaiting-skeptic — the watcher exemption

A worker parked in `await` is legitimately waiting, not idle and not
hung. Two facts make this safe:

- **It reads `busy`.** A worker blocked in the `await` Bash call shows
  the running-tool spinner, so `pane-state.sh` reports `busy` and the
  idle detector skips it.
- **The watcher exempts it explicitly.** Each `await` poll refreshes the
  worker's `skeptic-pending` marker mtime. The watcher's idle probe
  (`_idle_probe.sh`) treats a worker with a **live** marker (exists AND
  refreshed within `monitor.skeptic.await_hang_seconds`, default 600 s)
  as **`parked-awaiting-skeptic`**: exempt from `idle-too-long` and
  `no-wrap-up` flagging, and surfaced as its own informational row in the
  workspace snapshot so the orchestrator can see parked workers. A marker
  gone **stale** (the `await` died, or the worker never entered the loop)
  lapses the exemption, so a genuine hang resurfaces through normal idle
  classification — that mtime boundary is the hang-vs-wait threshold.

This reuses the **existing** pending marker (the same one `ng wrap-up`
writes for a `require` gate and `retire-preflight.sh` blocks a close on)
— no new pane-state taxonomy. **Scope note:** the watcher auto-respawns
only the orchestrator; worker windows are never auto-respawned on
staleness — they are flagged, and the orchestrator acts. So this
idle-flag exemption plus the retire-preflight marker gate is the complete
worker-side hardening; there is no separate worker staleness-respawn path.

`parked-awaiting-skeptic` is a first-class node in the worker-lifecycle
state machine — see the graph and classifications table in
[`docs/reference/worker-states.md`](../../docs/reference/worker-states.md)
(transitions: `wrapped` → `parked_skeptic` on a `require` wrap-up →
`retired_task` once a verdict clears the marker) and the orchestrator's
do-not-close handling in [`skills/nexus.window-cleanup`](../nexus.window-cleanup/SKILL.md).

### Operational gotchas when driving skeptics

Four traps that repeatedly cost idle worker-hours:

- **The `pending/<name>` marker is the authoritative "parked" signal — a
  busy pane is NOT.** A `require`/`auto` worker that wrapped can enter a
  periodic re-check/await loop whose pane reads `state=busy` with a long
  running timer (`✻ Worked 1h18m`) — indistinguishable from a worker
  still researching, and it suppresses the clean `parked-skeptic`
  transition emit. So on **every wake**, glance at `ls -A
  monitor/.state/skeptic/pending/` *before* trusting a busy timer: a
  marker present ⇒ the worker wrapped and is waiting for you to spawn its
  skeptic — spawn it now; a genuinely-researching worker has no marker.

- **Verify a skeptic WINDOW actually exists — by its ROLE RECORD, never by its
  NAME.** On a `parked-awaiting-skeptic`, do not trust the "skeptic reviewing"
  emit alone — ask `monitor/ng skeptic window <worker>`, which reads the spawn
  provenance records (`skeptic_role` / `skeptic_target`, written by
  `spawn-worker.sh`) and then checks each named window against tmux by exact
  name. Exit 0 = a recorded skeptic window is live; 1 = the records positively
  show none live; 3 = could not tell (treat as doubt, not as "none"). Do NOT
  `grep skeptic` over `tmux list-windows`: a window NAME is not a field, the
  launcher's convention is `<target>sk`, and measured 2026-09-15 that predicate
  could not see **151 of 613** recorded skeptic windows — every recent one —
  and its false "none" prescribes a DUPLICATE spawn (<your-org>/nexus-code#1536).
  If a `skeptic-request` is logged but no
  window exists (pre-#545 sessions could log the request without filing
  the spawn-skeptic channel; the orphan backstop is 600 s), spawn it
  manually — `--skeptic-role` **requires** a real `-p` prompt file **and a
  real `-r` report. `-r` is the only thing that gives the arm a SUBJECT**
  (<your-org>/nexus-code#1251): without it `spawn-worker.sh` writes the marker
  alone and appends no `armed` row, the verdict lands `no-arm-on-record`, and
  nothing later can repair it — the ledger is append-only and that class is
  terminal, so the only repairable moment is this one. This recipe is the
  RECURSIVE shape, where `spawn-worker.sh` is the ONLY writer of the arm:
  ```bash
  ./monitor/spawn-worker.sh -n <w>-skeptic -c <worker-workdir> \
    -p <skeptic-prompt-file> -r <the-report-the-skeptic-must-read> \
    --skeptic-role --skeptic-target <w> \
    --skeptic-orig <w> \
    --skeptic-subject <what-it-reviews>   # e.g. proj#275 — see below
  ```
  **Pass `--skeptic-subject` whenever the target has more than one review in
  flight** (`<your-org>/nexus-code#1849`). It is recorded on the reviewer's
  obligation edge. Two edges that both carry one supersede only for the SAME
  subject, so a second reviewer of a different PR can no longer void the
  first one's edge mid-review. Without subjects, a later reviewer supersedes
  only one that has already filed a verdict.
  Omit `--model` — the skeptic then inherits the `model` pin in
  `monitor/worker-settings.json`, so it tracks the operator's current
  default instead of a hardcoded id that goes stale on every release.

- **A skeptic that reached a verdict but ENDED ITS TURN before wrap-up.**
  The watcher flags `<skeptic> idle … WITHOUT wrap-up`. Read the pane
  first: a reached verdict + a "now close / wait then close" plan with no
  spinner and no running `Monitor` ⇒ **stalled** — nudge it through the
  sequence (`report-init → reconcile → ng wrap-up … --skeptic-role
  --skeptic-verdict <v> --skeptic-findings <n> → ng skeptic close
  <target>`). A live `✻ …ing · Monitor still running` ⇒ it's re-deriving
  async (good rigor) — let it finish, do not nudge.

- **A skeptic-channel answer misattributes as an operator submit.** When a
  parked worker answers the skeptic's question, the prompt-submit surfaces
  as a `UserPromptSubmit` the attribution logic can't tell from a real
  operator paste — the window hardens to `operator-engaged (src=submit)`
  and `retire-preflight.sh` returns `safe=0`. That gate is **correct to
  refuse** — do not force-kill. When the window is verifiably done
  (wrapped + credible verdict + channel closed), clear it with the
  *designed* release, not a kill: `monitor/ng engaged-done --window <w>`
  → preflight immediately returns `safe=1`. And if you drove the skeptic
  **externally** (spawned/closed it yourself rather than through the
  worker's channel), the worker's await loop waits on its own channel
  forever — paste an explicit RELEASE (`paste-followup <worker>`:
  "skeptic already ran, verdict `<v>`, closed — STOP the await loop, do
  not re-enter, end your turn") or it re-enters indefinitely and re-pins
  `safe=0` each pass.

---

### The recursive skeptic sees the WHOLE chain — and breaks ties

**When it exists (<your-org>/nexus-code#2039).** Only on pushback: the party
the prior skeptic reviewed rejected its points or overruled it on many of
them (`--skeptic-contradicted`, from either side). A prior skeptic that merely
wants more makes its own next pass. The recursive skeptic is skeptical of the
prior skeptic: it checks that each change and request it pressed was
beneficial, so it is never a supporter recruited for that skeptic's side.

A second-or-later skeptic is **not** there merely to grade the prior
skeptic. It validates the **entire chain**: **(a)** the original
worker's deliverable + report **and** **(b)** the prior skeptic's
critique. Both are read cold, from files. The chain root travels forward
as `--skeptic-orig <original-worker-window>`: the first skeptic's target
*is* the original deliverable (so `orig` defaults to `--skeptic-target`),
and `ng wrap-up`'s recursive spawn command threads `--skeptic-orig`
forward so every later pass still points at the true original. `ng wrap-up`
emits the spawn command pre-filled with both windows and the
whole-chain / tie-break briefing.

**It may question BOTH parties.** The comms channel is per-window, so a
recursive skeptic opens a channel to **each**:
`ng skeptic ask <original-worker> …` and `ng skeptic ask <prior-skeptic> …`.
Both are kept **parked-and-reachable** for it: when a pass recommends a
second pass, `ng wrap-up` keeps the original worker's `skeptic-pending`
marker **live** (it does not lapse mid-chain) and directs the prior
skeptic to enter `await` on its own window — so the next skeptic can
interrogate either. (If a party has nonetheless already retired, the
recursive skeptic proceeds from the artifact and notes it could not
reach them — graceful, not blocking.)

**It adjudicates disagreements — it breaks the tie in an "argument."**
When the original worker and the prior skeptic disagree on a point, the
recursive skeptic's job is to **resolve it with a reasoned verdict** —
*worker-right* / *skeptic-right* / *both-wrong* / *needs-more* — citing
the exact evidence (`file:line`, a log line, a commit SHA) that settles
it. It is the adjudicator of the chain, not a third opinion stacked on
the pile. This adjudication does **not** lift the depth cap: the chain is
still bounded by `max_depth`; at the cap, a persistent disagreement goes
to the **orchestrator**, which routes it to an agent or project that can
settle it or, in most cases, involves the operator.

**Channel-close discipline across the chain.** Only the **final** skeptic
(the one whose verdict terminates the chain) closes the original worker's
channel (`ng skeptic close <original-worker>`), releasing it to retire. A
skeptic that recommends a further pass must **leave the original worker's
channel open** — closing it early would retire the worker before the next
skeptic can question it. At chain termination (`credible`/no-new-issues,
or escalation at the cap), `ng wrap-up` clears the original worker's
marker for you; each skeptic still `close`s every channel **it** opened.

---

## A stamped window doing worker work

The skeptic role is derived from the window's **provenance record**
(`skeptic_role: true`), and a window is stamped for its **lifetime**, not
for one task. A retained skeptic that later authors a patch therefore
hits the role gate on a wrap-up that is not a verdict at all.

**Do not invent a verdict to get past it.** If the window authored the
work being wrapped up, any verdict it supplies is a self-review written
against another window's markers — and downstream it is indistinguishable
from an independent clearance, which is precisely what this protocol
exists to prevent. Say the true thing instead
(`<your-org>/nexus-code#879`):

```bash
ng wrap-up <issue> <report> --repo <owner>/<repo> \
    --not-a-skeptic-verdict "<what non-skeptic work this window did>"
```

It runs the **ordinary worker wrap-up** from there — so your own work
gets the normal skeptic decision for its spawn mode — and records
`skeptic-role-not-asserted` with your reason. The reason is mandatory and
must be substantive (>=20 chars), the `GH_IMPERSONATE_REASON` shape: an
opt-out nobody has to justify is a way to dodge an obligation.

It **discharges nothing** — not the stamped target's marker, and not
**your own**. If you still owe a verdict you still owe it, that target
stays blocked, and so do you; file it separately with a
`--skeptic-role --skeptic-verdict <v>` wrap-up. When a producer branch
would have cleared your own marker (spawn mode `deny`, an explicit
`--skeptic-decision deny`, or an operator waive) the removal is
suppressed and wrap-up prints `SKEPTIC MARKER KEPT`, because an opt-out
is a statement about *this hand-off*, not a release of a *pending
obligation* (`<your-org>/nexus-code#879` F1 — this paragraph asserted the
right behaviour before the code implemented it). The flag is mutually
exclusive with `--skeptic-role` and `--skeptic-verdict`, and refused
outright on a window that was never stamped.

---

## Action-log events (audit + orchestrator integration)

All written to `monitor/.state/action-log.jsonl`:

- `skeptic-request` — a skeptic is required for `target-window` at `depth`.
- `skeptic-spawn` — a skeptic was dispatched (`window` reviews `target-window`).
- `skeptic-verdict` — a verdict landed (`verdict`, `target-window`,
  `findings-stated`, and `findings` only when a count was supplied — `#881`).
- `skeptic-decision` — an `auto`/`deny`/`waived` decision was recorded.
- `skeptic-role-not-asserted` — a skeptic-STAMPED window wrapped up
  ORDINARY WORKER WORK via `--not-a-skeptic-verdict` (`reason` is
  mandatory). See "A stamped window doing worker work" below.
- `skeptic-escalate` — issues persist at the depth cap; operator needed.
- `skeptic-nudge` — a worker was nudged about pending requests.

The `skeptic-pending` markers under `monitor/.state/skeptic/pending/`
are the orchestrator's gate: a window with a pending marker has produced
a result that has **not yet** been validated. The gate is **enforced in
code**, not merely advisory — `monitor/retire-preflight.sh` (the
mandatory synchronous pre-kill check, see `skills/nexus.window-cleanup`)
returns

```
safe=0 window=<w> pane=<state> reason=required skeptic marker is LIVE — refusing kill; if a verdict exists, use `ng skeptic resolve <window> --reason …`
```

— `retire-preflight.sh:emit()` formats `safe=%s window=%s pane=%s reason=%s`,
and this reason carries one further suffix when the ledger can be read:
` | evidence=<class>: …` from `_sk_ev_clause` (empty when the class cannot be
established, so do not match on it). While a marker is live, so the orchestrator cannot retire the window until
a skeptic returns a verdict (clearing the marker), an operator waives, or
`ng skeptic resolve` releases it on the record.

**One carve-out, and it is the one that lets a kill through.** An
**ORPHANED** marker — `_idle_skeptic_orphaned` says no live skeptic past
the grace — does **not** block: `retire-preflight` notes it on *stderr*
(so the single stdout verdict stays authoritative), prints the
`ng skeptic-evidence` class, and **falls through**. So "physically cannot
retire" holds for a live pairing, not unconditionally. When that note says
`ledger evidence: none`, the kill is about to STRAND the required
validation — read it before proceeding.

---
