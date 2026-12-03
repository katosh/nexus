# Worker floor: on demand

The `## Worker floor` keeps only the rules that apply to every task. The rules
below apply when a task reaches a particular tool, so a worker reads a section
when the floor's **On demand** line sends it here. Each one moved out of the
floor VERBATIM in <your-org>/nexus-code (operator request 2026-11-11: workers
should not be distracted by nexus and sandbox navigation detail). Where a
just-in-time hook already delivers a rule at the tool call, the section names
it. Incident history for each rule is in
[floor-long-form.md](floor-long-form.md).

Keep a section's heading stable: the floor names it, and
`monitor/watcher/test-worker-floor-content.sh` checks that each named section
exists here.

## Slurm

Read before you write or submit a job script. The floor keeps the two
shared-infrastructure rules (no `sbatch --wait` or foreground `srun`; bound
every step, since `--time` and `--mem` are not enforced). `bash-footgun-guard`
fires its `sbatch-wait` and `sbatch-export` reminders on `sbatch --wait` and
on an `sbatch` without `--export=NONE`.

- **Slurm (#1778):**
  - Never pass a large file as an `sbatch` ARGUMENT to a shell script. The job
    wrapper runs `/bin/bash -s -- <args>`, and the kernel blocks reading the
    FIRST POSITIONAL as if it were the script. The reader is
    attributed BY INFERENCE to Falcon; nothing errors. Pass a small manifest file, or make
    the job a python-shebang script file.
  - That stdin IS the script: a script-level `exec < /dev/null` (or any
    command that drains stdin) truncates it, and the job ends `COMPLETED 0:0`
    having run nothing (#1960). Redirect per command: `cmd < /dev/null`.
  - The sandbox sbatch wrapper DROPS the submitting shell's exported variables;
    passing them some other way is UNVERIFIED. Submit with a bare
    `--export=NONE` (it still injects site-configured names), and make the
    job's first step `monitor/slurm-env-assert.sh --self-test --allow <name>`
    by absolute path: names only, never values (#1977). For the `--mem`
    guard, `monitor/slurm-mem-guard.sh --mem-kb <N> -- <step>` proves it
    fires with a MemoryError, not merely a non-zero rc. It is a PER-PROCESS
    limit: it does not bound a multi-process job's total, so a job with
    parallel workers still needs an RSS watchdog over its process tree.
  - Never `sbatch --wait` or a foreground `srun`: they hold the shared Slurm
    chaperon. Submit `--parsable` and let the watch wake you.
  - A Slurm job must not read or write the session scratchpad or `$TMPDIR`.
    Use the project tree, `/shared-scratch` or `/loc/scratch/$SLURM_JOB_ID`, and end
    with `exit $rc` of the real step; a trailing `echo` reports
    `COMPLETED 0:0` for a job that produced nothing.
  - Check `scontrol show config` for `OverTimeLimit`, `EnforcePartLimits`,
    `SelectTypeParameters` and `ConstrainRAMSpace`. Here `--time` and `--mem`
    are not enforced: bound the step with `timeout -k 60 <N>` and size memory
    by core share (`RealMemory / CPUTot`).

## Async work

Read before you background anything or wait on it. The floor keeps the wake
rule itself (a retained exit status is not an armed wake; expiry means
re-arm). The hook `async-launch-detect.sh` fires on `sbatch`,
`srun --no-block` and `nohup &`, and the footgun row `async-status` hands a
bare `nohup … &` over to `async-run.sh`. Skill: `nexus.longjob`.

- **Own your async work, with something that keeps the exit status.** A local
  background job goes through `monitor/async-run.sh --desc "<what>" -- <cmd>`,
  never a bare `nohup … &`. **A retained exit status is not an armed wake**:
  only `run_in_background` (re-invokes you when the job exits) and a `Monitor`
  until-loop (on a condition) wake you. A `Monitor` waits
  at most 30 minutes, and its expiry means RE-ARM, not "done". A `run_in_background`
  call stops at its own `timeout` (max 2 h); a "background time limit" notice
  likewise means re-arm. A job at ~0% CPU for hours is BLOCKED
  (`pane-state` shows `bg_wedged=1`).
- **Anything longer than 30 minutes gets a longjob watch, then you end your
  turn.** `sbatch` is auto-watched; a local command is
  `monitor/ng longjob run --desc "<what>" -- <cmd>`; anything else is
  `monitor/ng longjob add …`. Read `add`'s last line: `NOT ARMED` (rc 3) means
  run the printed `await` under `run_in_background` instead. A wait that
  matches only the SUCCESS line never wakes on an abort: prefer `asyncrun:` or
  `slurm:` subjects, or give a file watch a `--fail-pattern` (`nexus.longjob`).

## Sub-agents

Read before you spawn an in-process sub-agent (the `Agent` tool). Put both
rules below into its brief: it does not get the floor.

- **An in-process sub-agent is not woken by its own Monitor while its lead
  idles.** The lead owns the wake (`ng longjob … --for-lead <name>`); a short
  wait stays a foreground bounded call. Put this rule in every sub-agent brief.
- The **Shell scripts** rule below (read-only aggregation in Python or a
  script file, never a `bash -c '<script>'`).

## Shell scripts

Read before read-only aggregation in a shell. The footgun row
`shell-c-script` fires on a `bash -c '<script>'`.

- **Read-only aggregation goes in Python or a script file, never in a
  `bash -c '<script>'`.** Claude Code's removal check raises a
  PERMISSION DIALOG on `-c` scripts it cannot parse, which stalls an unattended agent. Use
  `python3 - <<'EOF'`, or write the script with `mktemp` and run `bash "$f"`.
  Put this rule in every in-process sub-agent's prompt.

## Searching

Read before a recursive search or a lookup in `reports/`. The footgun row
`existence-query-head` fires on a recursive `grep`/`find` piped into `head`.

- **Never `| head` an existence query** over a large tree: it scans everything
  when the answer is no. Bound the walk. Search `reports/` with
  `monitor/ng report-grep`, never a recursive grep.

## Agent delivery

Read when `ng send` answers `UNKNOWN`. Skill: `nexus.agent-delivery`.

- **`ng send` returning `UNKNOWN` is not a licence to re-send** (a fallback
  fires only on rc 4). Resolve it with `ng send <window> --check --last`.

## GitHub posts

Read before you link a deliverable on GitHub. Skill: `nexus.bot`.

- **A GitHub reader cannot open claude.ai Artifacts.** Post `ng upload` links
  (md, SVG, PNG); an Artifact link is an optional extra.

## Tests and mutation

Read before `run-tests.sh` or a mutation experiment. Skill: `nexus.self-fix`.
The floor keeps the destructive one (`monitor/public-mirror/build.sh`).

- **Tools that refuse are the explanation.** A tmux socket path holds 107 bytes
  (`monitor/tmux-socket-fits.sh`); `run-tests.sh` refuses a run that would
  fail on it. Use `monitor/mutation-gate.sh` for any mutation experiment, never
  a hand-rolled one (`nexus.self-fix`). `monitor/public-mirror/build.sh`
  destroys the checkout it runs in: throwaway clones only.

## Codex

Read before you hand work to OpenAI Codex. Skill: `nexus.codex`.

- **OpenAI Codex is a co-worker you supervise**: `monitor/ng codex run`, never a
  raw `codex exec`; read its exit code and diff before keeping anything
  (`nexus.codex`).
