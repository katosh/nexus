---
name: nexus.agent-delivery
description: "Delivering an instruction to another agent and knowing whether it arrived: `ng send`, transports, receipts, the delivery ledger, and when a re-send is safe. Use when sending from a script or adding a transport or harness."
---

# Agent delivery — the harness-neutral contract

**Status.** The contract is implemented by `monitor/send.sh` (`ng send`) against
two harnesses, `claude-code` and — since `<your-org>/nexus-code#1640` — `codex`
(see "The second harness" below). Everything marked *UNVALIDATED* below was
written before the second harness existed and has been re-scoped, not deleted. Those parts are
proposals; the rest is measured. The distinction is kept explicit on purpose —
`<your-org>/nexus-code#1049` exists because a delivery claim was believed without a
receipt, and a spec nobody has built against is the same failure one level up.

Measurements below were taken on `dev` @ `a2cefa2`, Claude Code **2.1.246** —
and **every `path:line` citation below is pinned to `a2cefa2`, not to HEAD.**
Resolve one with `git show a2cefa2:<path> | sed -n '<n>p'`; `a2cefa2` is an
ancestor of `dev`, so it resolves in any clone. Re-verified against that commit
on 2026-09-09: `_idle_probe.sh:1481` is the `$3 == "paste-followup"` match,
`_idle_probe.sh:1964-1967` the four-column compaction, `paste-followup.sh:597-601`
the `isMeta`/`promptSource` classifier. All three have since MOVED (to `:1756`,
`:2239-2241` and `:658-667` at `a3177ef6`) while the constructs are unchanged —
so grep the construct rather than trusting a line against a newer tree.

## Why this exists

An orchestrator must be able to hand an instruction to an agent and find out
whether it arrived. Today there is exactly one way to do that (`paste-followup.sh`,
47 dependent files) and it is welded to tmux + Claude Code's hooks. A nexus that
hosts a second kind of agent — a different harness, in the same board, at the same
time — has no way to address it, and no way for the delivery guard to see it.

The guard is the point. `_idle_unconfirmed_paste_epoch` is what catches a lost
instruction, and it is keyed on a **string in a ledger column**. Anything that
writes a different string is silently exempt. So the danger of adding transports is
not that a new one fails — it is that a new one **succeeds at bypassing the guard**,
and the symptom is an absence.

## 1. Identity — the tmux window name

**An agent is addressed by its tmux window name.** Not a session id, not a pid, not
a socket path. A window name is harness-independent by construction: it is assigned
by the nexus at spawn, it is stable across a respawn, and it is what `pane-state.sh`,
`paste-followup.sh` and `retire-preflight.sh` already key on.

Measured, not assumed: `#1047`/`#1048` merged at `2d32449` ("name a session after
its tmux window, so a respawned orchestrator stays addressable"), and the live
registry agrees — this window is `ngsend` and its Claude Code session record carries
`"name": "ngsend"`.

A conforming harness MUST accept the window name as the address. How it maps that
name onto its own internal handle is the adapter's business.

### The uniqueness boundary — stated, because an undocumented one is a false promise

Moved to [reference/detail.md](reference/detail.md#the-uniqueness-boundary--stated-because-an-undocumented-one-is-a-false-promise) (<your-org>/nexus-code#1949).

## 2. Capability — declared per AGENT, never assumed per nexus

In a mixed nexus the orchestrator may assume **nothing** is universal. The only
universal is what each agent declares.

Capability is resolved by a **harness adapter**, `monitor/harness/<harness>.sh`,
rather than stored in the descriptor. Storing a transport list would let it go stale
the moment a session dies — and a stale capability list is a confident wrong answer,
this workspace's dominant defect class. The adapter is asked at send time.

### The adapter contract

```
monitor/harness/<harness>.sh transports <window>
    → zero or more lines:  <name>\t<invoke>\t<receipt>\t<stamps>
      in PREFERENCE order, most-preferred first.

monitor/harness/<harness>.sh liveness <window> <transport>
    → rc 0  reachable
      rc 1  PROVABLY unreachable   (this is what licenses a fallback)
      rc 2  unknown                (never licenses a fallback)

monitor/harness/<harness>.sh send <window> <transport> <payload-file> <nonce>
    → performs a SHELL-invocable send; exit code per §5.
```

### `invoke` — the distinction that is easy to miss

- **`shell`** — a command a script can exec. **Only these can participate in an
  automatic chain**, because the watcher is a bash process with no tools.
- **`agent`** — reachable only from inside a running agent's own tool loop.
  `ng send` **cannot** invoke it. It can only stamp for it, via `--stamp-only`
  (§3 — the ledger; *not* §4, which is the nonce). A raw in-loop send that
  skips that stamp writes **no ledger row at all**; see §3's exception table.

This is not hypothetical, and it is the single most consequential finding here.
**Claude Code's `SendMessage` is `invoke: agent`.** Measured: `claude --help` at
2.1.246 offers `agents, auth, auto-mode, doctor, gateway, import, install, mcp,
plugin, project, setup-token, ultrareview, update` — **there is no `send` or
`message` subcommand**. The transport exists only as an in-process tool.

The private unix socket in the session registry (`messagingSocketPath`,
`/run/user/<uid>/cc-socks/<pid>.sock`) is *not* the loophole. It waits for the
client to speak first and publishes no frame format; the constants are not
recoverable from the 248 MB native binary (`grep -ao` over it yields the bare
strings `"sendMessage"`/`"SendMessage"` and no protocol). Reverse-engineering a
private IPC to carry production instructions would also be a cc-version-sensitive
surface of the exact kind `skills/nexus.cc-update` exists to police. **Not built,
deliberately.**

### `stamps` — who writes the ledger row

`self` means the transport stamps for itself; `caller` (the default) means
`monitor/send.sh` must stamp before invoking it.

The field exists because the answer is genuinely not uniform, and **the
implementation forced it**: `tmux-paste` runs `paste-followup.sh`, which stamps
before its own send and `die`s if that fails (`#665`). Stamping again in
`send.sh` would put **two rows in an append-only ledger for one send**, and the
watcher takes the max epoch per window — so the second row would move the
attribution instant off the moment the send actually began, which is the
precise false positive `#665` was filed to remove.

**`caller` is the default, and that direction is not arbitrary.** An adapter
that declares nothing gets stamped rather than silently exempted. A missing
field must never be the permissive arm, or the first harness whose author skips
the field re-opens the hole this contract exists to close.

`stamps: self` is legal **only** for a transport that writes the guard key
itself. `send.sh` never passes `--src` to `paste-followup.sh`, so its default
(`paste-followup`) stands.

### `receipt` — and `none` is a legal value

| receipt | meaning |
|---|---|
| `submit-stamp` | the peer wrote `<state>/user-prompt/<window>` = `epoch<TAB>session-id`, advancing past our epoch |
| `harness-ledger` | the peer's own transcript recorded a submission |
| `none` | the transport can produce no evidence of arrival |

**`submit-stamp` is the standard's receipt, and it is already harness-neutral.**
It is written by a *nexus-installed hook*, not by Claude Code: the hooks block
lives in **`monitor/worker-settings.json`** — which every spawn passes as
`claude --settings` (`spawn-worker.sh:21` is the comment that says so, not the
carrier) — and its `UserPromptSubmit` entry runs
`monitor/worker-heartbeat.sh user_prompt`, which writes
`<state-dir>/user-prompt/<window>` (`worker-heartbeat.sh:144`). A new harness
conforms by emitting that one file; it inherits the receipt, the guard and
the confirmation logic for free.

`harness-ledger` is **not** available to a cross-session message, and this was
measured rather than assumed (`#1049` constraint 2, re-verified at `a2cefa2`):
cross-session messages carry `promptSource: system` and `isMeta: true`, and the
classifier at `paste-followup.sh:597-601` rejects both — `select((.isMeta // false)
| not)` and `.promptSource != "system"`. `system` is the same bucket as
`<task-notification>`, so the exclusion is deliberate and not tunable.

**So a non-tmux transport confirms on ONE surface instead of two, and loses
specifically the one `paste-followup.sh` calls authoritative.** Stated here rather
than discovered later.

**`submit-stamp` IS NEVER WRITTEN FOR A QUEUED PASTE, so on that path it is not
a slow receipt — it is an absent one (`<your-org>/nexus-code#1099`).** The file is
written by the receiver's `UserPromptSubmit` hook, and a paste consumed out of
the QUEUE by an already-running turn does not fire it. Measured on two
independent sends in one hour: each window's stamp still read its SPAWN time
long afterwards and the file had never been rewritten, while one receiver had
quoted the pasted text back in its own report. `--check` therefore returned
`unknown` **terminally**, and its own "re-check" instruction named a loop that
could not exit on success. That is the shape this standard warns about
everywhere else: a PROXY (a hook fired) standing in for the PROPERTY (the bytes
reached the agent), sound on the path it was designed against and silently
absent on the path that happens when the board is busy.

**The second receipt — `content-digest`, and it is MESSAGE-scoped.**
`paste-followup.sh` records `digest=` (sha256 over the canonical bytes) in the
epoch-keyed sidecar BEFORE pasting, and `monitor/_submit_evidence.sh`'s
`se_submission_with_digest` matches it in the receiver's own transcript across
BOTH delivery spellings — a `type:"user"` submission and a
`queue-operation`/`enqueue`. The queued path produces the latter, so this
surface answers where `submit-stamp` cannot. `ng send --check` consults it
FIRST, because a hit is evidence about **this message** rather than about the
window (§5.1).

Both receipts need the receiver's SESSION-ID, which `se_session_id_for_window`
reads from `heartbeat/<window>.json`, then `user-prompt/<window>`. The
COORDINATOR has neither: it runs `orchestrator-settings.json`, which installs no
worker-heartbeat hook, so every send to it read `unknown` ("no session-id for
window orchestrator"). Its session-id is in `<state>/orchestrator-session-id`,
pinned every turn by `hooks/orchestrator-session-pin.sh`, and the coordinator
window (`MONITOR_TARGET`, else `monitor.target_window`, else `orchestrator`)
and only it falls back to that pin (<your-org>/nexus-code#1955 item 2). It still
has no `submit-stamp`, so `content-digest` is its one receipt, and a send
checked after more than `SE_TAIL_BYTES` (8 MiB) of its transcript has gone by
reads `unknown`: the orchestrator's transcript is large and fast-growing.

Two boundaries, both declared rather than discovered:

- it exists only for a send that recorded a digest — today, `tmux-paste`. Any
  other transport still confirms on `submit-stamp` alone;
- `enqueue` is **arrival**, not consumption, so a paste that was delivered and
  then CANCELLED out of the queue reads as delivered. There is no discriminator
  in the measured record set: `queue-operation`/`remove` fires for consumption
  and cancellation alike, and no `type:"user"` record is written when a queued
  message is consumed. This is tolerable **because of the licence, not the
  likelihood** — rc 0 and rc 3 permit the same action (no fallback), only rc 4
  licenses one, and no digest verdict can produce rc 4. So a false positive here
  cannot double-deliver; its whole cost is that a caller stops polling a message
  somebody deliberately cancelled.

A digest `no` never licenses a fallback either: it means "these bytes are in no
delivery record over the SCANNED RANGE", which is consistent with a paste
sitting unsent and with reading the wrong transcript. It sharpens the rc-3
diagnostic and changes no verdict.

### `none` is not "fast and silent" — it is ASYNCHRONOUS, and one observed delivery took FIVE MINUTES

Moved to [reference/detail.md](reference/detail.md#none-is-not-fast-and-silent--it-is-asynchronous-and-one-observed-delivery-took-five-minutes) (<your-org>/nexus-code#1949).

## 3. The common ledger — one stamp, one guard

Every delivery attempt **that `monitor/send.sh` carries** — by any transport, on
any harness — writes **one** row to `monitor/.state/machine-input.tsv`:

```
<window>\t<epoch-micros>\t<guard-key>\t<admin>
```

**Column 3 is a SELECTOR, not a label, and conforming writers MUST write the literal
`paste-followup`.** `_idle_unconfirmed_paste_epoch` (`_idle_probe.sh:1481`) matches
`$3 == "paste-followup"` **exactly**; anything else is invisible to the
`paste-unconfirmed` detector. Verified still true at `a2cefa2`.

This is `#1049`'s constraint 3, and under a pluggable design it inverts into the
load-bearing insight: **the guard key is fixed by the ledger writer, not chosen by
the transport.** If each transport picked its own token, every new harness would
have to remember a magic string or patch a matcher — and the one that forgets is
silently exempt, which is exactly the hole this contract exists to close. Because
`monitor/send.sh` writes the column and no transport can override it, the guard's
**VALUE** is structurally inescapable rather than conventionally respected.

### The exception, stated here because this is where the guarantee is made

**"Structurally inescapable" is a claim about the guard key's VALUE, not about
ROW COVERAGE — and the difference is not academic, because the transport that
escapes coverage is the one this contract names as the Claude Code peer's
preferred one.** An `invoke: agent` transport (§2) cannot be executed by a shell
caller at all, so `monitor/send.sh` never carries it and therefore never stamps
for it. Two distinct paths follow, and only one of them lands a row:

| path | row written? |
|---|---|
| `ng send … --transport cc-sendmessage --stamp-only`, then the agent performs the send from its own tool loop | **yes** — but only because the caller *chose* to stamp first |
| a raw agent-to-agent `SendMessage`, issued directly from a tool loop | **NO ROW AT ALL** |

The second path is not exotic; it is what an agent does by default, because
`SendMessage` is simply a tool in its loop and nothing in the loop routes through
`send.sh`. Measured (`skills/nexus.tmux-spawn`): **six `SendMessage`s to a worker
produced zero ledger rows; two `paste-followup.sh` calls to the same worker
produced two.**

So for `invoke: agent` the guard is **conventionally respected after all** — it
holds exactly as far as the sending agent remembers `--stamp-only`. The
consequence is the one `monitor/send.sh`'s header spells out: an unstamped send's
submit reads as **operator input**, the delivery guard never sees it, and the
`paste-unconfirmed` detector cannot fire for a delivery it has no record of.

**The ledger can NAME this gap, per window** (`<your-org>/nexus-code#1368`). An
auditor counting rows for a window read 8 evidenced deliveries against 7 rows and
nearly published "the correction never propagated" — because to a reader, a
missing row and a row a transport never writes are indistinguishable. Ask the
ledger's writer before reading its silence:

```
ng send <window> --ledger-coverage     # rc 0: every declared transport stamps a row
                                       # rc 3: an invoke=agent transport is declared —
                                       #       a MISSING ROW IS NOT EVIDENCE of no send
```

It answers from the same harness descriptor every send reads, one line per
declared transport (`row=yes` / `row=NO-ROW unless … --stamp-only`), and names
which `machine-input.tsv` it is talking about. It is a QUERY, deliberately not a
file beside the rows: coverage is a property of the window's declared transports,
not of any row, so a stored copy would go stale the moment a descriptor changed
and would be an unmanifested per-window surface to `bk_state_refs_unmanifested`
at every retirement.

**And WHICH ledger is not a free choice either** (same issue, reopened). `send.sh`
used to resolve its state dir with a private three-arm resolver ending at its own
script-relative `.state` — so a send from a secondary clone under
`<primary>/work/` stamped the CLONE's ledger: the fail-loud stamp succeeded, the
delivery went out, and the primary's ledger had no row. A fail-loud stamp into
the wrong ledger is a silent failure of the ledger. It now resolves the PRIMARY
through `monitor/_nexus-root.sh`, the one resolver `ng`, `upload-asset.sh` and
`watcher-supervise-tick.sh` share, and EXPORTS the answer as `NEXUS_ROOT` to the
adapter and its children — because the shipped shell transport execs
`paste-followup.sh` (`stamps: self`), which resolves a state dir of its own, and a
send.sh-only fix would have moved the sidecar to the primary while the row still
landed in the clone. Measured both ways by
`monitor/watcher/test-send-ledger-primary.sh`, which runs paste-followup.sh's real
resolver text in the child environment. A missing `_nexus-root.sh` is a refusal,
never a fall-through to the old arm.

**This is a property of `invoke: agent`, not a Claude Code quirk**, so any future
harness whose preferred transport is in-process inherits it. It is why §2 makes
`stamps: caller` the default and why `receipt: none` is a legal declaration: the
contract's honesty depends on a transport declaring what it genuinely cannot do,
rather than on a guarantee stated more broadly than it holds.

The historical name is kept. Renaming it would be a breaking change across the nine
files that match it and buys nothing; read it as *"machine-injected input, subject
to the delivery guard"*.

### Per-send facts go in the epoch-keyed sidecar, NOT in new columns

`monitor/.state/paste-verdicts/<window>.<epoch>`, `key=value` lines:
`digest=`, `outcome=`, `rc=`, and (added here) **`nonce=`** and **`transport=`**.

This placement is forced, and checking it caught a real trap. The ledger's
compaction (`_idle_probe.sh:1964-1967`) rebuilds surviving rows as **exactly four
columns** — `print w, m[w], s[w], a[w]` — so a fifth or sixth column would be
**silently dropped once the ledger passes 200 lines**, i.e. only on a busy board,
which is both the hardest case to reproduce and the one where a lost delivery costs
most. That is the same hazard `#683` documents for column 4 and the same reasoning
`#676` used to put the verdict in a sidecar: **column 4 is a property of the
window's newest machine input; a nonce is a property of one send.** Per-send facts
do not belong in a structure that keeps one row per window.

Consequence: this contract needs **no edit to `_idle_probe.sh`** at all.

## 4. The nonce, and why it is not the double-delivery defence

Moved to [reference/detail.md](reference/detail.md#4-the-nonce-and-why-it-is-not-the-double-delivery-defence) (<your-org>/nexus-code#1949).

## 5. Verdicts

| verdict | rc | scope | meaning |
|---|---|---|---|
| `delivered` | 0 | **the WINDOW** | a receipt was observed — **never merely "the send call returned 0"** |
| `unknown` | 3 | — | neither delivery nor non-delivery established — **chain halts** |
| `not-delivered` | 4 | **the MESSAGE** | established negative — **chain may advance**. Includes a ledger the pre-send probe finds unwritable (a read-only tree, <your-org>/nexus-code#1724): nothing was stamped or sent, and the message says `DEGRADED … NOTHING WAS SENT` and names `SendMessage` as the fallback |
| refused | 1 | — | usage, no such window, dead pane, a stamp that failed AFTER the probe passed, a window with no agent evidence (#1962), or a target pane that runs no claude/codex process (`paste-followup.sh` rc 5, checked before any stamp or byte, <your-org>/nexus-code#2016). `--force-raw` overrides both agent checks |

### The two codes DO NOT share a scope, and an implementer must know which is which

Moved to [reference/detail.md](reference/detail.md#the-two-codes-do-not-share-a-scope-and-an-implementer-must-know-which-is-which) (<your-org>/nexus-code#1949).

## 6. Registration and discovery — never `~/.claude`

An agent is discoverable through the **nexus-owned** descriptor
`monitor/.state/windows/<window>.json`, written by `spawn-worker.sh` at spawn. It
gains one field:

```json
{ "window": "ngsend", "harness": "claude-code", ... }
```

Harness resolution, in order: descriptor `.harness` → config
`monitor.default_harness` → `generic-tmux`.

**Explicitly out of bounds for the standard:** `~/.claude/sessions/*.json`,
`messagingSocketPath`, `peerFeatures`, `peerProtocol`, the transcript layout under
`~/.claude/projects/`. Every one of those is *one harness's implementation* of a
contract point, and belongs in `monitor/harness/claude-code.sh` and nowhere else.
A future reader should be able to grep the nexus for `.claude` and find it only
inside that adapter.

## 7. Graceful degradation — the conclusion varies, the citizenship does not

`generic-tmux` is the **terminal element of every chain**: it reaches anything with
a pane, needs no harness cooperation, and is why the chain always has a last
resort. It declares `receipt: submit-stamp` when the agent's hooks write the stamp
and `receipt: none` otherwise.

An agent that declares no receipt at all is still first-class. It is addressed the
same way, stamped the same way, and guarded the same way. The only thing that
changes is what the orchestrator may **conclude**: sends to it report `unknown`
rather than `delivered`. A no-receipt agent is not second-class; it is an agent
about which less is knowable, and the contract says so out loud instead of
inventing a confirmation.

## 8. Conformance checklist for a new harness

1. Accept the **window name** as the address.
2. Ship `monitor/harness/<name>.sh` implementing `transports` / `liveness` / `send`.
3. Emit the `submit-stamp` (`<state>/user-prompt/<window>`) on accepting input — or
   declare `receipt: none` and accept that sends report `unknown`.
4. Never write column 3 yourself; `monitor/send.sh` owns the guard key. If your
   transport genuinely must stamp (because it stamps before its own send, as
   `paste-followup.sh` does), declare `stamps: self` **and** write the literal
   guard key. Otherwise declare `caller` or nothing.
5. Return rc 1 from `liveness` **only** when unreachability is proven. rc 2 when
   unsure. A wrong rc 1 is what manufactures a double delivery.
6. Keep every harness-specific path inside your adapter.

## The second harness: OpenAI Codex (<your-org>/nexus-code#1640)

`monitor/harness/codex.sh` is the first adapter written against this
contract by someone other than its author's own harness. Measured on
codex-cli 0.156.1, the real TUI on a private tmux server against a mock
backend (`monitor/watcher/test-integration/test-codex-worker-e2e.sh`):

- **Identity (§1)** held unchanged: the window name, recorded as
  `harness: codex` in the descriptor.
- **Receipt (§2)**: `submit-stamp` works with no contract change. Codex's
  own command hooks run `monitor/codex-hook.sh` → `worker-heartbeat.sh`, so
  the stamp comes from the same writer as Claude's. `ng send` → `UNKNOWN`
  (paste-followup cannot read a Codex transcript), then
  `ng send --check --last` → `delivered [receipt=submit-stamp]`.
- **The queued path is better than Claude's.** A paste steered into a
  busy Codex fires `UserPromptSubmit` when Codex consumes it, so the
  §2 `#1099` gap (no stamp for a queued paste) does not exist for Codex.
- **`generic-tmux`'s paste reaches a foreign REPL**: Codex accepted the
  bracketed paste plus Enter, which retires the first item below for this
  one harness.
- **Not used:** `codex queue --thread <id> --message …` is shell-invocable
  but talks to an app-server daemon this nexus does not run; it is
  undeclared because nobody has watched it deliver.

## Sender-side traps

- **A `cc` in a message body delivers nothing**: every party that must act or
  verify gets its own send, in the same turn.
- **Address peers by NAME, never by `uds:` socket path**: after a sandbox
  restart every socket returns ENOENT while the name still resolves.
- **`scope=window content=no` is UNVERIFIED, whatever the rc**: the stamp
  advanced because SOMETHING was submitted (the spawn prompt) while the message
  was absent. Verify important sends in the recipient's transcript (its path
  encodes ITS cwd). rc 0 still forbids a fallback.
- **`ng send` is a raw tmux paste; a TUI reads it as keystrokes** (a paste
  closed the `services` cockpit). `ng pane-state <w>` first on a window you did
  not spawn.
- **Send GRANTS by SendMessage, not `ng send`**: a mid-turn paste surfaces
  inside a tool result, and a careful worker rightly refuses it as injection.
- **A worker's question to the orchestrator is ONE SendMessage** (options plus a
  recommendation), and the worker keeps working on independent steps. Not
  `AskUserQuestion`: the overlay blocks the worker's pane and reads to the
  watcher as awaiting-operator; the watcher relays it as a `blocked_question`
  decision only after a grace period (`docs/operating/watcher.md`, Case W), so
  a SendMessage reaches the orchestrator sooner and leaves the pane usable.
- **Do not supersede a proceed-by-default window you opened.** "Proceed unless
  told STOP" plus a later change races asynchronous delivery. Send "HOLD, do not
  write" first, confirm receipt, then rule; avoid proceed-by-default on
  irreversible writes.
- **Forwarding a request for authorization: quote its scope section** with line
  numbers. The authorizer copies your summary, and whatever it omits drops out.
- **Pane input has no origin signature**: a dialog rejection reading "STOP …
  wait for the user" came from another agent and held work for hours. Check
  `monitor/.state/decisions` for who answered, hold only the rejected action,
  and ask the operator in one line.
- **Operator text typed into a BUSY pane is not a `user` record.** It is stored as
  `type: attachment` / `attachment.type: queued_command` / `origin.kind: human`
  plus `queue-operation` rows; relays arrive as `<pasted_content>` blocks. A
  provenance search over user turns finds nothing and reads as "no operator
  approval": search every record type and cite uuid, timestamp and origin.

## What is UNVALIDATED

- The adapter contract has two implementations plus a generic fallback; the
  second (Codex) needed no contract change, but two harnesses are still a
  small sample, and both deliver through tmux.
- `generic-tmux`'s bracketed paste is exercised against Claude Code and
  Codex panes only.
- Harness resolution precedence is asserted, not exercised against a mixed board.
- The `invoke: agent` latency envelope is ONE observation (~5 min). The regime the
  loss claim describes — roughly 20 concurrent, many-minute subagents — is
  UNMEASURED, and no upper bound on delivery latency has been established.
- Whether a foreign harness can emit the `submit-stamp` at the right instant
  (before its own turn begins) is untested and is the likeliest place this contract
  breaks first.

## Reading order

`monitor/send.sh` is the implementation; `monitor/paste-followup.sh`'s header is
still the authority on the tmux transport itself and on why confirmation is not the
send's return value. `<your-org>/nexus-code#1049` carries the original measurements.
