# Principles

What nexus-code is for and how to change it. Read before any change to the
nexus itself. Built on the operator's direction (2026-11-30; simplicity rows
from <your-org>/<your-nexus>#559); a change that conflicts with a row needs the
operator.

## Purpose

An orchestration tool for efficient and powerful scientific work. It provides:

- **Multi-agent communication**: one orchestrator, many workers, one
  confirmed delivery path between them.
- **Large compute workloads**: Slurm jobs and long runs that wake their owner.
- **Inspectability and documentation**: every task ends in a report; state
  lives in plain files; a human can see what any agent did and why.
- **Human collaboration** through hosted services and several interfaces:
  GitHub, ssh, direct prompting, Claude remote.

## Qualities, in order

1. **Functionality**: the common path works end to end.
2. **Reliability**: a failure is loud, contained to one window or job, and
   recoverable. Refuse rather than guess; never report success on a proxy.
   A verdict does not depend on the caller's environment (locale, env vars).
3. **Performance**: in-session tools return in seconds; heavy work is a job.
   A tool that cannot decide within its bound says ERROR and names the step.

## How to change it

- **Simple beats complete.** Infrastructure serves the common path; rare
  cases are left to agent judgement or the orchestrator.
- **Cheapest durable fix first**: behaviour, then one sentence of
  instruction, then code. A new guard, lint, hook or suite needs evidence
  that a stated rule failed more than once.
- **Delete before you add.** Prefer removing a fragile check to patching its
  false positives. Fix root causes; one change may close many issues.
- **A misunderstanding is a doc fix**, not a feature.
- **Fewer, shorter instructions.** Docs are read mostly by agents: dense,
  one place per fact, link instead of restating, no incident narrative.
- **Task separation**: a worker sees its task and the floor, nothing else.
- **Ship ready fixes the same day**; bundle fixes that share a root cause.
