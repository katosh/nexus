---
description: "Registering, changing or removing a permanent service in the services cockpit (`monitor/services.registry`, `monitor/svc.sh`): registry row, URL convention, healthcheck design, supervision, exposure, verification."
---

# nexus.services — registering a permanent service in the cockpit

TRIGGER when: you are about to add a row to `monitor/services.registry`,
change one, or take one out; or `svc.sh status` printed
`WARN service … probes HTTP but shows no URL`.

Not this skill: responding to a `--- service health ---` emit is
`skills/nexus.service-recovery/SKILL.md`. JupyterLab and the remote SSH
endpoint have their own registrars (below); do not hand-write their rows.

The column-by-column reference, with every measured trap, is the comment
block in `monitor/services.registry.example`. This skill is the procedure;
that file is the specification. Where they disagree, the example file wins
and this skill has a bug.

## 1. Should it be registered at all?

**Only PERMANENT services go in the registry** (operator ruling,
2026-10-04). A registered row is relaunched by `bootstrap-recover.sh` after
every restart, health-checked by the watcher every cycle, and auto-restarted
on failure. That is the right contract for something the lab relies on
(a site, an overlay, a daemon), and the wrong one for anything you are
trying out.

| It is… | Do this |
|---|---|
| a temporary, testing or one-session server | run it unregistered: `monitor/async-run.sh --desc "<what>" -- <cmd>` or `monitor/ng longjob run --desc "<what>" -- <cmd>` |
| a JupyterLab | `monitor/jupyter-up.sh <project-dir>` (or `--root`); `--down` removes it. `skills/nexus.jupyter/SKILL.md` |
| the remote agent channel | `monitor/remote-up.sh`; `--down` removes it. `skills/nexus.remote-access/SKILL.md` |
| a permanent service of your own | the rest of this skill |

## 2. The row

One line, **TAB-separated** (not spaces), in `monitor/services.registry`
(operator-local, gitignored; copy the example file if it does not exist):

    <name>  <workdir>  <launch-cmd>  <healthcheck-cmd>  [<logfile>  [<policy>]]

| Column | What it is | Who reads it |
|---|---|---|
| `name` | tmux window name and idempotency key | svc.sh, bootstrap-recover, watcher |
| `workdir` | where launch and healthcheck run; ABSOLUTE (`~` and `$NEXUS_ROOT` expand); a missing workdir skips the row | all three |
| `launch-cmd` | a SUPERVISED restart loop (§4), never the bare server; its script path ABSOLUTE (`$NEXUS_ROOT/...` counts) | bootstrap-recover, svc.sh start |
| `healthcheck-cmd` | exit 0 healthy, 100 a FINDING, anything else DOWN (§3) | all three |
| `logfile` | optional; default `<workdir>/serve.log` | svc.sh logs, bootstrap-recover |
| `policy` | optional `auto-restart` (default) or `emit-only`; needs the 5th column present (leave it empty between two TABs) | the watcher's service-health task only |

**Absolute paths only** (<your-org>/nexus-code#1938). A relative workdir or
logfile resolves against whoever runs recovery (it opens the log before the
supervisor's `cd`), and a relative launch path leans on the cwd at exec.
`monitor/svc.sh lint` lists every row with a relative workdir, logfile or
launch path (exit 1); `jupyter-up.sh` and `remote-up.sh` refuse to write such
a row. Run `svc.sh lint` after adding a row by hand.

**`emit-only` is not "do not start".** It only means the watcher never
auto-restarts the row after a FAILURE; recovery still starts it after a
sandbox restart, which the tmpfs-guard reporter and nexus-remote-ssh depend
on. To keep a service from being started or restarted by anything automatic,
for a data-safety window, use `svc.sh hold` (§4).

**The URL convention.** The cockpit's DETAIL cell shows a copy-pasteable URL
taken from, in order:

1. the first `http(s)://…` in the healthcheck TEXT;
2. else `<workdir>/.deploy/endpoint`: one line, the URL, e.g.
   `http://localhost:8774/` (shape-validated; anything not URL-shaped is
   ignored).

Use (2) whenever the healthcheck is a script. **Never weaken a healthcheck
to get a URL into the cockpit**: a script is usually the better probe.
`svc.sh status` warns on stderr when a row's healthcheck probes HTTP
(curl/wget/a URL, in the row or in the script it names) and neither source
yields a URL (<your-org>/nexus-code#1742). Fix the warning by writing
`.deploy/endpoint`.

There is deliberately no URL column: three tools parse the registry
positionally, and a field that selects is not a label (#1050).

## 3. The healthcheck

The full reasoning, with the incidents behind it, is in the example file.
The rules:

- **Identity, not liveness.** The sandbox shares the host network
  namespace, so a port is host-global: another operator's process can win
  the bind and answer your probe. Ask for something only YOUR service
  produces: a marker string on a page you serve, an authenticated endpoint
  whose token lives in your tree (`monitor/jupyter-health.sh` is the
  reference), or a cryptographic identity (`monitor/remote-ssh-health.sh`).
  A bare `curl -fsS -o /dev/null http://localhost:PORT/` is a liveness
  PROXY; choose it knowingly.
- **Capture, then match:** `grep -q '<marker>' <<<"$(curl -fsS --max-time 3 …)"`.
  NEVER `curl … | grep -q …`: under `pipefail` (bootstrap-recover sets it)
  the early-exiting grep SIGPIPEs curl, and the check fails at the moment it
  found the marker, restarting a healthy service (#622).
- **Fast and side-effect free.** It runs every recovery sweep and every
  watcher cycle: a short `--max-time`, no writes, no builds.
- **Never `pgrep -f <name>`.** Agents' argv carries their whole prompt, and a
  prompt that merely quotes your script name satisfies it (#1222, #1073).
  Have the supervisor write a pid file and check
  `test -f x.pid && kill -0 "$(cat x.pid)"`, or check a heartbeat stamp's
  freshness.
- An `/healthz` route that returns your marker is the simplest way to
  satisfy all four.
- **Progress, not only liveness, for a loop whose every iteration can
  fail.** A watch or poller that catches its own errors and sleeps keeps
  a fresh heartbeat and a live pid while it achieves nothing. A
  pid-plus-freshness check then stays GREEN through an outage of the
  thing it watches: an evidence-site watch read healthy through repeated
  `FETCH-FAILED` iterations (2026-10-07). Have the loop record a
  consecutive-failure count beside its heartbeat (reset on success,
  written tmp+mv) and fail the healthcheck once it reaches N. Choose N
  knowingly and say why: one transient fetch failure is not an outage.
  `svc.sh` needs nothing new for this. Its contract is the healthcheck's
  exit code, so the counter belongs to the service, not to the cockpit.

## 4. Supervision

- The launch command is a **restart loop** in your project tree (the
  `run-supervised.sh` / `serve-supervised.sh` pattern): it starts the
  server, waits on it, logs the exit, sleeps, and starts it again, and it
  writes the server's pid for the healthcheck. The loop survives crashes
  inside a session; the registry survives the session itself dying.
- **Start, stop and restart with `monitor/svc.sh start|stop|restart <name>`
  only.** Registered services run as their own session leaders, which is
  exactly why `monitor/proc-kill-authorized` refuses them. That refusal is
  correct: never `pkill`, never signal by name.
- **`svc.sh stop <name>` is a durable stop** (<your-org>/nexus-code#1827). It
  writes `monitor/.state/services/<name>.stop-requested` (`at`/`iso`/`by`), and
  every automatic start path honours it: the watcher's service-health
  auto-restart opens no incident and never restarts, the `up`/boot recovery
  sweep skips the row, and an automated `svc.sh restart` (watcher,
  version-restart) is refused with rc 76. The cockpit row reads `STOPPED`,
  "stopped by request since <ts>". Only an explicit `svc.sh start|restart
  <name>` withdraws it — or a supervisor launched after the stop that is
  observed healthy (e.g. `jupyter-up.sh`), which the watcher records as
  `stop-request-superseded`. Use it to hold a service down, e.g. to pause an
  auto-deploy companion.
- **`svc.sh hold <name> --reason "<why>"` freezes a service as it is**
  (<your-org>/nexus-code#1938). It stops nothing. While
  `monitor/.state/services/<name>.hold` stands, the `up`/boot recovery sweep
  never starts the row, the watcher never restarts it (a DOWN one past grace
  escalates to the orchestrator, like `emit-only`), version-restart leaves it
  on its old code, `jupyter-up.sh` / `remote-up.sh` refuse to start it, and
  `svc.sh start|restart` refuse with rc 77, the operator's included unless
  `--force` (which overrides once and keeps the hold). The cockpit pins the row and leads its DETAIL with "HELD since <ts>
  by <who>: <reason>". `svc.sh release <name>` ends it and starts nothing.
  This is the tool for a data-safety window, not `emit-only` (which does not
  stop a full-stack restart from starting the service: 2026-10-23, 18:40).
  Release it when the window closes: nothing expires a hold.
- `auto-restart` is right when a blind restart is safe. Use `emit-only` for
  anything with side effects on relaunch, any network listener exposed
  beyond the host, and any reporter whose failure means "look at this".
- **Surviving a mount repair** (<your-org>/nexus-code#1938). The sandbox
  replaces the project bind after a filer blip, several times a day; every
  process whose cwd was inside the tree keeps a cwd on the OLD mount. That
  old mount keeps working for I/O (measured 2026-10-23: writes through fds
  opened before the swap landed in the live files, and a read through a
  detached cwd saw a file the watcher had just replaced through the live
  mount), but `getcwd()`, git and every printed path fail, and the cockpit
  reads the row `DEGRADED cwd detached`. So, in the supervisor script:
  1. start the long-lived SERVER with a cwd OFF the project tree (`cd /`, or
     a dir under `$TMPDIR`) and hand it absolute paths for everything it
     reads or writes (served dir, config, logs);
  2. re-enter the workdir BY PATH at the top of every loop iteration: copy
     the `>>> nexus cwd heal >>>` block from `monitor/remote-sshd-supervised.sh`
     (it refuses to land on the read-only parent mid-blip). The loop must
     TICK while the server lives (`sleep "$delay" & wait $!`, as that file
     does); a bare `wait "$pid"` never reaches the heal until the server exits;
  3. no need to re-open log fds periodically: a fd opened before the swap
     keeps writing to the live file.
  A supervisor with (2) but a server without (1) still reads DEGRADED. The
  cockpit and the watcher walk the supervisor's descendants AND its SESSION
  (<your-org>/nexus-code#1947), so a server that daemonized (reparented to
  init) is still seen while it stays in the session; one that calls `setsid`
  itself leaves it and is invisible. So do (1) in the script; do not rely on
  the cockpit to notice its absence.
- **The service is the supervisor's SESSION** (#1926, #1947). Recovery
  `setsid`s every supervisor, so `svc.sh stop` also stops what outlived it
  in its session (a daemonized child), and `restart` re-supervises. If
  something outside both the group and the session still serves after the
  stop, `restart` reports UNSUPERVISED (rc 1) instead of "healthy" (a labsh
  supervisor is launched to adopt it), and `status` reads such a row
  DEGRADED / `none`.
- Recovery waits, bounded (`NEXUS_RECOVER_LAUNCH_RO_WAIT`, default 30 s), for
  the tree to accept writes before launching, so a restart that overlaps a
  repair does not pin a service on the read-only parent.

## 5. Companion services (watch + auto-deploy)

A site that rebuilds from a repo usually wants a second row: a watcher that
deploys. The pattern that has held up in this workspace:

1. build into a STAGING directory, never in place;
2. smoke-check the staged build (the same marker the healthcheck uses);
3. swap atomically (rename a symlink or a directory), never copy over the
   live tree;
4. keep the last good build, so a bad deploy is one rename away from undone.

Give the companion its own row and its own pid/heartbeat healthcheck (§3).
It is a reporter, so `emit-only` is usually right.

## 6. Access

- Bind `127.0.0.1` unless the service is meant to be reached from other
  machines. When it is bound externally, the cockpit rewrites `localhost`
  in the URL to the host's FQDN.
- Who may reach it, and whether it needs auth, is the **operator's
  decision**. Ask; do not decide it in a worker.

### TLS for a registered service

A certificate and key the operator provides live in
`$NEXUS_ROOT/secrets/<service>/` (dirs 700, files 600, never committed:
`secrets/README.md`). **Paths only, never contents**: do not `cat`, print,
copy, upload or paste anything under `secrets/`; to inspect a cert use
`openssl x509 -in <cert> -noout -subject -enddate -fingerprint -sha256`.
Never add `-ext …` to that line: Homebrew OpenSSL (measured 4.0.3) then
prints a WRONG fingerprint at rc 0 with empty stderr, and one was published.
Fingerprint in its own call or as `openssl x509 -outform DER -in <cert> |
sha256sum`; prefer `/usr/bin/openssl` (the brew build also ships without
`openssl.cnf`).

- **Resolve the path in the supervisor, on every start**, and never
  hard-code it:

  ```bash
  cert=$("$NEXUS_ROOT"/monitor/secret-path.sh <service> tls-cert.pem) || exit $?
  key=$("$NEXUS_ROOT"/monitor/secret-path.sh <service> tls-key.pem)   || exit $?
  ```

  `secret-path.sh` resolves under the PRIMARY root from any clone and
  fails closed: rc 3 missing, 4 loose permissions, 5 wrong owner/kind or a
  symlink leaving `secrets/`. Make that rc the supervisor's exit status, so
  a broken secret restart-loops LOUDLY. **Never fall back to plain HTTP**:
  a service that quietly degrades still answers its healthcheck, and
  nothing ever reports the downgrade.
- `NEXUS_ROOT` is exported by `svc.sh` but NOT by the recovery sweep's
  headless launch, so a supervisor must find the resolver from its own
  path when the variable is unset. The resolver itself needs no env.
- One key shared by several services: a relative symlink inside
  `secrets/` (`secrets/<b>/tls-key.pem -> ../<a>/tls-key.pem`). The
  resolver refuses a symlink that points outside the tree.
- Healthcheck: probe `https://127.0.0.1:<port>` with `curl -k`. The cert
  names a person or a host, not `127.0.0.1`, so verification would fail on
  loopback. Identity still comes from the auth check (§3), not from TLS.
- `monitor/secrets-guard.sh`, run by the `leak-screen` workflow, refuses
  any tracked path under `secrets/` except the template README and
  `.gitignore`, `git add -f` included. A secret that was ever pushed must
  be ROTATED: untracking it leaves it in history.

## 7. Verify before you call it done

- [ ] `monitor/svc.sh status` shows the row **UP** with its URL, and prints
      no `WARN` for it.
- [ ] The healthcheck goes non-zero when the server is stopped, and a
      foreign listener on the port would fail it (identity, §3).
- [ ] `monitor/svc.sh restart <name>` brings it back UP.
- [ ] It survives a restart: `monitor/bootstrap-recover.sh` relaunches it
      when it is down and has no window.
- [ ] `monitor/svc.sh logs <name>` shows its log.
- [ ] Every path the row names passes `test -x`. `svc.sh` execs registry
      scripts by path, so a frozen 0444 script fails "Permission denied"
      while a test calling `bash <script>` passes. Freeze executables 0555
      in a new versioned directory; never chmod a cited copy.
- [ ] `svc.sh status` shows it SUPERVISED, not only healthy. `svc.sh`
      finds a supervisor by the registry launch basename in its cmdline;
      a shim ending `exec run-supervised.sh` drops that name and the live
      supervisor reads dead. Read the launcher to its last line.
- [ ] Nothing it reads depends on someone else's fetch. A service reading a
      remote-tracking ref it never fetches froze when the pusher moved off
      a linked worktree. Before moving work off a worktree or shared repo,
      grep every registered service's config for the old path and `*_ref`
      keys, and repoint them in the same step.

## 8. Removing a service cleanly

1. `monitor/svc.sh stop <name>`.
2. Delete its row from `monitor/services.registry`. A managed row is
   removed by its registrar instead: `jupyter-up.sh … --down`,
   `remote-up.sh --down`.
3. Check `monitor/svc.sh orphans` for anything it left running, and retire
   such a leftover with `monitor/svc.sh retire-orphan`, never by signal.
4. Leave or remove `<workdir>/.deploy/endpoint` as you like: without a row,
   nothing reads it.
