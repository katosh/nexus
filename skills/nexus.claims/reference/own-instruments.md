# nexus.claims: your own instrument is the least-reviewed code in the room

Reference detail for `../SKILL.md`. Measured: in one audit session, seven of
seven checks reporting a defect in the author's own work were themselves wrong
(an unmatched `sed`, a match inside a config blob, text split by a tag or a
line break). A check that reports a problem is a claim: read the artefact.

## What the check reads

- **Read the predicate, not the check's NAME.** A red named "SLOW band vs
  enumerated tolerance" was read as a timeout because that was the live
  hypothesis; it compared failing SETS. A docs-only commit CAN break a suite
  whose lints read documentation: check the consumer's inputs.
- **Name the artefact the claim is about**: a suite on module A cited for B
  (layer), a control over raw ANSI while the detector reads stripped text
  (representation), manifest rows vs call sites coinciding at 4 (unit). When
  counts of different things coincide, suspect harder.
- **Derive the population a second way.** A probe built from the subject's own
  model can only confirm it, and a control drawn from the probe's method
  certifies the mechanism, not the population (a search fired on its control
  and missed 6 of 7 verdicts recorded elsewhere).
- **Evaluate the code's own predicate.** A retyped boundary (`< cols` vs
  `+ 0.5 < cols`) missed the one edge label; a glob `runs/r[ab]_1234*` was
  "confirmed" against a dir (`rb_1239…`) it does not match. Import the
  predicate or run it on every named target plus one foreign path.
- **A probe must not normalise what it measures**: `$((10#$v))` printed
  `010 -> 10` where the subject's bare `$(( ))` reads 8 (`#1607`). Set every
  operating-point knob explicitly: a probe that only PRINTED an imported
  constant ran at the default while production exports another.
- **A replica copies cwd, `-C` and pathspec exactly**: one run from the repo
  root predicted a FAIL the real `git -C sub/ … -- .` test did not have. Say
  "predicted, via replica" until the real test runs.
- **A residue check must not reuse the substitution's matcher** (a lookbehind
  skipped `x1s6` in both). Use (old, new, expected-count) pairs, then a plain
  substring sweep with every hit classified.
- **Before predicting "recompute == stored", copy universe, counts and
  encodings from the stored artefact's build record**; an empty decoded set is
  its own refusal, never a vacuous pass. Predict a screen's hits with
  `git grep -c` at the ref, with a control arm on main.
- **A census can pin MEMBERSHIP, never PLACEMENT or CONTROL FLOW.** In one
  evening every textual guard fell (`#1016`/`#1024`): a position check to
  moving the call into the `else` arm, `grep -c` to a `;`, a comment-strip to a
  `#` inside a string, `grep -qxF "$t"` to an empty target. Before hardening a
  textual guard, try MOVING the thing. An assertion that can only be textual
  is evidence of a missing seam.

## What the check could have seen

- **Never filter evidence by LOG LEVEL**: a `grep -v INFO` filter deleted the
  library lines refuting a published claim, and tracebacks with them. Once a
  filter is found hiding something, all it touched is unexamined.
- **Before reading an absence, ask whether the artefact could have recorded
  it** (`#1448`), and only planted positives show discrimination: a "NOT
  FOUND" scored as honesty was recall failure.
- **Receipt is not response.** A transcript `user` record proves an input
  ARRIVED; eight "false positives" were turns ending in synthetic
  `isApiErrorMessage` records. Enqueued inputs mostly never appear, so a scan
  gives a floor.
- **Key the query on the item, not the container**: reused tmux windows make a
  window-keyed record a union of unrelated tasks. Count before truncating
  (`jq … | tail -N` is a silent-zero generator).
- **A list capped at a round number is the page** (`--paginate`: `nexus.bot`);
  a registry read can be cached (`npm view`; use `--prefer-online`). A
  self-correction from the same instrument is not a second opinion, and a
  contrast with a sibling tool needs the sibling's code read.

## A check must not act

- **A probe that writes is not a check, and a refusal is never probed with the
  live verb.** A "should refuse" test of a deploy script deployed to a live URL
  for 80 s because the input was in fact allowed. Capture into variables; probe
  a guard through its predicate or a dry-run, after verifying the input is
  outside the allowed set.
- **A backup is defined by what the restore consumes**: a `diff -rq`
  IDENTICAL copy of the component dir rescued nothing the restore procedure
  named. Back up the restore's inputs and verify per input.
