# nexus.tmux-spawn: rationale

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## Why

In-process `Agent` sub-agents are:

- **Blocking** — they consume the orchestrator's turn until they
  return.
- **Distracting** — they pull the nexus away from its main
  monitor-agent responsibilities.
- **Context-hungry** — their final result funnels back into the
  orchestrator's context even when launched async, eating tokens for
  output the orchestrator doesn't need to see in detail.

Tmux agents, in contrast:

- Run **truly parallel** on their own compute.
- Land their output **in the real world** — commits, reports in
  `reports/`, GitHub comments — without ever traversing the
  orchestrator's context.
- Are **visible** (`tmux list-windows`), **inspectable**
  (`tmux capture-pane`), and **redirectable** (paste-buffer
  follow-ups).

The orchestrator learns about their progress through the watcher loop
(reports under `reports/`, the dashboard, `tmux list-windows` snapshots),
not through the Agent tool's transcript.

**Cross-session `SendMessage` WORKS between tmux-spawned sessions —
but it is NOT a drop-in replacement for a paste.** This paragraph used
to say the call fails ("No agent named 'orchestrator' is currently
addressable") and that real cross-session messaging needed Agent Teams.
That was true when it was written (`b0e44230`, 2026-06-02) and is false
now: the feature shipped in Claude Code **2.1.224**. Measured on
2.1.246 against a purpose-spawned probe peer, with a negative control
(`<your-org>/nexus-code#1043`):

- an idle peer is **woken** — it starts a turn with no other stimulus;
- a **busy** peer receives it *between tool calls, mid-turn*, without
  interrupting the running tool or aborting its remaining work;
- a dead peer **on the LOCAL registry** fails loud (`success:false`) —
  measured for both a graceful exit and a `SIGKILL`. This is a TIE, not
  a win: `paste-followup.sh` is fail-closed against a dead pane too:
  it `die`s at `paste-followup.sh:1030-1033` before the send-keys —
  once for a positively DEAD pane and once for a verdict it could
  not establish — and refuses outright at `paste-followup.sh:555`
  when `_pane-live.sh` is unavailable at all. `#745` (a paste into a dead pane kills
  the tmux server, 20/20 measured) is the hazard of **raw** `tmux
  send-keys`, which no nexus caller uses. **Do not generalise the loud
  failure past the local path:** a send to a dead peer's *Remote
  Control* registration was measured returning `success:true` with a
  `msg_id` ~3 min after `SIGKILL`, with no receipt written — i.e. success
  reported into a void;
- it fires the receiver's `UserPromptSubmit` hook and is visible in the
  receiver's pane.

**worker→orchestrator: use it.** That direction previously had no
mechanism at all, only the report + `ng wrap-up` event and
`sandbox-notify` (which has been observed missed). It is now carried in
the always-injected worker floor (`skills/nexus.worker-defaults`), so
every worker is told the capability exists; `<your-org>/nexus-code#1096`
is why.

**Resolve the name from `ListAgents`. Do not construct it, and do not
scan `~/.claude/sessions/` for it.** `ListAgents` is the only source
measured to answer this correctly, because it filters for LIVENESS and
the session files do not:

- **`cwd == $NEXUS_ROOT` is NOT unique.** This paragraph said "(measured
  unique)" and that was refuted on 2026-08-27: **two** rows matched, both
  named `orchestrator`, same `sessionId` and `bridgeSessionId`, different
  `pid` and different `pidDomain` — a stale row surviving a sandbox
  restart (`0:@388.%388`, pid dead) beside the live one (`0:@1.%1`).
  `ListAgents` listed only the live one.
- **The `monitor.target_window` equivalence did not typecheck.** That key
  is a window **NAME** (default `orchestrator`); the session row's `tmux`
  field is `session:@window-id.%pane-id`. No string match relates them.
  The key is also absent from `config/nexus.yml` here, so a bare
  `config/load.sh monitor.target_window` exits **2**; every real caller
  passes the `orchestrator` default (`spawn-worker.sh:1973`,
  `watcher/_config.sh:24`).

Since `#1047` the messaging name of a TMUX-BACKED session IS its tmux window
name. **The two name sets are NOT equal, though, and reading them as equal is
its own mis-delivery.** Measured 2026-08-28T00:1x PDT on this board:

```
ListAgents names (18 peers + self) : 19
tmux list-windows names            : 12
intersection                       : 11   ← every tmux-backed agent, name == window
ListAgents only                    :  8   ← Remote Control sessions, no tmux window
tmux only                          :  1   ← `services`, a window that is not an agent
```

So each side contains something the other does not: an addressable agent need
not have a window, and a window need not be an addressable agent. **Never
enumerate `tmux list-windows` to find agents** — that is how you address
`services`, and how you miss every Remote Control peer.

The older hazard (a workdir-derived `nexus-code-agentmsg-1c` beside `-37`)
survives only on the DEGRADED path, where a Claude Code pin without `--name`
falls back to the derived form (`spawn-worker.sh:907` prints "NOT passing
--name; this worker self-names from its cwd basename"). That is the reason to
*read* the name rather than assume the window name, not a reason to go to the
session files.

**Never follow the `success:false` did-you-mean hint blind** — it
proposes near-neighbour names, and with sibling workers differing by two
characters (`overlay` beside `overlay-sk`) a blind retry is a
mis-delivery to the wrong agent. Re-read `ListAgents` instead.

**orchestrator→worker: keep using `monitor/paste-followup.sh`.**
A raw `SendMessage` fires the worker's `UserPromptSubmit` hook but
writes **no** `machine-input.tsv` stamp — six `SendMessage`s to a
worker produced zero ledger rows; two `paste-followup.sh` calls to the
same worker produced two.

It does **not** cause `operator-engaged`, and an earlier revision of
this paragraph wrongly said it did. The `UserPromptSubmit` hook fires
inside the *receiving* session, so the stamp carries the window's OWN
spawn session-id (`monitor/worker-heartbeat.sh` reads `.session_id`
from the hook payload); `_openg_prompt_is_self` (`_idle_probe.sh:1339`) compares it against
`windows/<window>.json`'s `session_id`, they match, and the SELF
branch at `_idle_probe.sh:2541` — which sits between MACHINE and
OPERATOR — classifies it as the worker's own pane activity. **The
stall-nag is not muted.**

**The real harm is that the re-task is INVISIBLE to the watcher**,
which is worse. A stamped paste re-anchors the window's idle-age and
supersedes its last wrap-up; a raw `SendMessage` does neither. So a
wrapped worker re-tasked by raw `SendMessage` never supersedes its
wrap-up, and once it idles again it classifies **`wrapped`** — an
affirmative all-clear for work it never reported.

**Live `pane-state` busy is NOT a backstop for this.** It defers
retirement and does not restore the report signal; by consuming the
standing `window-retain` it *promotes* the row from a suppressed
`retained` to a confident `wrapped`. `retire-preflight.sh:1609-1631`
applies the same `up_is_self` qualifier and will not defer either.
The failure mode is a **silently unreported task**, stated by the
board as a completed one.

`paste-followup.sh` also confirms submission against the target's own
transcript and reports exit 3 rather than asserting an outcome it did
not observe. That check cannot see a `SendMessage` at all: cross-session
messages arrive `promptSource=system`, `isMeta=true`, and the
`_JQ_SUBMISSION` filter at `paste-followup.sh:660-671` rejects both
(`select((.isMeta // false) | not)` and
`.promptSource != "system" and .promptSource != "sdk"`).
`SendMessage` confirms hand-off, not that the peer acted.

For worker-pane inspection, call `monitor/pane-state.sh <window-index>`
instead of parsing `tmux capture-pane` output yourself.
**`monitor/pane-state.sh --states` IS the vocabulary — run it
rather than trusting any list, here or elsewhere.** At the time of
writing it prints twelve: `idle | busy | user-typing |
autosuggest-only | empty | blocked | absent | over-limit |
working-background | working-self-paced | idle-orphan-async |
unknown`. The line also reports `active=<0|1>` and
`input=<typed|ghost|blank|?>` — the latter is the source-of-truth
for "is this real user input or just Claude Code's autosuggest
ghost", which is undecidable from plain text.

Do not match against a shorter list, and **never make a kill
decision from a list you enumerated by hand** — ask
`monitor/_bookkeeping.sh:bk_pane_kill_authorized`, an allowlist
(`idle`, `autosuggest-only`, `absent`, `idle-orphan-async`) with a
default-DENY arm. `working-background` and `working-self-paced`
both mean the worker is ACTIVE; `empty` means "don't know yet";
`unknown` means the classifier could not look at all. Dropping any
of them into a permissive else branch is how a live worker gets
retired — the misread that `retire-preflight.sh` Hard gate 0
exists to prevent (2026-06-15). Three FIELDS ride the `busy` line rather than
being states of their own — `queued=1` (input already waiting
behind a running turn: do not paste again), `throttled=1`
(mid-turn under `/low-priority`, retry banner up, no tokens
moving) and `retrying=<k>/<N>` (the request FAILED and the harness is
re-sending it by itself — the pane every agent shows during a backend
outage; `<your-org>/nexus-code#1552`).

**Manual fallback** when the helper returns something surprising or
appears miscalibrated (e.g. after a Claude Code release): inspect
the raw escape sequences yourself with

```sh
tmux capture-pane -t 0:<win> -e -p -S -10 | cat -v
```

and look at the line containing `❯<NBSP>` (the input row).
`cat -v` renders ANSI escapes as `^[`, so the markers are visible
as plain text:

| `cat -v` rendering         | Meaning                                  |
|---|---|
| `^[[7m<char>^[[0;2m...`    | autosuggest (dim ghost) — ignore         |
| `^[[38;5;231m...`          | bright user-typed text — respect         |
| `^[[7m ^[[0m` (space only) | empty input box                          |
| `↓ <N> tokens` near input  | active spinner — agent is busy           |
| `✻ <Verb>ed for <dur>`     | past-tense banner — agent is idle        |

If a Claude Code update shifts these markers (e.g. `0;2m` → `2m`
alone), update `_detect_autosuggest` / `_detect_user_typing` /
`_detect_busy` in `monitor/pane-state.sh` — they're the single
edit points.

When Agent Teams pane splitting fails (common in nested tmux / sandbox
environments), the prompt-file + launcher pattern is the reliable way
to spawn. **Never pass prompts inline via shell expansion** — it
breaks in nested tmux.

### Inline fallback (bootstrap only)

If `monitor/spawn-worker.sh` is unavailable — fresh clone that
hasn't synced this helper, ad-hoc spawning from a directory that
isn't a nexus root, or debugging the helper itself — fall back to
the inline pattern. **The orchestrator must inject the worker
floor manually in this case** — copy the `## Worker floor` body
from `skills/nexus.worker-defaults/SKILL.md` into the prompt above
the task content.

```bash
cat > /tmp/prompt-TASKNAME.txt <<'EOF'
[paste the ## Worker floor body verbatim here]

---

Your task-specific prompt.
EOF

# Resolve $CLAUDE_BIN: project-local install if present, else system
# claude on PATH. Spawn surfaces in monitor/ all source
# `monitor/_claude-bin.sh`; this inline fallback inlines the same logic
# so a bootstrap operator without the helper still picks the right
# binary.
CLAUDE_BIN="${CLAUDE_BIN:-}"
if [[ -z "$CLAUDE_BIN" ]]; then
    if [[ -x "$NEXUS_ROOT/node_modules/.bin/claude" ]]; then
        CLAUDE_BIN="$NEXUS_ROOT/node_modules/.bin/claude"
    else
        CLAUDE_BIN="$(command -v claude)"
    fi
fi

cat > /tmp/launch-TASKNAME.sh <<LAUNCHER
#!/bin/bash
prompt=\$(</tmp/prompt-TASKNAME.txt)
rm -f /tmp/prompt-TASKNAME.txt /tmp/launch-TASKNAME.sh
"$CLAUDE_BIN" --dangerously-skip-permissions "\$prompt"
LAUNCHER
chmod +x /tmp/launch-TASKNAME.sh

tmux new-window -d -n 'TASKNAME' -c '/path/to/workdir'
tmux send-keys -t 'TASKNAME' '/tmp/launch-TASKNAME.sh' Enter
```

### Why this shape

- **Floor injection by the launcher, not the orchestrator.** The
  irreducible safety floor lives in one editable file
  (`skills/nexus.worker-defaults/SKILL.md`); the spawn mechanism
  distributes it. Worker prompts under `work/<project>/` cwd
  cannot resolve relative `skills/` paths, so a "read this skill
  first" instruction would silently fail. Injecting the floor
  body sidesteps the path problem entirely.
- **Prompt file, not shell expansion.** Inline `"$(cat ...)"` or
  single-quoted multi-line prompts break with special characters,
  nested quotes, and zsh escaping in tmux. The `<<'EOF'` heredoc
  preserves the prompt verbatim.
- **Separate `new-window` and `send-keys`.** Combining them as
  `tmux new-window -n name "command"` can fail silently in nested
  tmux sessions.
- **`-d` flag.** Creates the window without switching the attached
  client's focus; the orchestrator keeps its current view.
- **`-c <absolute-workdir>`.** Sets the working directory for the
  spawned agent. Use absolute paths (e.g.
  `$NEXUS_ROOT/work/<project>`). Pass the worker's actual work dir,
  not the nexus root.
- **Self-cleaning.** The launcher removes its own temp files after
  reading them, so /tmp doesn't accumulate prompt scraps.
- **`"$CLAUDE_BIN" --dangerously-skip-permissions "$prompt"`.** Positional
  arg starts an **interactive** session with the prompt as the first
  user turn. Do not use `-p`/`--print` — that's non-interactive print
  mode and exits after one turn. `$CLAUDE_BIN` resolves to the
  project-local install (`$NEXUS_ROOT/node_modules/.bin/claude`) if
  present, otherwise system `claude` on PATH. `monitor/_claude-bin.sh`
  is the shared resolver; spawn surfaces source it before writing the
  launcher heredoc.

## VI-mode hazard (context for the helper's insert-mode guard)

Claude Code uses VI keybindings. If the agent is in **normal mode**
(no `-- INSERT --` in the status bar), keystrokes are interpreted as
VI commands and a raw-pasted message is silently lost (or worse,
executes random VI motions on the prompt line).

`monitor/paste-followup.sh` already sends the `i BSpace` insert-mode
guard before every paste (the `i` switches to insert mode when
needed and self-inserts otherwise; the `BSpace` erases the
self-inserted character — safe in both modes). Nothing to do
manually; this section survives as documentation of the guard's
purpose.

### A shared clone has a shared INDEX, and correct staging does not protect it

`<your-org>/nexus-code#1308`. Three agents in one clone. Agent A staged its
own paths explicitly. Agent B staged its own path explicitly — the
documented reason to stage, so `guards-for-diff` can see an untracked
file (`#1054`). Agent C then ran a **pathless** `git commit` after its
own explicit `git add`, and the commit swept **six files across three
agents** into one commit, freezing a **mid-flight** version of another
agent's file (blob `e44bb051d6d0` in the commit against `3d01e10a3914`
in the working tree minutes later — so that agent's next `git diff HEAD`
would have compared against a snapshot of its own half-finished work).

**Every `git add` involved was correct and explicitly path-scoped.** The
defect is one level down: `git commit` without a pathspec commits the
**entire index**, and the index is shared. So the natural remedy —
"stage explicit paths" — is necessary and **not sufficient**, which is
the shape this workspace warns about everywhere else: it *feels* like
the fix and leaves the hazard. Nothing detected it; another agent
noticed an unexpected HEAD move.

**The remedy has a caveat `#1308` does not state, and it is a second
silent loss.** `git commit -- <paths>` is pathspec-scoped and does
protect the siblings — but it commits **WORKING-TREE** content, not what
you staged, and then **overwrites the index entry too**. Measured on
this host, git 2.17.1, in a throwaway fixture: `a.txt` staged at `v2`
and edited on to `v3` in the worktree, with a sibling's `sibling.txt`
also in the index —

    BEFORE  staged a.txt=v2  worktree a.txt=v3  index=[a.txt sibling.txt]
    git commit -m scoped -- a.txt
    AFTER   committed a.txt=v3  files=[a.txt]  index still=[sibling.txt]
            worktree a.txt=v3   staged a.txt now=v3

The sibling survived; the **deliberate partial stage did not**. A worker
that staged a reviewed hunk and kept editing gets the *unreviewed* edit
committed, silently, at rc 0. So the remedy trades a loud-ish
cross-agent sweep for a quiet within-agent one.

**What to put in the brief, in order of preference:**

1. **A worker in a shared clone should not commit at all.** The
   orchestrator sequences commits — that is what was actually done on
   `#1308` after the fact, and it is the only form with no caveat.
2. If a worker must commit, brief it as **`git commit -m … -- <explicit
   paths>`**, *and* brief the caveat: the worktree is what lands, so do
   not leave a partial stage you care about.
3. **Isolation beats discipline.** If the legs need to commit
   independently, give each its own worktree or clone — the index is
   then not shared and neither remedy is needed. Lockfiles are not the
   mechanism; isolation is.

The same shared-clone class covers two more hazards worth naming in a
fan-out brief: **concurrent runs of one suite produce false reds** (`#1308`
§1 — measured `130 passed / 1 failed` overlapped against `128 / 0` solo,
and separately a `test-helper-honesty` red under three overlapping
`ng guards-for-diff --run` jobs), and **an accidental `async-run` job
cannot be stopped by its launcher** (`#1308` §3). Tell each leg to give
every scratch path a **unique per-leg** directory: a shared one silently
destroyed a parent's fixtures. **And "scratch" never means `/tmp/c$(id -u)`**
(<your-org>/nexus-code#1422): that directory holds SOCKETS ONLY — its short
name exists for the 107-byte `sun_path` limit — and briefs that named it
as general scratch left 16.5 GiB of worker payload there, which the
tmpfs reaper deliberately never touches. Scratch goes under the session
scratchpad (`$TMPDIR`, the directory the spawn brief names) or inside the
leg's own clone; the tmpfs reporter (`tmpfs-check` in
`monitor/services.registry.example`, `#1441`) now flags non-socket
bytes under `c$(id -u)` as a contract violation.

### Why three tiers (orchestrator meta-knowledge)

The internal / user-public / external public split is about
**WHETHER** (per-action vs standing approval), not WHO (always
bot). Rationale:

- **Internal** writes have full operator authority by default —
  the user runs the lab/repo, standing approval is implicit in the
  monitor-agent contract.
- **User-public** writes reach the user's broader audience
  (open-source users, collaborators); the user has initiated the
  work but ongoing direction-changes need re-confirmation.
- **External public** writes touch repos the user does not
  control, with audiences who do not implicitly grant the bot any
  trust; every action needs explicit go-ahead, and internal
  identifiers must be redacted from anything that surfaces.

The orchestrator picks the tier from the target repo's
owner+visibility at spawn time and embeds the per-tier rule into
the worker prompt. Workers don't need the taxonomy; they need the
rule for their target.

## Skeptic spawn modes

`monitor/spawn-worker.sh` decides at spawn time whether the
worker's result will be independently validated by a skeptic. The
full skeptic protocol (mandate, the worker↔skeptic comms channel,
verdict ladder, recursion) lives in
`skills/nexus.skeptic/SKILL.md`; this section covers only the
**spawn-time decision** the orchestrator makes.

Three flags govern it:

- `--skeptic <require|auto|deny>` — the mode (default `auto` when
  unspecified).
- `--skeptic-depth N` — recursion counter (default 0).
- `--skeptic-role --skeptic-target <reviewed-window>` — passed
  only when spawning a skeptic itself, not a normal worker.
- `--skeptic-orig <original-worker-window>` — with `--skeptic-role`
  on a RECURSIVE (second-or-later) skeptic: the chain root, so the
  skeptic reviews the WHOLE chain (original worker + prior skeptic)
  and can adjudicate their disagreement. Defaults to
  `--skeptic-target`; `ng wrap-up` threads it forward in the
  recursive spawn command it emits.

The mode is stamped into the worker's provenance record
`monitor/.state/windows/<window>.json` (fields `skeptic_mode`,
`skeptic_depth`, `skeptic_role`, `skeptic_target`, `skeptic_orig`)
and read back authoritatively by `ng wrap-up`. It is **NOT** written
into an ordinary worker's prompt — the worker is not pre-warned of a
possible subsequent skeptic and learns of it only at wrap-up
(`skills/nexus.skeptic`). Only a `--skeptic-role` spawn carries a
`Skeptic role: YES` line in its `## Worker environment` header, since
being a skeptic IS its task.

### The three modes

| Mode | Meaning | Wrap-up behaviour |
|---|---|---|
| `require` | A skeptic MUST validate this worker's result. | `ng wrap-up` emits "SKEPTIC REQUIRED", sets a skeptic-pending marker; the task is not "done" until a skeptic returns a verdict. |
| `auto` (default) | The worker DECIDES at wrap-up whether a skeptic is warranted, per the responsible-default heuristic. | The worker applies the heuristic and must record the decision. |
| `deny` | No skeptic (trivial / low-impact / easily-reversible work). | Wrap-up records the denial. |

### Picking a mode at spawn time

Bias toward skepticism. When unsure, leave it UNSPECIFIED — `auto`
is the default and lets the worker make the responsible call at
wrap-up.

- **`require`** — high-impact core-infra changes
  (watcher/monitor/spawn/`ng`/skills/CI), scientific
  results/figures/gene-lists/data/analysis, external-public writes,
  or anything hard to reverse.
- **`deny`** — genuinely trivial, reversible work (doc typo,
  one-line config).
- **UNSPECIFIED (`auto`)** — anything else, or when unsure. The
  worker applies the responsible-default heuristic at wrap-up.

### The responsible-default heuristic (the `auto` decision)

Also printed by `ng wrap-up`. Spawn a skeptic when the task:

- (a) touched shared infrastructure;
- (b) produced or altered scientific
  results/figures/gene-lists/data/analysis;
- (c) made or proposed external writes;
- (d) involved non-trivial reasoning the worker is uncertain about;
- (e) has high blast radius / is hard to reverse.

Skip ONLY trivial, low-impact, easily-reversible, high-confidence
work.

### Spawning a skeptic to review a worker

```bash
monitor/spawn-worker.sh \
    -n <orig>-skeptic \
    -c <workdir> \
    -p /tmp/prompt-skeptic.txt \
    --skeptic-role \
    --skeptic-target <orig-window> \
    --skeptic-depth <N+1>
```

This records a `skeptic-spawn` action-log event and seeds the
comms channel for the reviewed task. The skeptic's prompt should
brief it per `skills/nexus.skeptic/SKILL.md`.

A skeptic makes as many passes as it needs, in dialog with the worker. A
skeptic of the skeptic spawns only on pushback (the reviewed party rejects
the prior skeptic's points); it reviews the **whole chain** and breaks ties.
Depth is capped at `monitor.skeptic.max_depth` (default 3); at the cap the
orchestrator decides. Full details in `skills/nexus.skeptic/SKILL.md`.

## Spawning interactive windows (`--kind interactive`)

Most workers are **task windows**: they pick up a scoped job, file a
report, and close. Append `--kind interactive` (and `--topic "…"`) to
`monitor/spawn-worker.sh` when instead you are opening an open-ended
conversation window that the operator may return to repeatedly — a
Jupyter exploration session, a data-investigation shell, a live
debugging companion.

```bash
monitor/spawn-worker.sh \
    -n jupyter-explore \
    -c "$NEXUS_ROOT/work/kompot" \
    -p /tmp/prompt-jupyter.txt \
    --kind interactive \
    --topic "kompot UMAP exploration — operator-interactive"
```

What `--kind interactive` changes:

- A **provenance record** is written to
  `monitor/.state/windows/<window>.json` with `"kind": "interactive"`.
  Its absence from any window marks it as operator-manual (the
  orchestrator must not manage it autonomously).
- The watcher's `engaged-close-reminder` signal — already emitted
  when the operator has been away for
  `monitor.operator_engaged_close_reminder_seconds` (default 24 h) —
  becomes the **auto-retire trigger** for interactive windows. No new
  timer is needed.
- The `--topic` string feeds the `monitor/ng interactive-sessions`
  registry command, which upserts a markdown table into the overview
  issue so the operator can see all open interactive windows and the
  commands to resume them.

Interactive windows are **NOT** retired on the normal
`wrapped + idle` task-worker cycle. See
`nexus.window-cleanup` "Interactive-window auto-retire lifecycle"
for the full close flow (overview refresh → pre-close check →
`tmux kill-window` → tombstone pending decisions).

### Session resume for interactive windows

```bash
# Respawn a closed interactive window:
monitor/spawn-worker.sh --resume jupyter-explore

# Or equivalently:
monitor/ng respawn jupyter-explore

# Refresh the overview registry after manually closing:
monitor/ng interactive-sessions --upsert-overview
```

### When NOT to use `--kind interactive`

- The worker will file a report and wrap up: use the default
  `--kind task` (or omit `--kind`).
- The session is ephemeral (one-shot command execution): no kind
  flag needed.
- You are running a dedicated Jupyter service (not a CC session):
  see `nexus.jupyter` instead.
