# nexus.skeptic: reviewing a fix, a guard or a mitigation

The delta to the bug-first checklist in `../SKILL.md`. A guard proves nothing until seen to fire on
its claimed case and stay silent on a correct run; none of these was found by reading. Author side:
`docs/contributing/design-guidelines.md` ("Guard-design traps"); evidence of controls and kills:
[controls-and-mutants.md](controls-and-mutants.md).

## Scope the attack

- **The CLASS, not the attacked instances.** Enumerate every artifact the fix's principle covers
  (schemas and sidecars often show it) and attack each, with your own harness, never the worker's
  attack script. A re-run of the prior attack table passed a fix applied to one of four families.
  Test the over-broad direction too.
- **Every caller, every input shape**, including synthetic ones (a cache-hit placeholder), end to
  end, cold then warm. Three `credible` verdicts on focused tests missed a refusal that broke every
  warm cached run.
- **Holes in the mechanism, not the behaviour**: for a check with a list of known evasions, build
  one probe per branch of its decision procedure that has no member on the list.
- **Read the whole tail of the NEW file, not the hunk**, before claiming a branch is absent.
- **Verify the ASK, not the construct.** A sweep closed 18 issues by confirming constructs; a
  skeptic reopened 4 by re-deriving the ask and driving it (<your-org>/nexus-code#1398).
- **Coverage follows incidents**: compare `grep -c '<feature>'` in code vs suite. "Correct, but
  nothing would catch it going wrong" is a legitimate verdict.

## Does it fire, on the right thing

- **Show the mitigation firing**, or call the risk unmitigated. One naming a real, adjacent tool (a
  selector that never maps workflow files) feels checked and is not.
- **Cannot-fire and always-fires are one defect**: an assert on a branch that nulls its witness
  passed 135/0 with the mechanism deleted; a force-push check by `HEAD..origin/<b>` fires on every
  rebase. Compare by content (`git patch-id --stable`).
- **Assert the PAIR, not the value**: `"18"` matched with the value forged to 99.
- **A fix fitted to the finding asserts the finding's noun**: mutate unlike the finding.
- **Ran but did not gate**: does the query cover the whole population, and does non-zero stop the
  next step?
- **Coverage per channel**: refusals, accepts, warnings, routed rows, exit codes, summaries; grep
  that each declared fixture key is READ.

## Property or proxy

- **A gate satisfied by a value enforced nowhere.** If following its error message satisfies the
  proxy without the property (a refresh verb that only bumps a stamp), the message is the defect.
- **A fixed proxy becomes a finer proxy.** Ask at what LEVEL the property lives (text vs resolved
  runtime state). When a check keeps failing on new axes, ASK THE AUTHORITY (`git push --dry-run
  --porcelain`) instead of modelling it.
- **Close a parser's grammar**: unknown lines exit non-zero with `unclassified N` predicted 0.
- **Labels are identifiers** (a run-varying value reads LOST+NEW); render outcomes from the
  record's own fields, never take a test's expected value from the code's output.

## Before calling it a finding, or fixed

- **A defect found by reading is a LEAD until reachable from the entry points users call.** Report
  an unreachable defect; do not patch it.
- **State-machine defects: measure the live system with timestamps**, from the quoted failing
  assertion and a pristine baseline, never from a failure's shape.
- **Evaluate every gate line on the pinned inputs' known outcomes** (a guard requiring rc 0 from a
  checker whose input already recorded FAIL refused at T0), including a guard you ask to tighten.
- **Verify with the disproof that found the bug**; on Python 3.6 an absent method and its typo are
  both `False`, so keep a text-identity assert.
- **Counter-examples are executable**; a sampled residual is a FLOOR.
- **Cite the skeptic's final `reports/` file**, not a workdir interim; compare mtimes.
