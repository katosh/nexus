# nexus.window-cleanup: interactive windows

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## Interactive-window auto-retire lifecycle

Windows spawned with `--kind interactive` (see
`skills/nexus.tmux-spawn/SKILL.md`) are operator-engaging conversation
windows that should **last, but not forever**. Their lifecycle diverges
from task workers in two important ways:

- They are NOT retire-eligible on a normal `wrapped + idle` cycle
  (the operator may return with follow-up questions).
- They ARE retire-eligible once the operator has been away for a full
  reminder period: the watcher emits `engaged-close-reminder` (see
  the window-cleanup trigger table above) after
  `monitor.operator_engaged_close_reminder_seconds` (default 86 400 = 24 h).

**The orchestrator CONSUMES the `engaged-close-reminder` signal for
interactive windows by running the interactive auto-retire flow below.**
No new watcher timer is needed — the reminder is already the
"operator away too long" surface.

### Interactive auto-retire flow

When the watcher emits `engaged-close-reminder` for a window AND that
window's provenance record (`monitor/.state/windows/<window>.json`)
has `"kind": "interactive"`:

1. **Verify a resumable provenance record exists.** The session-id
   must be resolvable by `monitor/spawn-worker.sh --resume --dry-run
   <window>`. If it fails, attempt to collect it from the heartbeat
   (`monitor/.state/heartbeat/<window>.json`) and log a `window-close`
   event manually with `session-id=` captured — so resume is possible.

2. **Refresh the overview registry.**
   ```bash
   monitor/ng interactive-sessions --upsert-overview
   ```
   This ensures the overview shows the window as available for resume
   BEFORE it closes.

3. **Run the standard pre-close check.** Skip the wrap-up requirement
   for interactive windows: they may not have filed a formal report
   (they are conversation windows, not task workers). The orchestrator
   still verifies the session-id is logged and that no active work is
   in flight (pane not `busy`).

4. **Close the window** using the standard mechanism (log `window-close`
   with `reason=interactive-auto-retired`, then `tmux kill-window`).

5. **Tombstone any pending decision** for the window:
   ```bash
   monitor/ng decision-ack "$WIN" --all --reason interactive-auto-retired
   ```
   (`--all` is a no-op-with-a-diagnostic when the window has none. The
   hand-rolled loop this replaces wrote the tombstone *alongside* the
   live `.json` and therefore suppressed nothing — see the Tombstone
   recipe above, `#790`.)

### Distinction from task retire

| Aspect | Task worker | Interactive window |
|---|---|---|
| Retire trigger | `wrapped + idle` or `idle-too-long` | `engaged-close-reminder` (operator away ≥ reminder period) |
| Wrap-up required before close? | Yes | No (conversation window; session-id record is sufficient) |
| Overview registry updated? | No | Yes (step 2 above) |
| Close reason | `wrapped-idle` / `long-idle-no-report` | `interactive-auto-retired` |
| Resume path | Fresh worker with `-r prior-report` | `monitor/spawn-worker.sh --resume <window>` |

### Configuring the inactivity threshold

The interactive auto-retire TTL is driven by the same config key as the
`engaged-close-reminder` cadence:

```
monitor.operator_engaged_close_reminder_seconds  (default 86400 = 24 h)
MONITOR_OPERATOR_ENGAGED_CLOSE_REMINDER_SECONDS  (env override)
```

To adjust it (e.g. shorten to 4 h for transient interactive sessions):

```yaml
# config/nexus.yml
monitor:
  operator_engaged_close_reminder_seconds: 14400
```
