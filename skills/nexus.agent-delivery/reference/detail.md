# nexus.agent-delivery: detail

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

### The uniqueness boundary — stated, because an undocumented one is a false promise

This contract makes the window name the address, so it owes you a statement of
where that address is guaranteed unique. **It is unique among LIVE tmux windows in
THIS nexus, and nowhere wider.** `monitor/spawn-worker.sh` enforces exactly that,
refusing a colliding name with **exit 7**.

**A transport whose address space is wider MUST disambiguate, and `cc-sendmessage`
is such a transport.** A retired window frees its name — deliberately, and
`#73` D2 built structural support for reusing it — but the harness's peer set has
included those retired names, surfaced as the operator's sessions on other
machines. Measured 2026-08-27: **13 addressable peers against 8 live windows**, one
of them `fig4e-skeptic`, a retired nexus name that a fresh `-n fig4e-skeptic` would
have re-issued. The name would then denote two entries at once.

**The residual check is an ORCHESTRATOR obligation, not a script's, and that is a
capability fact rather than a preference.** The peer list is available to an AGENT;
there is no command `spawn-worker.sh` could run to enumerate it. So the script does
what it can see — it refuses a live collision, and since `#1081` it also NOTES when
the name has been used in this nexus before, reading the durable
`monitor/.state/windows/<key>.json` records rather than the ~20 live windows. It
warns rather than refusing, because refusing every previously-used name would break
the supported recycle workflow.

**And that check is only as durable as the surface it reads.** Its first version
keyed solely on `monitor/.state/windows/<key>.json` — which is a member of
`BK_RETIRE_SURFACES`, so `ng retire-window`, the verb this workspace tells the
orchestrator to PREFER, **deletes it**. Coverage would have shrunk exactly as
operators adopted the preferred verb, and a properly retired name would read as one
never used. It now keys on `monitor/.state/action-log.jsonl` first, which is
append-only and not a retire surface, with the `windows/` record as a second
witness. Verified: the retired name `fig4e-skeptic` has 6 action-log entries and is
caught.

The residual boundary is still real and is worth stating plainly rather than
implying it away: **the log is the record of THIS nexus.** A name that was never
spawned here — an agent registered by another operator, a session on another
machine — leaves no trace in it, so the local check cannot see that half of the
address space at all. That is the same gap the orchestrator obligation below
covers, and it is why the obligation is not optional.

Before relying on a recycled name as a delivery address, the orchestrator MUST
enumerate peers and confirm exactly **one** row bears it. **READ-ONLY**: rows that
are the operator's own sessions on other machines are enumerable but MUST NOT be
messaged.

**What is still unmeasured**, and it is one experiment: how the harness RESOLVES an
ambiguous name — refuse, prompt, or silently pick one. Its own documentation says a
bare name is insufficient when two rows share it, which suggests it fails loud; if
that holds, the impact is a REFUSED delivery rather than a MISDIRECTED one. Nobody
has constructed the collision between two entries they own and watched it resolve.
Until someone does, treat a duplicate as capable of misdirecting.

Note the gap is not constant. Re-measured 2026-09-01 on this nexus: **18 addressable
peers, 20 live windows, and the set difference in the hazardous direction was
EMPTY** — every addressable peer was a live window, with `orchestrator` and
`services` live but not addressable (the harmless direction). So the collision is
constructible but not always present, and a spot check that finds no gap has
established nothing about another moment.

### `none` is not "fast and silent" — it is ASYNCHRONOUS, and one observed delivery took FIVE MINUTES

`none` says the transport produces no evidence of arrival. It is read as though
it also said the send is *prompt* — so a sender waits, sees nothing, and
concludes the message was dropped. **That conclusion is unfalsifiable from the
sender's side, because an in-flight message and a lost one are the same absence**
(`<your-org>/nexus-code#1272`). This is the workspace's dominant defect class
arriving in the delivery path: silence used as a proxy for a negative.

Measured, one observation: a probe sent at 14:16 returned `success:true` with a
`msg_id` and **arrived at 14:21** — roughly five minutes and several intervening
turns later. Not lost. Queued.

**NO UPPER BOUND IS CLAIMED, and the five minutes must not be read as one.**
It is a single observation of a single delivery, not a distribution, not a
ceiling, and not a timeout to wait out. What it establishes is a lower bound on
how wrong "I saw nothing, therefore it was lost" can be — nothing more. A sender
that needs to KNOW must use a transport with a receipt (§2), not a longer wait.

**It is also the more parsimonious explanation for a loss claim already on this
board.** A report alleged a lossy subagent channel — *"all 20 subagent final
outputs failed to reach the parent"*. Twenty results that were merely SLOW
present exactly as twenty that were LOST, and nothing in the sender's view
separates them.

An attempted reproduction of the loss claim found **14 of 14 subagent final
outputs delivered inline, zero losses**, across 1-call/~6 s probes, an 8-wide
single-message fan-out, and two 80 s / 26-tool-call probes. So duration does not
detach a subagent into a lost-output path **at 80 s**.

**The reported regime — roughly 20 concurrent, many-minute subagents — is
UNTESTED. This is not a refutation of the loss claim; it is a competing simpler
mechanism that has to be excluded before loss is concluded.** Stated in that
direction on purpose: "14/14 delivered" over a smaller, shorter population is a
claim about the population measured, exactly as a green is a claim about the
tree tested.

Two corrections, both of which INVERT the natural reading and are the reason
this is worth writing down rather than filing as a latency note:

- **`success:true` DOES discriminate a reachable recipient.** A fabricated name
  returns `success:false`; a near-miss returns `success:false` with a
  did-you-mean. There is **no silent-accept path**, and an earlier inference of
  manufactured success was wrong. So the send-time answer is real information —
  about EXISTENCE.
- **The reachable set is WIDER than the system-reminder roster.** Absence from
  that listing is **not** evidence of non-existence, and the fuzzy-match
  suggester leaks the names of unrostered peers. A sender that treats the roster
  as the address space will refuse to address agents it can in fact reach.

**Existence validation at send time is NOT a delivery receipt.** The two answer
different questions — "is there someone at this address" versus "did these bytes
arrive" — and conflating them is how `success:true` gets read as delivery. That
is exactly the `none` class doing what it says: this transport's receipt is
`none`, and a truthful `success:true` does not change that.

The standing direction, unchanged: either surface a receipt, or document the
envelope so that *"I saw nothing"* is not read as *"it was lost"*. This section
is the second, and it is the weaker of the two.

### The two codes DO NOT share a scope, and an implementer must know which is which

**`rc 4` is message-scoped. `rc 0` is not — it is a property of the window's LAST SUBMISSION.**
Read that asymmetry before relying on either.

The receipt surface is `<state>/user-prompt/<window>`: one epoch per **window**. Any submission
after our epoch satisfies it, so with two outstanding nonces on one window and **one** actual
submit, `--check` reports `delivered` for **both**. Measured. One of those two messages was
never delivered and its sender is told it was — and the line even names the nonce
(`delivered … (nonce %s)`), implying a message-scoped confirmation it does not have.

This is **structural, not incidental**: §4 records that the nonce is not injected into the
payload, so the receipt surface genuinely cannot tell two messages apart. Closing it means
changing the message format, which this contract deliberately declines. It is written down
rather than fixed.

**Which direction it fails matters, and it is the safe one for the hazard this contract is
built around.** `rc 0` *stops* a fallback, so it cannot manufacture a double delivery. It
produces the opposite error — a message silently lost while its sender believes it arrived.
That is real, and it is the other half of `#1049`'s origin class, but it is not the failure the
exclusivity rule exists to prevent.

**So the class "answer about the MESSAGE, not the window" is half-closed**, and a conforming
implementation must not assume otherwise: treat `rc 0` **from the submit-stamp** as *"this
window submitted something after your send"*, and `rc 4` as *"the transport that carried YOUR
message is provably unreachable"*.

**§5.1 — the OTHER half is now closed for any send carrying a content digest
(`<your-org>/nexus-code#1099`).** `--check` asks `content-digest` (§2) before the
submit-stamp, and a hit there IS message-scoped: sha256 over the exact canonical
bytes cannot be satisfied by unrelated content, so it answers the question the
caller asked rather than a question about the window. The paragraph above still
holds verbatim for every send WITHOUT a digest, and for a digest that answers
`no` or `unknown`. When the stamp advances but the digest says the bytes are
absent, `--check` still exits 0 — the licence ("stop; do not fall back") is
correct under either reading — and says so on stderr, so the two-nonce hazard
above is visible rather than silent.

The residual gap is unchanged in shape: a harness whose transport records no
digest still needs an identifier the receiver echoes, which this contract does
not yet define.

**A caller-supplied `--transport` is a claim, never evidence.** `--check` refuses it when it
disagrees with the recorded carrier, and reports `unknown` when no carrier was recorded at all —
otherwise a named-but-unverified transport that happened to be dead would yield `rc 4` asserting
`the CARRYING transport <x>` about something nothing established had carried anything.

`ng send` reports the per-transport trail and the final verdict, and never reports a
verdict stronger than what it established.

**That last clause is enforced, not merely asserted.** A `shell` transport that
declares `receipt: none` and returns 0 reports **`unknown`**, not `delivered` —
because `none` means *this transport can produce no evidence of arrival*, and rc 0
then says only that the send call returned. This is the clause a second harness
exercises first, and the implementation shipped violating it: `receipt` was parsed,
plumbed and printed in a diagnostic, and never reached the verdict. Latent for the
one existing harness, live with the first new one — i.e. the moment the standard
starts being used. A contract whose only implementation cannot violate it has not
been tested.

`--check` is scoped the same way: it answers about the **carrying** transport, so
its rc 4 means *that* carrier is provably unreachable, not that something the agent
declares is.

## 4. The nonce, and why it is not the double-delivery defence

Every send carries a nonce, recorded in the epoch-keyed sidecar. It makes "did
this agent get instruction X twice?" answerable after the fact, and it is the
key `--check` uses to find the send it is polling for.

**The nonce is recoverable after the fact; losing it is not a reason to re-send**
(`<your-org>/nexus-code#1367`). `UNKNOWN` is the NORMAL outcome on a busy board
(7 of 8 measured UNKNOWNs had in fact been delivered), and the nonce was printed
on stdout alone — the stream a broadcast loop does not capture and a verdict-line
`grep` discards. With no nonce there was no way to resolve the UNKNOWN, and the
path of least resistance from "I cannot check" was "send again": the issue's own
author did exactly that within the hour of filing it. The sidecar had recorded
the nonce since `#1049`; nothing read it back. Now:

```
ng send <window> --check --last      # the NEWEST ng-send record on that window, nonce read back
ng send <window> --list              # every record, newest first: epoch= time= nonce= transport= outcome=
ng send <window> --check --nonce <hex>
```

`--last` selects the newest record that CARRIES a nonce; a direct
`paste-followup.sh` paste writes a sidecar without one, and `--last` says so on
stderr when such a record is newer. Neither flag sends anything — resolving an
`UNKNOWN` must never become a fallback, and every `UNKNOWN` line `send.sh` prints
now says "Do NOT re-send" beside the two `--check` forms.

**As implemented it is an AUDIT key and nothing more, and that limit is worth
stating plainly.** The nonce is **not** injected into the payload, so the
receiving agent never sees it and **receiver-side dedupe is not available
today**. Adding it to the payload is possible for `tmux-paste` and would change
the bytes the agent reads, which is a decision about message format rather than
about delivery — deliberately not taken here.

So the nonce is **not** the double-delivery defence, and must not be described
as one. Receiver-side dedupe would need receiver cooperation a foreign harness
may not offer, which is why the actual defence is structural and needs nothing
from the receiver at all:

> ### The exclusivity rule
> **Advance to the next transport ONLY on an ESTABLISHED negative. On `unknown`,
> STOP and report `unknown`. A fallback fires on a proven non-delivery, never on an
> absent confirmation.**

A negative is established two ways, and only two:

1. the transport's own receipt reports an established negative (for `tmux-paste`,
   `paste-followup.sh` rc **4** — Enter retried, budget elapsed, session completely
   inert); or
2. the transport's **liveness probe** returns rc 1, *provably unreachable*.

Everything else — including a send that returned success — is `unknown`, and
`unknown` never chains.

**The rule is scoped to a MESSAGE, not to an agent — and getting that wrong is
how a correct rule still produces a double delivery.** "Is a fallback licensed?"
must be asked of **the transport that carried this message**, never of the
transports an agent happens to declare. `ng send --check` shipped asking the
second question: it probed every declared transport and licensed a fallback when
*any* was provably dead, including one that never carried the send. The sidecar
recorded `transport=` and the check discarded it. Measured end-to-end against a
real live socket: carrier `cc-sendmessage` **live**, sibling `tmux-paste`
**PROVEN-DEAD**, verdict `not-delivered` — a false established negative, licensing
a second copy of a message still in flight.

The rule itself was never breached; the hazard arrived through a helper answering
a question about the wrong noun. **A guard scoped to the wrong noun is not a
weaker guard — it is a guard on something else.** So: record the carrier at stamp
time, read it back when judging, and when it was not recorded report `unknown`
rather than probing whatever is to hand. An explicit transport may NAME the
recorded carrier; it may never replace it.

This is what makes the fallback safe without receiver cooperation, and it is why
`#1049`'s `success:true` measurement matters so much: a send to a **SIGKILLed** peer
returned `success:true` with a `msg_id` and no receipt, ~3 minutes after the kill.
Under this rule that outcome is `unknown` and the chain **halts**, rather than
pasting a second copy of an instruction that may yet arrive.

**The cost is honest and must not be papered over:** a transport with no receipt and
no liveness probe can never license a fallback, so a chain that begins with one is
useless. That is not a defect in the rule — it is the rule making a real limitation
visible instead of trading it for a double execution. A duplicated instruction has
produced duplicate comments and duplicate commits on this board; a fallback whose
failure mode is double execution is strictly worse than the single-transport status
quo it means to improve.

**Where the liveness probe pays for itself.** For `claude-code`, a zero-byte
`connect()` to the session's `messagingSocketPath` distinguishes live from dead
*without knowing the protocol*: measured on this host, pids 18555 and 35683 (dead
sessions) both give `ECONNREFUSED`, while the live pid 27835 accepts. That converts
the `success:true` case above from `unknown` into an established negative, which is
what lets an `agent`-invoked SendMessage safely fall back to a paste. Single
measurement class, one harness, and the standard does not depend on it — an adapter
that cannot answer returns rc 2 and simply never chains.
