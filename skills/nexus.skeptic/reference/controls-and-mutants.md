# nexus.skeptic: controls and mutants

`monitor/mutation-gate.sh` handles the mechanics (proof of application, inert-mutant refusal,
bounds, `--predict`); `docs/contributing/tests.md` has the evidence standard for one run. This page
is whether a control, a kill count or a green suite is EVIDENCE. **A negative result without a
positive control in the same run is not a measurement**, and the control can itself be impotent.

## Controls

- **A control fails for the EXPECTED reason.** Grep for the specific failure, never rc != 0 alone:
  a "fired" that counts any non-zero exit reads a missing interpreter (rc 127) as success. For a
  two-check guard the plant must pass the first check.
- **It builds the offending input and runs the guard, THROUGH the suspect path.** A `_is_POTENT`
  test asserting over a string it just wrote survives the guard's own mutant. Measure what the code
  transmits: a body "under the cap" was spliced twice and sent at 2x, while the control called the
  API directly.
- **Draw it from a KNOWN REAL instance**, not the syntax you chose to search for. A probe caught
  its planted `VAR=value` and missed the real instance, a JSON `"command":` field. With no real
  instance, name the encodings the probe cannot reach and scope the zero.
- **Each row of an N-row check fires on its OWN witness**; a row reading `0` on subject and
  control is evidence of nothing. With equality rows, plant a difference in an unchanged part.
- **Against a race or timeout, repeat until it fails or the flake rate is bounded**; report the
  trial count.
- **Plant at the registered values, by class, both signs.** A 7x7 blur passing says nothing about
  the registered 3x3. A plant that moves the detector's own selection mask (brightening background
  over the tissue threshold) is spurious potency.
- **Name which guard rejected the stimulus**, of the right KIND (a noise correction needs noise).
  A correction gate asserts the replacement PRESENT; "delete everything" must fail it.
- **"Could not execute" is a third outcome.** A gate printing `presents ?, ours is ?` compared two
  unknowns and fired on a healthy daemon. Read the printed operands before the conclusion.
- **`"" == ""` passes** when the command in a substitution is missing (`/usr/bin/grep` that is only
  `/bin/grep` on a node). Require non-empty sides; `2>/dev/null` on a check is a red flag.
- **An extraction finds a known-present member before its set or zero is believed**
  (`grep -qx KNOWN "$SET" || echo BROKEN`): `^\s*FAIL` over timestamped CI logs matched nothing on
  both sides, which read as perfect agreement.
- **Re-pinning a consumer to a changed checker**: run the consumer's must-refuse tests too.

## Suites

- **A green covers the tree it STARTED on.** Re-run after the last file-creating change; before a
  batch run, run from a fresh detached worktree.
- **Assert the branch was REACHED**: count calls to the collaborator and fail on zero (stubs once
  kept the path under test at zero runs while six arms asserted the broken outcome).
- **A test cited for a property calls that function, with every OTHER guard satisfied**: a
  threshold test whose input the grace guard refused stayed green with the threshold deleted.
- **Registry tests enumerating `tests/` fire only when a file is ADDED**: run them on add or rename.

## Mutation scope

- **Cases added after a round were never subjected to it**: re-predict every mutant on them.
- **Mutation cannot reveal a baseline defect.** Vary the axis the mechanism varies on (a library
  major version).
- **A proposed remedy needs its own defeating mutant first** ("call-site count is 1" survived a
  mutant moving the call into `else`). A textual assertion is a smell for a missing seam.
- **"Witnessed" is per (guard, mutant) pair**: publish mutants executable.

## Did the mutant apply

- **In the TEXT UNDER TEST**: for extract-then-assert, a diff outside the region is inert.
- **A plant onto a 0444 copy is a no-op** (`cp` keeps the mode; unchecked `>>` fails silently; four
  recurrences). `cat src > copy`, `test -w`, check each write's rc, require planted sha != control.
  Before chmodding a copy, assert nlink 1 and a (dev, ino) unlike the source.
- **Never mutate in place where the builder refuses a dirty tree**: one `git clone --no-hardlinks`
  per mutant, committed; pass = predicted reds AND no refusal text.
- **Restore from a byte copy in a trap, never `git checkout -- <path>`** (restores from the INDEX,
  silently reverting unstaged fixes).
- **An edit to a file existing mutants target**: `bad(head)` must be a subset of `bad(base)`.
- **Redundant guards make mutants equivalent** (`.match` -> `.search` on a `^`-anchored regex).

## How each mutant died

- **Three classes, read from each death's log (`>` and `E` lines), never from rc alone:**
  - KILLED: the FIRST failure is the pre-stated assertion, raised in the test's own frame.
  - VIA-HELPER: the designed check fired, but its raise sits in a helper frame. That covers a
    raise inside a nested `def` in the test, even on an assert line, and a designed refusal whose
    exception class subclasses `AssertionError` (check bases: `git grep "class <Name>("`).
  - KILLED_OTHER: anything else. That includes a crash before the assertion (KeyError,
    generation failure) and a helper's unrelated guard (`assert 23 == 24` in a count guard), where
    the stated assertion never ran.

  Attribute by the innermost `def` enclosing the raise line, not by file:line. Name and count every
  KILLED_OTHER. Classify every row before publishing any count: one table's count was revised
  three times and never provably settled.
- **"Found" and "crashed" must not share an exit value**: Python exits 1 on a traceback. Score only
  a parsed result whose recorded content matches the rc (recorded exit == rc, no `Traceback`); ship
  crash-injection rows.
- **Missing output, I/O errors and wrapper rcs (124/137) are ERROR, never a kill**: one read-only
  blip fanned a single genuine kill out to about 20.
- **Show the mutated branch executed.** In a CODE-mutant run, exclude hash/pins tests and drop `-x`:
  a pins test "kills" every code edit in 1 s. A run that mutates the pinned files themselves keeps it.

## Harness safety

- **The unfixed arm of a write-guard run PERFORMS the write.** From a worktree it ran
  `update-ref -d` on the shared `.git` with `git status` clean; in the sandbox `/` is writable
  tmpfs. Run unfixed arms from a throwaway clone, aim refusal mutants at an unwritable target, probe
  with `test -w`, then audit `git show-ref` and `status --ignored`.
- **A mutant that defeats signal forwarding orphans its inner step**: use short inner timeouts in
  mutated copies; if `proc-kill-authorized --orphans` refuses twice, stop and report pids.
- **Size fixture bounds from the SLOWEST mutant** (>= 5x). Keep scratch under `$TMPDIR`, remove it
  by literal name.
