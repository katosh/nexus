# Briefing, relaying and reading back

What goes INTO a brief, what a relay must carry, and how to read what comes
back. A brief carries the orchestrator's authority without its verification,
so every defect in it is amplified.

## Writing the brief

- **Re-derive every premise at dispatch, with the command beside the value**
  (`git ls-remote` for a sha, a live `gh issue view`, a real count). A stored
  triage is a measurement of a tree at a time; one task was moot on arrival.
  Read the issue THREAD (`--paginate`, newest first), not the body. Add
  "re-derive every count in this brief at your own ref".
- **Establish facts in the clone the worker will use, and quote the commit**
  ("as of `<sha>`, X"). For a PRE-EXISTING clone put its `origin/<branch>` sha
  and date in the brief (`git -C <clone> log -1 --format='%h %ci (%cr)'
  origin/main`); if it must stay stale, say negative findings there are
  unreliable.
- **A failed `git clone` into an existing directory does not stop the spawn**:
  the worker starts in the leftover tree (measured: 42 commits behind). Use a
  path that cannot exist; after spawning check `rev-parse --abbrev-ref HEAD`
  and `rev-list --count HEAD..@{u}`.
- **Write gates between paired imperatives as a numbered sequence** (CI green,
  skeptic verdict, merge, close): two separate sentences were resolved in
  opposite directions by three workers on one template.
- **Do not foreclose.** "Already established, do not re-derive X" hid a round's
  key finding inside X. Write "prior rounds concluded X; re-derive if anything
  looks off"; ask "does the evidence support the claims", never "does it match
  what you found"; offer explanations as examples, never a closed set.
- **An "expected reds, never fix" list is a standing dismissal**: when the base
  moves it hides the worker's own regression. Re-measure it at dispatch. A
  cost-cutting directive states its precondition and what to do when it fails.
- **When you specify a probe you own its soundness**: say where the signal
  lives and whether the subject can emit it ("grep the band log for the NOTE"
  was blind: a passing suite's stderr is not echoed).
- **Fence the loop, not the call.** A conditional "contain IF you touch a
  tmux suite" was not applied to a whole-corpus `while read s; do timeout 300
  bash "$s"; done` (thousands of runaway processes). Hand over containment
  unconditionally with the sweep.
- **Enumerate in-flight ownership before bundling**: the open-issue list shows
  unclosed, never unowned. Screen open PR bodies for the numbers and map file
  sets from every open PR's `--json files` plus every branch ahead of `dev`
  with no PR.
- **Carry the operator's standing asks** into every bundle brief, and require
  new suites to pass under a CI-like env before the single push: `env -u
  BASH_ENV -u NEXUS_WORKER_WINDOW -u TMUX -u TMUX_PANE -u NEXUS_STATE_DIR
  PATH=<without the notify wrapper dir> NEXUS_ROOT=$PWD` (both strips needed).
- Never name the skeptic mode in a worker brief; never ask for prose in the
  parsed `disposition:` field (use `handoff:`).

## Fanning out one task

- **Say "fan out" and name the split.** Give each sub-agent the SOURCE, never
  your summary; one that cannot verify says "unverifiable here", never "looks
  fixed"; the worker adjudicates and does every irreversible write.
- **Pre-allocate shared vocabulary** (exit codes, tokens, manifest rows): legs
  that each pick "the next free" one collide, and a shared ratchet moves by the
  SUM of their deltas. At integration re-measure the pin on the final tree; for
  a union-valued constant, land the agent whose deliverable IS the number last.
- **Opposed framings buy independence only on SHARED material.** Duplicate a
  random ~10% across legs and report the disagreement rate; check the pooled
  count against the per-leg sum (an unchecked pool dropped 2 of 248).

## Relaying between agents: carry the warrant, not the gist

- **Commands: the full string.** An abbreviation that dropped
  `RUN_INTEGRATION=1` exits 77 (SKIP) with no counts.
- **Numbers: the definition and the digits.** A 13× disagreement between
  careful agents was sd vs span normaliser; "0.0003 vs 0.0003" was 1.22×.
- **Caveats: path:line, the comparator, verbatim and dated.** A flattened hedge
  can invert ("retracted" for a value that stands). Mark your own "my
  inference, unmeasured": one came back as a cited constraint.
- **A worker's self-diagnosis is a hypothesis**, above all when the remedy
  removes a safeguard. An interim status item means "as of HH:MM".
- **Stop orders need an ack from every helper** before you report "paused".

## Reading a worker's report

- **The forge is state; a report is a claim.** Verify every irreversible action
  with one forge call: a past-tense draft read "six merged" while all six were
  `merged=false`.
- **Audit an analysis from its brief** (`prompt_file` in
  `monitor/.state/windows/<window>.json`): a thesis supplied at spawn cannot be
  audited for curation from the report.
- **"Worth its own issue" from a LIVE worker: tell it to file.** The measuring
  agent writes the better issue.
- **Correcting the conversation is not correcting the record.**
