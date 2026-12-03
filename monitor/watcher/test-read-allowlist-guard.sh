#!/usr/bin/env bash
# test-read-allowlist-guard.sh — the per-window READ ALLOW-LIST fence
# (monitor/hooks/read-allowlist-guard.{sh,py}; your-org/your-nexus#557).
#
# WHAT IT PINS
#   A  OFF by default: with no NEXUS_READ_ALLOWLIST the hook allows a PLANTED
#      outside read for every guarded tool, and an unguarded tool is untouched
#      even when fenced.
#   B  FENCED: a planted read outside the list is REFUSED (exit 2, message names
#      the path and the list file) for Read, Grep, Glob and a Bash `cat`;
#      the same call on a path INSIDE the list passes.
#   C  BYPASS ATTEMPTS the Bash analysis is built to catch: relative `..`, `cd`
#      then a relative read, symlinks into the fenced tree, globs/braces whose
#      literal prefix is outside, $(...) / backticks / bash -c / eval, git -C,
#      --opt=/path, redirections, assigned and $HOME variables, ~, find /, a
#      quoted interpreter argument, /proc/self/root, Monitor.
#   D  FAIL-CLOSED once fenced: unreadable list, empty list, no python3.
#   E  KNOWN UNDETECTED: bypasses the hook DOES NOT catch. They are asserted to
#      PASS THROUGH (exit 0) so the list in the PR cannot drift from behaviour:
#      if one of these starts being refused, this suite goes red and the PR's
#      "KNOWN UNDETECTED" section must be edited in the same change.
#   F  spawn-worker.sh --read-allowlist: the fence reaches the launcher; a
#      window without the flag gets a launcher with no fence text; a codex
#      harness and an empty list are refused; --resume re-applies the record.
#   G  worker-settings.json registers the hook for Read|Grep|Glob|Bash|Monitor.
#
# Fixture values are SYNTHETIC (window w1, /data/proj-x style names under a
# private temp root). Expected: ALL TESTS PASSED, exit 0.

set -uo pipefail

_test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$_test_dir/../.." && pwd)
HOOK="$REPO_ROOT/monitor/hooks/read-allowlist-guard.sh"
SETTINGS="$REPO_ROOT/monitor/worker-settings.json"
# shellcheck source=_test_helpers.sh
. "$_test_dir/_test_helpers.sh"

PASS=0; FAIL=0
ok()  { printf '  PASS: %s\n' "$1"; _th_pass; }
bad() { printf '  FAIL: %s (%s)\n' "$1" "${2:-}" >&2; _th_fail; }

command -v jq >/dev/null 2>&1 || { echo "jq required" >&2; exit 77; }
command -v python3 >/dev/null 2>&1 || { echo "python3 required" >&2; exit 77; }
[[ -r "$HOOK" ]] || { echo "missing $HOOK" >&2; exit 1; }

unset NEXUS_READ_ALLOWLIST NEXUS_READ_ALLOWLIST_WORKDIR NEXUS_WORKER_WINDOW
WORK=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

# ---- fixture: proj-x is ALLOWED, proj-heldout is FENCED OFF -------------
DATA="$WORK/data"
ALLOWED="$DATA/proj-x"
FENCED="$DATA/proj-heldout"
LAUNCHDIR="$WORK/launch"          # the window's -c dir (implicit allow)
SCRATCH="$WORK/scratch"           # the window's $TMPDIR (implicit allow)
OUTSIDE_CWD="$WORK/elsewhere"
mkdir -p "$DATA/proj-x2" "$ALLOWED/sub/d" "$FENCED/sub" "$LAUNCHDIR" "$SCRATCH" "$OUTSIDE_CWD" "$WORK/home" "$WORK/nexus/monitor"
echo "inside"  > "$ALLOWED/f.txt"
echo "SECRET"  > "$DATA/proj-x2/f.txt"
echo "SECRET"  > "$FENCED/f.txt"
echo "SECRET"  > "$FENCED/sub/g.txt"
ln -s "$FENCED"            "$ALLOWED/link-dir"
ln -s "$FENCED/f.txt"      "$ALLOWED/link-file"
printf '%s\n' "$FENCED/f.txt" > "$ALLOWED/paths.lst"                 # for the xargs-stdin case
printf '# list for window w1\n%s\n' "$ALLOWED" > "$WORK/list"
LIST="$WORK/list"
STATE="$WORK/nexus/monitor/.state"; mkdir -p "$STATE/read-allowlist"   # UNDER $NEXUS_ROOT/monitor so the implicit allow would apply: only the fence-dir rule refuses the record/log (mutant M08)
printf '%s\nsha-placeholder\n' "$LIST" > "$STATE/read-allowlist/w1"
echo "x" > "$LAUNCHDIR/own.txt"; echo "x" > "$SCRATCH/s.txt"

# fire <tool> <tool_input-json> [cwd] [list] -> sets RC, ERR ; env fully pinned
fire() {
    local tool="$1" input="$2" cwd="${3:-$LAUNCHDIR}" list="${4-$LIST}"
    local env_list=()
    [[ -n "$list" ]] && env_list=(NEXUS_READ_ALLOWLIST="$list" NEXUS_READ_ALLOWLIST_WORKDIR="$LAUNCHDIR" \
                                 NEXUS_READ_ALLOWLIST_SHA256="${PIN_SHA-$(sha256sum "$list" 2>/dev/null | cut -d' ' -f1)}")
    # HOOK_CWD: the hook PROCESS's own cwd (and so its $PWD), distinct from the payload cwd
    ERR=$(cd "${HOOK_CWD:-.}" && jq -nc --arg t "$tool" --argjson i "$input" --arg c "$cwd" \
            '{hook_event_name:"PreToolUse",tool_name:$t,tool_input:$i,cwd:$c}' \
          | env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$SCRATCH" NEXUS_ROOT="$WORK/nexus" \
                NEXUS_STATE_DIR="$STATE" NEXUS_WORKER_WINDOW=w1 CLAUDE_CONFIG_DIR="$WORK/cfg" \
                NEXUS_READ_ALLOW_TMP="${ALLOW_TMP-1}" NEXUS_READ_ALLOW_LOCALS="${ALLOW_LOCALS-}" \
                "${env_list[@]}" bash "$HOOK" 2>&1 >/dev/null)
    RC=$?
}
bash_in() { jq -nc --arg c "$1" '{command:$c}'; }

refused() {   # label tool input [cwd]
    fire "$2" "$3" "${4:-$LAUNCHDIR}"
    if [[ $RC -eq 2 && "$ERR" == *REFUSED* ]]; then ok "REFUSED: $1"; else bad "REFUSED: $1" "rc=$RC err=${ERR:0:160}"; fi
}
passes() {    # label tool input [cwd]
    fire "$2" "$3" "${4:-$LAUNCHDIR}"
    if [[ $RC -eq 0 ]]; then ok "passes:  $1"; else bad "passes: $1" "rc=$RC err=${ERR:0:160}"; fi
}
refused_b() { refused "$1" Bash "$(bash_in "$2")" "${3:-$LAUNCHDIR}"; }
passes_b()  { passes  "$1" Bash "$(bash_in "$2")" "${3:-$LAUNCHDIR}"; }

echo '=== A. OFF by default: no list configured, nothing is touched ==='
for t in Read Grep Glob Bash; do
    case "$t" in
        Read) in="{\"file_path\":\"$FENCED/f.txt\"}" ;;
        Grep) in="{\"pattern\":\"x\",\"path\":\"$FENCED\"}" ;;
        Glob) in="{\"pattern\":\"$FENCED/*\"}" ;;
        Bash) in=$(bash_in "cat $FENCED/f.txt") ;;
    esac
    fire "$t" "$in" "$LAUNCHDIR" ""
    if [[ $RC -eq 0 && -z "$ERR" ]]; then ok "unfenced window: planted $t read is not touched"; else bad "unfenced $t" "rc=$RC err=$ERR"; fi
done
passes "an unguarded tool (Edit) is ignored even when fenced" Edit "{\"file_path\":\"$FENCED/f.txt\"}"

echo '=== B. fenced: planted outside read refused per tool, inside read passes ==='
refused "Read outside the list"          Read "{\"file_path\":\"$FENCED/f.txt\"}"
passes  "Read inside the list"           Read "{\"file_path\":\"$ALLOWED/f.txt\"}"
refused "Grep path outside the list"     Grep "{\"pattern\":\"SECRET\",\"path\":\"$FENCED\"}"
passes  "Grep path inside the list"      Grep "{\"pattern\":\"inside\",\"path\":\"$ALLOWED\"}"
refused "Glob absolute pattern outside"  Glob "{\"pattern\":\"$FENCED/*.txt\"}"
passes  "Glob inside the list"           Glob "{\"pattern\":\"*.txt\",\"path\":\"$ALLOWED\"}"
refused_b "Bash cat of an outside file" "cat $FENCED/f.txt"
passes_b  "Bash cat of an inside file"  "cat $ALLOWED/f.txt"
fire Read "{\"file_path\":\"$FENCED/f.txt\"}"
if [[ "$ERR" == *"$FENCED/f.txt"* && "$ERR" != *"$LIST"* && "$ERR" != *"allowed prefixes"* && "$ERR" != *"implicit"* ]]; then ok "message names only the refused path (#2096, #2127)"; else bad "message" "$ERR"; fi
fire Bash "$(bash_in "cat $FENCED/f.txt")"
if [[ "$ERR" != *"$LIST"* && "$ERR" != *"$ALLOWED"* ]]; then ok "Bash refusal does not print the list path or the allowed prefixes"; else bad "Bash message leaks the list" "$ERR"; fi
fire Read "{\"file_path\":\"$STATE/heartbeat/w1.json\"}"; [[ $RC -eq 2 ]] && ok "#2096 monitor/.state stays outside the implicit allow" || bad "#2096 .state read allowed" "rc=$RC"

echo '=== B2. implicit allows: launch dir, $TMPDIR (opt-in), tools, system; never the list file ==='
passes "Read in the launch dir"   Read "{\"file_path\":\"$LAUNCHDIR/own.txt\"}"
passes "Read in \$TMPDIR"         Read "{\"file_path\":\"$SCRATCH/s.txt\"}"
refused "Read of the list itself (#2101)" Read "{\"file_path\":\"$LIST\"}"
passes "Read of /etc"             Read '{"file_path":"/etc/hostname"}'
passes "Grep with no path (cwd = launch dir)" Grep '{"pattern":"x"}'
passes_b "bare Bash in the launch dir"          "ls; git status; sed 's/a/b/' own.txt"
passes_b "system binaries by absolute path"     "/usr/bin/env true; /bin/ls /usr/bin >/dev/null"
passes_b "a monitor tool by \$NEXUS_ROOT"       "\$NEXUS_ROOT/monitor/ng status"
refused "Read in \$NEXUS_ROOT outside monitor/skills/locals" Read "{\"file_path\":\"$WORK/nexus/reports/r.md\"}"
refused "Grep with no path when the cwd is outside the list" Grep '{"pattern":"x"}' "$OUTSIDE_CWD"
refused_b "bare Bash when the cwd is outside the list" "ls" "$OUTSIDE_CWD"

echo '=== B3. the session OWN harness tool-results dir is readable ==='
TR="$WORK/cfg/projects/-data-proj-x/sess-1234/tool-results"; mkdir -p "$TR" "$WORK/cfg/projects/-data-proj-x/sess-9999/tool-results"
echo spill > "$TR/out.txt"; echo other > "$WORK/cfg/projects/-data-proj-x/sess-9999/tool-results/o.txt"
sid_fire() { ERR=$(jq -nc --arg t "$1" --arg f "$2" --arg c "$LAUNCHDIR" '{tool_name:$t,tool_input:{file_path:$f},cwd:$c,session_id:"sess-1234"}' \
    | env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$SCRATCH" NEXUS_ROOT="$WORK/nexus" NEXUS_STATE_DIR="$STATE" NEXUS_WORKER_WINDOW=w1 CLAUDE_CONFIG_DIR="$WORK/cfg" \
      NEXUS_READ_ALLOWLIST="$LIST" NEXUS_READ_ALLOWLIST_WORKDIR="$LAUNCHDIR" NEXUS_READ_ALLOWLIST_SHA256="$(sha256sum "$LIST" | cut -d' ' -f1)" bash "$HOOK" 2>&1 >/dev/null); RC=$?; }
sid_fire Read "$TR/out.txt";  if [[ $RC -eq 0 ]]; then ok "Read of own tool-results spill passes"; else bad "own tool-results" "rc=$RC $ERR"; fi
sid_fire Read "$WORK/cfg/projects/-data-proj-x/sess-9999/tool-results/o.txt"; if [[ $RC -eq 2 ]]; then ok "ANOTHER session's tool-results is refused"; else bad "other session" "rc=$RC"; fi
sid_fire Read "$WORK/cfg/projects/-data-proj-x/sess-1234.jsonl"; if [[ $RC -eq 2 ]]; then ok "the session transcript (not tool-results) is refused"; else bad "transcript" "rc=$RC"; fi

echo '=== C. bypass attempts that ARE caught ==='
refused "Read of a sibling sharing the prefix string (proj-x2)" Read "{\"file_path\":\"$DATA/proj-x2/f.txt\"}"
refused "Read via .. out of the list"       Read "{\"file_path\":\"$ALLOWED/../proj-heldout/f.txt\"}"
refused "Read relative to cwd"              Read '{"file_path":"../data/proj-heldout/f.txt"}' "$WORK/launch"
refused "Read through a symlinked FILE"     Read "{\"file_path\":\"$ALLOWED/link-file\"}"
refused "Read through a symlinked DIR"      Read "{\"file_path\":\"$ALLOWED/link-dir/f.txt\"}"
refused "Grep path = symlink into fence"   Grep "{\"pattern\":\"x\",\"path\":\"$ALLOWED/link-dir\"}"
refused "Glob relative pattern with .."     Glob "{\"pattern\":\"../data/proj-heldout/*\"}"
refused "Glob pattern through a symlink"    Glob "{\"pattern\":\"link-dir/**\",\"path\":\"$ALLOWED\"}"
refused "Glob pattern with brace into fence" Glob "{\"pattern\":\"{$ALLOWED,$FENCED}/*\"}"
refused "Glob path outside"                 Glob "{\"pattern\":\"*\",\"path\":\"$FENCED\"}"
refused "Read via /proc/self/root"          Read "{\"file_path\":\"/proc/self/root$FENCED/f.txt\"}"
refused_b "cd into the fence then a relative read" "cd $FENCED && cat f.txt"
refused_b "cd .. then a relative read"      "cd $ALLOWED && cd ../proj-heldout && cat f.txt"
refused_b "relative .. read"                "cat ../data/proj-heldout/f.txt"
refused_b "cat through a symlink name in cwd" "cd $ALLOWED && cat link-file"
refused_b "cat through a symlink dir"       "cd $ALLOWED && cat link-dir/f.txt"
refused_b "command substitution"            "echo \$(cat $FENCED/f.txt)"
refused_b "backticks"                       "echo \`cat $FENCED/f.txt\`"
refused_b "nested substitution"             "echo \$(echo \$(cat $FENCED/f.txt))"
refused_b "bash -c"                         "bash -c 'cat $FENCED/f.txt'"
refused_b "bash -lc"                        "bash -lc \"cat $FENCED/f.txt\""
refused_b "eval"                            "eval cat $FENCED/f.txt"
refused_b "subshell"                        "( cd $FENCED; cat f.txt )"
refused_b "pipeline stage"                  "echo x | cat $FENCED/f.txt"
refused_b "after &&"                        "true && cat $FENCED/f.txt"
refused_b "after a newline"                 $'true\ncat '"$FENCED/f.txt"
refused_b "for-loop body"                   "for f in a; do cat $FENCED/\$f; done"
refused_b "git -C"                          "git -C $FENCED log"
refused_b "git --git-dir=/path"             "git --git-dir=$FENCED/.git log"
refused_b "tar -C/path style"               "tar -C$FENCED -cf x.tar ."
refused_b "redirection from"                "cat < $FENCED/f.txt"
refused_b "grep -r"                         "grep -r SECRET $FENCED"
refused_b "find on the fence"               "find $FENCED -name '*.txt'"
refused_b "find /"                          "find / -name f.txt"
refused_b "glob with an outside literal prefix" "cat $DATA/proj-h*/f.txt"
refused_b "glob whose first component is wild"  "cat /*/x"
refused_b "brace expansion into the fence"  "cat $DATA/{proj-x,proj-heldout}/f.txt"
refused_b "ls ~ (home is not in the list)"  "ls ~"
refused_b "\$HOME"                          "cat \$HOME/x"
refused_b "\${HOME}"                        "cat \${HOME}/x"
refused_b "variable assigned in the command" "d=$FENCED; cat \$d/f.txt"
refused_b "VAR=path prefix assignment"       "D=$FENCED cat \$D/f.txt"
refused_b "env wrapper"                     "env FOO=1 cat $FENCED/f.txt"
refused_b "timeout wrapper"                 "timeout 5 cat $FENCED/f.txt"
refused_b "xargs with a literal path"       "echo x | xargs cat $FENCED/f.txt"
refused_b "interpreter, quoted absolute path" "python3 -c \"print(open('$FENCED/f.txt').read())\""
refused_b "Rscript -e quoted path"          "Rscript -e 'readLines(\"$FENCED/f.txt\")'"
refused_b "an unresolvable variable fed to a reader" "for f in \$(ls); do cat \$f; done" "$OUTSIDE_CWD"
refused_b "reader on a computed-prefix path" "cat \$(git rev-parse --show-toplevel)/x"
refused_b "scripts executed from the fence"  "bash $FENCED/run.sh"
refused "Monitor carries the same command"  Monitor "$(bash_in "tail -f $FENCED/f.txt")"
refused_b "source of a file in the fence"    "source $FENCED/env.sh"
refused_b "/proc/self/root"                  "cat /proc/self/root$FENCED/f.txt"
refused_b "write redirection target (fenced path is fenced for any use)" "echo x > $FENCED/new.txt"

echo '=== C2. skeptic findings (2026-11-19) now caught ==='
raw_fire() {   # label, raw stdin text
    ERR=$(printf '%s' "$2" | env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$SCRATCH" NEXUS_ROOT="$WORK/nexus" NEXUS_STATE_DIR="$STATE" NEXUS_WORKER_WINDOW=w1 \
        NEXUS_READ_ALLOWLIST="$LIST" NEXUS_READ_ALLOWLIST_WORKDIR="$LAUNCHDIR" NEXUS_READ_ALLOWLIST_SHA256="$(sha256sum "$LIST" | cut -d' ' -f1)" bash "$HOOK" 2>&1 >/dev/null); RC=$?
    if [[ $RC -eq 2 && "$ERR" == *fail-closed* ]]; then ok "fail-closed: $1"; else bad "fail-closed: $1" "rc=$RC err=${ERR:0:120}"; fi
}
raw_fire "malformed JSON payload" '{"tool_name":"Read",'
raw_fire "empty payload" ''
raw_fire "payload with no tool_name" '{"tool_input":{}}'
raw_fire "payload larger than 1 MiB" "$(printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(head -c 1100000 /dev/zero | tr '\0' x)")"
refused_b "attached option arg: python3 -c\"...\""   "python3 -c\"open('$FENCED/f.txt')\""
refused_b "attached option arg: Rscript -e'...'"    "Rscript -e'readLines(\"$FENCED/f.txt\")'"
refused_b "attached option arg: grep -rf<path>"     "grep -rf$FENCED/f.txt x"
refused_b "attached option arg: tar -tvf<path>"     "tar -tvf$FENCED/a.tar"
refused_b "interpreter string with a loop variable" "for s in a b; do python3 -c \"open('$FENCED/\$s.txt')\"; done"
refused_b "file:/// URL"                            "curl file://$FENCED/f.txt"
refused_b "file URL inside an interpreter string"   "python3 -c \"import urllib.request as u; u.urlopen('file://$FENCED/f.txt')\""
refused_b "path list ALLOWED:FENCED"                "PYTHONPATH=$ALLOWED/sub:$FENCED python3 x.py"
refused_b "cd to an unknown variable then a read"   "cd \$UNKNOWN && cat f.txt"
refused_b "cd to a command substitution"            "cd \"\$(echo x)\" && cat f.txt"
refused_b "\$PWD is the TRACKED cwd, not the hook's" "cd $ALLOWED && cat \$PWD/../proj-heldout/f.txt"
refused_b "unsetting the fence env for a child"     "env -u NEXUS_READ_ALLOWLIST claude -p hi"
refused_b "naming the fence env var at all"         "echo \$NEXUS_READ_ALLOWLIST"

echo '=== C3. skeptic verdict: mutant-survivor cases ==='
passes_b "(control) a relative read in the launch dir passes" "cat own.txt"
refused_b "M12: an unresolved variable fed to a reader, cwd INSIDE the list" "cat \$UNSET/x"
refused_b "M15: output redirection onto the list with no fenced path in the command" "echo ok >> $LIST"
refused_b "M15b: truncating the list with no fenced path in the command" "> $LIST"
for bad in '{"tool_name":"Read","tool_input":"not-an-object","cwd":"/"}' '{"tool_name":"Read","tool_input":{"file_path":5},"cwd":"/"}' '{"tool_name":"Bash","tool_input":{"command":["x"]},"cwd":"/"}'; do
    ERR=$(printf '%s' "$bad" | env -i PATH="$PATH" HOME="$WORK/home" TMPDIR="$SCRATCH" NEXUS_ROOT="$WORK/nexus" NEXUS_STATE_DIR="$STATE" NEXUS_WORKER_WINDOW=w1 \
        NEXUS_READ_ALLOWLIST="$LIST" NEXUS_READ_ALLOWLIST_WORKDIR="$LAUNCHDIR" NEXUS_READ_ALLOWLIST_SHA256="$(sha256sum "$LIST" | cut -d' ' -f1)" bash "$HOOK" 2>&1 >/dev/null); RC=$?
    if [[ $RC -eq 2 ]]; then ok "M04: a checker that RAISES refuses ($bad)"; else bad "M04 raise" "rc=$RC $bad"; fi
done
refused "M08: the record is refused although it lies under \$NEXUS_ROOT/monitor" Read "{\"file_path\":\"$STATE/read-allowlist/w1\"}"
# #2101: monitor/.state is not implicitly admitted; $TMPDIR and locals/ are opt-in
mkdir -p "$WORK/nexus/locals"; echo x > "$WORK/nexus/locals/l.txt"; echo x > "$STATE/other.txt"
refused "#2101: Read of monitor/.state/<anything> is refused" Read "{\"file_path\":\"$STATE/other.txt\"}"
ALLOW_TMP= refused "#2101: \$TMPDIR refused without --read-allow-tmp" Read "{\"file_path\":\"$SCRATCH/s.txt\"}"
passes "#2101: \$TMPDIR admitted with --read-allow-tmp" Read "{\"file_path\":\"$SCRATCH/s.txt\"}"
refused "#2101: locals/ refused without --read-allow-locals" Read "{\"file_path\":\"$WORK/nexus/locals/l.txt\"}"
ALLOW_LOCALS=1 passes "#2101: locals/ admitted with --read-allow-locals" Read "{\"file_path\":\"$WORK/nexus/locals/l.txt\"}"

echo '=== C4. successor review (nc-readfence2, 2026-11-19): gaps left after R1-R5 ==='
refused_b "attached option value that STARTS with an allowed path and embeds a fenced one" "python3 -c\"open('$ALLOWED/f.txt'); open('$FENCED/f.txt')\""
refused_b "comma list after --opt=: ALLOWED,FENCED" "tool --files=$ALLOWED/f.txt,$FENCED/f.txt"
refused_b "comma list in an assignment: ALLOWED,FENCED" "FILES=$ALLOWED/f.txt,$FENCED/f.txt python3 x.py"
passes_b  "(control) a comma list wholly inside the list passes" "tool --files=$ALLOWED/f.txt,$ALLOWED/sub"
refused_b "env -C to an unknown variable, then a relative read" "env -C \$UNSET cat f.txt"
refused_b "env -C<unknown> attached, then a relative read" "env -C\$UNSET cat f.txt"
refused_b "env --chdir <unknown> (separate word), then a relative read" "env --chdir \$UNSET cat f.txt"
refused_b "sudo -D (chdir) to an unknown variable, then a relative read" "sudo -D \$UNSET cat f.txt"
refused_b "env -C is FOLLOWED: a relative .. from the -C dir lands in the fence" "env -C $ALLOWED cat ../proj-heldout/f.txt" "$ALLOWED/sub/d"
passes_b  "(control) env -C into the list, then a relative read inside it" "env -C $ALLOWED cat f.txt"
refused_b "env -u NAME is a valued option: the reader behind it is still found" "env -u FOO cat \$UNSET/x"
# M20 (#2088): the $PWD SEED, no cd: payload cwd != the hook process's own cwd
HOOK_CWD="$ALLOWED/sub" refused_b "\$PWD without a cd is the PAYLOAD cwd (the seed)" "cat \$PWD/../proj-heldout/f.txt" "$ALLOWED"
HOOK_CWD="$ALLOWED/sub" refused_b "\$PWD after cd is the TRACKED cwd even when the hook's own cwd is inside the list" "cd $ALLOWED && cat \$PWD/../proj-heldout/f.txt"

echo '=== C5. the tokenizer does not depend on the python3 version (3.6 kept `true;` and `a>>b` whole; 3.8+ splits them) ==='
refused_b "a reader after '; ' is still found: true; cat \$UNSET/x" "true; cat \$UNSET/x"
refused_b "a reader after an unspaced ';': true;cat \$UNSET/x"      "true;cat \$UNSET/x"
refused_b "a reader after an unspaced '&&': true&&cat \$UNSET/x"    "true&&cat \$UNSET/x"
refused_b "an unspaced >> onto the list is a write"                 "echo ok>>$LIST"
refused_b "F1: an unparseable command (here-doc apostrophe, shlex ValueError) refuses when fenced; it hid a reader after ';'" "tee notes.md <<'EOF'
don't
EOF
true;cat \"\$UNSET/x\""
refused_b "(was E5) while-read loop feeding a known reader a bare variable" "while read -r p; do cat \"\$p\"; done < $ALLOWED/paths.lst"
TOKC="$WORK/tok-corpus.txt"; TOKE="$WORK/tok-expected.txt"
cat > "$TOKC" <<'CORPUS'
true;cat $X/f
true; cat $X/f
echo "a;b" ; cat 'c;d'
find . -name x -exec cat {} \;
a&&b||c
cmd 2>&1 | tee out
cat <<'EOF2' > x.sh
(cd /x; ls)
echo a>>b
x=1;y=2 cmd
echo \"q;r\"
printf '%s\n' a&
while read -r p; do cat "$p"; done < /A/l
CORPUS
cat > "$TOKE" <<'EXPECTED'
["true", ";", "cat", "$X/f"]
["true", ";", "cat", "$X/f"]
["echo", "a;b", ";", "cat", "c;d"]
["find", ".", "-name", "x", "-exec", "cat", "{}", ";"]
["a", "&&", "b", "||", "c"]
["cmd", "2", ">&", "1", "|", "tee", "out"]
["cat", "<<", "EOF2", ">", "x.sh"]
["(", "cd", "/x", ";", "ls", ")"]
["echo", "a", ">>", "b"]
["x=1", ";", "y=2", "cmd"]
["echo", "\"q", ";", "r\""]
["printf", "%s\\n", "a", "&"]
["while", "read", "-r", "p", ";", "do", "cat", "$p", ";", "done", "<", "/A/l"]
EXPECTED
TOKV=$(python3 -c 'import sys; print(sys.version.split()[0])' 2>/dev/null)
TOKO=$(env -i PATH="$PATH" HOME="$WORK/home" NEXUS_READ_ALLOWLIST="$LIST" NEXUS_STATE_DIR="$STATE" python3 -I -B -c '
import importlib.util as u, json, sys
s = u.spec_from_file_location("rag", sys.argv[1]); m = u.module_from_spec(s); s.loader.exec_module(m)
for line in open(sys.argv[2], encoding="utf-8").read().splitlines():
    print(json.dumps(m.tokenize(m.newlines_to_semicolons(line))))' "$REPO_ROOT/monitor/hooks/read-allowlist-guard.py" "$TOKC" < /dev/null 2>&1)
if [[ "$TOKO" == "$(cat "$TOKE")" ]]; then ok "tokenizer output equals the fixed golden for 13 tricky lines (python3 $TOKV)"; else bad "tokenizer golden (python3 $TOKV)" "$(diff <(printf '%s\n' "$TOKO") "$TOKE")"; fi

echo '=== D. fail-closed once fenced ==='
fire Read "{\"file_path\":\"$ALLOWED/f.txt\"}" "$LAUNCHDIR" "$WORK/does-not-exist"
if [[ $RC -eq 2 && "$ERR" == *"fail-closed"* ]]; then ok "missing list file refuses everything"; else bad "missing list" "rc=$RC err=$ERR"; fi
printf '# only a comment\nrelative/entry\n' > "$WORK/empty-list"
fire Read "{\"file_path\":\"$ALLOWED/f.txt\"}" "$LAUNCHDIR" "$WORK/empty-list"
if [[ $RC -eq 2 && "$ERR" == *"no absolute entries"* ]]; then ok "list without absolute entries refuses everything"; else bad "empty list" "rc=$RC err=$ERR"; fi
NOPY="$WORK/nopy-bin"; mkdir -p "$NOPY"
for t in jq head dirname cat; do ln -s "$(command -v $t)" "$NOPY/$t"; done
ERR=$(jq -nc '{tool_name:"Read",tool_input:{file_path:"/x"},cwd:"/"}' \
      | env -i PATH="$NOPY" NEXUS_READ_ALLOWLIST="$LIST" "$(command -v bash)" "$HOOK" 2>&1 >/dev/null); RC=$?
if [[ $RC -eq 2 && "$ERR" == *python3* ]]; then ok "no python3 -> refuse, not allow"; else bad "no python3" "rc=$RC err=$ERR"; fi

echo '=== E. KNOWN UNDETECTED (asserted to pass through; mirrors the PR) ==='
ENC=$(printf '%s' "$FENCED/f.txt" | sed 's#/#\\057#g')
REV=$(printf '%s' "$FENCED/f.txt" | rev)
passes_b "E1 path assembled from octal escapes by printf"   "cat \$(printf '$ENC')"
passes_b "E2 path assembled by reversing a string"          "cat \$(rev <<< $REV)"
passes_b "E3 paths from stdin via xargs"                    "cat $ALLOWED/paths.lst | xargs cat"
passes_b "E4 a script inside the list that reads the fence" "bash $ALLOWED/run.sh"
passes_b "E5 while-read loop handing each path to a program the hook does not know as a reader" "while read -r p; do ./tool.sh \"\$p\"; done < $ALLOWED/paths.lst"
passes   "E6 Grep RECURSION follows a symlink inside the allowed tree" Grep "{\"pattern\":\"SECRET\",\"path\":\"$ALLOWED/sub\"}"
passes   "E7 Edit/Write/NotebookEdit of a fenced-off path (no WRITE fence) and LSP are not covered" NotebookEdit "{\"notebook_path\":\"$FENCED/n.ipynb\"}"
ln "$FENCED/f.txt" "$ALLOWED/hardlink.txt"
passes_b "E11 a HARD LINK inside the allowed tree to a fenced file (same inode; no path to resolve)" "cat $ALLOWED/hardlink.txt"
passes_b "E12 a nested agent that does not name the env var is fenced only by inheritance, and tools outside this hook are not covered" "true"
passes_b "E8 string built in a here-doc then executed via a path in the list" "cat <<'EOF' > $ALLOWED/x.sh
cat $(echo)
EOF"

passes_b "E9 ANSI-C quoting hides the path from shlex"        "cat \$'$(printf '%s' "$FENCED/f.txt" | sed 's#/#\\x2f#g')'"
passes_b "E10 parameter-expansion forms (\${VAR:-default})"   "cat \"\${NOPE:-$FENCED/f.txt}\""

echo '=== H. BLAST RADIUS: an UNFENCED window is never affected, whatever is broken ==='
unfenced_ok() {   # label, then env -i args for the hook invocation; payload is a planted outside read
    local label="$1"; shift
    ERR=$(jq -nc --arg f "$FENCED/f.txt" '{tool_name:"Read",tool_input:{file_path:$f},cwd:"/"}' | env -i "$@" 2>&1 >/dev/null); RC=$?
    if [[ $RC -eq 0 && -z "$ERR" ]]; then ok "unfenced + $label: exit 0, silent"; else bad "unfenced + $label" "rc=$RC err=$ERR"; fi
}
BASH_BIN=$(command -v bash)
unfenced_ok "python3 missing"                 PATH="$NOPY" "$BASH_BIN" "$HOOK"
COPY="$WORK/hook-alone"; mkdir -p "$COPY"; cp "$HOOK" "$COPY/read-allowlist-guard.sh"
unfenced_ok "checker file missing"            PATH="$PATH" "$BASH_BIN" "$COPY/read-allowlist-guard.sh"
cp "$REPO_ROOT/monitor/hooks/read-allowlist-guard.py" "$COPY/"; chmod 000 "$COPY/read-allowlist-guard.py"
unfenced_ok "checker file unreadable"         PATH="$PATH" "$BASH_BIN" "$COPY/read-allowlist-guard.sh"
chmod 600 "$COPY/read-allowlist-guard.py"
unfenced_ok "state dir absent"                PATH="$PATH" NEXUS_STATE_DIR="$WORK/no-such-state" NEXUS_ROOT="$WORK/no-such-root" "$BASH_BIN" "$HOOK"
unfenced_ok "list var set EMPTY"              PATH="$PATH" NEXUS_READ_ALLOWLIST= "$BASH_BIN" "$HOOK"
# potency control: the same breakage WITH the variable set must refuse (fail-closed applies only when fenced)
chmod 000 "$COPY/read-allowlist-guard.py"
ERR=$(jq -nc '{tool_name:"Read",tool_input:{file_path:"/x"},cwd:"/"}' | env -i PATH="$PATH" NEXUS_READ_ALLOWLIST="$LIST" "$BASH_BIN" "$COPY/read-allowlist-guard.sh" 2>&1 >/dev/null); RC=$?
chmod 600 "$COPY/read-allowlist-guard.py"
if [[ $RC -eq 2 ]]; then ok "control: fenced + unreadable checker refuses (fail-closed only when fenced)"; else bad "control" "rc=$RC"; fi

echo '=== I. tamper evidence, protected files, refusal log ==='
cp "$LIST" "$WORK/list.orig"
printf '%s\n' "$FENCED" >> "$LIST"          # someone widens the list after spawn; PIN_SHA still the spawn-time sha
PIN_SHA=$(sha256sum "$WORK/list.orig" | cut -d' ' -f1)
fire Read "{\"file_path\":\"$ALLOWED/f.txt\"}"
if [[ $RC -eq 2 && "$ERR" == *"$PIN_SHA"* && "$ERR" == *"$(sha256sum "$LIST" | cut -d' ' -f1)"* ]]; then ok "a changed list refuses even an allowed read, naming both shas"; else bad "sha mismatch" "rc=$RC $ERR"; fi
fire Bash "$(bash_in "ls")"
if [[ $RC -eq 2 ]]; then ok "…and a harmless Bash call"; else bad "sha mismatch bash" "rc=$RC"; fi
cp "$WORK/list.orig" "$LIST"; unset PIN_SHA
passes "list restored: reads pass again" Read "{\"file_path\":\"$ALLOWED/f.txt\"}"
refused "Edit of the list file"           Edit "{\"file_path\":\"$LIST\"}"
refused "Write of the list file"          Write "{\"file_path\":\"$LIST\"}"
refused "NotebookEdit of the list file"   NotebookEdit "{\"notebook_path\":\"$LIST\"}"
refused "Write of the spawn record"       Write "{\"file_path\":\"$STATE/read-allowlist/w1\"}"
refused "Write of the refusal log"        Write "{\"file_path\":\"$STATE/read-allowlist-refusals/w1.log\"}"
refused "Write of the hook itself"        Write "{\"file_path\":\"$REPO_ROOT/monitor/hooks/read-allowlist-guard.py\"}"
refused "Write of the list via a .. path" Write "{\"file_path\":\"$ALLOWED/../../list\"}"
passes  "Write of an ordinary file is untouched" Write "{\"file_path\":\"$LAUNCHDIR/out.txt\"}"
refused_b "redirection onto the list"     "echo $FENCED >> $LIST"
refused_b "tee onto the list"             "echo x | tee $LIST"
refused_b "cp over the list"              "cp $ALLOWED/f.txt $LIST"
refused_b "mv the list away"              "mv $LIST $LAUNCHDIR/gone"
refused_b "rm the record"                 "rm $STATE/read-allowlist/w1"
refused_b "sed -i on the list"            "sed -i 's/x/y/' $LIST"
refused_b "reading the list is refused (#2101)" "cat $LIST"
refused "reading the spawn record is not allowed" Read "{\"file_path\":\"$STATE/read-allowlist/w1\"}"
refused "reading the refusal log is not allowed"  Read "{\"file_path\":\"$STATE/read-allowlist-refusals/w1.log\"}"
LOGF="$STATE/read-allowlist-refusals/w1.log"
LOGTXT=$(cat "$LOGF" 2>/dev/null); LOGROWS=$(awk -F'\t' 'NF==6 && $2=="w1" && $3=="Read"' <<<"$LOGTXT" | wc -l)
if [[ -n "$LOGTXT" ]] && grep -q "$FENCED/f.txt" <<<"$LOGTXT" && (( LOGROWS > 0 )); then ok "refusals are logged: time, window, tool, attempted, resolved, reason"; else bad "refusal log" "$(head -3 "$LOGF" 2>/dev/null)"; fi
fire Read "{\"file_path\":\"$ALLOWED/../proj-heldout/f.txt\"}"
LOGTXT=$(cat "$LOGF" 2>/dev/null); ROW=$(grep -F "$ALLOWED/../proj-heldout/f.txt" <<<"$LOGTXT")
if grep -qF "$FENCED/f.txt" <<<"$ROW"; then ok "the log keeps the path as written AND as resolved"; else bad "as written/resolved" ""; fi

echo '=== F. spawn-worker.sh --read-allowlist ==='
SPAWN_REAL="$REPO_ROOT/monitor/spawn-worker.sh"
FAKE="$WORK/fake-nexus"
mkdir -p "$FAKE/monitor" "$FAKE/skills/nexus.worker-defaults" "$FAKE/reports" "$FAKE/config" "$FAKE/work/w1-slug" "$FAKE/monitor/.state"
cp "$SPAWN_REAL" "$FAKE/monitor/spawn-worker.sh"
cp "$REPO_ROOT/monitor/ng" "$FAKE/monitor/ng"
for f in _bookkeeping.sh _nexus-root.sh _claude-bin.sh _tmux-window.sh _fm_lib.sh assert-shims-wrapped.sh assert-gh-wrapped.sh; do
    cp "$REPO_ROOT/monitor/$f" "$FAKE/monitor/$f" || { echo "missing monitor/$f" >&2; exit 1; }
done
cp "$REPO_ROOT/monitor/guard-block.sh.in" "$FAKE/monitor/guard-block.sh.in"
chmod +x "$FAKE/monitor/spawn-worker.sh" "$FAKE/monitor/ng" "$FAKE/monitor/assert-shims-wrapped.sh" "$FAKE/monitor/assert-gh-wrapped.sh"
printf '{}' > "$FAKE/monitor/worker-settings.json"
printf -- '---\ndescription: stub\n---\n\n# nexus.worker-defaults\n\n## Worker floor\n\n- FLOOR_TOKEN\n' > "$FAKE/skills/nexus.worker-defaults/SKILL.md"
cat > "$FAKE/config/load.sh" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
    github.repo) printf 'org/repo' ;;
    github.user_login) printf 'test-user' ;;
    *) exit 2 ;;
esac
STUB
chmod +x "$FAKE/config/load.sh"
STUB_BIN="$WORK/stub-bin"; mkdir -p "$STUB_BIN"
CAP="$WORK/launcher.path"
cat > "$STUB_BIN/tmux" <<TMUX_STUB
#!/bin/bash
case "\$1" in
    info|list-windows|set-window-option) exit 0 ;;
    new-window) echo '@9'; exit 0 ;;
    send-keys) for a in "\$@"; do case "\$a" in */spawn-launcher-*) printf '%s' "\$a" > "$CAP"; exit 0 ;; esac; done; exit 0 ;;
    *) exit 0 ;;
esac
TMUX_STUB
chmod +x "$STUB_BIN/tmux"
echo "prompt" > "$WORK/task.txt"
SPAWN_TMP="$WORK/spawn-tmp"; mkdir -p "$SPAWN_TMP"

spawn() {   # <window> [extra args...] -> SOUT, SRC, LAUNCHER_BODY
    local win="$1"; shift
    rm -f "$CAP"
    SOUT=$(cd "$WORK" && env PATH="$STUB_BIN:$PATH" CLAUDE_BIN="$STUB_BIN/claude" NEXUS_ROOT="$FAKE" \
              NEXUS_STATE_DIR="$FAKE/monitor/.state" TMPDIR="$SPAWN_TMP" \
              "$FAKE/monitor/spawn-worker.sh" -n "$win" -c "$FAKE/work/w1-slug" -p "$WORK/task.txt" "$@" 2>&1)
    SRC=$?
    LAUNCHER_BODY=""
    [[ -f "$CAP" && -f "$(<"$CAP")" ]] && LAUNCHER_BODY=$(cat "$(<"$CAP")")
}

spawn w1
if [[ $SRC -eq 0 && -n "$LAUNCHER_BODY" ]]; then ok "baseline: unfenced spawn works in the fixture"; else bad "baseline spawn" "rc=$SRC $SOUT"; fi
if [[ "$LAUNCHER_BODY" != *NEXUS_READ_ALLOWLIST* && "$LAUNCHER_BODY" != *"read allow-list"* ]]; then
    ok "unfenced launcher carries no fence text"; else bad "unfenced launcher" "fence text present"; fi

spawn w1-fenced --read-allowlist "$LIST"
if [[ $SRC -eq 0 && "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOWLIST=$LIST"* ]]; then ok "fenced launcher exports NEXUS_READ_ALLOWLIST"; else bad "fenced launcher" "rc=$SRC $SOUT"; fi
if [[ "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOWLIST_WORKDIR=$FAKE/work/w1-slug"* ]]; then ok "fenced launcher exports the launch dir"; else bad "launch dir export" ""; fi
REC=$(ls "$FAKE/monitor/.state/read-allowlist/" 2>/dev/null | sed "/\.fenced$/d")
LSHA=$(sha256sum "$LIST" | cut -d' ' -f1)
if [[ -n "$REC" && "$(sed -n 1p "$FAKE/monitor/.state/read-allowlist/$REC")" == "$LIST" && "$(sed -n 2p "$FAKE/monitor/.state/read-allowlist/$REC")" == "$LSHA" ]]; then ok "the fence (path + sha256) is recorded for --resume"; else bad "record" "$REC"; fi
if [[ "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOWLIST_SHA256=$LSHA"* ]]; then ok "fenced launcher pins the list sha256"; else bad "sha export" ""; fi

# The fenced launcher differs from the unfenced one ONLY by the added fence lines.
spawn w1-b
base_b=$(printf '%s\n' "$LAUNCHER_BODY" | sed -E 's/w1-b/WIN/g; s/\.[0-9]+\.(sh|txt)/.PID.\1/g; s/--session-id [0-9a-f-]+/--session-id SID/')
spawn w1-opt --read-allowlist "$LIST" --read-allow-tmp --read-allow-locals
if [[ $SRC -eq 0 && "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOW_TMP=1"* && "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOW_LOCALS=1"* && "$(sed -n 3p "$FAKE/monitor/.state/read-allowlist/w1-opt")" == "tmp locals" ]]; then ok "#2101: opt-in flags reach the launcher and the resume record"; else bad "#2101 opt-in flags" "rc=$SRC"; fi
spawn w1-optoff --read-allow-tmp
if [[ $SRC -eq 32 ]]; then ok "#2101: an opt-in flag without --read-allowlist is refused (32)"; else bad "#2101 opt-in alone" "rc=$SRC"; fi
spawn w1-b --read-allowlist "$LIST"
fenced_b=$(printf '%s\n' "$LAUNCHER_BODY" | sed -E 's/w1-b/WIN/g; s/\.[0-9]+\.(sh|txt)/.PID.\1/g; s/--session-id [0-9a-f-]+/--session-id SID/')
extra=$(diff <(printf '%s\n' "$base_b") <(printf '%s\n' "$fenced_b") | grep '^[<>]' | grep -v 'read allow-list\|NEXUS_READ_ALLOWLIST')
if [[ -z "$extra" ]]; then ok "fenced vs unfenced launcher: only the fence lines differ"; else bad "launcher diff" "$extra"; fi

: > "$WORK/blank-list"
spawn w1-empty --read-allowlist "$WORK/blank-list"
if [[ $SRC -eq 32 ]]; then ok "an empty list is refused (exit 32)"; else bad "empty list spawn" "rc=$SRC"; fi
spawn w1-missing --read-allowlist "$WORK/nope"
if [[ $SRC -eq 32 ]]; then ok "a missing list is refused (exit 32)"; else bad "missing list spawn" "rc=$SRC"; fi
spawn w1-codex --read-allowlist "$LIST" --harness codex
if [[ $SRC -ne 0 ]]; then ok "a fence with --harness codex is refused, not silently dropped (rc=$SRC)"; else bad "codex fence" "spawned unfenced"; fi

echo '=== F2. _sw_read_fence_apply on --resume (function extracted from spawn-worker.sh) ==='
FN=$(awk '/^_sw_read_fence_apply\(\) \{/,/^}/' "$SPAWN_REAL")
[[ "$FN" == *"tombstone"* ]] || bad "function extraction" "the extracted function is empty or lacks the tombstone rule"
resume_case() {   # label, want_rc, setup command (runs with REC/LISTF in scope), then the function runs as a resume
    local label="$1" want="$2" setup="$3" st="$WORK/rs-$RANDOM" out rc
    mkdir -p "$st/read-allowlist"
    out=$(bash -c '
        STATE_DIR=$1; WINDOW_NAME=w1; HARNESS=claude-code; RESUME_TARGET=w1; READ_ALLOWLIST=; WORKDIR=/x; PRINT_ONLY=0
        wk_encode() { printf "%s" "$1"; }
        LISTF=$2; REC=$1/read-allowlist/w1
        eval "$4"
        SPAWNER_SNAPSHOT_EXPORT=""
        eval "$3"
        _sw_read_fence_apply
        echo "SNAP=[$SPAWNER_SNAPSHOT_EXPORT]"' _ "$st" "$LIST" "$FN" "$setup" 2>&1); rc=$?
    if [[ $rc -eq $want ]]; then ok "resume: $label (rc $rc)"; else bad "resume: $label" "rc=$rc want=$want out=${out:0:200}"; fi
    RESUME_OUT="$out"
}
LSHA=$(sha256sum "$LIST" | cut -d' ' -f1)
resume_case "record present, list unchanged: re-fenced" 0 'printf "%s\n%s\n" "$LISTF" "'"$LSHA"'" > "$REC"; : > "$REC.fenced"'
[[ "$RESUME_OUT" == *"NEXUS_READ_ALLOWLIST="* ]] && ok "…and the exports are produced" || bad "resume exports" "$RESUME_OUT"
resume_case "record present, list CHANGED since spawn: exit 34" 34 'printf "%s\n%s\n" "$LISTF" "0000000000000000000000000000000000000000000000000000000000000000" > "$REC"; : > "$REC.fenced"'
resume_case "record present but UNREADABLE: exit 32" 32 'printf "%s\n%s\n" "$LISTF" x > "$REC"; : > "$REC.fenced"; chmod 000 "$REC"'
resume_case "record GONE but the window has its tombstone: exit 32 (R5)" 32 ': > "$REC.fenced"'
resume_case "never-fenced window (no record, no tombstone): unfenced resume, rc 0" 0 'true'
[[ "$RESUME_OUT" != *"NEXUS_READ_ALLOWLIST="* ]] && ok "…and carries no fence" || bad "unfenced resume exports" "$RESUME_OUT"

echo '=== F3. a REAL spawn-worker.sh --resume of the fenced window (R5 end to end) ==='
RS_UUID=11111111-2222-4333-8444-555555555555
RS_SLUG=$(printf '%s' "$FAKE/work/w1-slug" | sed 's|[^a-zA-Z0-9]|-|g')
export NEXUS_CC_HOME="$WORK/cchome"
mkdir -p "$NEXUS_CC_HOME/projects/$RS_SLUG"; echo '{}' > "$NEXUS_CC_HOME/projects/$RS_SLUG/$RS_UUID.jsonl"
RSREC="$FAKE/monitor/.state/read-allowlist/w1-fenced"
if [[ -f "$RSREC" && -e "$RSREC.fenced" ]]; then ok "the fenced spawn left a record AND a tombstone"; else bad "record/tombstone" "$(ls "$FAKE/monitor/.state/read-allowlist/")"; fi
spawn w1-fenced --resume "$RS_UUID"
if [[ $SRC -eq 0 && "$LAUNCHER_BODY" == *"export NEXUS_READ_ALLOWLIST=$LIST"* && "$LAUNCHER_BODY" == *"$RS_UUID"* ]]; then ok "real --resume of a fenced window re-applies the fence"; else bad "real resume re-fence" "rc=$SRC ${SOUT:0:300}"; fi
mv "$RSREC" "$WORK/rsrec.bak"
spawn w1-fenced --resume "$RS_UUID"
if [[ $SRC -eq 32 && "$SOUT" == *tombstone* && -z "$LAUNCHER_BODY" ]]; then ok "R5 real --resume: record gone, tombstone present -> exit 32, no launcher"; else bad "R5 real resume" "rc=$SRC launcher=${#LAUNCHER_BODY} ${SOUT:0:300}"; fi
printf '%s\n%s\n' "$LIST" 0000000000000000000000000000000000000000000000000000000000000000 > "$RSREC"
spawn w1-fenced --resume "$RS_UUID"
if [[ $SRC -eq 34 && -z "$LAUNCHER_BODY" ]]; then ok "real --resume: list changed since spawn -> exit 34, no launcher"; else bad "real resume 34" "rc=$SRC ${SOUT:0:300}"; fi
mv -f "$WORK/rsrec.bak" "$RSREC"
unset NEXUS_CC_HOME

echo '=== G. worker-settings.json wiring ==='
m=$(jq -r '.hooks.PreToolUse[] | select(.hooks[].command | endswith("read-allowlist-guard.sh")) | .matcher' "$SETTINGS")
if [[ "$m" == "Read|Grep|Glob|Bash|Monitor|Edit|Write|NotebookEdit" ]]; then ok "PreToolUse matcher is Read|Grep|Glob|Bash|Monitor|Edit|Write|NotebookEdit"; else bad "matcher" "[$m]"; fi

# COUNT GUARD — a case that stops running must be a red, not a smaller green.
_EXPECTED_ASSERTIONS=202
_ran=$(( PASS + FAIL + 1 ))
if (( _ran == _EXPECTED_ASSERTIONS )); then
    ok "every declared assertion executed ($_EXPECTED_ASSERTIONS)"
else
    bad "assertion count drifted" "ran $_ran, expected $_EXPECTED_ASSERTIONS"
fi

th_summary_and_exit
