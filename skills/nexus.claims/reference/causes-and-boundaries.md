# nexus.claims: causes, boundaries, provenance of code, corrections

Reference detail for `../SKILL.md`: a rule, its reason, at most one measured
example. Read the section matching the claim you are about to publish.

## Before you name a CAUSE

A correct measurement plus an unverified mechanism is worse than no finding,
because the measurement vouches for the mechanism.

- **Make the zero go away by changing exactly ONE input** (shell, scope,
  pattern, ref, window); if nothing moves it, you have an absence, not an
  explanation. Try `bash` against the interactive shell first (wrapped
  coreutils are the commonest zero generator here). A wrong mechanism inside
  a RETRACTION is believed harder.
- **Trigger vs generator.** The event just before is salient; the standing
  state that will re-provoke it is invisible. Fix both, say which is which,
  and if your fix moved two variables, non-recurrence attributes to neither.
- **Attribute to the CONSTRUCT, not to proximity.** A ratchet indexing
  unresolved `source` tokens went red; the big recent commit in that subsystem
  had zero such tokens, which makes it impossible. Look first for the fact
  that would make your hypothesis impossible. Never fix a ratchet by
  regenerating it: add only rows you can explain.
- **Self-blame needs a counterfactual too.** When two causes were each
  sufficient, "I caused it" is as false as "they caused it". State what you
  cost separately from what you did not.
- **A baseline taken after the event blames the subject**: a watchdog armed
  16 s after a restart recorded the new pid and reported "never killed". Make
  gates refuse at arm time with a DISTINCT exit code.
- **A streak is not a standing failure.** Compute the base rate over the whole
  ledger in one unit, strip fixture rows (`0.0.0-test`), and count how many
  recorded failures your fix would have prevented.
- **A stable failing count under a growing denominator points at ONE member**
  (8 failing across 76 → 173): with the refs a chain and the failing SETS
  equal, name the commit that introduced it.

## Closure, absence and "does not touch X": declare the boundary

- **A closure claim against an undeclared subset IS the defect.** Write the
  boundary in one sentence ("every X reachable from Y is covered; Z is not,
  because W") on the axis the MECHANISM varies on. Test its quantifier against
  your own unfixed list, and back it with a MANIFEST test asserting the member
  set equals a literal list, unfixed members pinned as present.
- **Two instruments sharing a boundary are one instrument twice**: two tools
  reading TIP TREES agreed on 387 blobs; the reachable population
  (`git rev-list --objects --all`) was 509. Add one whose boundary differs.
- **Run every count or watch expression on a KNOWN POSITIVE first** and print
  it beside the zero. `find -mindepth 2 -maxdepth 2 -name .DONE` with the
  marker at depth 3 read 0 for hours and raised an urgent false alarm; prefer
  depth-free forms (`-path '*/row/.DONE'`). Check that quantity and threshold
  share a unit.
- **Query the authority before asserting absence.** A rule always answers; an
  observation can say "I don't know", so the rule wins exactly where it is
  wrong. A REDUCED error count is not a CORRECT one: re-verify every member.
- **"My job does not touch X"** covers the code the job RUNS (suite config,
  tools, library calls), not just your wrapper; keep a
  `find ROOT -newer t0` write-check.
- **Population scope.** A window, an exemplar list, an aggregate bar and a
  capped `fails` list are not the population: add a per-subgroup bar (an aggregate
  bar passed at 11 failures in 1,455, 0.76%, and all 11 were the requested
  marker labels), report a capped list
  as n of N, calibrate a threshold at the granularity it is applied. A
  content-preserving transform needs a CONSERVATION total per class beside any
  per-item check (attribution passed 209/209 while a label was dropped).
- **Units and margins.** Before "refutes", recompute one figure in the other's
  unit (per report vs per record: 61% vs 18.5% became 61% vs 56%). A cap on a
  sub-step is no cap on the whole.
- **A defect that erases its own evidence can only be counted as a FLOOR.**
- **A stated limit is a claim**: "reasons undeterminable" from a broken probe
  reads as diligence. Verify the probe first.

## A claim about a record, a scope or a gate

- **Derive a scope from its record mechanically.** A log's sha checks the
  record, not "it touched 3 trees": group the real paths
  (`grep -o … | cut -d/ -f… | sort | uniq -c`). A declared set is the UNION of
  every write field the record carries (replaced ∪ new ∪ removed).
- **"A equals B modulo exclusions" says nothing about the excluded part**:
  intersect the exclusions with the step's write set before calling it
  subsumed. **String checks do not establish existence**: lstat every entry
  of an adopted path list and report ALL missing.
- **Name the record that HOLDS each fact**, never the agent you expect to log
  it; quote the gate owner's pass line before acting "after gate N".
- **Hash in the same command as the read** (`sha256sum f; cat -n f`). A log's
  last phase marker is not the payload's end.
- **A cited measurement keeps its raw record**, read-only, by path and sha256,
  produced by the REAL code path (import the function at a named ref), never a
  re-implementation. No `rm` in the producing command; controls built in the
  kept evidence dir, not `$TMPDIR`. Console-only output is not citable.

## Which code produced a result, and when it changed

- **A logged `git rev-parse HEAD` names the last commit, not the tree that
  ran**: a job on a dirty tree logged a commit older than the code it printed.
  Log `git status --porcelain | wc -l` beside HEAD plus a content fingerprint
  of the output-changing parameters; stamp at START and refuse a mismatch at
  the end. In a multi-task run "the commit" is per task: print the
  block → HEAD map from the payload and say which run was delivered.
- **Analysing an old run through a LIVE import measures the new code.** Vendor
  the exact file into the run dir and assert its sha at import.
- **Verified on ONE implementation, published of the concept.** A write-time
  gate caught only 3 of 14 spellings its own parser rejected (the other 11
  exited 0); a precedence true of
  an audit script was false of the CLI verb people read. Name the
  implementation verified, or test both, presentation layer included.
- **When did a ref MOVE? `git reflog show --date=iso <ref>`**, never
  `git log -g --format=%ci`, which prints the COMMIT's date at rc 0.
- **A commit diff cannot date a working-tree edit**: `-X/+Y` proves the parent
  had X, not what the file held when you edited it. Use mtime, a diff taken
  BEFORE your edit, or your command's match count, or say "can't tell".
- **"Additions only" quotes `git diff --name-status A B`**; for every `M`, say
  what it is. **A timestamp is not a change**: `updated_at` moves on comments;
  compare blobs or `cmp` artefacts.

## Premises: read the producer, not the summary

- Before building on an artefact's FORM, read the config that produced THAT
  artefact (the sha in its run dir) and quote the line; a sibling config is
  not a description of it. "Matches X to within N" names the reference the
  instrument actually compared against.
- A reused build path holds whichever build ran last: name a store by artefact
  id and build-log commit. For the one value a premise rests on, a disagreeing
  second source is the finding, not noise to explain away.

## Readings, hedges and corrections

- **A reading is not a measurement.** In one investigation every failed claim
  rested on a reading (a code comment, a cited issue, behaviour assumed from
  another path); every measurement stood. An image impression is unmeasured
  until a script measures it. A minimal fixture shows a mechanism; only a
  FAITHFUL one measures the consequence. Label an n=1 mechanism a hypothesis
  IN the artefact.
- **Hedges are stripped while WRITING.** At publication re-read each
  load-bearing claim's artefact status, above all claims your edit promoted.
  A narrow statement in a filed issue is usually the measured one.
- **Softening clauses are claims**: a "makes no difference here" rider needs
  its own measurement.
- **A retraction's measurement is the least audited artefact**: give
  corrections the same controls, and state what survives before what failed.
  **Correct every site**: grep each place stating the corrected claim, tables
  and captions included, and require 0. Then ask: *"Does anything here still
  rest on a single method, and is that method named?"*
- **Hedging a claim leaves its imperative standing**: an irreversible action
  on non-discriminating evidence is mis-gated however well hedged.
- **Sample before relaying a regex count**: print 3-5 matched spans. A count
  over raw HTML matched `&#39;` as an issue ref 203 times on a page with none.
  Publish the literal expression and FILE beside a derived value.
- **Present, current, true.** A verbatim match proves PRESENT, not CURRENT;
  only re-derivation proves TRUE. A clearance or stamp describes a moment; a
  REQUIRED field is not a CURRENT one; a recorded decline on disk IS the
  settlement.
