# nexus.skeptic: gate and settlement

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

### When the gate stays shut on a verdict that DID come back

The marker is removed by exactly **three** writers, and the third is the
repair rather than the ordinary path: a skeptic's `--skeptic-role` wrap-up
(`monitor/ng:5345`) and `skeptic-channel close`
(`skeptic-channel.sh:1375`) are the two that discharge it in the normal
course; **`skeptic-channel resolve` (`skeptic-channel.sh:1618`) is the
audited release** — see "the release is `ng skeptic resolve`" below. If a
verdict exists but neither of the first two ran against the *primary* state
dir, the gate stays shut on its own — `retire-preflight` reports
`safe=0 … required skeptic marker is LIVE` for a window whose verdict you
can read — until someone runs `resolve`. **Do not `rm` the marker**: a guard
whose only visible bypass is hand-deleting it is a guard that trains its own
bypass, which is why `resolve` exists and writes a rationale beside the
record.

**Several rounds can be open on ONE target at once** (<your-org>/<your-nexus>#414).
A round is an open `armed` row on the ledger, one per deliverable (issue, report
path) and keyed by its sha; the pending marker is their AGGREGATE. So parallel
batch skeptics on one window are supported, with three rules: each reviewer
files its verdict with `--skeptic-subject <the report it reviewed>`, which
closes only that round and leaves the marker while any other round is open
(the banner says `open rounds : N other round(s) still open`); its
report-predates-round check is measured against ITS round's arm, not a
sibling's newer one; and `skeptic close` leaves the channel OPEN (no `DONE`, no
release, **exit 16**) only on positive evidence that another round is live: an
open arm armed after the closer's own round's arm and before its verdict, or a
live recorded reviewer other than the closer. An earlier round abandoned by a
sequential re-arm under a new report path is released as before (#1810 F1). `ng skeptic-arm` opening
a sibling round archives only the terminal sentinels and leaves the live
`*.answered.md`. The target retires only when every round is closed: the last
verdict releases the marker, or `ng skeptic resolve` releases them all on the
record (naming the review with `--reviewer` while any edge is live, below). A marker with no ledger is a legacy single round and behaves as before.

**Ask the ledger which kind of "missing" this is before you do anything.**

```zsh
monitor/ng skeptic-evidence <window>     # READ-ONLY; authorises nothing
```

It answers the question the marker cannot: *does a verdict EXIST, could the
bookkeeping match it, and **which verdict is the standing one**?*
`evidence=none` means nobody reviewed the work — get a review.
`evidence=unmatched-subject | no-open-arm | verdict-without-arm |
unmatched-other | ambiguous-arms | rearm-after-close | superseded-verdict |
prior-verdict-other-artefact | attributed` all mean a verdict **was
delivered** and the record cannot match it. There is deliberately **no class** for "supersession
could not be established" — that lives on `superseded=?`, because a
single-winner precedence chain is the wrong shape for a property orthogonal to
the one it ranks: placed high it masks a definite matching answer, placed low it
is unreachable. All of them mean — repair the record, and do **not** file a
`spawn-skeptic` request or push the reviewer, which has already discharged.
`evidence=?` means it could not tell, and asserts nothing in either direction.
`retire-preflight` now carries the same tag in its refusal, so you usually get
the answer without asking. Every class prints the discharge rows that produced
it, so you can check the classification rather than believe it
(<your-org>/nexus-code#1156).

**`superseded=` is the one to read even when another class wins**, and it has
**three** states, because a later verdict row is not automatically a superseding
one:

| `superseded=` | what it means | what to do |
|---|---|---|
| `1` | same issue, **differing** verdicts — a reader taking the cleanly-attributed row gets an answer that no longer holds | **take the later one** |
| `0` | different issues (unrelated **tasks** — neither supersedes the other), or the same verdict recorded twice (a **re-record**) | nothing; the attributed row is fine |
| `?` | an issue field is absent, so the relation **cannot be established** | read both rows before acting on either |

`superseded_why=` names which of those it is, so the judgement is checkable
rather than trusted.

**`0` also covers "the question does not apply", which is why you read
`superseded_why` and not the number.** `sup_state` is computed only when a
cleanly-matched row exists, so a ledger whose verdicts are ALL unmatched cannot
reach `1` or `?` — it falls through to `0`, whose gloss above is "the attributed
row is fine" when `attributed_verdict=-` sits on the same line. Measured over the
64 ledgers in this nexus's live `.state/skeptic/pending` on 2026-08-31: **19**
print `matched=0 superseded=0`, and **14 of those carry a delivered
`standing_verdict`**. Those now read
`superseded_why=no-attributed-row-to-supersede`. The VALUE stays `0` — only `1`
licenses discarding a verdict, and a third value would be a gate change wearing a
wording fix (`<your-org>/nexus-code#1199`). Distinct from `standing_stale`, which
answers whether the standing verdict is about the CURRENT artefact; this answers
whether `superseded` is answering anything at all.

**`standing_stale=` is the other three-valued field, and its `0` is NARROW.**
It answers whether the standing verdict is about the artefact's *current* bytes,
and it is **ledger-internal by design** — it reads `armed` rows, never the file
on disk. So it can only ever see an amendment that was *re-armed*:

| `standing_stale=` | what it means | what to do |
|---|---|---|
| `1` | a later `armed` row names a **different** sha — the standing verdict is about superseded bytes | read the REPORT alongside the ledger; do not treat the verdict as current |
| `0` | a later `armed` row names the **SAME** sha — the artefact was re-hashed at the same path and is unchanged | nothing; the standing verdict is current |
| `?` | **nothing established it** — no later arm at all, no standing verdict, no artefact named, or an unparseable ledger | read the report; `?` is not "fine" |

**A `0` here is a MEASURED currency claim, and only a same-sha re-arm earns
one.** "No arm after the standing verdict" used to print `0`, and that was the
one value it must never print: `ng send` — the transport a re-pin arrives on —
writes neither an arm nor a discharge, so a report **amended in place** and
re-reviewed leaves a ledger byte-identical in shape to a healthy one. Both then
printed `standing_stale=0 standing_stale_why=no-arm-after-the-standing-verdict`:
one line, two opposite realities, with the value that means *checked, and
current* on the case where nothing was checked. It now reads
`standing_stale=? standing_stale_why=no-arm-after-the-standing-verdict-artefact-bytes-not-re-examined`.
`retire-preflight` acts only on `1`, so this is a wording-and-honesty change and
not a gate change (`<your-org>/nexus-code#1199`).

**The `?` arm is DEFENSIVE, not common**, and an earlier revision of this table
said the opposite. It cited `#1146` — which is about the task/`disposition:`
field in report FRONTMATTER, a *different field* from a ledger row’s issue —
and asserted an absent issue was "the common case". Measured on this board:
**0 of 72** `discharged` rows and **0 of 88** `armed` rows lack one. The arm is
still right to exist, because `_skeptic_record_discharge` writes `${issue:--}`
so a wrap-up with no issue produces one by construction; it has simply never
fired on real data here. Cited here because a prevalence claim that measures
zero is exactly the kind of thing a skeptic should refuse to inherit — and this
one was inherited, from me, through a skeptic brief.

**Only `1` licenses "take the later one"** — that instruction *discards a
verdict*, and deciding it from ledger order alone would be window-keyed
newest-wins, the container error `#1156` exists to fix and `#962` forbids. It
can be excluded from the gate and still re-enter through the **prose**, and the
prose is what an operator acts on. Measured on a planted ledger: `credible` on
issue 1156 by `sk-a`, then `suspect` on issue **1200** by `sk-b` — two
unrelated tasks, and an order-only rule told the reader to discard a valid
verdict. And identical verdicts are **not** a supersession: nothing is weaker or
stronger about two identical strings.

Seven ways a delivered verdict goes unmatched. The middle four were all observed
on ONE afternoon, and before this existed each produced a byte-identical
refusal — which is what fired three duplicate `spawn-skeptic` requests (one for
a PR that had already merged) and two pushes at reviewers that had already
discharged:

- **State fork (<your-org>/nexus-code#577).** A skeptic spawned via a
  *secondary clone's* `spawn-worker.sh` used to inherit
  `NEXUS_ROOT=<clone>`, so its spawn record, its require-marker and its
  verdict report all landed in `work/<clone>/monitor/.state` and
  `work/<clone>/reports` — while the marker blocking retirement sat in the
  primary. Now fixed at the source (`spawn-worker.sh` resolves the primary
  root; `ng report-init` pins to the corpus), but an old marker can still
  be sitting there.
- **Re-armed after the fact** (`evidence=rearm-after-close`). A worker re-runs
  `wrap-up … --skeptic-decision require` *after* a verdict already
  returned, opening a round no one will answer.
- **The report was AMENDED after arming** (`evidence=unmatched-subject`). An
  arm names the report's CONTENT HASH; editing the report moves the hash off
  the armed one, and the reviewer's `--skeptic-subject` then recorded
  `asserted-not-armed` — a verdict that names an artefact nobody armed.

  **Pass the PATH and this now attributes** (<your-org>/nexus-code#1156).
  `--skeptic-subject reports/<the report you read>.md` is matched back to the
  arm that named that path on the same issue, and the round closes with detail
  `asserted-path`; the hash you actually held is kept in the row's eighth field
  as the drift evidence. **A bare sha is still a claim about BYTES** and is
  refused exactly as before — so is a path armed on a different issue, and a
  path nobody armed. The class is deliberately not `asserted`: "I read the
  revision that was armed" and "I read a LATER revision of the same
  deliverable" are different facts and this record keeps them apart.
- **Several rounds armed against ONE report path** (`evidence=ambiguous-arms`).
  Three `wrap-up` runs arm three rounds; one discharge could not close three
  arms, so it attributed nothing.

  **This no longer happens for one deliverable** (<your-org>/nexus-code#1156). A
  DELIVERABLE is `(issue, report path)` and the sha says which REVISION of it;
  a later arm on the same deliverable now REPLACES the earlier open arm, so
  three `wrap-up` runs over one report leave one arm and an ordinary verdict
  attributes — **with no flag at all**. Arms on DIFFERENT paths still stay
  distinct and still go ambiguous, which is the honest answer: state cannot say
  which of two artefacts the reviewer saw.
- **A SUPERSEDING verdict** (`evidence=superseded-verdict`, `superseded=1`). Two
  real verdicts from one reviewer on one target. The target landed a fix **while
  the skeptic was still reviewing**; the skeptic re-derived its findings against
  the new head rather than accepting the fix on its description, and amending
  its report to publish that moved the content hash off the arm. Arming happened
  once, against the original report. **The ledger then records the WEAKER first
  verdict as matched and the stronger later one as unmatched.**

  Two discharges for one arm is a **legitimate state, not a duplicate** — and
  note what this costs if left unnamed: it fires precisely *because* the skeptic
  did the harder, more correct thing. A reviewer that ignored the moving head,
  or re-armed and started over, would have recorded cleanly. A bookkeeping layer
  whose failure mode selects **against** the behaviour the protocol wants is a
  design fault, not an accounting gap. `--skeptic-subject <the report path>` on
  the amended report is the clean way to record it, and since
  <your-org>/nexus-code#1156 it ATTRIBUTES rather than landing
  `asserted-not-armed` — the superseding verdict closes the arm and the record
  keeps both hashes. Pass the PATH, not a sha: a sha is a claim about bytes and
  is still matched as one.
- **NOBODY EVER ARMED A SUBJECT** (`evidence=verdict-without-arm`, detail
  `no-arm-on-record`). The armed state has TWO writers and only one of them
  recorded a subject: a worker's `wrap-up --skeptic-decision require` wrote the
  marker AND an `armed` row, while `spawn-worker.sh --skeptic-role` wrote the
  marker ALONE. Its own source says it is "the ONLY thing that restores the
  block" for a second-or-later pass — so every re-validation round, the rounds
  that exist *because* something was already found wrong, armed with nothing the
  ledger could credit. `spawn-worker.sh` now records the arm it establishes,
  against the report the reviewer is POINTED at, via `ng skeptic-arm`.

  Worse, such a verdict used to be DROPPED entirely, so the key reported
  `evidence=none` — *get a review* — for work a reviewer had finished. It is now
  recorded with subject `-`, which authorises nothing. **Do not confuse this with
  `no-open-arm`**, which means a ledger EXISTS and everything on it is
  discharged — the ordinary terminal verdict of a chain that closed cleanly,
  where nothing is owed and no repair is needed. Here nothing ever armed the key,
  and the repair is to the ARM (`<your-org>/nexus-code#1207`, `#1191`).
- **The other ledger.** `$STATE_DIR/obligations` records the same dependency
  separately, and it can hold a **live edge** while the skeptic ledger is fully
  settled (matching hash, `attributed`, verdict recorded). `retire-preflight`
  names this as a `TWO-LEDGER DESYNC` and points at
  `ng obligation settle`/`ng skeptic close` — the fix is to settle the EDGE, not
  to ask for another review.

### Settling the EDGE does not release the CHANNEL

`skeptic-channel.sh close` is the **sole** writer of the `DONE` sentinel, and
`obligations.sh` writes nothing under `skeptic/<task>/` at all.

Do not try to establish that with a census of the `_done_sentinel` accessor —
**the writer does not use it.** `cmd_close` builds `"$dir/DONE"` literally
(`skeptic-channel.sh:1037`); the accessor's only non-comment sites are its own
definition and the READER in `await`. An earlier revision of this section cited
those two as "the writer in `close` and the reader in `await`", which is wrong
about which sites they are — the right total for the wrong reason. Keying on the
sentinel PATH does not rescue it either: the write is `mv -f "$tmp" "$sentinel"`,
so no `DONE` literal appears on the writing line at all. The claim is
behavioural, so it is tested behaviourally — settle a real edge and look for the
file (`test-skeptic-arm-recording.sh`).

So **`ng obligation settle` cannot release a counterpart sitting in `await`**, and
it never could. The two verbs read as interchangeable at the point of use — both
end an obligation, in different ledgers — and settling then walking away leaves
the target looping to its timeout. `settle` now says so on stderr, naming
`ng skeptic close <creditor>` and whether the require-marker is still live.

**And mind the NAME**: a reviewer awaits on its OWN channel, not its target's, so
closing the target releases nothing. `retire-preflight` detects this shape
directly and names the right window (`<your-org>/nexus-code#1190`).

When diagnosing it, note the ordering trap: running `close` *before* `settle`
cannot tell you which of them wrote the sentinel. The answer is structural, not
experimental.

The release is **`ng skeptic resolve <window> --reason "<why>"`** —
orchestrator-only (refused inside a worker), rationale mandatory and
substantive, refuses when there is no marker, appends the reason to
`.<window>.cleared-rationale` beside the marker and logs a
`skeptic-resolve` event. **Never `rm` the marker**: hand-clearing is what
this verb exists to replace, and a guard that trains its own bypass is
worse than no guard.

**A resolve names the review it settles** (`<your-org>/nexus-code#1848`).
- **No obligation edge is live:** `resolve <window>` behaves as above (a
  marker clear or a disposition release).
- **Any edge is live:** it is REFUSED (rc 9). The refusal prints the exact
  command for each live reviewer:
  `ng skeptic resolve <window> --reviewer <w> --reason "…"`.
- **`--reviewer W`** settles ONLY W's edge. While other reviewers are still
  live, the marker, the ledger, the await and any owed-delta record are left
  for them, and `--delta-owed`, `--withdraw-delta` and `--disposition` are
  refused.
- **`--all-reviewers`** settles every live reviewer, deliberately and on the
  record.

Why the edge count was not the test: edges supersede by time. In the
2026-10-16 incident the one live edge belonged to the OTHER reviewer, so the
resolve credited a review its `--reason` was not about. If the review your
`--reason` cites is not among the live reviewers the refusal lists, its edge
is already gone: settle nothing.

It is not a waive. `--skeptic-waive` says *no skeptic was required after
all* and is recorded as a decision about the **requirement**; `resolve`
says *the validation happened, here is where it landed* and is recorded as
a statement about the **evidence**. Waive also only ever clears the marker
of the window whose own wrap-up invokes it, so it structurally cannot
release another window's gate.

The orchestrator picks the mode at spawn time. When in doubt, leave it
unspecified (`auto`) and trust the worker's wrap-up decision — that is
the design's default and its point.

**Enforcement runs BEFORE the GitHub hand-off.** `ng wrap-up` evaluates
the skeptic step *first* — before it uploads the report, posts the link
comment, or rockets the trigger. So a wrap-up the gate refuses (an
undecided `auto` worker under `enforce_auto_decision`, a `require` worker
trying `--skeptic-decision deny`, a worker-context waive) returns early
and announces **nothing** externally, and a retry does **not** double-post.
This is why the undecided-`auto` block needs no pending marker of its
own: under enforcement the wrap-up simply *cannot complete* — there is no
external "done", and with no `wrap-up` action-log event the window has no
completed hand-off for cleanup to act on. The marker is the gate for a
*decided*-`require` result (wrap-up completes, but a skeptic must still
validate); the undecided state is gated by the wrap-up failure itself.
With `enforce_auto_decision` off (advisory), an undecided wrap-up records
`auto-undecided` and proceeds — the documented escape hatch.

### Declining a pass closes THAT chain — `resolve` releases the await too

Decline with `ng skeptic resolve <window> --reason "…" [--disposition]` (or
`ng request reply <id> --status declined`, which calls it), **never** with
`close`: a `DONE` planted on a decline is exactly what a later pass misreads.

**A decline is REFUSED while a skeptic is still live** on the origin
(`<your-org>/nexus-code#1848`; measured on ncbundle29). Declining a duplicate
request discharged a review that was still running. The reply now passes
`--refuse-live-reviewer`, and on its refusal you choose one of two forms:
- `--status spawned --worker <live reviewer>`: the request is covered by the
  review already running, and ITS verdict discharges the gate;
- `--status declined --settle-live-reviewer`: the live review is abandoned on
  purpose, and is settled with the gate.
`resolve` now also writes a `RELEASED` sentinel stamped `kind: resolution`, so
an `await` on that window — live, or re-entered after the marker was already
gone — ends with **exit 14** and the orchestrator's reason instead of waiting
for a reviewer that was never coming (measured twice on 2026-09-17: a declined
depth-2 left the skeptic `working-background` and un-retirable until a separate
`close`). `ng request reply … --status declined --skeptic-resolved` skips
`resolve` by design, so it runs `skeptic-channel.sh release` instead: that verb
ends a WAIT and never a GATE, and it **refuses** (the reply is then refused too,
nothing written) while a marker, an outstanding arm or a live reviewer shows the
review is still PENDING. `ng skeptic status` carries `done_at=`,
`done_delivered=`, `released=` and `marker=` so a `done=1` can no longer hide
that it is hours old and predates the live reviewer.

**Resolve after the record is final.** `retire-preflight` check 1c reads the
target report's frontmatter LIVE, so a report amended after `resolve
--disposition` with `disposition: second-pass` still in it re-arms the gate.
Fix the frontmatter (`disposition: no-further-pass`); do not re-clear the gate.
Resolve only once `ng skeptic-evidence <target>` shows the verdict row with a
real sha and the worker has reported its final edit.

**A skeptic brief names the reviewed REPORT as the subject.** A brief that tells
the skeptic `--skeptic-subject <the brief file>` records `asserted-not-armed`
for every skeptic it spawns (see "The report was AMENDED after arming" above).
Take the subject from the spawn request's `report-path:`.

### A resolution that PROMISES a further review must RECORD it — `--delta-owed`

`ng wrap-up` deliberately does not re-arm a gate the orchestrator resolved
(`#815`: a worker must not be able to reverse a resolution by wrapping up). So a
resolution whose `--reason` says *"a delta review will follow"* promises
something nothing keeps: measured on `killsafe` 2026-09-18, the worker fixed four
kill-direction findings, ran a plain wrap-up, no request was filed, and the
window read *"can retire"* with the fixes never reviewed. When a further review
IS owed, say so as a record:

```bash
ng skeptic resolve <window> --reason "<why round N is settled>" [--disposition] \
    --delta-owed "<what the delta review must cover>"
```

It releases the current wait as before, and additionally: `retire-preflight`
**refuses** while the record stands; the worker's next plain `ng wrap-up`
**arms and files the spawn-skeptic request** (the orchestrator's own recorded
instruction, not the worker reversing anything — `#815` is unchanged for every
resolution without the flag); `release` refuses; a released `await` is told a
delta is owed. The record leaves only by being armed or by an EXPLICIT
`ng skeptic resolve <window> --reason "…" --withdraw-delta` — a resolve carrying
neither flag is refused, because `ng request reply --status declined` calls
`resolve` and a routine decline must not evaporate a promise as a side effect. A
`--reason` that merely READS as a promise gets a loud warning naming the flag.

### A settlement is about a SUBJECT, not a window (#1619)

`#815`'s suppression and the `close` settlement (`#1209`) used to be keyed on the
WINDOW, so round 1's resolution bound every later round: a second round of new
work (new code, a NEW report) wrapped up with `--skeptic-decision require` got
*"ALREADY RESOLVED — NOT RE-ARMING"*, no arm, no request, rc 0 — and a reviewer
spawned by hand then recorded `unmatched-subject`, because the arm it should
attribute to never existed. Both now ask the ledger whether this DELIVERABLE —
`(issue, report path)`, the ledger's own notion (#1156) — was ever armed here:

| wrap-up of… | result |
|---|---|
| a deliverable never armed on this window | **arms** — marker, `armed` row, spawn-skeptic request |
| the same report, same bytes | declines; files ONE `kind=skeptic-rearm-declined` request |
| the same report, amended (the `#815` "write your findings and wrap up" case) | declines the same way — so complying cannot re-block the worker |
| a ledger that cannot say (no subject-bearing arm) | declines as before, and reports it |

The decline keeps rc 0 on purpose (the step runs before the upload, so a
non-zero would refuse the hand-off itself) and is put to the orchestrator as an
adjudication request, one per `(window, sha)` ever — identical re-runs never
re-file. Adjudicate with `ng skeptic-arm` + a spawn, or `ng request ack`.

### The push signal (`kind=spawn-skeptic` request, #545)

Spawning a skeptic is orchestrator work by design — there is no auto-spawn.
Historically the orchestrator learned to spawn only by *polling* the
worker's pane or via the 600s-delayed `orphaned-skeptic-pending` backstop,
so first-pass requires routinely waited minutes (or were missed overnight).
`ng wrap-up` now closes that gap: on a `require`/`required-escalated`
resolution (and when a skeptic recommends a second pass), it files a
`kind=spawn-skeptic` request into the watcher-mediated request inbox
(`monitor/request-channel.sh`), which surfaces in the next watcher emit's
`--- requests ---` section. The request is filed **after** the report
uploads + the link comment posts, so it carries the asset + comment URLs
and the skeptic always has a complete artifact. Filing is **best-effort** —
a failure never fails the wrap-up (the pending marker + orphan backstop
still cover it). The inbox is **on by default** as of #545
(`monitor.requests.enabled: true`; reversible via `config/nexus.yml`).

The request `## Details` carries **pointers** (not inline copies): `issue`
+ `trigger-comment` (the operator's original ask), `report-path` +
`report-asset-url` + `link-comment-url` (**both are SNAPSHOTS pinned when the
request was filed, and are NOT re-pointed if the report is amended and
re-wrapped — `report-path` is the authoritative, current deliverable; read
that**, `<your-org>/nexus-code#1148`), the worker's
`worker-prompt-file` (the orchestrator's spawn brief + woven-in operator
context), `window`/`session-id`, and `depth`/`orig`/`mode`. The
orchestrator composes the skeptic brief from these, spawns
`spawn-worker.sh --skeptic-role`, and the spawn **auto-acks** the request
(join key `request.origin == --skeptic-target`), so it self-clears without
a manual `ng request ack`.

**A WORKER MAY NOT SPAWN ITS OWN SKEPTIC, and this is now ENFORCED
(`<your-org>/nexus-code#1098`).** `spawn-worker.sh --skeptic-role
--skeptic-target <w>` REFUSES with exit 20 when the spawning agent IS
`<w>` — matched on the session id recorded for `<w>`, or on the spawning
window's own `$NEXUS_WORKER_WINDOW`. It was prose here and nowhere else
until a careful worker walked straight through it: on 2026-08-27 a worker
filed a request at 23:43:53 and spawned its own reviewer at 23:44:35, 39 s
before the orchestrator acted on that same request. Two agents reviewed
one target, and one read a mandate written by the party under review. The
hazard is not a wrong answer — the brief that worker wrote was good — it
is an **unexamined region**, and an omission is invisible from inside the
brief that omits it. That is why brief-composition belongs to the
orchestrator, which has the spawn context the worker does not.

If you are a worker and you want review: file `ng request file --origin <your-window> --kind spawn-skeptic --slug <slug> --message '<what to review and why>'` and
stop. If a self-spawn is genuinely intended, it must be loud and audited
the way `GH_IMPERSONATE` is — `NEXUS_SKEPTIC_SELF_SPAWN=1` **plus**
`NEXUS_SKEPTIC_SELF_SPAWN_REASON='<why>'`, both required, recorded in
`monitor/.state/skeptic-self-spawn.log`.

**Is a reviewer already on this? — `live-skeptic-window` (`#771`).** The
request carries a tri-state field so the orchestrator does not have to
reconstruct the answer from tmux by hand:

- `yes: <window> (state=<s>) …` — a reviewer exists. **Re-pin it**; do not
  spawn a duplicate. The incumbent holds an enumeration a fresh skeptic
  would have to rebuild, and a second one starts blind to any findings the
  first has retracted.
- `no (…)` — checked, and nothing is there. The evidence is quoted.
- `unknown (…)` — the probe could not look (no tmux, no window list, no
  `jq`). **Not** the same claim as `no`.

A window counts as live when it is named by either the **spawn record**
(`monitor/.state/windows/<w>.json`, `skeptic_role` + `skeptic_target` — the
authority) **or** the legacy `<target>-skeptic` convention (kept as a union
member, so a window predating the records still counts), **and** a tmux
window of that name exists now, **and** the pane does not positively assert a
dead agent. It used to be the name match *alone* — which **43% of skeptic
windows on the reporting nexus** do not follow (one operator's store, not a
universal rate), so `fig4sk` reviewing `fig4rev` was invisible and four
duplicate requests were filed in twelve minutes. **Wrapped-up is not gone**: an `idle` skeptic is the most
re-pinnable state there is. The field errs toward `yes`, because it never
suppresses the request — a wrong `yes` costs one look at a named window,
while a wrong `no` costs a duplicate reviewer posting into an issue the
operator is reading.

**The orchestrator's say — `deliberate`.** The request carries a
`deliberate` flag so the orchestrator spends attention only when it matters:
- `deliberate: false` — a clean first-pass require. Auto-spawnable
  (rubber-stamp); the orchestrator composes the brief and spawns.
- `deliberate: true` — flagged when a prior skeptic disputed (a second-pass
  recommendation, `depth > 0`) **or** the worker overrode a skeptic
  suggestion via **`--skeptic-contradicted "<what/why>"`** at wrap-up. Here
  the orchestrator reads the prior verdict / the contradiction and decides
  (spawn-with-adjudication, decline, or escalate) rather than
  rubber-stamping — the consensus case where its bigger-picture view is
  wanted. Pass `--skeptic-contradicted` whenever you (the worker) knowingly
  did NOT follow a skeptic's recommendation, so the disagreement is
  arbitrated rather than silently shipped.
