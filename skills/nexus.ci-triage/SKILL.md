---
description: "A PR's CI went red and you do not yet know whether the base or your diff caused it: check dev in isolation (CI builds the merge ref), in a unique worktree, and read the failing lint's offender list."
---

# nexus.ci-triage — is `dev` broken, or is it me?

TRIGGER when: a PR's CI is red and you have not yet established whose
red it is; you are about to read your own diff looking for the cause;
you are about to run a suite "at the base" to compare; a lint has gone
red and you are counting its output lines.

The rule this skill exists to enforce lives in the workspace
`CLAUDE.md` under "When CI goes red"; this is the recipe and the
measured detail behind it.

**CI runs only for `main`** (since 2026-11-19, CI budget): a PR to `dev` has
no CI, so the red you are triaging is on a promotion PR (`dev` into `main`)
or a `workflow_dispatch` run. On a promotion PR the "base" is `main`, and the
suspects are the `dev` merges since the last promotion: bisect them with the
recipe below, using a merge sha in place of `origin/dev`. Policy:
`skills/nexus.self-fix/reference/merge-and-ci-policy.md`.

## First move, before you read your own diff

CI builds the **merge ref**, so every open PR inherits whatever is
broken on the base. A red at your head is a claim about `base + yours`;
it says nothing about the part you did not vary. Hold your diff
constant, vary the base, and the question answers itself.

```zsh
WT=$(mktemp -u -d /tmp/devcheck.XXXXXX)                       # UNIQUE per caller — never a fixed path
git worktree add --detach "$WT" origin/dev || return 1        # CHECK THE RC — see below
bash "$WT"/monitor/watcher/test-<the-failing-suite>.sh < /dev/null
git worktree remove --force "$WT"
```

### The path is unique and the rc is checked, and both are load-bearing

`<your-org>/nexus-code#1215`. This recipe once named `/tmp/devcheck`
literally, and **a fixed path in guidance that many agents read is a
coupling mechanism** — it re-couples exactly the agents the
clone-isolation rule just separated. Measured, two repos and one fixed
path:

    agent 1: git worktree add --detach /tmp/devcheck  -> rc 0, tree created
    agent 2: git worktree add --detach /tmp/devcheck  -> rc 128 "already exists"
    agent 2: bash /tmp/devcheck/…/test-X.sh           -> ran AGENT ONE's TREE

`git worktree add` does NOT silently clobber — it REFUSES, loudly, at rc
128. That is why this is not the same defect as an `rsync` into a shared
directory, and it is also exactly why it bit: the recipe was three lines
with **no rc check anywhere**, so the loud failure went unread and the
next line measured another agent's tree at another agent's ref. The
status that matters is not the status anything tests.

The DIRECTION is the worst available for a recipe whose entire purpose
is to answer *"is `dev` broken, or is it me?"*: a wrong answer sends a
worker into another agent's code, which is the outcome the recipe exists
to prevent. (A foreign repo cannot destroy the owner's worktree —
`git worktree remove` from the wrong repo refuses at rc 128, *"is not a
working tree"* — so the cleanup line is safe; it is the measurement that
is not.)

**The general rule, worth more than the fix:** any path a piece of
guidance hands to EVERY reader must be unique per caller, or the
guidance is a coupling mechanism. Isolation that stops at the repository
boundary is not isolation. Banners, READMEs and `CLAUDE.md` snippets are
precisely the surfaces that get copied into many briefs at once.

### A worktree, NOT `git checkout origin/dev`

Not a style preference. Checking `dev` out in the main clone is the
operation the workspace `CLAUDE.md` bans, because the watcher sources
its helpers once at startup and a swapped-out `monitor/watcher/_*.sh`
breaks `snapshot_github` SILENTLY. A worktree also needs no stash, which
removes a second failure: `git stash -u` on a CLEAN tree creates no
entry, so a closing `git stash pop` exits 1.

If you only need to READ a file at another ref rather than run a suite,
`git show "${ref}:${path}"` is cheaper and touches nothing — braced, per
the zsh history-modifier entry.

### `git worktree add` has no `-q` on every git — state the BOUNDARY

Measured across every git installed on the reporting host: `-q` is
rejected ONLY at **2.17.1** (exit 129, and NO worktree is created); it
is accepted at 2.23.0, 2.28.0, 2.32.0, 2.33.1, 2.36.0 and 2.38.1. Say
the boundary rather than the bare fact — passing it under a loaded
`git/2.2x+` module creates the worktree silently, and a reader who hits
that concludes the guidance is wrong, which is worse than no guidance
because it discredits its neighbours.

Which way that cuts: CI's runner has a newer git, so **CI cannot catch
this**, and a suite asserting the rejection unconditionally would be
green on one host and red everywhere else.

## The remedy narrows the tested population

`<your-org>/nexus-code#1150`. A worktree contains neither GITIGNORED nor
UNTRACKED files, so the population you test is not the population your
suite runs against at home, and nothing errors. Measured on git 2.17.1,
a planted repo with one file of each kind at the SAME commit:
`tracked.txt` `clone=YES worktree=YES`; a gitignored
`reports/ignored_fixture.txt` `clone=YES worktree=NO`; an untracked
`untracked_fixture.txt` `clone=YES worktree=NO`.

The `WORKTREE-BLIND-SPOT` block in `CLAUDE.md` carries the guard and the
positive control. Run them BEFORE you read any absence — this is not
ceremony. `#1150`'s own author passed a `-q` that does not exist at that
host's default git, so the worktree was never created and both probes
duly reported the files "absent" from a directory that did not exist: a
perfect false zero, produced while writing up false zeroes, caught only
by a HEAD cross-check. It reproduced while the entry was being drafted,
from a different mistake with an identical signature (a fixture whose
`git commit` never ran) — the TRACKED positive control then read
`clone=YES worktree=NO` too, which is exactly what a positive control is
for and the only reason the run was thrown away rather than believed.

### The witness pair, and why it is a pair

One test is fixture-marked against a GITIGNORED data directory and SKIPS
in a worktree, so a real regression there is unobservable. A second
FAILS only in a worktree, for want of UNTRACKED vendored assets. One
gitignored, one untracked, opposite directions — which is what stops
*"just add the data"* being a rebuttal. (The two node IDs are on
`#1150`; they name tests in another project.)

**The dangerous direction is the SKIP, not the failure.** A
fixture-gated test whose data is gitignored skips in BOTH arms, so it
cannot fail at base and cannot be seen to STOP failing — it leaves the
population rather than turning red, and its absence reads as stability.

### A matching total is not evidence

Same repo, same ref, two instruments: `45P/70F/4S/11E` in a worktree
against `48P/70F/1S/11E` in a clone — the F column MATCHES while
membership differs by one each way, one test swapped out and one swapped
in. A reader comparing totals concludes stability and stops; that
reading was published and corrected. **Diff the failing-ID SETS.** It is
the repo's own *"a number that reconciles because its errors cancel is
not verified"* rule arriving in the verification INSTRUMENT rather than
in the code under test.

Where known reds exist, the gate is SUBSET: the failing set must lie inside
that environment's known-red set. When the reds are timeouts near a ceiling
the failing set is drawn from a pool, so two sets that merely DIFFER are
near-worthless from one pair of runs; the shape that IS evidence is
NESTING (the PR's set a strict subset of the base's). Otherwise re-run, or
narrow to the one suite on both refs.

### The HEAD guard is necessary and NOT sufficient

`<your-org>/nexus-code#1228`. A worktree carrying a LEFTOVER MUTATION
PLANT passes it — found by an agent in its OWN verification worktrees:
two carried unreverted plants from a run lost to a session limit, `HEAD`
matched, the guard passed, and the trees were not the ref. The DIRECTION
is what makes it expensive rather than merely possible: **a leftover
plant pushes toward KEEP-OPEN, and KEEP-OPEN is the prior.** An error
that disagrees with your expectation gets investigated; one that agrees
with it gets published.

`#1228` proposed `git -C WT rev-parse 'HEAD^{tree}'` as the better
remedy. Measured, it is the WEAKER one and does not catch the reported
case. Four plants, one fixture, git 2.17.1:

| plant in WT | `HEAD` equal | `HEAD^{tree}` equal | `status --porcelain` | …`--ignored` |
|---|---|---|---|---|
| uncommitted edit | passes | **passes** | FIRES | FIRES |
| committed | FIRES | FIRES | passes | passes |
| into a GITIGNORED path | passes | passes | **passes** | **FIRES** |
| empty commit, same tree | FIRES | passes | passes | passes |

`HEAD^{tree}` is a pure function of `HEAD`, so wherever `HEAD` matches
its tree matches **by construction** — it can add nothing to a HEAD
check, and row 4 shows it is strictly more PERMISSIVE. The line that
earns its place is `status --porcelain --ignored` **in the WORKTREE**,
which asks a different question from `--ignored` in the SOURCE tree. Row
3 is the one to fear: a plant into a gitignored fixture or `reports/`
path is invisible to `HEAD`, to the tree object, AND to a plain
`status --porcelain` — and gitignored data is exactly what this section
is otherwise about.

**So:** if the suite you are about to run has fixture-gated or
asset-dependent tests, run it in a fresh CLONE and copy the gitignored
data in — or say plainly that those rows are unmeasured.

## Inheriting a red is the NORMAL case

Measured, 2026-08-08, three-for-three on one night:

| red at my head | `dev` in isolation | whose |
|---|---|---|
| `test-early-exit-reader-manifest.sh` | green | **mine** — a new `\| head` under `pipefail` |
| `test-ambient-shell-option-scope.sh` | **red** (49/1) | `#823`'s broadened recogniser |
| `test-summary-honesty-manifest.sh` | **red** | `#827`'s three unrecorded suites |

Two of three were inherited, and reading the diff first would have sent
a worker into another agent's code both times.

That night was not special. `<your-org>/nexus-code#829` is a `dev-red
hotfix` opening "`dev` has been RED on `tests` since `5feba193` (the
`#823` merge) — **six of six** unit-suite bands"; `#841` is a second,
independent `dev-red hotfix`, for `#827`'s three unrecorded suites.
Every PR open across either window inherited a red it did not cause. The
point is not the count, which keeps growing — it is that checking the
base first is the DEFAULT move rather than a last resort.

## Two corollaries that cost real time

- **`ci-signal` green is NOT merge clearance, and this is observed, not
  asserted.** At head `18ec3dca`, `ci-signal` concluded `success` while
  `tests` concluded `failure` in the same run set. Enumerate the bands
  independently; `ci-signal`'s own log says it is not a clearance.
- **`gh pr checks` rc 0 is NOT a green either, and a PR body edit is enough
  to produce it** (`<your-org>/nexus-code#1885`). `tests.yml` takes the `edited`
  event, every job is skipped for a body or title edit, and that skipped run is
  the NEWEST at the head, so `gh pr checks` reads it. Measured on `#1883`: rc 0
  while the real `tests` run at the same head was `in_progress`. Gate on the
  runs at the head sha: `ng ci-attempts <PR#>`, or merge with
  `ng pr merge <n>`, which asks it right before the PUT by default
  (`<your-org>/nexus-code#1889`; opting out takes `--no-verify-ci <reason>`,
  which is recorded in the action log).
- **Do not enumerate the bands by hand — `ng ci-attempts <sha|branch|PR#>`
  exists for it.** `gh run list` and the check-runs API return only the LATEST
  attempt, so a band that concluded `failure` and was re-run to `success` at the
  SAME sha is byte-identical to one that passed first time. Its exit vocabulary
  is wider than the four you will meet most — read `monitor/ci-head-attempts.sh`'s
  own header rather than this sentence — but those four are `0` first-pass green,
  `5` a live red, `6` a green that REPLACED a red at the same sha, and, given a
  PR number, `4` for a band that should have gated the change and carries NO
  verdict, including the partial case where every run that DID happen is green.
  `3` is the one that is not a verdict at all: still running.
  It also prints, in its `Merge-ref base: VERIFIED` block, the full
  base sha the green was computed against (`monitor/_merge_ref_base.sh`), which
  is what `ng pr merge --base-sha` consumes: a green is a claim about a
  base+head PAIR, and the base half is the half that moves under you.
- **A failing lint names its offenders — read the LIST, not the count.**
  `test-ambient-shell-option-scope` printed three paths; two were its
  own planted positive-control FIXTURES and one was the real tree
  offender. Counting them made one problem look like three.
  Independently hit and written up by a different worker on a different
  night (`#829`, "exactly ONE test file, exactly ONE assertion, exactly
  ONE real-tree offender"). Same lint, same trap, twice.
- **A job's conclusion is set by whichever STEP ended it.** A `cancelled`
  cell whose log ended `… 458 tests; 0 failed` was reported "8 suites never
  ran". Where `monitor/slow-band-known-red.tsv` tolerates reds, a job
  `success` says nothing about one test. Read the runner's total line and
  the known-red file AT THAT SHA (`git show <sha>:…`).
- **A red only in CI: suspect an ambient variable first.** Window-keyed
  tools refuse when `NEXUS_WORKER_WINDOW` is unset (CI never sets it), and a
  helper discarding stderr reads the refusal as an empty answer. Reproduce
  with `env -u NEXUS_WORKER_WINDOW -u NEXUS_ASYNC_RUN_WINDOW` and no tmux.
- **`guards-for-diff` green is not PR-CI green.** After every push to a PR
  into `main` run `ng ci-attempts <PR>` and classify each failing job from its log: RUNNER (no
  test ran), INHERITED (red on `dev` alone) or MINE.
- **Merged-tree coverage: enumerate the workflows the merge EVENT fired.**
  A `dev` merge fires none. `cc-harness.yml` has no `push:` trigger, so a
  `main` merge runs `tests` only; check `gh api
  "…/actions/runs?head_sha=<merge-sha>"`, then `gh workflow run
  cc-harness.yml --ref main`.
- **Name the interpreter you ran**: `monitor/toolchain-bash.sh
  --print-path` resolves a built bash 5.x, so a re-test "under 4.4" through
  it is mislabelled. Print `$BASH_VERSION`.

## A LOCAL band is evidence about ONE tree — so run it from a tree you never edit

When CI cannot run, a local `run-tests.sh` band is the only evidence there is,
and it has a failure mode CI does not: **every suite reads its files from the
working tree at the moment IT starts.** A band launched from the clone you are
developing in, while you keep developing, tests commit A for the suites that
started early, commit B for the ones that started late, and a half-written
file for whichever began in between (`<your-org>/nexus-code#1586`: a 12:20 band,
an edit between 12:40 and 12:49, ~85 suites logged inside the window). Its
failing set reads exactly like a clean tree's. It is evidence for NEITHER.

The recipe, in order — the guards are the `WORKTREE-BLIND-SPOT` ones above,
applied BEFORE launch rather than after a red:

1. `git -C <clone> worktree add --detach <band-dir> <sha>` — no `-q` (absent at
   git 2.17.1), and a path unique to you.
2. `git -C <band-dir> rev-parse HEAD` equals `<sha>`; `git -C <band-dir> status
   --porcelain --ignored` is EMPTY; `git -C <band-dir> ls-files -- CLAUDE.md`
   prints it. Any of the three failing means the tree is not the one you think.
3. Launch the band THERE. Keep editing in the clone. Never touch `<band-dir>`.

`run-tests.sh` now enforces the property rather than trusting the recipe: it
records HEAD and the CONTENT of every tracked-modified path at the start,
re-reads them at the end, and exits **5 — NOT A VERDICT**, naming what moved,
when they differ. 5 outranks 0, 1 and 3 alike: a red from a mixed tree is no
more a finding than a green from one. An UNTRACKED path that appears or changes
is reported loudly and does NOT void the verdict (suites plant files while they
run) — so `git add` a new suite before a band, or an edit to it mid-band is the
one mixed-tree case this check errs toward missing.

The same hazard exists at every smaller scale. A single suite whose source is
rewritten while it runs fails with a parse error that is not in the file:
`bash` reads a script incrementally, so an edit shifts the bytes under it.

**Load is asymmetric evidence**: contention makes false REDS, not false
greens. A red at high load is a hypothesis to re-run alone; record the load
beside any local result, and settle it with a plant/revert pair (a real red
names the plant and clears on revert). Stagger parallel runs.

## Reading a job log

Read it with `gh api repos/O/R/actions/jobs/<id>/logs`, never
`gh run view --job <id> --log`, on ANY client — the latter IGNORES the
job id and serves the run's LATEST attempt. Client-version detail and
the two corollaries for briefs: `skills/nexus.bot/SKILL.md`.

## See also

- `CLAUDE.md` "When CI goes red" — the rule and the executed
  `WORKTREE-BLIND-SPOT` block.
- `skills/nexus.claims/SKILL.md` — a red is a claim about the tree you
  tested, exactly as a zero is a claim about the population you
  searched.
- `skills/nexus.self-fix/SKILL.md` — `ng guards-for-diff`, and filing on
  `<your-org>/nexus-code`.
