---
description: "JupyterLab as a nexus service: `monitor/jupyter-up.sh`, one work-root session with all project kernels, per-project mode, agent access via labsh-root.sh, supervised revival. Builds on <yourlab>.labsh."
---

# nexus.jupyter — JupyterLab as a supervised nexus service

TRIGGER when: a user asks for a "jupyter" / "jupyterlab" / "notebook
session" (with or without specifics); a worker needs a persistent
kernel that survives across agent turns AND across reboots; an agent
should "chime in" on a notebook a human has open; a project's
JupyterLab should come back by itself after a crash or machine
restart; a project kernel needs registering.

This skill is the nexus *service* layer. The labsh *primitives*
(`start`/`stop`/`kernel add`/`kernel exec`/`kernel inspect`/`notebook
attach`/`notebook append`, shared-node etiquette, networking, the
Rust/AI-extension fallback chain) are documented in the **`<yourlab>.labsh`**
skill (`~/.claude/hpc-skills/skills/<yourlab>.labsh/SKILL.md`) and
`work/labsh/doc/labsh.md` — read those for anything kernel-level. Here:
how a project's labsh JupyterLab becomes an activate-once, self-healing,
boot-surviving nexus service, and what to do by default.

## The foolproof default

**When a user asks for "a jupyter session" with no project specified
(or wants to roam across projects), run exactly this and relay the
output:**

```bash
monitor/jupyter-up.sh --root
```

ONE JupyterLab, registered as the single service `jupyterlab`, with EVERY
project's venv available as its own kernelspec (`proj-<project>`) —
browse into any `work/<project>/` and open a notebook on that
project's kernel. `monitor/jupyter-kernel-crawl.sh` registers the
kernels: fired async at activation, re-run by the supervisor every
~10 min (`LABSH_SVC_PERIODIC_EVERY`), runnable on demand. Idle
kernelspecs cost nothing — a kernel process only spawns when a
notebook attaches — so registering all projects is free until used.
New project appears under `work/`? It gets a kernel on the next
crawl, no re-activation. Deleted project? Its stale `proj-*`
kernelspec is pruned on the next crawl.

**When the request names ONE project and isolation matters (its own
port/token/lifecycle, or a server rooted inside the project), use
per-project mode:**

```bash
monitor/jupyter-up.sh /path/to/project
```

Both are idempotent and safe to re-run anytime ("is it up?" → just
run it again). The activate path either way:

1. **Kernel(s)** — root mode launches the kernel crawl (async);
   per-project mode runs `labsh kernel add` if no kernelspec is
   registered (reuses an existing `./.venv`, creates one otherwise —
   also idempotent).
2. **Registry** — ensures the service row (`jupyterlab` /
   `jupyter-<project>`) in `monitor/services.registry`, which makes it
   a real service: `bootstrap-recover.sh` revives it on boot, `svc.sh`
   shows and manages it.
3. **Start** — launches `monitor/labsh-supervised.sh` headless through
   recovery's own idempotent decision path (healthy / already
   supervised → leave alone; never a second server).
4. **Report** — waits for the healthcheck, prints the access URL with
   its token REDACTED, the token path, and the agent quickstart. The
   full tokened URL goes to `monitor/.state/services/<name>.url` (mode
   0600), which the banner names — the same file `svc.sh status` writes
   (<your-org>/nexus-code#1803). Never `cat` that file, `labsh url` or the
   token file in an agent session: whatever a tool prints lands in the
   transcript, and from there in reports and issue comments. Hand the
   operator the file PATH.

Then interact through labsh, exactly as `<yourlab>.labsh` documents:

```bash
cd /path/to/project
labsh notebook attach analysis.ipynb        # ensure a kernel for the notebook
labsh kernel exec -n analysis.ipynb 'CODE'  # stateful; persists across turns
labsh kernel inspect -n analysis.ipynb      # whos-style live variables
labsh kernel find QUERY                     # resolve "the alignment notebook"
```

The operator never needs to know any of the underlying details — don't
make them choose ports, venvs, or supervision modes unless they ask.

## Where the root session runs (<your-org>/<your-nexus>#560)

The browser root is a scratch directory on /shared-scratch
(`monitor/jupyter-root-dir.sh path`), NOT the nexus tree: the nexus
mount goes read-only now and then, and a service whose cwd sits on it
gets restarted (kernels lost). The directory is read-only (0555) and
holds only symlinks, each named after its target under `$NEXUS_ROOT`:

| Link | Why |
|---|---|
| `work` | notebooks and project venvs; the crawl's `proj-*` kernels |
| `reports` | read reports from the Lab |
| `data`, `figures` | shared data root and figure exports (linked only if present) |
| `.jupyter` -> `work/.jupyter` | the service's state: token, kernelspecs, server pin, runtime, logs (hidden in the UI) |

Never linked: `secrets/`, `monitor/`. **Open and save notebooks under
`work/`**: the top level is read-only, because /shared-scratch purges files
30 days after creation. Nothing there is irreplaceable; `jupyter-root-dir.sh
ensure` rebuilds it at activation, every supervisor tick and before
recovery. Everything durable stays in `work/.jupyter`, so the token,
`labsh-root.sh`, `jupyter-health.sh` and the crawl are unchanged.

The server starts with `--ServerApp.root_dir=$NEXUS_ROOT` (what labsh
maps notebook paths against) and `--FileContentsManager.root_dir=<scratch>`
(what the browser shows), both in `work/.jupyter/labsh-service.opts`.
Because link names mirror `$NEXUS_ROOT`, `work/p/a.ipynb` is the same API
path either way; a kernel's cwd is the notebook's real directory.
`NEXUS_JUPYTER_ROOT_DIR=none monitor/jupyter-up.sh --root` returns to the
old layout (rooted at `work/`).

### Upgrading a clone that already runs `jupyterlab`

- **On pull, nothing happens.** The running server keeps serving. A restart that finds it still serving (the watcher's version restart after a pull, or an adopted orphan) adopts it in place and kills nothing.
- **The move happens at the next launch with no live server.** That covers `monitor/svc.sh restart jupyterlab`, the watcher's revival of a dead service and boot recovery. Recovery then re-runs `jupyter-up.sh --root --no-start`, which rewrites the row to the scratch root.
- **What carries over.** All state stays in `work/.jupyter`, so the port, token, URL path and kernelspecs carry over unchanged. Repeat runs change nothing.
- **To move now:** `monitor/svc.sh restart jupyterlab`. Running kernels are lost, as with any restart.
- **Fallbacks.**
  - No `/shared-scratch/*/<user>`: nothing changes and nothing is moved.
  - A scratch root that cannot be prepared: the service stays at, or returns to, `work/`, with one `WARNING` line. It is never failed over this.
- **A clone that never ran JupyterLab** is unaffected: nothing is started.

## Project agents on the ROOT session (`labsh-root.sh`)

labsh anchors on `$PWD` — server discovery, the helper venv, and the
token all live under `./.jupyter`. The root session's `.jupyter` is at
the WORK ROOT, so a bare `labsh notebook attach` inside
`work/<project>` cannot see the root server. A project agent targets
it through the wrapper (it points `JUPYTER_CONFIG_DIR` /
`JUPYTER_DATA_DIR` at the work root and execs labsh; relative
notebook paths still resolve against the agent's cwd):

```bash
cd work/myproj
monitor/labsh-root.sh notebook attach analysis.ipynb --kernel-name proj-myproj
monitor/labsh-root.sh kernel exec -n analysis.ipynb 'CODE'   # stateful
monitor/labsh-root.sh url                                    # root server URL — prints the TOKEN; operator use only
```

The `--kernel-name proj-<project>` on the FIRST attach is what binds
the notebook to that project's venv; after that, `kernel exec -n`
finds the running kernel by notebook path (a process scan — also
works with bare `labsh` once the kernel is alive, but use the wrapper
for everything root-session so the failure modes stay boring).

Caveats: lifecycle verbs pass through too — `labsh-root.sh stop`
stops the SHARED root server (the supervisor bounces it, everyone's
kernels die). Stick to kernel/notebook/url/token verbs. If the same
notebook also has a kernel under a per-project server, `-n` will
report the ambiguity and refuse — disambiguate with `-k PID`.

## Decision tree (when something isn't the default)

- **Already running?** `jupyter-up.sh` re-run is a no-op that prints
  the URL. `monitor/jupyter-up.sh DIR --status` for a one-liner;
  `monitor/svc.sh status` for the whole stack.
- **No kernel yet?** The default path auto-registers. Extra packages at
  creation: `--pkgs "scanpy kompot"`. Later:
  `labsh kernel install PKG...` (per `<yourlab>.labsh`).
- **Existing venv elsewhere (Lmod python, shared env)?**
  `monitor/jupyter-up.sh DIR --venv /dir/containing/venv` — the
  argument is the directory CONTAINING `.venv`, not the `.venv`
  itself. Uses `labsh kernel register --project` (bakes
  `LD_LIBRARY_PATH` into `kernel.json` — required for Lmod-built
  pythons).
- **Port collision?** Not your problem: first start picks a
  deterministic per-project port in 9700–9949; labsh auto-increments
  past anything taken, and the supervisor persists the ACTUAL port to
  `.jupyter/labsh-service.env` so the healthcheck follows. Pin one
  explicitly with `--port N` only if the user asks.
- **Multiple projects?** The root session already covers them all from
  one server (kernelspecs `proj-<dir>`, namespaced by directory name —
  a same-name-after-sanitization clash is refused and logged, never
  clobbered). Per-project services remain available and coexist with
  the root session: each is its own service (`jupyter-<basename>`,
  path-hash-suffixed on basename clashes) with kernelspecs under its
  own `.jupyter/` — no cross-project collisions, ever.
- **Crawl now, not in ~10 min?** `monitor/jupyter-kernel-crawl.sh` runs
  on demand (idempotent; concurrent crawls are flock-guarded). Crawl
  log: `work/.jupyter/labsh-periodic.log`. The crawl never installs: it
  registers only a venv that already contains `ipykernel` and skips (and
  logs) the rest, so a pinned or digest-asserted venv is never touched.
  A venv on an Lmod python without the module loaded fails registration
  (logged, skipped) until activated with the module environment available.
- **Locked-down access?** `--ip 127.0.0.1` (SSH tunnel to use the UI),
  `--https` (self-signed TLS). Persisted; replayed on every restart.
  Default matches labsh: `0.0.0.0` + token auth — fine on the campus
  network, and the activation output warns like labsh does.
- **Human + agent on the same kernel?** Built in: the human opens the
  URL from the 0600 file the banner names and works in the browser; the agent `labsh kernel exec`s
  against the same kernel from the CLI. Same server, same namespace.
  If the human already started `labsh` by hand, activation ADOPTS that
  server rather than starting a second one.
- **Server died / machine rebooted?** Nothing to do. The supervisor
  bounces a dead server within ~45 s; `bootstrap-recover.sh` (run on
  orchestrator wake / `svc.sh up`) relaunches a dead supervisor. The
  `/tmp` helper venvs labsh uses are recreated automatically on the
  next start. Kernels do NOT survive a server bounce — long-lived
  state that must survive restarts belongs in files, not kernel memory.
- **Token rotated?** (`labsh token --rotate`) The healthcheck fails,
  the supervisor bounces the server, the new token applies. Re-run
  `jupyter-up.sh` (or `svc.sh status`) to refresh the 0600 URL file;
  the operator reads it there. Running kernels are lost (above).
- **Done with the project?** `monitor/jupyter-up.sh DIR --down` stops
  everything AND removes the registry row — otherwise boot recovery
  resurrects it. `svc.sh stop jupyter-<name>` stops WITHOUT
  deactivating (it comes back on the next recovery sweep) — that is a
  pause, not a teardown. Root session: `monitor/jupyter-up.sh --root
  --down` (kernelspec files stay on disk — inert, reused on the next
  activation).

## Worker-prompt snippet (for orchestrators delegating)

When spawning a worker that needs a jupyter session, include: the
project dir; whether to use the root session (default — "interact via
`monitor/labsh-root.sh notebook attach <nb> --kernel-name
proj-<project>` then `labsh-root.sh kernel exec`") or per-project
isolation ("activate with `monitor/jupyter-up.sh <dir>` (idempotent),
interact via `labsh kernel exec/inspect` per `<yourlab>.labsh`"); and the
shared-node etiquette line from `<yourlab>.labsh` if the target is node04.
Workers must NOT hand-edit `services.registry` — `jupyter-up.sh`
owns those rows.

Workers in a **secondary clone** must still invoke the MAIN clone's
`monitor/jupyter-up.sh` for live services: `NEXUS_ROOT` defaults to
the script's own checkout, so a secondary clone's copy registers
into that clone's registry — a service the live recovery sweep
never sees. (Tests/fixtures override via `NEXUS_SERVICES_REGISTRY`
+ `NEXUS_STATE_DIR`.)

## Anatomy (for debugging, not for the default path)

| Piece | Role |
|---|---|
| `monitor/jupyter-up.sh` | activation entrypoint; `--root` (work-root session), `--down`, `--status`, `--no-start` |
| `monitor/labsh-supervised.sh` | foreground watchdog the registry row launches; bounces unhealthy servers; runs the optional `.jupyter/labsh-service.periodic` hook async; TERM → `labsh stop` |
| `monitor/jupyter-health.sh` | authenticated probe of `/api/status` (registry healthcheck + watchdog probe — one implementation) |
| `monitor/jupyter-kernel-crawl.sh` | shallow sweep of `work/*/`: registers each project venv as `proj-<dir>` in the root session, prunes stale `proj-*` specs; flock-guarded, idempotent |
| `monitor/jupyter-root-dir.sh` | the root session's scratch working directory: `path`, `ensure` (idempotent re-create of the dir + links), `is-managed DIR` |
| `monitor/labsh-root.sh` | project-agent door into the root session: exports `JUPYTER_CONFIG_DIR`/`JUPYTER_DATA_DIR` at the work root, execs labsh |
| `<project>/.jupyter/labsh-service.env` | `PORT=`/`SCHEME=` of the live server (written after every start) |
| `<project>/.jupyter/labsh-service.opts` | persisted extra `labsh start` args (`--ip`, `--https`) |
| `<project>/.jupyter/labsh-service.log` | supervisor log; jupyter's own stdout is `.jupyter/labsh.bg.log` — `svc.sh logs` tails both |
| `monitor/services.registry` | the service row (operator-local, gitignored) |
| `monitor/labsh-pin.sh` + `labsh-uvx-shim/uvx` | pins the SERVER env's resolution to the last env that served healthy, so a restart reuses the cached env instead of a >30-min cold rebuild (<your-org>/nexus-code#1676). `labsh-pin.sh status` shows it; `labsh-pin.sh refresh` builds the current release set in the background, smoke-tests it, and swaps the pin (the supervisor does this weekly, `LABSH_SVC_REPIN_DAYS`); the next restart picks it up warm. `LABSH_SVC_PIN=0` starts unpinned |
| `<project>/.jupyter/labsh-server.pin` | the frozen server-env requirements; `.prev` = the pin a refresh replaced, `.bad` = a pin a start could not resolve against (quarantined) |
| `_labsh_build_evidence.sh` `labsh_build_release` | the ONE verdict on whether a cold build in flight may be killed — used by svc.sh's guard, the watcher and the supervisor's reaper. Protected inside the ceiling (1800 s), then only while still making progress, released when stalled 600 s or past the 7200 s hard cap |
| `monitor/uv-builds-gc.sh` | reaps the half-built `builds-v0/.tmp*` dirs a KILLED cold build leaves in the uv cache (<your-org>/nexus-code#1686; `uv cache prune` does not touch them). DRY RUN unless `--yes`; keeps anything younger than 24 h, newer than a live uv builder or cache-lock holder, held open (cwd/fd/map) by a live process, or targeted by `environments-v2`. Reports `du` (upper bound) and `freed` (link-count-1 bytes, lower bound) per dir. Slow on NFS: run under `ng longjob run` |

Troubleshooting starts with `monitor/svc.sh logs <name>` (tails the
supervisor log and jupyter's own stdout together); `monitor/svc.sh
status` shows the access URL, token redacted, in the `DETAIL` column while
the service is UP, and names the 0600 file holding the full URL. The full lifecycle is documented in
`monitor/README.md` ("JupyterLab as a service").
