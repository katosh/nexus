# nexus.window-cleanup: continue vs spawn

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## Continue-vs-spawn — what to do when the user follows up

The wrap-up auto-retain default keeps wrapped workers alive
for 24 h. When a user comment lands on the same tracking
issue (or routes to the same window via `@<window>:`), the
orchestrator chooses between **continuing** the retained
worker and **spawning** a fresh one. Default-to-continue is
the workspace bias — the whole point of retention is to
preserve loaded context and skip ramp-up.

Tilt continue when ALL of:

- **Same topic.** The new request is on the same tracking
  issue, the same `work/<project>`, or names the same
  `@<window>` the prior wrap-up came from. Active-exchange
  follow-ups (bug refinement, design tweak, "also do X on
  the same branch") are the textbook case.
- **Pane state is `idle`, `autosuggest-only`, or `empty`**
  per `monitor/pane-state.sh <window-index>` (this is
  `ng spawn-decision`'s own continue arm). A pane in `busy` /
  `user-typing` is mid-flight — queue the comment as a
  paste-buffer follow-up, don't double-spawn. **`empty` is
  acceptable HERE and nowhere near a kill**: continuing a
  window that turns out to be busy costs a queued paste;
  killing one costs the work. The kill gate
  (`bk_pane_kill_authorized`) refuses `empty`.
- **Worker is at < 70% context utilisation.** Check the
  pane's status bar token-counter (e.g. `↓ 38k tokens` near
  the input chevron). When in doubt, prefer continue;
  Claude's compaction kicks in before failure.
- **Within retain TTL.** `now - retain.ts ≤
  monitor.retain_ttl_seconds`. After TTL expiry the window
  may still exist, but a fresh worker is cleaner than a
  retain-expired one.
- **No conflicting concurrent work.** No other worker is
  currently editing the same files / branch. Two workers
  on one branch is the canonical conflict footgun.

Tilt fresh-spawn when ANY of:

- **Materially different scope.** New task is a different
  project, a different layer of the stack, or a new
  direction the prior worker isn't briefed for. The prior
  report is still useful — feed it in via
  `monitor/spawn-worker.sh -r <prior-report-path>` so the
  fresh worker reads What Was Done / Current State / How to
  Resume without resuming the loaded conversation.
- **High context utilisation (≥ 70%).** Continuing risks
  hitting context limits mid-task. Fresh worker preserves
  operating headroom; pass `-r` to keep the lineage.
- **Prior worker handled finalised work.** Tracking issue
  closed, PR merged, report wrapped with `--no-retain`.
  Spawn fresh; reference the prior report only if the new
  task builds on the same surface.
- **You're not sure the prior worker is healthy.** Pane in
  `blocked`, `pane-absent`, or `wrapped-but-stub`. Spawn
  fresh after triage; the wrapped-but-stub case may also
  warrant a follow-up paste to expand the stub before close.

**Default to continue when the call is ambiguous.** The
user's stated preference is collaboration efficiency:
ramp-up cost is real and the user feels it. A wrong-continue
costs at most a context-window squeeze; a wrong-fresh-spawn
costs all the loaded state plus the user's time waiting for
a redundant bootstrap.

### Advisory helper: `monitor/ng spawn-decision <window>`

`ng spawn-decision <window>` collapses the pane-state + retain-age
+ TTL checks above into one advisory verb. Output:

```
decision=<continue|spawn|ambiguous> reason=<short>
pane_state=<state> retain_age_s=<n|none> spawn_age_s=<n|none>
```

- `decision=continue` — retained, idle, within TTL → paste the
  follow-up into the existing window.
- `decision=spawn` — no retain on record, retain expired, pane
  blocked / absent → spawn fresh (optionally with `-r <prior-report>`).
- `decision=ambiguous` — pane mid-flight (busy / user-typing) or
  state unknown → queue the comment as a paste-buffer follow-up
  rather than double-spawning, then re-evaluate next cycle.

Exit 0 whenever a decision was rendered; **exit 1 when it could
not be** — no `tmux` on `PATH`, or `tmux list-windows` itself
failed (`decision=ambiguous reason=enumeration-failed`). That
second case used to be spelled `decision=spawn reason=window-absent`
at rc 0, i.e. a failed enumeration AUTHORISED a duplicate spawn
(`<your-org>/nexus-code#802`) — so read the rc, not just the
`decision=` field. The verb is advisory, not authoritative: the
orchestrator still owns the call and may override on
loaded-context or cross-issue-spillover grounds the helper can't
see.

### Mechanism — `claude --continue` against a retained window

The retained worker's tmux window still exists; its
underlying Claude session is the most recent one in its
workdir's `~/.claude/projects/<slug>/`. To re-engage:

1. Confirm the window is alive: `tmux list-windows | grep <name>`.
2. Confirm pane state: `monitor/pane-state.sh <window-index>` — must be
   one of `idle`, `autosuggest-only`, `empty`. (`empty` qualifies
   for a PASTE, never for a kill — see the `empty` note above.)
3. Paste the follow-up via `monitor/paste-followup.sh
   <window> --file <msg>` (see `skills/nexus.tmux-spawn/SKILL.md`
   "Sending follow-up messages") — it stamps the machine-input
   ledger (issue #201) and handles the VI-mode insert guard.

Note: `claude --continue` is the CLI for *starting a new
session* by resuming the most recent transcript in the cwd —
useful when the window has been closed but the prior session
jsonl is still on disk (see "Optional resumption" below). To
re-engage a still-running retained worker you just paste into
the existing tmux window; no `--continue` call is needed.

After the user's follow-up is delivered, the worker should
re-wrap with a fresh `monitor/ng wrap-up` once the new task
finishes (auto-retain refreshes the TTL on each successful
wrap-up).
