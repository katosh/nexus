---
description: "Fixing the nexus itself (watcher, monitor scripts, skills): the gate before filing an issue or PR on <your-org>/nexus-code, writing or changing a guard or test suite, adding a state-field value, and `ng guards-for-diff` exit codes."
---

# nexus.self-fix — bug-fixing the nexus and propagating across forks

TRIGGER when: agent is about to file an issue on
`<your-org>/nexus-code` or propose a nexus-self fix; agent is editing
files under `monitor/`, `skills/`, or the workspace `CLAUDE.md`;
agent is writing or changing a guard or test suite HERE; agent is
about to write a value into an existing field in `monitor/` state;
agent is about to push under `monitor/` and is reading a
`ng guards-for-diff` exit code;
agent is investigating a nexus-infra bug (watcher silently dropping
deliveries, eligibility filter misclassifying, `ng` verb
misbehaving); agent needs to propagate a nexus-internals fix to
sibling fork repos.

This skill is **nexus-self-only**. Project agents (kompot,
proj-x, proj-y, etc.) doing GitHub writes against
their own work should rely on `nexus.bot` instead — cross-fork
discovery and propagation are nexus-bug-fix concerns, not general
GitHub-write concerns.

## Before filing an issue or proposing a fix

Read `docs/PRINCIPLES.md` (40 lines) first: it ranks what a change must serve.

**First: does this need code at all?** (operator instruction,
2026-11-19.) Take the cheapest durable fix: the agent changes its
behaviour; or one sentence of instruction is added or corrected; or,
for a rare or complicated case, the orchestrator handles it. File an
issue only for a reproduced defect that will recur. Propose a new
guard, lint, hook or suite only when a stated rule has failed more
than once, and say where in the issue.

Self-improvement is high-leverage but easy to misfire — a
mis-scoped issue or a stale-checkout repro burns the operator's
triage budget and pollutes the tracker. Run these five checks
before opening an issue on `<your-org>/nexus-code` or authoring a
self-fix PR.

1. **Pull before you claim.** `git fetch origin && git pull
   --rebase origin dev` on the clone you're diagnosing from,
   then cite the SHA (`git rev-parse HEAD`) in the issue body.
   `dev` is the nexus-code integration branch — diagnose
   against it, and base self-fixes on it, not `main` (which is
   promoted from `dev` separately, on an operator-gated soak).
   A repro against a stale checkout proves nothing about
   current behavior — "filed against already-fixed code" is a
   recurring false-positive when an agent's clone lags
   `dev`.

2. **Substantiate the repro.** The issue body must carry:
   - Exact command(s), copy-pasteable.
   - Expected vs observed output as literal bytes, not
     paraphrase.
   - The SHA the repro ran against.
   - The file and line in nexus-code identified as
     responsible. Can't point to the code? The issue is not
     ready — keep investigating.

3. **Scope gate — is this nexus-specific?** Apply the mental
   test: *Would the same symptom occur in a clean shell with
   no nexus involvement?* If yes, the venue is the upstream
   project, not nexus-code. Common false positives that have
   landed as nexus-code issues and shouldn't have:

   | Upstream surface | Symptoms misread as nexus-bugs |
   |---|---|
   | Claude Code Bash tool | cwd persistence between calls, pane render, autosuggest, `settings.json` semantics |
   | `gh` CLI version drift | `gh 1.13.0` (base image) missing flags / different error messages than `gh 2.x`. **But WHICH client the wrapper selects is ours** — that half is `#755`, and it is a nexus-code bug, not an upstream one |
   | tmux platform quirks | window-name parsing, `remain-on-exit`, `automatic-rename` interactions |
   | Anthropic API behavior | rate limits, token counting, prompt cache hits, cache TTL |
   | Linux kernel | Landlock ABI, user namespaces, seccomp filters |

   If upstream is at fault: file there (Anthropic, `cli/cli`,
   `tmux/tmux`, the relevant kernel surface), or document the
   host-side workaround on the operator's instance — **don't**
   absorb into nexus-code core docs or the auto-injected
   worker floor. If you genuinely believe nexus-code's
   *integration with* the upstream tool is wrong (the wrapper
   carries an avoidable error path, the watcher misuses an
   API), the issue body must make the nexus-specific dimension
   explicit and substantiate it on its own merits.

4. **Read the relevant docs first.** Grep `docs/`,
   `monitor/README.md`, `skills/`, `monitor/agent-prompt.md`,
   and `CLAUDE.md` for existing coverage before claiming a
   feature is missing or a knob doesn't work. Cite the doc you
   checked in the issue body. Coupled with check 1, this
   catches the stale-checkout-against-recently-added-feature
   failure mode.

5. **Search the tracker by PATH, not by symptom — and search
   all three places work can already be.** Check 2 above already
   made you name the responsible file. Search with it before you
   write a line of the issue body, and cite what you found or
   state that you searched and the count was zero.

   **Why the path and not your description.** Five agents filed
   the same `monitor/force-push-check.sh` defect (`#898`, `#909`,
   `#910`, `#912`, `#920` — three of them inside 39 minutes), and
   each described the mechanism in its own vocabulary: "anonymised
   `To` line", "scp-style remote", "drops `git@`", "user-stripped
   URL". Measured over the whole issue corpus, a **title** search
   on any one agent's own word returns **1 of 5** — only that
   agent's own issue. The **basename** returns **5 of 5**. Symptom
   vocabulary diverges between agents; a path does not.

   Search **title AND body**, never title alone. The basename
   happens to score 5/5 on titles too *for this family*, because
   all five filings named the file in their title — that is a
   property of those five, not of the method. `porcelain` scores
   1/5 on titles and 5/5 on title+body, and body search costs
   nothing extra.

   <!-- BEGIN SELF-FIX-TRACKER-SEARCH -->
   ```zsh
   BASENAME=force-push-check.sh        # the file check 2 made you name
   REPO=<your-org>/nexus-code

   # (a) ISSUES — text, title AND body. `--state all`: a CLOSED
   #     duplicate is still the answer to "has this been reported".
   gh issue list --repo "$REPO" --state all --limit 1000 \
       --json number,title,body \
       -q ".[] | select((.title + \" \" + .body) | test(\"${BASENAME}\";\"i\")) | \"\(.number)\t\(.title)\""

   # (b) OPEN PRs — an EXACT PATH match, not a text search. `gh issue
   #     list` does NOT return PRs, so (a) cannot see a fix in flight.
   gh pr list --repo "$REPO" --state open --limit 200 \
       --json number,title,headRefName,files \
       -q ".[] | select(.files[].path | test(\"${BASENAME}\")) | \"\(.number)\t\(.headRefName)\t\(.title)\"" | sort -u

   # (c) PUSHED BRANCHES WITH NO PR — the case (a) and (b) both miss.
   #     Needs a real fetch first: refs/remotes reads your LOCAL store.
   git fetch --prune origin
   for b in $(git for-each-ref --format='%(refname:short)' refs/remotes/origin | grep -v '/HEAD$'); do
       git merge-base --is-ancestor "$b" origin/dev 2>/dev/null && continue   # already merged (cost filter: its 3-dot diff is empty anyway)
       files=$(git diff --name-only "origin/dev...${b}" 2>/dev/null)
       [ "$(printf '%s\n' "$files" | grep -c .)" -gt 60 ] && continue          # mirror/squash root, not a feature branch
       printf '%s\n' "$files" | grep -q -- "$BASENAME" && printf '  %s\n' "$b"
   done
   ```
   <!-- END SELF-FIX-TRACKER-SEARCH -->

   **All three, not just (a).** Each finds something the others
   cannot, measured on this repo:

   | probe | cost | what only it finds |
   |---|---|---|
   | (a) issues | ~2.6 s / 393 issues | closed duplicates, and reports nobody turned into work |
   | (b) open PRs | ~2.2 s / 36 PRs | a fix in flight. `gh issue list` **excludes PRs**, so `#930` — the PR that consolidated all five filings above — is invisible to (a) |
   | (c) unmerged branches | ~7 s / 279 refs + the fetch | **finished work that was never submitted.** `#966` is exactly this: a complete, reviewed, `dev`-descended fix sitting on a pushed branch with no PR in any state. Neither (a) nor (b) can see it |

   (c) is not a hypothetical tail case. `#981` measured the
   corpus-level bottleneck as **submission and merge, not
   fixing** — so "somebody already fixed this and it never
   landed" is the *likeliest* form of duplicate work here, and it
   is the one form a tracker search cannot reach.

   Two ways (c) goes wrong, both measured and both handled above:
   `refs/remotes/origin` is your **local** store, so without the
   `git fetch` it answers about whenever you last synced; and
   without the 60-file cap the loop reports `gh-pages` (755 files
   vs `dev`), `public-mirror-squash-v2` (574) and
   `strip-institutional` (241) for *any* path you ask about, while
   the real hit diffs 9. Three confident false positives around
   one true one is how a probe teaches you to skim its output.

   **If you find something open, comment on it with your repro
   rather than opening a new issue.** A second independent
   reproduction is worth more to triage than a second issue. If
   (c) finds a branch, the cheapest next action in the whole
   corpus is usually to verify its tip and open the PR.

   *`monitor/watcher/test-self-fix-tracker-search.sh` executes the
   (c) probe above against a purpose-built fixture, so that block
   is checked, not asserted.*

Each check is a verifiable action (run the command, paste the
SHA, name the file, cite the search). Pass all five before
opening the issue or the PR — not posture, output.

**`<your-org>/nexus-code` issues carry verdicts about OTHER operators'
clones.** Read `author.login` and diff the tree it describes before
inheriting its conclusion; a blanket title ("blocked: X") is scoped to
its author's tree. Record your cross-operator measurement in your own
report; do not post on their thread.

## Code comments: the rule, not the story

A comment says what the code must do and why, in one line, with the issue
(`# why: #N`). The incident, the measurements and the rejected alternatives go
in the commit message. When you touch a function whose comment is a story,
shorten it to that line in the same commit; no bulk rewrites.

## Opening the self-fix PR — base `dev`, gated merge

Once the five checks pass and you have a fix, open the PR
against **`dev`** (`--base dev`), never `main`. `dev` is the
integration branch where self-fixes soak; `main` is promoted
from `dev` separately, on an operator-gated soak, so a self-fix
that targets `main` directly jumps the integration step.
No CI runs on a PR to `dev`: your evidence is a local test run, and the
merge passes it as `ng pr merge <n> --no-verify-ci "<job id and result>"`
([reference/merge-and-ci-policy.md](reference/merge-and-ci-policy.md)).

**Do NOT merge your own self-fix PR.** The merge is gated, not
autonomous. After opening the PR (base `dev`), wait for an
explicit OK from the current code owner OR a direct
confirmation from the operator before merging. A self-fix
touches the very machinery every operator runs — letting the
authoring agent self-merge removes the one human checkpoint
that catches a plausible-but-wrong infra change before it fans
out. Open it, link it, and stop; the code owner or operator
pulls the trigger.

### Merge-time gotchas

Contributing policy (issue ledger, CI budget, one push per PR, when to
merge), seam defects of a clean merge, and ratchets:
[reference/merge-and-ci-policy.md](reference/merge-and-ci-policy.md).

- **CI red because of infra, not code, is an operator-override case —
  not a self-merge license.** When the `dev → main` (or PR) CI is red
  because GitHub Actions is *blocked before any step runs* (billing cap
  hit → jobs rejected in 2–7 s, log shows only "Waiting for a runner…";
  or a runner outage / scoped-token expiry), a **fresh clone of the head
  SHA** run through `monitor/watcher/run-tests.sh --jobs 2` showing a full
  green (e.g. 72/72) is sufficient evidence for the operator to authorise
  the merge. Clone fresh (never the primary clone the watcher reads),
  verify HEAD matches the PR's `headRefOid`, surface the SHA + X/Y
  assertion count, and merge **only** after explicit operator
  authorisation — local-green is evidence, not a self-authorising
  override. Document it in the report's `## What Was Done` +
  `## Infrastructure Issues`. **Never** use this for *code-side* CI
  failures — those need a real fix.

- **A stacked PR whose base already merged does NOT auto-retarget to
  `dev`.** GitHub only auto-retargets an OPEN stacked PR when its base
  merges; if the base (Phase-1) merged to `dev` *before* the stacked
  (Phase-2) commits were pushed onto it, merging the stack lands its
  commits on the already-merged base branch — they never reach `dev`
  (observed: `#379` stranded 4-ahead/14-behind `dev`; recovery was a
  fresh cherry-pick PR). Always verify a stacked PR's commits actually
  reached `dev` after merge:
  `gh api repos/<owner>/<repo>/compare/dev...<stacked-branch> --jq .ahead_by`
  (>0 with the expected commits = stranded). Prefer not stacking on a
  base that may merge first, or land the stack as one PR.

## Watch for sandbox-only test passes

A test that references a nexus-exported env var (`NEXUS_ROOT`, …) **bare
under `set -u`** passes in the sandbox (where the var is exported) but
FAILS on a clean CI runner where it's unset — `set -u` aborts a fixture
heredoc *after* `>` already truncated the target, so emit-body fixtures
render EMPTY and hash to the empty-string SHA-256, silently defeating the
discriminating assertion (sandbox 32/32, CI 31/32). Pin the default in
the harness: `NEXUS_ROOT="${NEXUS_ROOT:-/nexus}"; export NEXUS_ROOT`.
Debugging rule: when a nexus/nexus-code test is green in the sandbox but
red on a clean runner, reproduce with `env -u <VAR> bash test-X.sh`
**before** suspecting a code bug or tool-version drift.

## Upstream-tool defects don't belong in nexus core docs

Distinguish a *nexus-code defect* (fix it here) from an *upstream-tool
defect surfacing in a nexus context* (Claude Code Bash-tool cwd
persistence, `gh` CLI version artifacts, tmux platform quirks). The
latter's home is upstream (file with Anthropic / gh / tmux) plus a
host-side fix if applicable (`brew install gh` for a stale binary) — NOT
a doc PR bolting the workaround into the worker floor, `nexus.bot`, or
other always-loaded core skills, which only dilutes their load-bearing
nexus-specific content. When triaging an issue or a fix proposal, decline
upstream-issue band-aid patches to core docs and explain the root cause +
the upstream/host fix.

## Cross-fork pings (`nexus-fork` topic) — legacy

Moved to [reference/detail.md](reference/detail.md#cross-fork-pings-nexus-fork-topic--legacy) (<your-org>/nexus-code#1949).

## Cross-fork PR body convention (for the future `ng propagate` verb)

Moved to [reference/detail.md](reference/detail.md#cross-fork-pr-body-convention-for-the-future-ng-propagate-verb) (<your-org>/nexus-code#1949).

## Adding a value to an existing field in `monitor/` state

**A FIELD THAT *SELECTS* IS NOT A LABEL — before writing a value into an
existing field, find out whether anything MATCHES on it**
(`<your-org>/nexus-code#1050`). If a value selects, adding a member is a
BEHAVIOURAL CHANGE that must teach the matcher in the same commit. **When in
doubt add a COLUMN, not a TOKEN.**

**The mechanism is why nobody notices: two matchers can read one column and
filter it differently, and the documentation at the WRITE site describes the
matcher its author cared about.** `monitor/.state/machine-input.tsv`'s `src`
column reads as a label, and two readers disagree about it —
`_openg_machine_input_epoch` matches `$1 == w && $2 ~ /^[0-9]+$/` with **no
src filter at all** (to it, `src` is pure provenance), while
`_idle_unconfirmed_paste_epoch` matches `$3 == "paste-followup"` **exactly**
(to it, `src` dispatches). So an author who reads the call site carefully,
believes the comment, and picks a descriptive token has done everything right
and still switched off the lost-instruction guard. **Grep every READER of a
field, not the comment next to the writer.**

**The exemption is LIVE and CORRECT, which is worse for discoverability, not
better.** Measured 2026-09-01, `awk -F'\t' '{print $3}'` over the ledger:
`paste-followup` 95, `over-limit-wake` 6, `skeptic-notify-delta-busy-skip` 5,
`unstick-permission` 1, `skeptic-answer` 1, `paste-followup-no-enter` 1 — six
distinct tokens where the issue found three, and every non-matching one is a
deliberate, reasoned exemption. Nothing is broken today. **A dormant trap is
found by whoever trips it; a live one that is working correctly generates no
signal at all** and will never be debugged into.

The worked example is `#683`, the sharpest member: it put `--administrative`
in **column 4**, deliberately NOT a new `src` token, because *"relabelling an
administrative paste would exempt it from the `paste-unconfirmed` detector
entirely."* The right call, for the right reason, discoverable only by reading
the header of the file its author happened to be editing. `monitor/send.sh` has
since made the same fact a load-bearing design rule — *"a transport that writes
any other token is SILENTLY exempt from the delivery guard"* — and
`monitor/watcher/_lib.sh` carries a correction of its own comment, which had
said the token was "purely additive audit/debug provenance". **That comment was
the document an agent enumerating this hazard would have trusted, and it named
the wrong axis.**

**Not confined to `src`.** `monitor/watcher/_idle_probe.sh` reaches for the same
shape twice, and the two are not the same predicate. The `n_idle` tally is an
awk allowlist over the classification column —
`$2=="no-wrap-up" || $2=="wrapped" || $2=="wrapped-but-stub" ||
$2=="paste-unconfirmed" || $2=="orphaned-skeptic-pending"` — so a new
classification silently drops out of the COUNT and lands in the `busy` residue.
The `paste-unconfirmed` conversion is a narrower bash gate on two tokens,
`[[ "$cls" == "wrapped" || "$cls" == "no-wrap-up" ]]`. Both are exact-token
allowlists; neither has a default arm that would tell you it had met something
new. Grep the CONSUMERS before you add a token.

Why it is nastier than the usual proxy-vs-property defect: a proxy approximates
a property and diverges at the edges, so there is a wrong thing a reviewer can
find. This is **two functions wearing one name**, coinciding perfectly until
someone adds a member — so every existing caller is correct, every test passes,
and **the trap is armed only for code not yet written**. "It would pass review"
is not a lapse here; it is the predicted outcome.

When a CLOSED issue's symptom recurs, check the INTERFACE before the
implementation: grep the script's argument loop (`--*)` arms) and header,
not only its usage line. A remedy parsed but absent from the usage string
is undiscoverable, and "the fix never landed" is then the wrong report.

Companion rule from the same investigation: **order any two-part operation so
the failure mode is the OBSERVABLE one.** `paste-followup.sh` stamps BEFORE it
sends (`#665`) because stamp→send fails LOUD and send→stamp fails SILENT.

## Writing a test suite here — fixture-repo preconditions

`git -C ""` and `cd ""` are NO-OPS, so a fixture path that expanded EMPTY aims
git at the ENCLOSING repository and WRITES there at rc 0
(`<your-org>/nexus-code#1429`). It is the repository-walk-up trap's empty-string
cousin, and the one `--show-toplevel` cannot catch, because the command never
left the repository you are standing in. A `local a="$1" b="$a"`
expansion-order slip, an unset variable under no `set -u`, a `mktemp` whose rc
nobody read — none of them makes the next `git -C "$dir"` fail.

Call `th_require_fixture_repo "$dir"` (in
`monitor/watcher/_test_helpers.sh`) before the first git command against a
fixture. It refuses an empty path, a non-directory, and a directory that is not
its OWN repository root (via `monitor/repo-root.sh`), at **exit 97** — chosen
so the refusal cannot be read as an assertion failure.

Related and one script over: `monitor/git-https-setup` once wrote bot identity
into the ENCLOSING repository's config (`#1080`), and a third place had the
same walk-up as a silent-hook hazard (`#1174`). All three now ask
`monitor/repo-root.sh`, and
`monitor/watcher/test-repo-root-provenance.sh` reverts each caller to its
pre-fix form and requires the assertion to flip.

**A fixture that patches another fixture's generated output by literal
text makes that text an interface.** Renaming a string in a positive broke
a later mutate keyed on it. Before editing a fixture's steps, grep the
whole suite for each removed or renamed string; only the full suite run
proves it.

Mutation-test evidence (recording the mutant diff, classifying every kill,
parsing pytest logs for a kill table):
[nexus.skeptic/reference/controls-and-mutants.md](../nexus.skeptic/reference/controls-and-mutants.md).

### Fixture CONTENT: synthetic stand-ins, never the incident's real values

Every suite here ships to the public mirror, scrubbed only of the identifier
categories the dictionary already names (`<your-org>/nexus-code#1762`). A
fixture reproduced from a real incident carries that incident's sample IDs,
project paths, window names, Slurm job ids, UIDs and hostnames, and a
category nobody has written down passes the leak gate. On 2026-10-07 a real
sample ID and a project folder name had been public for weeks before anyone
noticed. So replace them WHILE writing the test:

| real | stand-in |
|---|---|
| sample ID | `SAMPLE_A`, `SAMPLE_B` |
| project path / name | `/data/proj-x/`, `proj-x` |
| window name | `w1`, `w1-sk`, `orch` |
| Slurm job id | `1234567` |
| UID | `1000` (`/tmp/c1000`) |
| hostname | `node01` |
| IP address | `192.0.2.10` (RFC 5737 documentation range) |

Keep what the assertion keys on (the SHAPE: an underscore-and-digits id, a
two-segment path, a `-sk` suffix), and change the VALUE. For a captured
`.ansi` pane, edit the text runs and leave the SGR escape sequences alone,
since those are what pane-state parses. The leak gate's shape rows
(`test-public-mirror-form-rows.sh`) are a backstop for known shapes, not a
licence to paste.

## The axis your harness cannot reach — a guard can be INERT and green

Moved to [reference/detail.md](reference/detail.md#the-axis-your-harness-cannot-reach--a-guard-can-be-inert-and-green) (<your-org>/nexus-code#1949).

## `ng guards-for-diff` — the exit codes, worked

The rule and the executed `GUARDS-FOR-DIFF` block are in the workspace
`CLAUDE.md`. What is here is why each code is not a clearance.

The vocabulary is six-valued — `monitor/guards-for-diff.sh`'s own header is the
authority, so read it there rather than counting the paragraphs below. `1` is
the only unambiguous one: under `--run`, a selected guard FAILED. `5` is the one
worth naming beside it, because it is a NON-verdict wearing a failure's clothes:
under `--run --timeout <s>`, the deadline expired with selected guards left
without a verdict — never started, or started and cut off. They are named. A
guard that did not finish is not a guard that passed, and before `5` existed a
truncated `--run` was indistinguishable from a clean one
(`<your-org>/nexus-code#965`). The remaining four are the ones that look like
answers and are not.

**`3` = no registered guard reads your diff.** A measured answer, not a green
light.

**`2` = REFUSED** — a guard's population probe errored. Fail-closed on purpose,
because an index that silently drops a guard it could not ask looks exactly
like one that had nothing to say.

A refusal is a third verdict, never retry-until-green: under load the
probe that times out differs run to run. Report UNAVAILABLE with the load,
re-run the named probe alone, run the affected suites directly. **When
supervising, a refusal BLOCKS the step it gates** (a "flag and move on" PR
merged with three red ratchets). **If the diff ADDS or REMOVES a suite, only
a completed `--run` will do**: census suites read the directory listing. A
refusal in ONE tree and never in a clean clone is tree shape (a population
walk over a large untracked `work/`), not load.

**`4` = green but UNVERIFIED**, and it is the code that looks most like
success (`<your-org>/nexus-code#1054`). SELECTION counts your full working set —
committed vs base, staged, unstaged **and untracked** — while a population
guard enumerates `git ls-files`, i.e. **tracked only**. So a guard can be
selected, run, and return a confident green *about a tree that does not contain
your new file*. Measured on `dev` @ `2d32449`, content held constant and
trackedness the only variable: a planted file with one early-exit reader scored
**21 passed / 0 failed** while untracked and **20 passed / 1 failed** once
`git add`ed — the plant is absent from the guard's population in the first case
and present in the second. Two agents reported opposite results for the same
guard at the same commit without either being careless; the discriminating
variable was **the index**, not the ref. `--run` now prints such a green as
`UNVERIFIED` and exits 4 rather than `PASS`/0. A red still exits 1 — adding the
untracked files can only find more.

`4` has a second cause, and it is printed as its own verdict: a guard that
exits **77** (the automake SKIP convention — the codex integration suites
without `RUN_INTEGRATION=1`) DECLINED TO RUN and asserted nothing
(`<your-org>/nexus-code#1860`). It is neither `FAIL` (it used to be, so a clean
run read `66 of 68 passed`) nor `PASS`; it prints `SKIP`, is counted in the
reconciliation line's `skipped` column, and makes the run exit 4. Only 77 — a
69 is still `FAIL`. Precedence is `5` > `1` > `4` > `0`: a SKIP never softens a
red.

**`0` is the code nothing warned you about** (`#1078`). It says only that SOME
declaring guard read a file you changed. It never says the guard that matters
ran, because a suite that declares no population is INVISIBLE to the index
rather than excluded by it: it appears in neither `SELECTED` nor `CONSIDERED
AND EXCLUDED`, so its absence looks exactly like a considered exclusion. Most
tracked suites declare nothing. The line to read is therefore the tool's own
per-run blind-spot count, and that line is printed byte-identically at 0 and at
3 — the measured reason 0 deserves the same suspicion. `#1065` is the worked
example: exit 0, a header announcing the selected guards, and the one suite
about to go red named nowhere in the output.

It is **not a substitute for the full suite**. Do not quote an
enrolled-vs-tracked ratio anywhere: the figure moved within a single day while
`#834` was open, so a pinned number is wrong before it is read. Read the count
the tool prints on the run you actually did.

A `0` also never covers the repo-wide construct ratchets a bundle moves
(new suite, reader, `| head`, `ng` flag): run the full unit band on the
merged tree before merging
([reference/merge-and-ci-policy.md](reference/merge-and-ci-policy.md#ratchets-fire-on-exactly-the-change-a-bundle-makes)).

## Editing the workspace `CLAUDE.md` and `docs/reference/agent-traps.md`

**`CLAUDE.md` is always-loaded context for every agent, so it holds one-line
rules only** (<your-org>/nexus-code#1949; Anthropic's guidance is under 200
lines). The measurement, the remedy and the incident behind each rule live in
`docs/reference/agent-traps.md`, a skill, or the issue. A new trap gets one
imperative line in `CLAUDE.md` (only if every agent needs it) and its long form
in `agent-traps.md`. `test-claude-md-entry-budget.sh` holds the line count.

**Your branch's edit is NOT auto-loaded into your own session.** A worker in a
nexus-code clone under `work/` runs with `claudeMdExcludes` for `<root>/work/**`
(<your-org>/nexus-code#1779). When a test or a behaviour depends on the edited
text, read the file deliberately.

The executable blocks live in `docs/reference/agent-traps.md`. No suite pins
that page's wording (#2108); a wrong sentence is fixed when found. Two
`BEGIN`/`END` marker pairs remain (GREP-BRE-DIALECT, DASH-PATTERN-OPTION) because
`test-grep-delegation-arms.sh` reads them: leave them in place, and do not write
the literal marker text in prose. Before rewording a phrase elsewhere, `git grep`
it under `monitor/watcher/`: a few suites still pin prose.
- Guard-authoring entries that moved out of `CLAUDE.md` (arm order before a
  default-deny arm, `shopt` dynamic scope and its `BASH_ENV` carriers, the
  `git -C ""` no-op) are in `agent-traps.md`. Read them before writing a
  classifier or a population predicate.

## See Also

- `nexus.bot` — general GitHub-write rules (bot identity, `ng` verb
  table, the wiki-upload rule). All cross-fork writes still flow
  through the bot-identity discipline documented there.
- `nexus.report` — the `## Infrastructure Issues` section is where
  nexus-bug findings get recorded for the periodic infra meta-review.
- `nexus.infra-review` — the periodic review that turns infra-issue
  reports into a ranked backlog of nexus self-fixes.
- `nexus.watcher` — *operating* the running watcher (liveness, recovery
  recipes); this skill is for *changing* watcher code.
- `monitor/README.md` — runtime architecture, watcher liveness,
  env-var precedence; the canonical reference when investigating a
  watcher-side bug.
- `monitor/BOT_ADMIN_GUIDE.md` — fresh-fork stand-up walkthrough;
  step 14 is the topic-tag step that makes a new fork discoverable.
