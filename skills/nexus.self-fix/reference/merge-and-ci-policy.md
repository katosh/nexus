# nexus-code: contributing policy, merges and CI budget

Read before opening, bundling or merging a nexus-code PR. The operator rulings
are quoted verbatim with their dates.

## Contributing policy (operator rulings)

- **A PR may not file an issue against its own diff** (operator rule, 2026-09-03):
  > A PR may not file an issue against its own diff. A defect **introduced** by the change gets
  > **fixed** in the change, or the change does not land. Filing it is disowning it, and the board
  > grows without bound.

  Pre-existing defects found while working ARE filed, with the measurement. Every
  PR body carries `Issue ledger: closes … · introduces 0 · pre-existing found …`;
  if `introduces` is not 0, send it back. "Unreachable today" is a claim about
  today's corpus, never about the code.
- **Merge promptly, keep a bundle in flight.** Operator, 2026-09-28: "make sure to
  merge nexus-code PRs in time and close resolved issues"; 2026-09-30: "Make sure
  we are working on the next bundle to close as many issues of nexus-code as
  possible and keep closing issues as they are resolved and merge PRs as they
  become ready." Cleared = required skeptic credible, failing set clean vs base,
  head pinned. Bot `cc-floor/<v>` PRs that only raise `package.json` to a
  gate-verified version count. Never merge a CONFLICTING PR or one whose head
  moved since review.
- **Merge only when the AUTHOR's pane is affirmatively idle**
  (`monitor/pane-state.sh <window>`); `empty` means unknown. A merged-sha ==
  branch-tip check speaks only about what was pushed.
- **Agents may edit `.github/`** (operator, 2026-09-25: "agents should have
  permission to edit `.github` in this project."). Push workflow files with the
  operator's git identity: an App installation token cannot push them.

## CI minutes are scarce: the local gate is the gate, CI confirms

**Since 2026-11-19 CI runs only for `main`.** Operator, in session 2026-11-19:
"Keep our very limited GitHub CI budget for privat porjects like nexus-code in
mind. Test locally and bundle things before triggering the CI for a final
check. We should consider merging to dev with only local tetsing and do a CI
run only when merging dev to main."

- No workflow runs on a pull request to `dev` or a push to `dev`; there is no
  nightly run. Pull requests to `main`, pushes to `main` and `workflow_dispatch`
  still run.
- **Merging to `dev`:** run the affected suites locally (one Slurm job when
  they take over a minute), then `ng pr merge <n> --no-verify-ci "<job id and
  result>"`. The reason is recorded in the action log, so name the evidence.
- **Merging `dev` to `main`:** open the promotion PR; that is the CI run. Read
  it per cell and attribute every red before merging (`ng ci-attempts <n>`,
  `nexus.ci-triage`). The reds it finds belong to the `dev` merges since the
  last promotion, so fix them on `dev` first.
- Never `gh workflow run` against a `dev` branch to get a verdict for a single
  PR: that spends the budget this rule saves.

Earlier rulings, still in force:

Operator, 2026-08-31: "We should always test well locally, so, we ideally have
only one CI run per PR. We can also have an agent make testing more efficient,
and less redundant."
Operator, 2026-10-01: "We do not have a lot of github CI budget and need to be
very careful with its runs (e.g., when working on nexus-code)."
Operator, 2026-10-18: "all nexus-code PRs have to bundle as many fixes as possible
due to the little CI budget for privat repos. Please avoid running the CI for
individual fixes and instead run most testing here."

- Push a PR branch ONCE, when local evidence is complete. Never a single-fix
  PR: fold it into the in-flight bundle. No re-runs "to confirm a flake", no
  raised timeouts or new matrix jobs without the operator's OK.
- Local green does not imply CI green: the `tests` matrix spans login shell,
  jobs 2/4, `NEXUS_ROOT` set/unset and tmux versions. Run those axes locally.
- Whether a body edit re-runs `tests` depends on the workflow's `edited` gate;
  a base retarget does re-run. Read the gate.
- Deferring per-PR runs to the promotion run is a DEBT: read that run when it
  lands, attributing a red per cell (same in every cell = defect; varying =
  load).
- Before proposing a CI cut, measure per-job wall (`gh api …/runs/<id>/jobs
  --paginate`): the visible matrix redundancy was 3% of the bill. Identical
  wall across sibling jobs means sleep-bound (a hidden per-call fork retry).

## A clean merge or rebase is not a clean result

- **Two correct PRs can make a defect at their SEAM.** Exit-code ladders,
  dispatch tables and verdict chains are order-semantic: an arm the base
  inserted above yours changes what yours does, and both suites stay green. On
  every rebase ask what the base changed in your control flow, and tell the
  skeptic which merges arrived since its verdict.
- **A port the base already holds merges TWICE without conflict.** Check
  invariants (unique keys, parse, self-pins of files both sides changed) on the
  FINAL tip.
- **Enumerating tests couple PRs through files neither edited together**: run
  each side's enumerating tests on the predicted merged tree. A pin against
  another repo's moving ref couples the two repos: re-pin the consumer first.
- **Serialize merges only on MEASURED overlap** (every merge expires every
  other PR's base clearance). Compare `gh pr diff N --name-only`, and for
  append-only files the `@@` anchors. In a `merge-tree` diff the conflict
  marker is prefixed: `grep -cE '^\+?<<<<<<<'`; bare `^<<<<<<<` returns 0.
- **Suites plant files into the tree they run in** (`.gfd-plant-*/`): `git add
  <explicit paths>` only, never `-A`/`-u`.

## Ratchets fire on exactly the change a bundle makes

Every new suite, reader, `| head`, `source "$1"` shape, launcher, pragma or `ng`
flag moves a repo-wide construct ratchet (summary-honesty PROTECTED list,
early-exit-readers and guard-populations manifests, the usage-flag lint,
realmodel census) that `guards-for-diff` does not select. Before merging such a
PR run the FULL unit band on the merged tree; there is no separate ratchet
runner. On a ratchet red, in order: (1) drop the construct; (2) if it must stay,
check whether its pipeline status is consumed (a real hazard); (3) only then add
the row, naming why the site is safe. After a fix commit, re-run every selected
guard whose verdict it could move (declaring a population moves
`test-guards-for-diff.sh` itself). The usage lints key on the function NAME
`cmd_<verb>()`: keep the parser under that name, wrappers under a private one.

## Design for the slow filer

The workspace lives on a large NFS filer with high metadata latency, D-state
stalls and short read-only blips (one day: watcher cycle EMA 906 s, an operator
comment emitted 12 min late, `svc.sh status` at 328 s). When a change touches a
per-cycle path, profile a cycle first and put before/after numbers in the PR; a
fix that scales with window count needs a measurement at the real count.
Robustness to blips belongs in infrastructure (bounded EROFS retry in state
writes, loops that re-`cd` by path each iteration), not in standing worker rules.
