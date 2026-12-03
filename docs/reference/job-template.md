# The standard Slurm job template (`ng job-new`)

Ruling PIPELINE-r1 §1 and §3 (operator directive, 2026-11-09), tracked in
<your-org>/<your-nexus>#509. Most job rejections on 2026-11-09 were for missing boilerplate,
not science. The generator writes every floor element; the lane writes its STEPS block
and, optionally, a NOTES block of `#` comment lines. Nothing else.

## Writing a job

```bash
cat > steps.sh <<'EOF'
/usr/bin/timeout -k 10 900 "$W/.venv/bin/python" -B -I tools/run.py --out "$OUT" < /dev/null; rc=$?
echo "RUN rc=$rc"
EOF
ng job-new new --out /abs/lane/jobs/x/run.sbatch --name lane-x --steps steps.sh \
    --mem 4G --cpus 1 [--notes notes.txt] [--partition gpu --gres gpu:1]   # --gres only on a GPU partition (gpu)
ng job-new --check /abs/lane/jobs/x/run.sbatch          # 0 PASS, 10 FAIL
ng job-precheck jobs/x/run.sbatch                      # the desk's checklist agrees
sbatch --parsable /abs/lane/jobs/x/run.sbatch <the sha256 the generator printed>
```

STEPS rules (`--check` enforces them):

- STEPS sets `rc` from the real step (`rc=$?`). The floor prints `END rc=$rc` and exits with
  it. A STEPS block that never sets `rc` ends with rc 16.
- A `$?` capture reads its own step (#2051). `--check` refuses a `$?` that reads an `&&` / `||` list
  (`a && b; rc=$?`, or a `{ }` group opened after `&&` / `||` and closed just before it) or a
  pipeline without `set -o pipefail` (`a | b; rc=$?`, `x=$(a | b); rc=$?`): the status is
  whichever side ran last. `cmd || rc=$?` and `cmd || exit $?` pass. For a pipe, name the stage:
  `a | b; rc=${PIPESTATUS[0]}`, or `set -o pipefail` (which also fails `producer | head`). A pipe
  whose LAST stage is the step is refused too: the rule cannot tell, so name it. Not seen: a list that ends
  in a `( )` subshell, `$?` after `echo` or `:`, a whole `if` without `else`.
- Every step runs under `/usr/bin/timeout -k K N` with stdin redirected. Its N+K goes into
  the sizing. In STEPS, the program is the literal `/usr/bin/timeout`, and K and N are
  literal durations (`600`, `10m`). A bare `timeout`, `"$TIMEOUT"` or a variable duration
  is refused: a function, a PATH entry or a rebinding (`printf -v`, `read`, …) could stand
  in for it where the sizer does not look.
- A timeout inside a loop, or inside a function body, needs a region around it:
  `# job-new: repeat N` … `# job-new: end`. Around a function, the region holds the
  definition, and N must equal its call count.
- The sizing is FAIL-CLOSED (skeptic sk2012 on PR 2012; the orchestrator's design): every
  STEPS timeout, and every call of a sized function, must be attributable to a statically
  resolved, top-level call site. Otherwise `--check` refuses and names the line:
  - each `timeout` token in a STEPS line is one the sizer sized: one per command, not
    inside a string, a heredoc, `xargs` or `find -exec`;
  - a loop in a repeat region is the region's only loop, a `for NAME in w1 … wN` over
    exactly N literal words. `while`, `until`, `select` and nested loops are refused;
  - a sized function is defined on its own lines (not `f() { …; }` on one line), at top
    level, inside its region. Every other occurrence of its name is one top-level call:
    a call from another function, from `$(…)`, from `trap`, in a pipeline, a condition or
    a loop is refused;
  - no STEPS function shadows a floor function or has `timeout` or `/` in its name.
- In M2, `capped` and `browser` are floor functions. The step each one runs must be
  `/usr/bin/timeout -k K N <cmd>`, and that timeout is sized. This holds inside `$(…)` too.
- Command words (skeptic sk2012 pass 2; the orchestrator's rule). A STEPS command word,
  and the program a wrapper or a timeout runs, is one of:
  - a literal absolute path, a builtin, a floor function or a STEPS function;
  - or `"$VAR"`, where VAR is assigned EXACTLY ONCE, at top level of STEPS, to a literal
    absolute path that a `pin` line pins, and its name appears nowhere else but as
    `$VAR` / `${VAR}`. So no `printf -v`, `read`, `declare`, `export` or nameref of it.

  `eval`, `source`, `.`, `alias`, `enable`, `builtin`, `command` and `hash` are refused,
  as is a `trap` that sets a command (`trap - SIG…` and `trap '' SIG…` reset). A bare
  program name (`python3`) is refused: a PATH entry or a function could stand in for it.
- Bytecode (BYTECODE r1). STEPS never name `PYTHONDONTWRITEBYTECODE` (no assignment, prefix
  assignment, `unset`, `export -n`, `env -u`, or a `python -c` that pops it; the check reads
  the words after quote removal too). No `env -i`, `env -`, `env --ignore-environment`, or
  `env -S` (which can hide an `-i`); an `env -u` target is a literal name. A python run with
  `-I` or `-E` ignores every `PYTHON*` variable, so it must carry `-B` too
  (`python -B -I script.py`). A python is a word whose basename is `python`, `python3`,
  `python3.11`, …, or `"$VAR"` for a STEPS variable assigned such a path. BOUNDARY: an
  interpreter under another name, a script whose shebang passes `-I`, and code that sets
  `sys.dont_write_bytecode` are not seen.
- Builtins with code in their arguments (sk2012 pass 3, H1). `mapfile` and `readarray`
  (`-C <callback>`), `complete`, `compgen`, `bind`, `coproc` and `fc` are refused. The
  names `PS4` (run under `set -x`), `PROMPT_COMMAND`, `BASH_ENV` and `ENV` must not appear.
  The program `exec` runs is checked as a command word.
- Binding by name (H2). Bindings are read from the parsed words, after quote removal, so
  `printf -v "P""YX"` rebinds `PYX` and is refused for a command variable. The target of
  `printf -v`, `read` and `getopts` must be a literal name, and so must every operand of
  `declare`/`typeset`/`local`/`readonly`/`export`/`unset`. A nameref (`-n`) is refused.
  Names are counted by token, so `MYPYX` is not `PYX`.
- Arithmetic sinks (H3, the orchestrator's ruling). Bash runs a `$(…)` hidden in a value
  when the value reaches arithmetic: `$(( ))`, `(( ))`, `let`, `declare -i`, the
  comparisons `-eq -ne -lt -le -gt -ge`, an array subscript, and `${x:off:len}`.
  - An arithmetic sink takes only integer literals and variables that are bound only to
    integers in STEPS: a literal, `$?`, `$((…))`, or a `for` over integer literals. The
    first occurrence of such a variable must be one of those bindings, since before it
    the value comes from the environment.
  - `read` targets, `${v:=…}` and environment variables (`$SLURM_*`) are data, and are refused
    in a sink. Copy them into a literal-integer variable first.
  - The integer attribute (`-i`) and `$[ ]` are refused.
  - A single-quoted or `$'…'` string must not contain (or decode to) `$(` or a backtick.
  - Double-quoted TEXT is not a subscript: bash never evaluates `b[i]` written inside double
    quotes, so inline Python such as `-c "… b[i] = 1"` passes (r17; r16 refused it, suite-r10).
    An expansion inside the quotes still is a sink: `"${a[$v]}"` and `"$(( v ))"`. A quoted
    operand of declare/typeset/local/readonly/export/unset, and of `-v`, still evaluates its
    subscript (`declare "a[$v]=1"`, `[[ -v "a[$v]" ]]`).
  - Consumers of a value that NAMES a variable, or is a prompt string, are refused outright (sk2012
    pass 4; each measured on bash 4.4.20): indirection `${!…}` with any operator, a `-v` operand
    built by expansion (`test -v "$w"`, `[[ -v $w ]]`), and prompt expansion `${…@P}`. The offsets of
    `$@`, `$*` and `$N` substrings, and each `[sub]=` of a compound array assignment, are sinks.
    Measured as NOT evaluating a value: `[ x -eq y ]`/`test -eq`, `printf %d`, `shift`/`return`/
    `exit`/`break`, `${#v}`, `case`, `@Q`/`@E`/`@A`, `-R` (the -eq family stays refused in `[ ]`).
  - Comments are whole lines only (r20f, the orchestrator's design change after skd2's depth-2 pass). A `#`
    is accepted ONLY as the first non-blank character of a line that does not continue the previous one,
    and only when that line starts in top-level code: not inside a quote, a here-document body, `$( )`,
    `${ }`, backticks, `( )` or `(( ))` (a subshell, an array, arithmetic, `for (( ))`), `[[ ]]` or
    `case … esac`. Every other `#` in STEPS is refused, wherever it appears: a trailing comment
    (`x=1 # note`), a `#` inside quotes (`'a#b'`), a word with a `#` (`a#b`), extglob and regex forms
    (`@(#)`, `[[ =~ (#) ]]`), and the parameter forms `$#`, `${#v}` and `${v#pat}`. Each earlier rule
    below enumerated places where bash and the scanner disagree on where a comment starts; r20f accepts
    only the one place where they cannot disagree. Bash measured at each boundary: kept probes
    r20f-linestart-probe.sh (an unquoted here-doc body, a multi-line `"…"` and a multi-line `(( ))` run
    the `$( )` on a line starting with `#`) and r20f-linestart-probe-2.sh.
    r20g (skd2's re-attempt on r20f): the tracker keeps ONE stack of open constructs (every `(`, `[[`,
    case, and a `[` inside a word such as `a[` or `$[`), and a closer closes only the innermost construct of
    its own kind. A closer that matches nothing, or matches a different construct (`((esac` inside a case
    body, a stray `)`, `]]` or `]`), makes the tracker give up: every later line-start `#` is refused, and
    the message names the give-up. Inside `$( )`, write case patterns in the `(pat)` form. A bare `pat)`
    there closes the scanner's `$( )` early, so later comments are refused.
    The parameter forms have two routes. Compute the value outside STEPS (a job parameter, or a
    variable the floor sets), or write the character as `printf '\x23'`, for example
    `h=$(/usr/bin/printf '\x23')`, then use `"$h"`.
  - The accepted STEPS subset (r20, sk2012 pass 6; the orchestrator's ruling): a comment (an unquoted `#`
    at the start of a word, to end of line) holds no quote character (' " `) and does not end in a
    backslash, and STEPS hold no here-documents (`<<`, `<<-`; a here-string `<<<` is fine). Bash takes
    quotes inside comments and here-doc bodies literally, so text scans could not tell where a quote
    opens. Write a here-doc's text with printf, or keep it in a file, and rephrase the comment.
    Also refused (r20d, sk2012 pass 7): a `#` glued to a closer (`)`, `}`, a closing backtick or quote)
    or right after `<`, `>` or `((`. Bash continues the word there (`: $((0))#; cmd` runs cmd), so put a
    blank before a comment. A `'` or `$'` inside a double-quoted `${...}` is refused too: bash reads it
    by neither quoting rule there.
    Also refused (r20e): a `#` right after a backslash-escaped character (`a\ #`, `a\;#`): the escaped
    character is part of the word, so bash continues it. And any comment inside `$( )`, `$(( ))` or
    backticks: bash keeps those bodies verbatim, so the blanking there cannot be checked. Under r20f a
    comment goes on a line of its own, in top-level code.
    A differential test checks the scanner against bash's own canonical form (`declare -f`, never
    executed) on every fixture and job script (records r20-differential*). A second test checks
    exactly what the scanner blanks as a comment against the words bash keeps (r20d-blank-differential*).
    Under r20f both are secondary checks. Their blind spot: an input bash cannot canonicalise (an extglob
    form, `declare -f` rc 2) is not compared. r20f closes that blind spot by refusing every `#` that is
    not a line-start comment in top-level code, whatever the context.
  - Rules read STEPS as bash reads it, not as it is spelled (sk2012 pass 5; measured on bash 4.4.20):
    - Backslash-newline continuations are joined before any scan. A comment line is never joined: a
      comment ending in a backslash does not continue, so the next line runs.
    - `test`, `[` and `[[` are decided from the parsed, quote-removed words, so `"-v"` and `'-v'` are
      `-v`. A `-v`/`-R` operand must be a literal name.
    - `test`/`[` take their operator from the expanded words (`o=-v; test "$o" "$w"` runs), so:
      every operator position must be a literal word; at most 3 operands after one `!` (no `-a`/`-o`
      or parentheses); every expansion must be one whole double-quoted word; and `"$@"`, `$*`,
      `${a[@]}` are refused. `[[` takes only a literal, unquoted operator.
      Words are split as bash splits them: quotes and `$( )`/backtick nesting are honoured, so the
      template's `[ "$(git -C "$C" rev-parse HEAD)" = <sha> ]` is one quoted word, and `$'...'` never
      splits. (r19b: a shlex-based first version refused that pin line.)
    - Every `${...}` is scanned brace-balanced (`${p[${i}]@P}`). A leading `!` (indirection) and any
      `@` operator are refused.
    - PS0–PS4, PROMPT_COMMAND, BASH_ENV and ENV may not appear.
  - The rule stays conservative elsewhere: `-eq`-style words and `NAME[` outside double quotes
    count as sinks even where bash would not evaluate them.
- No `#SBATCH` lines, block markers or floor headers inside STEPS or NOTES.
- The floor provides `$J` (the job dir), `$OUT` (a FRESH `$J/out-$SLURM_JOB_ID`), `$TIMEOUT`,
  `$GREP`, `$SELF` (this file's sha256) and `pin <path> <sha256>`.

## The floor (v4)

| Element | What the job does |
|---|---|
| sbatch | `--exclude` from `job-precheck.conf`, `--export=NONE`, a computed `--time`, `--output=$J/slurm-%j.log` |
| memory M1 | a HARD top-level `ulimit -v 4194304` with a refusal (exit 9), set BEFORE the re-exec. A larger cap needs `--cap-kb N --cap-need "<measured need>"` and `--mem` ≥ the cap |
| memory M2 | see below |
| re-exec | `exec /usr/bin/timeout --kill-after=120 T_OUTER /bin/bash -p <this file's path> "$@"` (by path: the sandbox runs the body as `bash -s`, so `$0` is the shell). `-p` (privileged mode, sk2022 H3): the inner shell reads no `BASH_ENV`/`ENV` file and imports no exported function, so the job's environment cannot redefine `exit`, `builtin` or `[` under it. The next line refuses (exit 8) if any function exists before the floor defines its own; that line is a second layer only (it calls `builtin compgen`, which an imported `builtin()` could shadow if `-p` were dropped). BOUNDARY: the OUTER pass (the chaperon's `bash -s`) still sources `BASH_ENV` before the re-exec; that environment comes from Slurm and the chaperon, outside the floor's control |
| export | `SLURM_EXPORT_ENV` must be `NONE` (exit 5) |
| bytecode | (BYTECODE r1, the desk's floor rule of 2026-11-12; floor v3+) `export PYTHONDONTWRITEBYTECODE=1; readonly PYTHONDONTWRITEBYTECODE`, before any step, so no job python writes `__pycache__` into a shared venv (a shared venv's `__pycache__` changed during an unrelated job). The floor's own watchdog calls run `python -B -I`. The STEPS rules below keep STEPS from undoing it |
| self-sha | `$0` is this file's path, and its sha256 equals argv 1 (exit 8). A family member checks the manifest instead (below) |
| pins | sha256sum (checks itself), timeout, bash, grep, hostname, mkdir, slurm-env-assert.sh and the net-fallback control. M2 adds python3 and the watchdog; a family adds stat |
| outer | (v4, #2089) before the re-exec the outer shell pin-checks sha256sum and hashes the file against argv 1 (a family member: the manifest against argv 1 and its row for the member against the file); a mismatch is exit 8 and no exec |
| env | `unset NEXUS_BOT_PRIVATE_KEY_PATH` (the sandbox injects it into every job; recorded in the header) and `unset NAME` for each `--unset NAME`, then `slurm-env-assert.sh --self-test --allow …`; no default allow list (any other secret-path variable in the job env refuses) |
| out dir | `mkdir "$OUT"` with no `-p`; it is refused if the dir exists (exit 3) |
| witness | (JOB-PINNED-CODE r1, ruling C-V6 r1; floor v2 and later) `new` writes a 0444 byte copy of the script OUTSIDE the job dir, at `<parent of the job dir>/.job-new-witness/<job dir name>/<script name>.<sha256>`, and a `*` `.gitignore` in `.job-new-witness/` (a run-time record, never committed, so job-precheck's tracked-file scan never reads it as lane code). Outside the job dir because the job dir holds only the script (below) and a cleanup or `--force` of the job dir cannot take the record with it; keyed by the full sha256 so every version keeps its own copy and none is overwritten. At START the job refuses (exit 8) unless the witness for its START sha exists and hashes to it. `SELF`, `WITNESS` and `SHA` are readonly. The witness is a RECORD, not proof of provenance: anyone can copy a file and chmod it 0444 |
| END re-hash | an `EXIT` trap, plus a `TERM` trap (the outer timeout's signal) that exits 124 through it, armed just before START. On EVERY exit after that point (the normal end, a STEPS `exit`, a crash, the TERM) the job re-hashes `$0` and the witness and compares both with the START sha. Equal: `REHASH END OK script=witness=START sha=… rc=<rc>` and the job's own rc. Any mismatch or a missing witness: one line `REHASH END INVALID rc=17: script=… witness=…\|missing START=… (the job's own rc was …)` and **exit 17**. The END path names nothing STEPS can rebind or shadow: the literal `/usr/bin/sha256sum`, `builtin` for each builtin, `[[ ]]` (a keyword), `$?` saved by a plain assignment (`RH_X=$?`) and a literal `IFS` reset before anything is expanded (sk2022 X2: `builtin local` is not parsed as a declaration, so its words split), `set +e +u`, quoted exits. **The decision rule (sk2022 N1)**: a STEPS step can print a forged line, even after the real one, or print one and then redirect its output away; only the exit code Slurm records cannot be forged. So a run is **VALID iff** its Slurm exit code is not 17, AND its log holds **exactly one** line containing `REHASH END`, AND that line is `REHASH END OK script=witness=START sha=<64 hex> rc=<N>`, AND N equals the Slurm exit code (and the sha is the pinned one). Anything else is not verified; a STEPS rc of 17 errs safe that way. `ng job-new --end-verdict <log> --exit <sacct ExitCode, N or N:SIG> [--sha <pinned sha>]` applies exactly this rule: `JOB-NEW END VALID …` (exit 0) or `JOB-NEW END INVALID <why>` (exit 10). **The outer timeout (sk2022 M1)**: its TERM reaches the inner shell, but bash runs a trap only after the running foreground step returns, and a STEPS `/usr/bin/timeout` step sits in its own process group, so the TERM never reaches it. A step that ends within the 120 s kill-after lets the trap run (rc 124, re-hash line). A step that outlives it gets the job SIGKILLed: **no REHASH line, outer rc 137, not 124** (both cases are fixtures in group W). SIGKILL runs no trap, so **a log without a `REHASH END OK` line is not verified**. STEPS `exec` is refused in every form (sk2022 X1: `exec <cmd>` runs no trap and hands the job that program's rc, so a forged OK line would match the exit code; `exec <redirect>` hides the floor's own lines). STEPS may not `set -n` / `set -o noexec` (sk2022 N2), `trap` EXIT/0/TERM/SIGTERM/15, name `end_rehash`, define a function named for a bash builtin or keyword, or bind a floor variable (`SELF WITNESS SHA OUT J TIMEOUT GREP MANIFEST RSSW NEXUS_JOB_OUTER`: assignment, `read`, `printf -v`, `declare`/`export`/`local`, `unset`, `${V:=…}`); they read them as `$V` |
| job dir | `--check` (and so job-precheck) FAILs a job dir holding anything but the script and what the template writes there: `out-<id>/`, `slurm-<id>.log`, the suite job's `precap*-<id>.txt`, a family manifest kept there. Keep steps, notes and helpers elsewhere; `new` refuses before writing |
| markers | `START node=… job=… floor=v4 sha=…`; `END rc=<rc>`; `exit "${rc:-0}"`. In-job exit codes: 3 OUT exists, 5 export, 8 pin/self/witness refusal, 9 cap, 15 NETFB FAIL, 16 no rc, 17 REHASH END INVALID |
| fin | (v4) one function on every exit after START, a STEPS `exit` included, run before the END re-hash: no rc set is 16; the sandbox banner is counted WHOLE LINE (`grep -cxF`) in the job's REAL log, `<sandbox state>/slurm-logs/__abs__$J/slurm-$SLURM_JOB_ID.log`, after a pinned control (`monitor/job-template/netfb-control.txt`) counts exactly 1. A missing log, a failed grep or a control that does not count 1 is `NETFB FAIL` (rc 15 if the steps passed); a count above 0 says `network use NOT MEASURED`; then `END rc=`. No file is written to `$OUT` (v3 planted a log copy there, #2133; the proof that the counter counts on the real log's bytes is gone, the control-file count stays) |
| sizing | header rows computed from the file's own `timeout -k` lines (job-precheck's code, so the two cannot disagree): bound = Σ (N+K) × repeat over every timeout except the outer one; T_OUTER = bound + 1069 (or `--t-outer`, which may not be lower); `--time` = T_OUTER + 120 + 180, rounded up to the minute |

## Memory: M1 and M2 (the orchestrator's ruling, 2026-11-09)

- **M1**, the default: the hard top-level cap above. Every step inherits it. An RSS guard
  on top is optional.
- **M2**, Chromium only: `--form M2 --rss-mb N --m2-reason "<why>" --python /abs/python`.
  There is NO top-level cap (a soft `ulimit -S -v` is not a guard: any process can raise it).
  - `--python` (REQUIRED for M2) is the watchdog's interpreter. The CHECKER fixes it: it
    must equal `m2_python` in `job-precheck.conf`, its sha256 must equal `m2_python_sha256`,
    and it must be a regular file with exactly one link. With no key configured, M2 is
    refused. A lane-chosen interpreter could fake the watchdog's self-test and run the
    browser step unguarded (skeptic sk2012, pass 2). The floor pins it by sha. Prefer an interpreter on
    the shared filesystem (for example a uv-managed CPython under the nexus `locals/`): the
    system `/usr/bin/python3` depends on the node image in two ways. Its build, and so its
    sha, differs between images: an M2-style pin refused on node01 (2026-11-09). On some
    images it is a regular file with 2 links, which job-precheck's hard-link rule reads as a
    possible served twin (small=no): node02, 2026-11-09. The same advice holds for the
    lane's own steps.
  - Every non-browser step runs as `capped <cmd>`: a subshell under a HARD
    `ulimit -v <cap>`. The floor's own steps are capped too.
  - The browser step runs as `browser <cmd>`, under `monitor/slurm-rss-watchdog`. The
    watchdog sums RSS over the whole process tree, and as a subreaper it also keeps
    orphans that called `setsid`. It is self-tested in-job before the steps, prints
    SENTINEL lines, and kills the group.
  - `--check` FAILs an M2 job with any un-wrapped step, or with no browser step.
    job-precheck accepts M2 only through a verified floor; a hand-written M2 job is
    FAIL mem.

## The suites' interpreter (node independence, 2026-11-09)

`test-job-new.sh` and `test-job-precheck.sh` run every fixture step under one interpreter. It
is `$NEXUS_TEST_PYTHON` when set (the suite job exports a shared-filesystem CPython), else a
private copy of the system `python3` in the suite's temp dir. At its start, each suite asserts
that the interpreter is a regular file with one link and imports `json` and `hashlib`, and
otherwise REFUSES (exit 2) naming the node. Before this, a node whose `/usr/bin/python3` has 2
links (node02) failed 63 fixtures one by one. A planted multi-link interpreter still covers
the hard-link rule (test-job-new P, and test-job-precheck group (b)).

## The suite job's pre-cap exception (the orchestrator's rulings, 2026-11-09)

Nothing may run before the M1 cap, with one exception: the template's own suite job
(`--precap-probe`, allowed only for the M1 job named `nexus-job-new-suite`). On a compute node a
job starts with unlimited limits, a state no capped harness can create. So that job records,
with shell builtins only, on the first pass only and before M1, two template-rendered lines:

- the REAL M1 line, run with `ulimit -v 1048576` in a subshell, written to
  `$J/precap-<jobid>.txt`;
- three BROKEN limit blocks, each in its own subshell with no payload: `true`, `-H` before `-S`
  (the EINVAL defect), and `-S` only. After them the parent's limits are re-read and must still
  be the starting state. They are written, at mode 0444, to `$J/precap-mutants-<jobid>.txt`.

The suite (`test-job-new.sh`, group U) asserts that the real line lowers hard and soft to the
cap, and that the same predicate FAILS on each mutant record. In the harness, every U fixture
is also shown to FAIL on the same three mutants, and on the r2 fixture defect (limits read in the
parent shell). `--check` accepts exactly these two lines; any other pre-M1 line, or any edit to
them, is a FAIL.

## Rebuilding a job: `--rev` (#2043)

`new` never overwrites an existing script on its own. After a failed run, regenerate into a
NEW job dir instead of clearing the old one, so that run's `out-<id>/` records survive:

```bash
ng job-new new --out /abs/lane/jobs/x/run.sbatch --rev --name lane-x --steps steps.sh ...
# JOB-NEW REV /abs/lane/jobs/x-r2 (the next free revision; no existing dir was touched)
```

`--rev` writes `<stem>-r<N>/<script name>` beside the job dir, with N one above the highest
revision present (the plain `<stem>/` is revision 1; `--out` may name any revision, and a gap
is never filled). The dir is created exclusively. `--rev` excludes `--force` and does not
apply to a family member (re-issue the member as a new manifest version). `--force` still
replaces a script, but refuses while the job dir holds any `out-*` entry: it never stands in
for deleting run records.

## Check mode

The header line `# NEXUS-JOB-FLOOR v4 {json}` holds every parameter. `ng job-new --check`
re-renders the whole file from that line plus the file's own NOTES and STEPS, and compares
BYTES. So any edit outside the two blocks is a FAIL, and so is a STEPS edit that changes the
sizing without regenerating. It also checks:

- the STEPS rules;
- `nexus` is the checker's OWN root (the directory above the `monitor/` that holds this
  job-new), and `state` is the configured sandbox state dir (`sandbox_state_dir` in
  `job-precheck.conf`, else `$SANDBOX_PROJECT_DIR/.sandbox-state`). The floor runs its env
  assert, its watchdog and its net-fallback control from `nexus`, and finds the real log
  under `state`. Pins prove those files are unchanged, not where they came from, so the
  lane never chooses them (skeptic F1);
- the header paths (`script`, `jobdir`, `nexus`, `state`, a family manifest) use only
  `[A-Za-z0-9_./-]`, and node names only `[A-Za-z0-9_.-]`: these are rendered into shell
  lines, some of which run before any refusal (skeptic F4);
- nothing about the exclude list: job-precheck's `check_exclude` is the one authority at submit (#2078), so a node added to `exclude_nodes` does not invalidate rendered jobs;
- a pin over 1 GiB is not hashed and is listed `pins=NOT-CHECKED <path> <size>` (#2130); the in-job `pin` decides (`new` still hashes every pin once to write the header; only its self-check and `--check` skip);
- a job dir directly under a `work/` dir is refused (#2023: the witness would land in a shared tree; use `work/<lane>/<job>/`);
- a rendered script over 120 KiB is refused (#2040: the chaperon passes the script in one 128 KiB argument; read a long list from a sha-pinned 0444 file in the job);
- a script over 64 KiB logs one stray `printf: write error: Broken pipe` after `REHASH END OK` (#2033): the chaperon pipes the body into `bash -s` while the floor re-execs from the file. Harmless: the verdict reads only the `REHASH END` line and the Slurm exit code;
- every pin against the file's sha256 now (a stale pin would make the job refuse;
  `--no-pin-check` skips this).

A floor template version never changes once released. A change is a new version.

## job-precheck agreement

When the header verifies, job-precheck exempts the template's lines from its per-line step
checks (timeout, stdin, unpinned or unclassified path notes, shell constructs). A FAIL on a
template line is a tool bug, not a job defect. A deny or hard-link hit on any line still
counts. A header that does not verify is `FAIL floor`, and every line is then analysed as
hand-written.

Sizing (all jobs, #509). A job with an outer re-exec is checked as
bound + `time_margin_seconds` ≤ T_OUTER and T_OUTER + kill-after + 180 ≤ `--time`. The inner
bounds are inside T_OUTER; adding them on top of it was the double-count.

A single-job lane repository built from the template is `PASS small=yes` (rc 0). A
repository holding several job scripts reads small=no: the repository scan sees each
sibling script's `J=` line as a repository directory named in tracked code. That is
conservative, and not a FAIL.

A copy at another path (#2075). The identity of a template job is its CONTENT and its header's
script path S, not where the file lies, so a byte-identical copy (a minimal run tree, a second
repository) verifies the floor and gets the exemption and job-new's own bound. Two conditions
hold it to that:
- S itself must hold the copy's bytes at check time: a regular file with one link and the same
  sha256, opened without following a symlink. The outer line re-execs S, never the copy, and
  every in-job self-check after it lives in S's own bytes, so a copy whose S is absent, hand
  written, another render, a symlink or a hard link is `FAIL floor` (skeptic F1).
- The copy reads `PASS small=no` (rc 11), never small=yes: the job writes its log and `$OUT`
  into the header's job dir, which lies outside the copy's repository.

Named limits (skeptic nc-precheck-bc-sk L1 to L4, L1 corrected):
- L1, S replaced after the precheck (before the submit, or while the job waits in the queue).
  The precheck cannot see it. START catches it only when the replacement is itself a floor
  render: its START checks refuse unless sha256($0) equals the sha given at submit and its
  witness exists. A hand-written replacement carries no START check at all, and it runs. The
  submitted copy's own lines, the only bytes the desk's sha binding covers, end at the re-exec.
  This is not new with copies: the original at S is re-read from disk at START the same way.
- L2, STEPS or NOTES edits with a self-written witness verify the floor. By design: STEPS and
  NOTES are lane text, and job-precheck still analyses them line by line.
- L3, a minimal-tree verdict does not scan S's repository, the code the job may read from its
  lane. Its notes name the header's job dir, so the verdict stays small=no and goes to a notice.
- L4, a change to S between the check and its read inside job-precheck. The check hashes S
  once, from one descriptor, so type, link count and bytes belong to one inode; a later swap
  is L1.
- L5, the END re-hash cannot flag such a swap after the fact either: the EXIT trap that prints
  `REHASH END` is also a line of S. A hand-written S can print a well-formed `REHASH END OK`
  line and exit with the same code, which the decision rule (`--end-verdict`) reads as VALID.
  Floor v4 (#2089) closes the swap made BEFORE the job starts: the outer shell, whose bytes are the
  submitted copy, pin-checks sha256sum and hashes S against argv 1 (a family member: the manifest, and
  its row) before the re-exec, and refuses with exit 8. What remains: a swap between that hash and the
  exec's read of S (a re-read race), and the BASH_ENV the outer pass sources (Slurm and the chaperon's).
The precheck also cannot see whether the compute node resolves S to the same file as the host
that ran it.

## Families (PIPELINE-r1 §3)

```bash
ng job-new new --out /abs/jobs/a/run.sbatch ... --family-manifest /abs/jobs/fam.v1.tsv --member a
ng job-new new --out /abs/jobs/b/run.sbatch ... --family-manifest /abs/jobs/fam.v1.tsv --member b
ng job-new manifest --out /abs/jobs/fam.v1.tsv --family fam a=/abs/jobs/a/run.sbatch b=/abs/jobs/b/run.sbatch@a
ng job-new --check-manifest /abs/jobs/fam.v1.tsv
sbatch --parsable /abs/jobs/a/run.sbatch <sha256 of fam.v1.tsv>
```

The manifest is written once, at mode 0444. It has one row per member: member, script
sha256, path, argv (`MANIFEST_SHA256`), after, bound, T_OUTER, `--time`. One notice and one
PIN (or FAST-GO) cover the manifest's sha256.

In-job, each member pins the manifest by the sha256 given as argv 1, requires mode 0444,
finds exactly one row with its member name, and requires that row's sha256 to be its own
(exit 8 otherwise).

A failed member is re-issued as a NEW manifest version for that member only. The generator
refuses to overwrite a manifest.

## Not covered (boundary)

- Job arrays (`%A_%a` logs): v4 writes `slurm-%j.log` only.
- A STEPS command that writes outside `$OUT`. job-precheck still classifies it.
- The net-fallback count runs after the steps, in `fin` on the EXIT trap: a STEPS `exit` still prints it
  and the END line. STEPS may not call or unset `fin`, `end_job` or `end_rehash` (`--check` refuses).
- The END re-hash proves the script path's bytes at END equal those at START (and the witness's).
  bash reads the script as it runs, so a change still present at END is caught, not prevented; an
  in-place edit undone before END is not seen. A write-new + `mv` swap leaves bash reading the old
  inode and gives INVALID (conservative). Code the script runs from other
  files is outside it: pin those (JOB-PINNED-CODE r1 closure). STEPS `exec` is refused; a missing
  `REHASH END OK` line means not verified.
- Floor v1 (before the witness) and v2 (before the bytecode guard) are refused by `--check`:
  regenerate with `ng job-new new`.
- The witness lands in the PARENT of the job dir, so a job dir directly under `work/` (or a lane root)
  creates `.job-new-witness/` there (sk2022 L4; not refused yet, <your-org>/nexus-code#2023).
- The template's own constants: the cap, the 120 s kill-after and the 180 s margin are the
  rulings' values. The overhead is the config's `time_margin_seconds` (1069 in the live
  config).
