# nexus.worker-defaults: design

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## What this skill is for

The single source of truth for the executable rules every nexus
worker must follow regardless of task shape. Editing the
`## Worker floor` section below propagates to every subsequent
spawn through the launcher; no per-spawn boilerplate to update.

The floor stays tight (~6 bullets) and **executable**: a worker
can act on every line without consulting another skill. Anything
that needs deeper prose (verb tables, push-author-verify, fetch-
asset, the Infrastructure Issues feedback loop, the slug
convention) lives in `nexus.bot` / `nexus.report` and is consulted
**only when the floor is insufficient** for the case at hand.

**Design principle (context engineering).** Every token in the
floor is prepended to EVERY worker prompt, ahead of the worker's
actual task, and spends the model's finite "attention budget"
whether or not the worker ever needs it — and irrelevant
front-loaded instructions measurably degrade accuracy, not just
token count (Anthropic, *Effective context engineering for AI
agents*, 2025; Chroma, *Context Rot*, 2025; Anthropic, *Best
practices for Claude Code* — "bloated CLAUDE.md files cause Claude
to ignore your actual instructions"). So a rule earns its place in
the floor only if it is **generally relevant to every worker** AND
either cheap or load-bearing-with-no-hookable-trigger. A rule that
only matters at a specific command (self-matching `pkill`, a
wrong-clone `git push`, a `gh` write, an async launch, a poisoning
asset URL) is delivered **just-in-time** by a hook that fires at
that command — the same progressive-disclosure pattern
`ng wrap-up` already uses to carry report + skeptic guidance at
wrap time rather than front-loading it. See `## Just-in-time hooks`
below for the mechanisms and `reports/nexus-code-workerfloor_*.md`
for the full taxonomy + research.

**Worked example of that split — the force-push rule
(<your-org>/nexus-code#835).** The floor used to say *"never
force-push"*, flat. That contradicted the merge gate, which
*requires* a rebase onto the current base before merge: a
`pull_request` run is computed against a merge ref built at run
creation, and `rerun-failed-jobs` reuses that same stale ref — so a
later green can describe a base that has moved, and rebasing onto the
current base makes the push non-fast-forward.

**Do not say "only a new head re-evaluates" — that was REFUTED by
experiment.** The merge ref is **demand-triggered**: `refs/pull/N/merge`
is recomputed when something asks GitHub for the PR's mergeability, and
not otherwise. Measured: two refs sat stale for **26 and 36 hours**
across many base advances, while one refreshed to the base's current tip
**within two minutes of a single `GET /pulls/{n}`** and an untouched
control did not move. (A model, not a mechanism: a `GET` has since been
measured refreshing `mergeable` while the ref's base stayed put, n=2 —
see `monitor/_merge_ref_base.sh` and `#923` before leaning on "one GET
refreshes it".) Two consequences, and the second is the sharp one:
"it has been a while, it must have refreshed" is false; and **querying
the PR refreshes it, so the act of checking changes what you are
checking.** Never read a green, then query the PR, then treat that green
as describing what you just queried. Safe order: **GET the PR** to force
the refresh, **then create a new run**, **then enumerate** it. `#823` merged on a green
computed against a stale merge ref and turned `dev` red. The floor
now carries only the **boundary** (shared branch vs your own PR
branch, one sentence); the checkable precondition, the
`--force-with-lease` caveat, and the merge-ref rationale live in the
`force-push` rows of `bash-footgun-patterns.conf`, delivered by
`bash-footgun-guard.sh` at the instant the worker runs `git push`.
Don't restore the blanket ban here: it reads as correct, and it
tells every worker to refuse a rebase the merge gate demands.

**And do not re-key the boundary on AUTHORSHIP.** The first version of
this rule shipped `git log --format='%an' origin/dev..HEAD | sort -u`
as the precondition, glossed as "if this lists only you, no other agent
has commits here". That is **false in this workspace, and this very
floor is why** — it mandates *"`git commit` / `git push` use your
identity"*, so every agent commits as the operator and the author check
can never see a sibling. Measured on a purpose-built two-agent branch,
it returned one name and read SAFE while a sibling's commit sat on the
branch; the force-push then destroyed that commit and its file.
`--force-with-lease` did **not** save it, because the lease is satisfied
by the very `git fetch` that rebasing onto current `dev` requires.
The boundary must key on the **property** — commits on the remote you
would destroy. Caught by the `#835` skeptic pass; it is the workspace's
dominant defect class (a proxy asserted in place of the property)
re-instantiated inside the fix.

**And the property check must FAIL CLOSED, which the first correction
did not.** Shipped as prose — *"`git fetch origin <branch>`, then
`git log --oneline <branch>..origin/<branch>`"* — it was right whenever
it could look and **silently safe whenever it could not**. Three states
print empty: the branch is not on the remote yet, the fetch **failed**,
or the tracking ref is stale because the fetch was skipped. The first
two are byte-identical at the terminal (same empty stdout, same
`rc 128`), so the failure renders as the clearance. It is now one
command that fetches and compares together and cannot be half-run —
`monitor/force-push-check.sh`, exit codes `0` safe / `1` UNSAFE / `2`
REFUSED / `3` no such remote branch, mirroring `guards-for-diff.sh`'s
`#803` shape where "could not check" and "nothing found" are separate
codes and neither is a pass.

**And its `1` is a claim to reconcile, not a verdict to obey**
(`#835`, `#898`). The check matches commits by patch-id, so a rebase
whose replay needed conflict resolution, a content-changing `--amend`,
and a rebase that flattens a merge all report UNSAFE — byte-identical
to a real loss — while destroying nothing. The `force-push` conf rows
now say so at the push, name the per-file patch-id reconciliation
that separates the two, and mark the one PERMANENT `2` (a multi-URL
remote, `#930`) with its per-URL next step. The posture is not
weakened: a false UNSAFE costs one reconciliation, a false SAFE costs
a sibling their commit.

**And it must compare the ref the push MOVES, not `HEAD`** — the third
correction, and a false SAFE rather than a refusal. A push updates
`refs/heads/<dst>` on the remote from `<src>` locally, and neither is
necessarily the checked-out branch. Measured: local `feature` lacking a
sibling commit while HEAD sat on `integration` which contained it
printed `SAFE rc 0`, and the push then reported `(forced update)` with
the sibling gone. The script now resolves `<branch>` / `<src>:<dst>` /
`push.default` the way git does, and refuses (never guesses) for
`matching`, `nothing`, and a detached HEAD with no ref given.

**And a fourth: it compared the wrong REMOTE.** `remote.pushDefault` and
`branch.<n>.pushRemote` select the push remote; the check assumed
`origin`, said SAFE, and the push destroyed a commit on the other remote.

Four false clearances on four distinct axes — authorship, cannot-tell-
failure-from-clearance, wrong ref, wrong remote — and **every one found
by BUILDING the failing case, never by reading the code**. The diagnosis
that ended it is not any of the four fixes: each round was
**re-implementing a piece of git's own push-target resolution**, and that
surface (`push.default`, `remote.pushDefault`, `branch.<n>.remote`,
`branch.<n>.merge`, `branch.<n>.pushRemote`, explicit refspecs, `+`
markers, `--all`, `--mirror`, per-remote push refspecs) is larger than
anyone enumerates in advance. Fixing one axis per round only relocates
the hole.

So the check now **asks git instead of modelling it** —
`git push --dry-run --porcelain --force <your args>` reports exactly
which refs move on which remote, authoritative by construction because it
IS the resolution. That deleted the class rather than adding a fifth
axis, and as a side effect multi-ref pushes became answerable instead of
refused.

Two transferable rules: **an answer you cannot vouch for must not look
like a good one**, and **when a check keeps re-deriving something a tool
already computes, stop deriving and ask the tool.**
