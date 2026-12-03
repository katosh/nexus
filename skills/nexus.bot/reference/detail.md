# nexus.bot: detail

Reference detail moved out of `../SKILL.md` by <your-org>/nexus-code#1949, verbatim.

## The bot is the DEFAULT — the `gh` wrapper is a BACKSTOP

A bare `gh <write>` normally runs as the bot. **Do not rely on that.**
Lead with `GH_TOKEN=$("$NEXUS_ROOT"/monitor/mint-token.sh) gh <write> …`
and then assert the identity with
`"$NEXUS_ROOT"/monitor/assert-bot-author.sh <url>`. The wrapper has been
observed broken on a live clone — five operator-authored writes in one
day (`#497`) — and the failure is silent by construction: the write
succeeds, GitHub mutes the operator's self-notification, and the thread
goes dark. The assertion is the only loud check, and it is independent
of whether the wrapper is healthy — so lead with the explicit mint +
`assert-bot-author` REGARDLESS. The wrapper is what catches the quick
ack you fire off without thinking; it is not the mechanism you design
around. A PATH-FRONT `gh` wrapper (`monitor/ghwrap/gh`) is prepended to
the front of `PATH` for every agent process: process-wide by
`monitor/locals-env.sh` (full mode), and re-asserted to the FRONT
per-command by a shared snippet (`monitor/shellenv/front-path.zsh`)
sourced from `.zshenv` AND the interactive/login proxies
`.zshrc`/`.zprofile`/`.zlogin` (reached via
`ZDOTDIR=$NEXUS_ROOT/monitor/shellenv`). The per-command force-front is
the load-bearing bit — `~/.zshenv`/`~/.zshrc` re-prepend linuxbrew (where
the real `gh` lives) on every shell, so the wrapper dir is pushed back to
the front AFTER that, winning the race (<your-org>/nexus-code PR #349,
operator request comment 4795415597).

`#578` closed the specific hole behind the `#497` breakage — the
Claude Code Bash tool sources a PATH SNAPSHOT captured by a
LOGIN+INTERACTIVE shell, and the `.zshrc` proxy re-prepended linuxbrew
without re-fronting, so the snapshot buried the wrapper — by re-fronting
in all four proxies, AND made wrapper reachability a fail-CLOSED
spawn-time precondition (`monitor/assert-shims-wrapped.sh`, run by every
agent launcher). So the bare-`gh` backstop is now RELIABLE rather than
silently broken.

`#589` generalised that precondition. The PATH root cause is not
`gh`-specific — it buries EVERY PATH-front shim at once — and the other
shims fail in the opposite direction: an unwrapped `gh` is fail-SAFE by
accident (the scoped `GH_CONFIG_DIR` leaves it with no credentials),
whereas an unwrapped `pip` is fail-OPEN and takes the node down
(`#487`). So the guard now enumerates the shim set from the shim
DIRECTORIES (`monitor/*wrap` → `gh`, `pip`, `pip3`, `sandbox-notify`, …)
rather than a hand-maintained list, refuses if any is unresolved or
shadowed by an alias, and additionally OBSERVES that the worker's soft
`RLIMIT_NPROC` ceiling reaches a spawned child and grandchild (the
launcher's `ulimit -Su … || true` swallows its own failure, so the
ceiling cannot be inferred from the source). `monitor/assert-gh-wrapped.sh`
survives as a deprecated forwarding shim for stale launchers and forks.

`#612` gave it a THIRD outcome. When the guard cannot examine its subject at
all — `NEXUS_ROOT` unset, no shim dirs, no probe shell — it exits **79 "NOT
CHECKED"** rather than `0`, because a guard that did not run must not be
indistinguishable from one that passed. 79 still allows the spawn, but the
launcher records it as a durable row in
`monitor/.state/guard-unverified.log`, so "this agent started unverified" is
establishable after the fact; `NEXUS_REQUIRE_SHIM_CHECK=1` turns it into a
refusal. If you see that row for your own window, the bare-`gh` backstop was
NOT verified for your spawn — lead with the explicit mint and assert the
author, which you should be doing anyway.

That does NOT demote the lead-with-explicit rule: the
`assert-bot-author` loud check remains the only thing that catches an
identity slip from ANY cause, and in a spawn context with no operator
ambient auth the explicit bot-token mint is also what makes even READS
resolve. Explicit mint + assert stays the default; the reliable wrapper
is the safety net under it.

A real **executable** — not the earlier zsh *function* — because a
function only shadows `gh` inside the zsh shells that source it; the
wrapper, being on PATH, is inherited by EVERY child an agent spawns
(bash subshells, `python subprocess`, Makefiles). The classification
+ token logic is single-sourced in `monitor/gh-shim.sh`, which the
wrapper sources after resolving the real `gh` — the first candidate on
`PATH` that is not itself AND meets the declared capability floor (see
"Which `gh` client the wrapper runs" below). Passing the resolved
ABSOLUTE path into the shim is what makes it recursion-safe.

What it does, per invocation:

- **WRITE verb → auto-inject the bot token** (minted via
  `monitor/mint-token.sh`, the same source `ng` uses — no token
  logic is reimplemented). It FAILS LOUD on an empty/failed
  mint (refuses the call) rather than letting `GH_TOKEN=""` fall
  through to the operator's ambient auth (the security-boundary
  rule below).
- **READ + `gh auth …` → run as the OPERATOR, on the operator's own
  credentials.** Not "untouched": `locals-env` scopes the ambient
  `GH_CONFIG_DIR` to a credential-free dir (so an unwrapped `gh` fails
  CLOSED), and the wrapper RE-SUPPLIES the operator's real config for
  reads. So a read — including of a PRIVATE repo — succeeds with NO
  caller-supplied token; do NOT hand-roll
  `GH_TOKEN=$(./monitor/mint-token.sh) gh …` for a read. `gh auth token`
  is the user-PAT path `ng fetch-asset` needs.
- **`GH_TOKEN` already set → pass through unchanged.** The watcher
  and correct callers (incl. `GH_TOKEN=$(./monitor/mint-token.sh)
  gh …`) set it explicitly; the wrapper never double-injects.

Verb classification is **FAIL-CLOSED, and the table below is the READ
side** (`monitor/gh-shim.sh` branch 3, `<your-org>/nexus-code#568` A3). The
classifier does not enumerate writes: it enumerates the reads and
defaults **everything else to WRITE** — an unenumerated subcommand, a
subcommand a future `gh` adds, a command group the shim has never heard
of. This document enumerates the same side the code does, so the two
cannot disagree about what the DEFAULT is. It used to list the WRITE
side, and that list went stale the moment an arm was added: `gh project
item-create`, `gh codespace create`, `gh release delete-asset`, `gh repo
deploy-key add` and `gh agent-task create` all posted as the OPERATOR
until the polarity was inverted.

| Group | Classified READ (runs as the operator) when the subcommand is… |
|---|---|
| whole groups | `auth` · `alias` · `config` · `extension` · `completion` · `help` · `version` · `status` · `search` · `browse` — read-only, or purely local `gh` state. `gh auth token` is load-bearing: it is the user-PAT path `ng fetch-asset` depends on. |
| `pr` | list · view · diff · checks · status · checkout |
| `issue` | list · view · status |
| `release` | list · view · download |
| `repo` | list · view · clone · license · gitignore; `deploy-key`/`autolink` → list · view |
| `label` · `secret` · `variable` · `cache` · `gpg-key` · `ssh-key` · `org` | list |
| `gist` | list · view · clone |
| `workflow` · `agent-task` | list · view |
| `run` | list · view · watch · download |
| `codespace` | list · view · logs · ports · code · ssh · jupyter |
| `project` | list · view · item-list · field-list |
| `ruleset` | list · view · check |
| `attestation` | verify · download · trusted-root |
| `api` | a plain GET: no `--method`/`-X` in {POST,PATCH,PUT,DELETE}, not `graphql`, and no request body (`-f`/`-F`/`--field`/`--raw-field`/`--input`). **`api graphql` is a WRITE** — mutations are hard to tell from queries, so graphql defaults to the bot. |
| no group token | `gh` bare, or flags only (`gh --version`, `gh --help`). An UNRECOGNISED group is a WRITE. |

`gh <group>` with no subcommand prints help and is a read. Everything
not in that table is a WRITE and runs on the bot token.

**A fail-closed WRITE verdict announces itself on stderr** — `gh-shim:
\`gh <group> <sub>\` is not on any read allowlist — classified WRITE
(fail-closed), using the BOT identity.` — except for the long-familiar
writes (`pr create`, `issue comment`, `release upload`, …), which stay
quiet. Set `GH_SHIM_QUIET=1` if you parse stderr. The cost of the
inversion, stated honestly: a READ mis-classified as a WRITE runs under
the bot's installation token and can 404 on a repo where the bot is not
installed. That failure is LOUD and immediate; the one it replaced was
silent by construction (the `#497` signature). The remedy for both is
`GH_IMPERSONATE=1 GH_IMPERSONATE_REASON='…'`.

Scope: the wrapper is **inert for the watcher** (it runs with
`WATCHER_WINDOW` set and presets `GH_TOKEN` inline, so its
deterministic `gh` calls — including `snapshot_mentions`'
intentional user-PAT `gh api graphql` — short-circuit straight to
the real `gh`) and **inert for the operator's own interactive
shells** (they use `locals-env`'s PATH-only mode, which never
prepends the wrapper dir). A PreToolUse backstop
(`monitor/hooks/gh-write-guard.sh`) WARNS (does not block) if a `gh`
write bypasses the wrapper via `command gh` / an absolute path with
neither a token nor `GH_IMPERSONATE`.

## Why

GitHub mutes mobile push notifications for actions taken by the
recipient's own account. Any PR opened, issue created, or comment
posted as `@<user>` silently fails to notify `@<user>` — defeating the
whole point of the GitHub-issues control surface. The bot has its own
account (`<bot>[bot]`), so its writes always wake the user.

The bot also gives the watcher's eligibility filter a clean signal:
only comments authored by `github.user_login` are surfaced to the
monitor agent, so bot-authored content can never be mistaken for a
directive.
