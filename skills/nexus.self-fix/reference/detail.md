# nexus.self-fix: detail

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## Cross-fork pings (`nexus-fork` topic) — legacy

> **Heads-up — partly obsolete after the asset-repo cutover.** With
> the canonical implementation living at `<your-org>/nexus-code` (every
> operator clones the same repo; `git pull` fans out updates), most
> "propagate this fix to sibling forks" cases now collapse to a
> single PR on `<your-org>/nexus-code`. The topic-discovery path below
> applies to legacy forks that still hold their own copy of the
> implementation, and to per-operator asset+issue repos when an
> operator-specific fix needs sibling-operator awareness.

When a fix in one nexus fork should be propagated to siblings (a bug
that affects every fork's watcher, a doc correction in a shared
skill), enumerate live forks via the `nexus-fork` GitHub topic that
each fork maintainer tags their repo with:

```bash
gh search repos topic:nexus-fork org:<your-org> --json fullName,description
```

This uses **bare `gh`** under the caller's user PAT, not the bot
token: bot installation tokens are scoped per-fork and don't see
sibling forks they aren't installed on. Topic search is read-only
metadata and works for any logged-in user.

For each fork the fix applies to, ping the maintainer in the PR or
issue body:

```
cc @<maintainer> (`<owner>/<repo>`)
```

Listing the repo in backticks alongside the mention disambiguates
multi-fork pings and avoids GitHub's `#N` auto-link surprises if a
number ever creeps in. New forks must run
`gh repo edit <your-org>/<user>-nexus --add-topic nexus-fork` once to
appear in the lookup; see `monitor/BOT_ADMIN_GUIDE.md` step 14.

## Cross-fork PR body convention (for the future `ng propagate` verb)

When opening a cross-fork PR via `ng propagate <PR>`, the PR body on
each target fork should differ from the upstream PR's body. Lead with
a simple, non-technical explanation aimed at the fork's maintainer
(who may not be deep in nexus internals):

```
## What this does for your fork

[1-2 plain-English sentences: this PR brings <fix> from upstream nexus.
 Merging it means <user-visible consequence>. No action required after
 merge beyond the standard `git pull` — the version-aware watcher
 self-restarts onto the new code.]

## Upstream PR

Full technical detail and discussion: <upstream PR URL>.

## What changed (one-line summary per file)

[terse table of file paths + change kind, no implementation depth]
```

Tone: "what merging this does for you" first; "how it works" linked,
not embedded. The upstream PR body is for nexus developers; the
cross-fork PR body is for fork maintainers who want the fix without
becoming nexus-internals experts.

The `ng propagate` verb does not exist yet — this convention is
documented now so the eventual implementation has a target.

## The axis your harness cannot reach — a guard can be INERT and green

**A guard whose answer depends on a property of the ENVIRONMENT that no test
harness reproduces does not fail as a red test. It fails as a confident, allowed,
EMPTY answer, in production only** (<your-org>/nexus-code#1497, #1498).

The measured instance. `monitor/assert-shims-wrapped.sh` probes shim
reachability by spawning `$SHELL -lic` under `timeout`. GNU `timeout` puts the
child in a new — therefore **background** — process group, and an interactive
shell in a background pgrp cannot make progress against the controlling
terminal. That needs a **controlling tty**, and a tmux pane always has one.

**THE FORM OF THE FAILURE IS SHELL-DEPENDENT, and that decides whether the
bound works at all.** Read from `/proc/<pid>/status` rather than inferred:

| `$SHELL` | what happens | does the bound end it? |
|---|---|---|
| zsh 5.4.2 | **SPINS** — `stat=R`, `pcpu=100` for the whole bound. `SigBlk` `0x380000` blocks TSTP/TTIN/TTOU, so `tcsetpgrp` errors instead of stopping and zsh retries | yes — no handlers, so SIGTERM kills it. 40 s, empty surface, **one core pinned per spawn** |
| bash 4.4 | **STOPS** — `SigIgn` `0x280004` **ignores SIGTTOU**, so the stop is **SIGTTIN** | **NO. Never returns.** |

**The bash row is why `-k` is load-bearing rather than tidy.** bash *catches*
SIGTERM (`SigCgt` bit 14), and a caught signal cannot be delivered to a stopped
process. Measured directly: after `kill -TERM` the child is still `T` with
`ShdPnd: 0000000000004000` — the TERM **pending and undelivered**; `kill -CONT`
only lets it re-stop; **only SIGKILL ends it**. So a bare `timeout` has *no
bound at all* on a bash host — one such pair was observed here at **4909 s
against a 10 s bound, 491x** — and `$SHELL` is what selects which mode a given
operator gets. `setsid` cures both by removing the controlling terminal.

**Do not write this class up as "SIGTTOU".** That was the first account, it was
published, and bash's own `SigIgn` refutes it. Read the dispositions.

Measured 2026-09-10 on node03, the guard run inside a real tmux pane:

| | dev `b87192b9` | with the #1498 fix |
|---|---|---|
| orchestrator launcher shape | 42149 ms, **5** `did not resolve at all (empty)` | 3135 ms, 0 |
| worker launcher shape | 44092 ms, **5** | 3064 ms, 0 |

**`rc 0` in every cell.** The guard degraded to allow — correctly, by design —
so nothing downstream disagreed. **The failure is not the 13x; it is the 5 → 0.**
For weeks the guard burned 42 s on every spawn and vouched for a surface it had
never resolved. That is worse than a guard that refuses and worse than no guard,
because both of those are visible.

**Why no suite caught it.** Swept `git ls-files` (903 files) for pty creation —
`openpty|forkpty|posix_openpt|command -v script|SCRIPT_BIN|socat…pty`: **0 hits
at `b87192b9`, 6 at the fix.** No harness in this repo could create a controlling
tty, so the axis was unreachable by construction. Not overlooked — unreachable.

**What to do when you write or review a guard here:**

- **Name the environment properties your probe's answer depends on** — a
  controlling tty, an interactive shell, a real `$HOME`, network, a writable
  tree, a process-group placement — and say for each whether your suite
  reproduces it. An axis you cannot reach is an axis to DECLARE, not to assume
  benign.
- **A degrade-to-allow arm needs a test that pins the ALLOW, not just the
  return.** #1498's own kill-path case asserted `rc != 124` (came back fast) and
  not `rc == 0` (came back permissive) — and the guard exits `1` and `79` on its
  refusal paths, so the case passed on a refusal. The property that makes a
  bounded probe safe is *which verdict* it degrades to.
- **A latency is an observable.** If a guard's cost is documented anywhere, the
  figure is a claim: `_lib.sh` carried "a ~1.7 s window … dominated by
  `assert-shims-wrapped.sh` (~2.2 s)" — a whole smaller than the part said to
  dominate it, ~25x off, and visible as wrong without measuring anything. A
  budget sized against a stale figure fires on healthy runs
  (`NEXUS_SPAWN_TRUST_VERIFY_SECONDS=20` against a 42 s guard), and an alarm that
  always fires is an instrument with no signal.
- **Give the sweep a positive control before you believe its zero.** The sweep
  above returned 0 on BOTH trees on the first attempt, because it keyed on a
  literal `script -qfc` and the fixture uses `$SCRIPT_BIN`. A "no test does X"
  claim needs a tree that DOES X to prove the instrument can see it.
