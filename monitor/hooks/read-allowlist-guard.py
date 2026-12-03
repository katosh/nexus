"""monitor/hooks/read-allowlist-guard.py — the checker behind
read-allowlist-guard.sh (read its header first: scope, fail-closed rule, the
implicit allows, and what the Bash analysis can and cannot see).

Reads one PreToolUse payload on stdin. Exit 0 = allow. Exit 2 = refuse, with
the reason on stderr. Any uncaught exception also exits non-zero and the
shell wrapper turns that into a refusal (a crashed checker is not a clearance).

Run as `python3 -I -B`; stdlib only.
"""
import hashlib
import json
import os
import re
import shlex
import sys
import time

LIST_FILE = os.environ.get("NEXUS_READ_ALLOWLIST", "")
HOME = os.path.expanduser("~")
WINDOW = os.environ.get("NEXUS_WORKER_WINDOW", "unknown")
_nr = os.environ.get("NEXUS_ROOT", "")
STATE = os.environ.get("NEXUS_STATE_DIR") or (os.path.join(_nr, "monitor", ".state") if _nr else "")
FENCE_DIRS = [os.path.realpath(os.path.join(STATE, d)) for d in ("read-allowlist", "read-allowlist-refusals")] if STATE else []
LOG = os.path.join(STATE, "read-allowlist-refusals", re.sub(r"[^A-Za-z0-9._-]", "_", WINDOW) + ".log") if STATE else ""


def real(p):
    return os.path.realpath(p)


def log_refusal(what, shown, resolved, reason):
    """Append one TSV row per refusal to <state>/read-allowlist-refusals/<window>.log
    (outside the fenced window's allow-list). A log failure never turns a
    refusal into an allow; it is reported in the message instead."""
    if not LOG:
        return "no state dir, not logged"
    try:
        os.makedirs(os.path.dirname(LOG), mode=0o700, exist_ok=True)
        fd = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as fh:
            clean = lambda x: str(x).replace("\t", " ").replace("\n", " ")[:2000]
            fh.write("\t".join([time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), clean(WINDOW),
                                clean(what), clean(shown), clean(resolved), clean(reason)]) + "\n")
        return ""
    except OSError as e:
        return "refusal NOT logged: %s" % e


def deny(reason, what, shown, resolved, body):
    note = log_refusal(what, shown, resolved, reason)
    sys.stderr.write("read-allowlist-guard: REFUSED %s\n%s%s\n" % (body, "", ("  (" + note + ")") if note else ""))
    sys.exit(2)


def refuse(what, shown, resolved):
    log_refusal(what, shown, resolved, "outside-allow-list")
    # Only the refused path: no list path, no prefixes, no implicit set (#2096, #2127).
    sys.stderr.write(
        "read-allowlist-guard: REFUSED %s of '%s'%s: outside this window's read "
        "allow-list; ask the orchestrator to widen it, do not route around the fence.\n"
        % (what, shown, "" if resolved == shown else " (resolves to '%s')" % resolved))
    sys.exit(2)


# ---------------------------------------------------------------- the list
def load_prefixes():
    out = []
    try:
        with open(LIST_FILE, encoding="utf-8") as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip()
                if not line:
                    continue
                if not line.startswith("/"):
                    # A relative entry has no stable meaning: skip, never guess.
                    continue
                out.append(real(line))
    except OSError as e:
        sys.stderr.write("read-allowlist-guard: REFUSED (fail-closed): cannot read the allow-list %s: %s\n" % (LIST_FILE, e))
        sys.exit(2)
    if not out:
        sys.stderr.write("read-allowlist-guard: REFUSED (fail-closed): the allow-list %s has no absolute entries.\n" % LIST_FILE)
        sys.exit(2)
    return out


PREFIXES = load_prefixes()


def _sha(path):
    with open(path, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


_want = os.environ.get("NEXUS_READ_ALLOWLIST_SHA256", "")
if _want:
    try:
        _have = _sha(LIST_FILE)
    except OSError:
        _have = "unreadable"
    if _have != _want:
        deny("list-sha-mismatch", "ALL", LIST_FILE, LIST_FILE,
             "ALL reads (fail-closed): the allow-list %s changed since this window was spawned.\n  sha256 recorded at spawn: %s\n  sha256 now:               %s\n  Ask the orchestrator; do not edit the list from inside the window."
             % (LIST_FILE, _want, _have))

_root = os.environ.get("NEXUS_ROOT", "")
_cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
IMPLICIT = []
_tmp = os.environ.get("NEXUS_READ_ALLOW_TMP") == "1"        # why: #2101 opt-in, off by default
_locals = os.environ.get("NEXUS_READ_ALLOW_LOCALS") == "1"
for _p in (os.environ.get("NEXUS_READ_ALLOWLIST_WORKDIR", ""), _tmp and os.environ.get("TMPDIR", ""),
           _root and os.path.join(_root, "monitor"), _root and os.path.join(_root, "skills"),
           _locals and _root and os.path.join(_root, "locals"), os.path.join(HOME, ".linuxbrew"),
           "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/dev",
           "/proc/meminfo", "/proc/cpuinfo", "/proc/loadavg", "/proc/version"):
    if _p:
        IMPLICIT.append(real(_p))
_SID = ""   # set from the payload in main(): a session reads only ITS OWN spilled tool output
def _tool_results_re():
    sid = re.escape(_SID) if _SID else "[^/]+"
    return re.compile("^" + re.escape(real(_cfg)) + r"/projects/[^/]+/" + sid + r"/tool-results(/|$)")
_TOOL_RESULTS = _tool_results_re()


_HOOK_DIR = os.path.dirname(os.path.realpath(__file__))
WRITE_PROTECTED = [real(LIST_FILE)] + FENCE_DIRS + [os.path.join(_HOOK_DIR, n) for n in
                   ("read-allowlist-guard.sh", "read-allowlist-guard.py")]
if _root:
    WRITE_PROTECTED.append(real(os.path.join(_root, "monitor", "worker-settings.json")))


def write_protected(r):
    return any(under(r, p) for p in WRITE_PROTECTED)


STATE_REAL = real(STATE) if STATE else ""


def under(r, prefix):
    return r == prefix or r.startswith(prefix.rstrip("/") + "/")


def allowed(r):
    # The fence's own record/log dirs and list copy are never readable. why: #2101
    if any(under(r, d) for d in FENCE_DIRS) or r == real(LIST_FILE):
        return False
    for p in PREFIXES:
        if under(r, p):
            return True
    if STATE_REAL and under(r, STATE_REAL):
        return False   # why: #2101 monitor/.state needs an explicit list entry
    for p in IMPLICIT:
        if under(r, p):
            return True
    return bool(_TOOL_RESULTS.match(r))


def resolve(path, base):
    p = os.path.expanduser(path) if path.startswith("~") else path
    if not os.path.isabs(p):
        p = os.path.join(base, p)
    return real(p)


def check(what, shown, base):
    r = resolve(shown, base)
    if not allowed(r):
        refuse(what, shown, r)


# ------------------------------------------------------------ glob helpers
_META = re.compile(r"[*?\[{$]")
_BRACE = re.compile(r"\{([^{}]*,[^{}]*)\}")


def brace_expand(s, limit=64):
    outs = [s]
    for _ in range(6):
        nxt, changed = [], False
        for o in outs:
            m = _BRACE.search(o)
            if not m:
                nxt.append(o)
                continue
            changed = True
            for alt in m.group(1).split(","):
                nxt.append(o[:m.start()] + alt + o[m.end():])
        outs = nxt[:limit]
        if not changed:
            break
    return outs


def glob_dir(word):
    """The directory a (possibly globbed) word is anchored at: its literal
    prefix up to the first metacharacter, trimmed back to a directory."""
    m = _META.search(word)
    if not m:
        return word
    prefix = word[:m.start()]
    if prefix.endswith("/"):
        return prefix
    d = os.path.dirname(prefix)
    return d if d else "."


# ------------------------------------------------------------ Bash analysis
READERS = set("""cat head tail less more tac nl od xxd hexdump strings grep egrep fgrep
rg ag ugrep ls find git sed awk gawk cut sort uniq wc diff cmp cp mv rsync tar zcat
zgrep bzcat xzcat file stat du tree xargs ln source . python python3 R Rscript node
perl ruby jq bash sh zsh dash ksh tee readlink realpath md5sum sha256sum sha1sum
cksum base64 open less view vim vi nano emacs bat batcat parallel""".split())
WRAPPERS = {"sudo", "env", "command", "time", "nohup", "exec", "builtin", "nice",
            "timeout", "stdbuf", "setsid", "ionice", "chronic"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
_ASSIGN = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)
_FILEURL = re.compile(r"file://(/[^\s'\"<>)]*)")
_EMBED = re.compile(r"(?<![\w.:/~)\]\-])/[A-Za-z0-9_.@%+,=~-]+(?:/[A-Za-z0-9_.@%+,=~-]*)*")
_VAR = re.compile(r"\$(\{)?([A-Za-z_][A-Za-z0-9_]*)(?(1)\})")
_KNOWN_VARS = ("HOME", "NEXUS_ROOT", "TMPDIR", "USER", "NEXUS_READ_ALLOWLIST_WORKDIR")   # PWD is tracked per command, OLDPWD is unknown


def split_subst(text):
    """Return (outer, inners): $(...) and `...` bodies lifted out of `text`
    (quote-aware for single quotes only); outer keeps a placeholder word."""
    outer, inners, i, n, sq = [], [], 0, len(text), False
    while i < n:
        c = text[i]
        if sq:
            outer.append(c)
            if c == "'":
                sq = False
            i += 1
            continue
        if c == "'":
            sq = True
            outer.append(c)
            i += 1
        elif c == "\\" and i + 1 < n:
            outer.append(text[i:i + 2])
            i += 2
        elif text.startswith("$(", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text[j] == "(":
                    depth += 1
                elif text[j] == ")":
                    depth -= 1
                j += 1
            inners.append(text[i + 2:j - 1] if depth == 0 else text[i + 2:])
            outer.append("SUBST")
            i = j
        elif c == "`":
            j = text.find("`", i + 1)
            j = n if j < 0 else j
            inners.append(text[i + 1:j])
            outer.append("SUBST")
            i = j + 1
        else:
            outer.append(c)
            i += 1
    return "".join(outer), inners


def newlines_to_semicolons(text):
    out, q = [], ""
    for i, c in enumerate(text):
        if q:
            if c == q and text[i - 1] != "\\":
                q = ""
        elif c in "'\"":
            q = c
        elif c == "\n":
            c = ";"
        out.append(c)
    return "".join(out)


_PUNCT = ";&|()<>"


def space_punct(text):
    """Put a space around every maximal run of UNQUOTED, unescaped `;&|()<>`.
    shlex with punctuation_chars AND whitespace_split splits those runs off on
    Python 3.8+, but NOT on 3.6 (the cluster's /usr/bin/python3), which kept
    `true;` and `a>>b` as one word, so a reader after `;` was never the
    command (your-org/nexus-code#2079 CI). Spacing first makes both versions
    tokenize alike; 3.8+'s tokens are unchanged, since it splits there already."""
    out, q, i, n = [], "", 0, len(text)
    while i < n:
        c = text[i]
        if q:
            out.append(c)
            if c == "\\" and q == '"' and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if c == q:
                q = ""
            i += 1
            continue
        if c in "'\"":
            q = c
            out.append(c)
            i += 1
        elif c == "\\" and i + 1 < n:
            out.append(text[i:i + 2])
            i += 2
        elif c in _PUNCT:
            j = i
            while j < n and text[j] in _PUNCT:
                j += 1
            out.append(" " + text[i:j] + " ")
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def tokenize(text):
    try:
        lex = shlex.shlex(space_punct(text), posix=True, punctuation_chars=_PUNCT)
        lex.whitespace_split = True
        lex.commenters = ""
        return list(lex)
    except ValueError:
        # Unbalanced quotes (e.g. an apostrophe in a here-doc body): the
        # command cannot be split, so it cannot be examined. Fail closed
        # (#2079 skeptic sk2 F1; the old `text.split()` fallback skipped
        # segmenting and hid a reader after `;`).
        deny("unparseable-command", "Bash", text[:120], "",
             "Bash (fail-closed): the command could not be tokenised (unbalanced quotes, e.g. an apostrophe in a here-doc body), so it cannot be examined. Write the text with the Write tool, or quote it so it parses.")


class R(str):
    """A word that is the target of an output redirection."""


def segments(tokens):
    seg = []
    out_redir = False
    for t in tokens:
        if out_redir and not (t and all(ch in "<>;&|()" for ch in t)):
            seg.append(R(t))
            out_redir = False
            continue
        if t and all(ch in ";&|()" for ch in t):
            if seg:
                yield seg
            seg = []
        elif t and all(ch in "<>" for ch in t):
            out_redir = ">" in t          # its target is the next word, checked as a word
        else:
            seg.append(t)
    if seg:
        yield seg


def expand(word, variables):
    """Expand ~, $HOME-style and in-command variables. Returns (text, unresolved)."""
    unresolved = [False]

    def sub(m):
        name = m.group(2)
        if name in variables:
            return variables[name]
        if name in _KNOWN_VARS and os.environ.get(name):
            return os.environ[name]
        unresolved[0] = True
        return m.group(0)
    w = _VAR.sub(sub, word)
    if w.startswith("~"):
        w = os.path.expanduser(w)
    return w, unresolved[0]


def pathlike(w):
    return w.startswith(("/", "~", "./", "../")) or w in (".", "..") or "/" in w


# Wrapper options that take a VALUE as the next word: consumed so the wrapped
# command is found (`env -u FOO cat`), and the chdir ones are followed like cd.
_WRAP_VALUED = {
    "env": {"-C", "--chdir", "-u", "--unset", "-S", "--split-string"},
    "sudo": {"-u", "--user", "-g", "--group", "-D", "--chdir", "-C", "--close-from", "-h", "--host",
             "-p", "--prompt", "-U", "--other-user", "-r", "--role", "-t", "--type", "-T", "--command-timeout"},
    "timeout": {"-k", "--kill-after", "-s", "--signal"},
    "nice": {"-n", "--adjustment"},
    "ionice": {"-c", "--class", "-n", "--classdata", "-p", "--pid", "-P", "--pgid", "-u", "--uid"},
    "stdbuf": {"-i", "-o", "-e", "--input", "--output", "--error"},
}
_WRAP_CHDIR = {"env": ("-C", "--chdir"), "sudo": ("-D", "--chdir")}


def _wrapper_chdir(wname, opt, nxt):
    """(value, consumed_next) when `opt` sets the wrapped command's cwd, else (None, False)."""
    for o in _WRAP_CHDIR.get(wname, ()):
        if opt == o:
            return (nxt, True) if nxt is not None else (None, False)
        if o.startswith("--") and opt.startswith(o + "="):
            return opt[len(o) + 1:], False
        if not o.startswith("--") and opt.startswith(o) and len(opt) > len(o):
            return opt[len(o):], False
    return None, False


WRITERS = {"tee", "cp", "mv", "rm", "truncate", "dd", "ln", "install", "touch", "chmod", "rsync", "shred", "unlink"}


def check_word(word, cwd, variables, cmd, what, writing=False):
    if not word:
        return
    candidates = []
    if word.startswith("-"):
        # An option word: the path may hang off it with no separator
        # (`-c"open('/x')"`, `-rf/x`, `-C/x`, `--opt=/x`). Take everything from
        # the first '/' (and, separately, whatever follows '=').
        if "=" in word:
            candidates.append(word.split("=", 1)[1])
        if "/" in word:
            candidates.append(word[word.index("/"):])
        if not candidates:
            return
    else:
        m = _ASSIGN.match(word)
        candidates.append(m.group(2) if m else word)
    for cand in candidates:
        for c in brace_expand(cand):
            c, unresolved = expand(c, variables)
            if unresolved:
                if cmd in READERS and re.match(r"^\$\{?\w+\}?(/|$)", c):
                    refuse(what, word, word + " [unresolvable variable]")
                lit = c.split("$", 1)[0]
                if lit and pathlike(lit):
                    check(what, glob_dir(lit + "*"), cwd)   # the literal part before the variable
                for e in _EMBED.findall(c):
                    check(what, glob_dir(e), cwd)           # `open('/F/$s.txt')`
                continue
            if "SUBST" in c and c != "SUBST" and cmd in READERS and "/" in c:
                refuse(what, word, word + " [path computed by a command substitution]")
            if writing and (pathlike(c) or os.path.lexists(os.path.join(cwd, c))):
                wr = resolve(glob_dir(c), cwd)
                if write_protected(wr):
                    deny("write-to-fence-file", what, word, wr,
                         "%s: '%s' (resolves to '%s') is one of the fence's own files (allow-list, its record/log, hook, settings); a fenced window may not write them." % (what, word, wr))
            if pathlike(c):
                check(what, glob_dir(c), cwd)
            elif os.path.lexists(os.path.join(cwd, glob_dir(c))):
                check(what, glob_dir(c), cwd)    # a bare name that is a symlink in cwd
            for e in _EMBED.findall(c):                     # also when c itself starts with an allowed path
                check(what, glob_dir(e), cwd)               # (`-c"open('/A/x'); open('/F/y')"`)
            for m2 in _FILEURL.finditer(c):
                check(what, glob_dir(m2.group(1)), cwd)     # file:///path
            if ":" in c or "," in c:
                for seg in re.split(r"[:,]", c):            # PATH-style and comma lists: /A:/F, /A,/F
                    if seg.startswith("/") and not seg.startswith("//"):
                        check(what, glob_dir(seg), cwd)


def analyse(cmdtext, cwd, variables, what, depth=0):
    if depth > 5:
        refuse(what, cmdtext[:80], "nesting too deep to examine")
    if "NEXUS_READ_ALLOW" in cmdtext:
        deny("fence-env-named", what, cmdtext[:120], "", "%s: the command names the fence's own environment (NEXUS_READ_ALLOWLIST*); a fenced window may not unset, override or inspect it." % what)
    outer, inners = split_subst(cmdtext)
    for inner in inners:
        analyse(inner, cwd, variables, what, depth + 1)
    tokens = tokenize(newlines_to_semicolons(outer))
    check("cwd of " + what, cwd, cwd)
    variables.setdefault("PWD", cwd)
    for seg in segments(tokens):
        # leading VAR=value words
        i = 0
        while i < len(seg) and _ASSIGN.match(seg[i]) and not seg[i].startswith("-"):
            name, val = _ASSIGN.match(seg[i]).groups()
            ev, unres = expand(val, variables)
            if not unres:
                variables[name] = ev
            check_word(seg[i], cwd, variables, "", what)
            i += 1
        words = seg[i:]
        while words and words[0] in ("do", "then", "else", "elif", "if", "while", "until", "{", "}", "!", "time"):
            words = words[1:]
        # unwrap env/timeout/... to find the effective command
        k = 0
        seg_cwd = cwd                  # env -C / sudo -D change the cwd of the wrapped command only
        while k < len(words) and os.path.basename(words[k]) in WRAPPERS:
            wname = os.path.basename(words[k])
            k += 1
            while k < len(words) and (words[k].startswith("-") or re.match(r"^[0-9.]+[smhd]?$", words[k])
                                      or _ASSIGN.match(words[k])):
                opt = words[k]
                k += 1
                if opt == "--":
                    break
                val, took = _wrapper_chdir(wname, opt, words[k] if k < len(words) else None)
                if val is not None:
                    k += 1 if took else 0
                    tgt, unres = expand(val, variables)
                    if unres or "SUBST" in tgt:
                        refuse(what, "%s %s" % (wname, opt), "the wrapped command's cwd is computed; cannot follow it")
                    seg_cwd = resolve(tgt, seg_cwd)
                    check(what, seg_cwd, seg_cwd)
                elif opt in _WRAP_VALUED.get(wname, ()) and k < len(words):
                    k += 1                 # the option's value, not the wrapped command
        eff = words[k:]
        cmd = os.path.basename(eff[0]) if eff else ""
        _sed_i = cmd == "sed" and any(x.startswith("-i") or x == "--in-place" for x in words)
        for idx, w in enumerate(words):
            check_word(w, cwd if idx < k else seg_cwd, variables, cmd, what,
                       writing=isinstance(w, R) or cmd in WRITERS or _sed_i)
        if cmd in ("cd", "pushd") and len(eff) >= 1:
            args = [a for a in eff[1:] if not a.startswith("-")]
            tgt, unres = expand(args[0], variables) if args else (HOME, False)
            if unres or "SUBST" in tgt or tgt == "-":
                refuse(what, "cd " + (args[0] if args else ""), "cd target is computed; cannot follow it")
            cwd = resolve(tgt, cwd)
            variables["PWD"] = cwd
            check(what, cwd, cwd)
        elif cmd in SHELLS:
            for j, a in enumerate(eff[1:], 1):
                if a.startswith("-") and "c" in a[1:] and j + 1 < len(eff):
                    analyse(eff[j + 1], cwd, dict(variables), what, depth + 1)
                    break
        elif cmd == "eval":
            analyse(" ".join(eff[1:]), cwd, dict(variables), what, depth + 1)
    return cwd


def main():
    try:
        payload = json.loads(sys.stdin.read())
        assert isinstance(payload, dict) and payload.get("tool_name")
    except Exception:
        deny("unparseable-payload", "ALL", "", "", "ALL calls (fail-closed): the hook payload could not be parsed, so the call cannot be examined.")
    global _SID, _TOOL_RESULTS
    _SID = re.sub(r"[^A-Za-z0-9_-]", "", str(payload.get("session_id") or ""))
    _TOOL_RESULTS = _tool_results_re()
    tool = payload.get("tool_name", "")
    ti = payload.get("tool_input") or {}
    cwd = payload.get("cwd") or os.getcwd()
    if tool == "Read":
        if ti.get("file_path"):
            check("Read", ti["file_path"], cwd)
    elif tool == "Grep":
        check("Grep", ti.get("path") or cwd, cwd)
    elif tool == "Glob":
        base = ti.get("path") or cwd
        check("Glob", base, cwd)
        pat = ti.get("pattern") or ""
        for p in brace_expand(pat):
            if p.startswith("~"):
                p = os.path.expanduser(p)
            check("Glob pattern", glob_dir(p), resolve(base, cwd))
    elif tool in ("Edit", "Write", "NotebookEdit"):
        # NOT a read fence: only the fence's own files are protected from writes.
        tgt = ti.get("file_path") or ti.get("notebook_path")
        if tgt:
            wr = resolve(tgt, cwd)
            if write_protected(wr):
                deny("write-to-fence-file", tool, tgt, wr,
                     "%s of '%s' (resolves to '%s'): one of the fence's own files (allow-list, its record/log, hook, settings); a fenced window may not write them." % (tool, tgt, wr))
    elif tool in ("Bash", "Monitor"):
        analyse(ti.get("command") or "", cwd, {}, tool)
    sys.exit(0)


if __name__ == "__main__":   # the wrapper runs this file as a script; the suite imports it for the tokenizer golden
    main()
