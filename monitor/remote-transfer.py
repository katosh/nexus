#!/usr/bin/env python3
"""remote-transfer.py: the confined store behind the remote channel's
`file …`, `repo …` and git-over-ssh verbs (your-org/nexus-code#1963).

THIS IS NOT A CLIENT-FACING ENTRY POINT. It is exec'd ONLY by
remote-forced-command.sh, which has already tokenized the client's command
without a shell and refused anything outside the allowlist. Every argument
that names a place on disk (--store, --grants, --log) is SERVER-derived; the
client contributes only a slug or repo name, re-validated here.

── What it confines, and how ─────────────────────────────────────────────
  * GRANT. Transfer is OFF unless the key that authenticated THIS session
    is listed, by fingerprint, for THIS principal in the operator's grants
    file. The key comes from sshd's ExposeAuthInfo record ($SSH_USER_AUTH),
    never from the client. No record, no grants file, a grants file that is
    a symlink, foreign-owned or group/other-writable: refused (exit 15).
  * NAMESPACE. A client addresses only <store>/<principal>/{files,repos}.
    Names are strict slugs (no '/', no leading '.', no '..'), so there is
    no path to traverse. Below the store root every directory is opened
    with openat(O_NOFOLLOW|O_DIRECTORY) from its parent's fd and checked by
    fstat (a directory, owned by us, not group/other-writable). A symlink
    or a special file anywhere on that chain is refused, and so is one that
    appears while a transfer is running: the directory's identity is
    re-checked by fd before the upload is linked into place.
  * FILES are created O_CREAT|O_EXCL|O_NOFOLLOW under a temporary name,
    fchmod'ed 0600 (no executable bit survives), size-bounded while
    streaming, then hard-linked to the final name (link(2) never replaces
    an existing entry, so an existing name, symlink or FIFO is a refusal,
    never an open). Nothing is ever executed or acted on.
  * REPOS are bare, created by `repo init` only, and recorded in a
    server-written registry with their (st_dev, st_ino). git-upload-pack
    and git-receive-pack run only on a registered repo whose identity,
    config and layout still verify: no hooks/ entry, no alternates, no
    symlink or special file anywhere inside, config keys on an allowlist.
    git runs with cwd = the VERIFIED directory fd (fchdir), path ".", a
    scrubbed environment (no GIT_*, no global or system config), and
    `-c core.hooksPath=/dev/null` (a path that can never contain a hook),
    receive.fsckObjects, and receive.maxInputSize bounded by the quota.
  * QUOTA. One byte budget per client covers files and repos together.

Exit codes (the forced command passes them through):
   0  ok (git ops: git's own status)
  15  transfer not granted for this key (the per-key toggle is off)
  16  refused: confinement (bad name, symlink, special file, unknown repo,
      layout or config that does not verify, directory swapped mid-transfer)
  17  refused: size or quota limit
  18  internal error: failed closed (lock timeout, git missing, timeout)

`file put <slug> --sha256 <hex>` makes the helper verify the client's digest
before the upload is linked into place, so a dropped connection (which reads
as a clean EOF) cannot leave a truncated file behind.

Python 3.6 compatible on purpose: it is the system python3 on the
reference host, and sshd runs the forced command with the daemon's PATH.
Run as `python3 -I -S` (no user site, no PYTHON* env, no site imports).
"""

import errno
import fcntl
import hashlib
import base64
import os
import re
import resource
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time

EXIT_NOT_GRANTED = 15
EXIT_REFUSED = 16
EXIT_QUOTA = 17
EXIT_INTERNAL = 18

# File slugs may carry an extension; repo names may not carry dots at all
# (".git" is the one suffix, added server-side).
SLUG_RE = re.compile(r'\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z')
REPO_RE = re.compile(r'\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')
PRINCIPAL_RE = re.compile(r'\A[A-Za-z0-9_-]+\Z')
SHA256_RE = re.compile(r'\A[0-9a-f]{64}\Z')
FP_RE = re.compile(r'\ASHA256:[A-Za-z0-9+/]{43}\Z')

DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC

# Config keys `repo init` writes, plus what `git init --bare` writes on the
# git versions we run. Anything else in a repo's config is refused: the
# repo config is server-written, so an unknown key means something other
# than this helper touched it.
ALLOWED_REPO_KEYS = frozenset([
    'core.repositoryformatversion', 'core.filemode', 'core.bare',
    'core.hookspath', 'core.logallrefupdates', 'core.ignorecase',
    'core.precomposeunicode',
    'extensions.objectformat', 'extensions.refstorage',
    'receive.fsckobjects', 'transfer.fsckobjects', 'fetch.fsckobjects',
    'receive.autogc', 'receive.advertisepushoptions', 'gc.auto',
    'nexus.remoteprincipal', 'nexus.remoterepo',
])

# Entries that must never exist in a channel repo. hooks/ is refused even
# though core.hooksPath already points away from it: the operator asked for
# "no hooks/ content", and refusing is louder than ignoring.
FORBIDDEN_REPO_ENTRIES = ('hooks', 'commondir', 'gitdir', 'worktrees')
FORBIDDEN_OBJECT_INFO = ('alternates', 'http-alternates')

# Per-client entry ceiling for the usage walk: bounds the walk's own cost,
# and is the post-hoc bound on ref-file inflation (a push's ref commands
# are not counted by receive.maxInputSize).
MAX_WALK_ENTRIES = 200000
# Ref commands one push may carry. Counted in the pkt-line relay BEFORE git
# sees the flush, so an over-cap push is killed before any ref is written.
MAX_REF_UPDATES = 1000
# Shallow lines a push may carry before its commands. git sends one per
# shallow boundary of the client; receive-pack keeps each in memory, so the
# relay bounds them too (skeptic E1).
MAX_SHALLOW_LINES = 1000
CONTROL_BYTES = re.compile('[\x00-\x1f\x7f]')


class Refusal(Exception):
    def __init__(self, code, msg):
        Exception.__init__(self, msg)
        self.code = code
        self.msg = msg


def refuse(code, msg):
    raise Refusal(code, msg)


# ── audit log ─────────────────────────────────────────────────────────────
class Audit(object):
    """Appends to the forced-command audit log, in its line format. Names,
    sizes and digests only; content is never logged."""

    def __init__(self, path, principal):
        self.path = path
        self.principal = principal

    def __call__(self, msg):
        if not self.path:
            return
        # No control byte reaches the log, whatever a value carried.
        msg = CONTROL_BYTES.sub('?', msg)[:4096]
        line = '%s principal=%s transfer %s\n' % (
            time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
            self.principal or '?', msg)
        try:
            fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT |
                         os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        except OSError:
            return
        try:
            os.write(fd, line.encode('utf-8', 'replace'))
        finally:
            os.close(fd)


# ── the per-key grant ─────────────────────────────────────────────────────
def key_fingerprint(blob_b64):
    try:
        blob = base64.b64decode(blob_b64.encode('ascii'), validate=True)
    except Exception:
        return None
    if not blob:
        return None
    digest = base64.b64encode(hashlib.sha256(blob).digest()).decode('ascii')
    return 'SHA256:' + digest.rstrip('=')


def session_key_fingerprint():
    """Fingerprint of the key that authenticated this session, from sshd's
    ExposeAuthInfo record. Fails closed on anything unexpected."""
    path = os.environ.get('SSH_USER_AUTH', '')
    if not path:
        refuse(EXIT_NOT_GRANTED,
               'the authenticating key is unknown (no SSH_USER_AUTH: the sshd '
               'must run with ExposeAuthInfo=yes); transfer stays off')
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    except OSError as e:
        refuse(EXIT_NOT_GRANTED, 'cannot read the sshd auth record: %s' % e.strerror)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
            refuse(EXIT_NOT_GRANTED, 'sshd auth record is not a regular file we own')
        data = os.read(fd, 65536).decode('ascii', 'replace')
    finally:
        os.close(fd)
    keys = []
    for line in data.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0] == 'publickey':
            keys.append(parts[2])
    if len(keys) != 1:
        refuse(EXIT_NOT_GRANTED,
               'sshd auth record names %d public keys (need exactly 1)' % len(keys))
    fp = key_fingerprint(keys[0])
    if not fp:
        refuse(EXIT_NOT_GRANTED, 'sshd auth record carries an undecodable key')
    return fp


def read_grants(path):
    """{(principal, fingerprint)} from the operator's grants file."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return set()
        refuse(EXIT_NOT_GRANTED, 'grants file unreadable or a symlink: %s' % e.strerror)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            refuse(EXIT_NOT_GRANTED, 'grants file is not a regular file')
        if st.st_uid != os.geteuid() or st.st_mode & 0o022:
            refuse(EXIT_NOT_GRANTED, 'grants file is foreign-owned or group/other-writable')
        chunks = []
        while True:
            b = os.read(fd, 65536)
            if not b:
                break
            chunks.append(b)
            if sum(len(c) for c in chunks) > 1 << 20:
                refuse(EXIT_NOT_GRANTED, 'grants file is implausibly large')
    finally:
        os.close(fd)
    grants = set()
    for line in b''.join(chunks).decode('utf-8', 'replace').splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        parts = line.split()
        if len(parts) >= 2 and PRINCIPAL_RE.match(parts[0]) and FP_RE.match(parts[1]):
            grants.add((parts[0], parts[1]))
    return grants


def require_grant(principal, grants_path):
    fp = session_key_fingerprint()
    if (principal, fp) not in read_grants(grants_path):
        refuse(EXIT_NOT_GRANTED,
               'file/repo transfer is not enabled for this key (%s). The sandbox '
               'operator enables it per key: ng remote transfer grant --principal %s'
               % (fp, principal))
    return fp


# ── fd-confined directory primitives ──────────────────────────────────────
def check_dir_fd(fd, what):
    st = os.fstat(fd)
    if not stat.S_ISDIR(st.st_mode):
        refuse(EXIT_REFUSED, '%s is not a directory' % what)
    if st.st_uid != os.geteuid():
        refuse(EXIT_REFUSED, '%s is not owned by the nexus user' % what)
    if st.st_mode & 0o022:
        refuse(EXIT_REFUSED, '%s is group/other-writable' % what)
    return st


def open_dir_at(parent_fd, name, what, create=False):
    if '/' in name or name in ('', '.', '..'):
        refuse(EXIT_REFUSED, 'illegal path component for %s' % what)
    if create:
        try:
            os.mkdir(name, 0o700, dir_fd=parent_fd)
        except OSError as e:
            if e.errno != errno.EEXIST:
                refuse(EXIT_INTERNAL, 'cannot create %s: %s' % (what, e.strerror))
    try:
        fd = os.open(name, DIR_FLAGS, dir_fd=parent_fd)
    except OSError as e:
        if e.errno == errno.ENOENT:
            refuse(EXIT_REFUSED, '%s does not exist' % what)
        # ELOOP: a symlink. ENOTDIR: a file, FIFO, socket or device. O_DIRECTORY
        # makes the kernel refuse a FIFO before open() could block on it.
        refuse(EXIT_REFUSED, '%s is a symlink or not a directory (%s)' % (what, e.strerror))
    try:
        check_dir_fd(fd, what)
    except Refusal:
        os.close(fd)
        raise
    return fd


def same_entry(parent_fd, name, fd):
    """Does `name` in parent_fd still resolve, without following symlinks,
    to the directory we hold open as fd?"""
    try:
        a = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except OSError:
        return False
    b = os.fstat(fd)
    return stat.S_ISDIR(a.st_mode) and (a.st_dev, a.st_ino) == (b.st_dev, b.st_ino)


def lstat_at(dir_fd, name):
    try:
        return os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
    except OSError as e:
        if e.errno == errno.ENOENT:
            return None
        raise


def charge(st, alloc):
    """Bytes an entry costs. alloc: what the disk actually holds (blocks),
    never less than the size, so many tiny files (one push can create
    thousands of ref files) cost what they occupy, not their few bytes."""
    if not alloc:
        return st.st_size
    return max(st.st_size, getattr(st, 'st_blocks', 0) * 512)


def walk_usage(dir_fd, budget, strict=False, where='.', alloc=False):
    """(bytes, entries, anomalies) under dir_fd, never following a symlink
    and never opening anything but directories. `budget` is a one-element
    list holding the remaining entry allowance. strict: refuse on the first
    symlink or special file instead of counting it. alloc: charge allocated
    blocks, directories included (see charge())."""
    total = 0
    entries = 0
    anomalies = []
    for name in os.listdir(dir_fd):
        budget[0] -= 1
        if budget[0] < 0:
            refuse(EXIT_QUOTA, 'entry ceiling (%d) exceeded under this client' % MAX_WALK_ENTRIES)
        entries += 1
        st = lstat_at(dir_fd, name)
        if st is None:
            continue
        path = '%s/%s' % (where, name)
        if stat.S_ISDIR(st.st_mode):
            sub = os.open(name, DIR_FLAGS, dir_fd=dir_fd)
            try:
                b, n, a = walk_usage(sub, budget, strict, path, alloc)
            finally:
                os.close(sub)
            total += b + (charge(st, alloc) if alloc else 0)
            entries += n
            anomalies.extend(a)
        elif stat.S_ISREG(st.st_mode):
            total += charge(st, alloc)
        else:
            if strict:
                refuse(EXIT_REFUSED, 'symlink or special file inside the repo: %s' % path)
            anomalies.append(path)
    return total, entries, anomalies


# ── the per-client store ──────────────────────────────────────────────────
class Store(object):
    def __init__(self, root, principal, limits, audit):
        self.principal = principal
        self.limits = limits
        self.audit = audit
        if not os.path.isabs(root):
            refuse(EXIT_INTERNAL, 'store root is not absolute (server misconfiguration)')
        try:
            os.makedirs(root, 0o700, exist_ok=True)
        except OSError as e:
            refuse(EXIT_INTERNAL, 'cannot create the store root: %s' % e.strerror)
        try:
            self.root_fd = os.open(root, DIR_FLAGS)
        except OSError as e:
            refuse(EXIT_INTERNAL, 'store root is a symlink or not a directory: %s' % e.strerror)
        check_dir_fd(self.root_fd, 'the store root')
        self.client_fd = open_dir_at(self.root_fd, principal, 'the client directory', create=True)
        self.files_fd = open_dir_at(self.client_fd, 'files', 'files/', create=True)
        self.repos_fd = open_dir_at(self.client_fd, 'repos', 'repos/', create=True)
        self.meta_fd = open_dir_at(self.client_fd, '.meta', '.meta/', create=True)
        self.lock_fd = None

    # One lock per client serializes everything that changes usage.
    def lock(self, exclusive=True, wait=60):
        try:
            fd = os.open('lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC,
                         0o600, dir_fd=self.meta_fd)
        except OSError as e:
            refuse(EXIT_REFUSED, 'client lock is not a regular file: %s' % e.strerror)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            refuse(EXIT_REFUSED, 'client lock is not a regular file')
        op = (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB
        deadline = time.time() + wait
        while True:
            try:
                fcntl.flock(fd, op)
                break
            except (IOError, OSError) as e:
                if e.errno not in (errno.EAGAIN, errno.EACCES) or time.time() > deadline:
                    os.close(fd)
                    refuse(EXIT_INTERNAL, 'client store is busy (lock not acquired in %ds)' % wait)
                time.sleep(0.2)
        self.lock_fd = fd

    def verify_chain(self):
        """Re-check, by fd, that nothing on the client chain was swapped."""
        if not (same_entry(self.root_fd, self.principal, self.client_fd)
                and same_entry(self.client_fd, 'files', self.files_fd)
                and same_entry(self.client_fd, 'repos', self.repos_fd)):
            refuse(EXIT_REFUSED, 'a store directory changed during the transfer '
                                 '(symlink swap?); nothing was stored')

    def usage(self):
        budget = [MAX_WALK_ENTRIES]
        b1, _, a1 = walk_usage(self.files_fd, budget, where='files')
        # Repos are charged by allocation: git's own files are many and small.
        # Uploads keep exact sizes (one file each, capped by max_files).
        b2, _, a2 = walk_usage(self.repos_fd, budget, where='repos', alloc=True)
        return b1 + b2, a1 + a2

    def remaining(self):
        used, _ = self.usage()
        return self.limits['quota_bytes'] - used, used

    # ── ledger + registry (server-written TSVs under .meta/) ──
    def _append_meta(self, name, row):
        fd = os.open(name, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW |
                     os.O_CLOEXEC, 0o600, dir_fd=self.meta_fd)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                refuse(EXIT_REFUSED, '.meta/%s is not a regular file' % name)
            os.write(fd, ('\t'.join(row) + '\n').encode('utf-8'))
        finally:
            os.close(fd)

    def _read_meta(self, name):
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK,
                         dir_fd=self.meta_fd)
        except OSError as e:
            if e.errno == errno.ENOENT:
                return []
            refuse(EXIT_REFUSED, '.meta/%s is a symlink or unreadable' % name)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                refuse(EXIT_REFUSED, '.meta/%s is not a regular file' % name)
            with os.fdopen(os.dup(fd), 'r', encoding='utf-8', errors='replace') as fh:
                return [l.rstrip('\n').split('\t') for l in fh if l.strip()]
        finally:
            os.close(fd)

    def registry(self):
        reg = {}
        for row in self._read_meta('repos.tsv'):
            if len(row) >= 4 and REPO_RE.match(row[0]):
                if row[1] == 'removed':
                    reg.pop(row[0], None)
                else:
                    try:
                        reg[row[0]] = (int(row[1]), int(row[2]), row[3])
                    except ValueError:
                        continue
        return reg


# ── name validation ───────────────────────────────────────────────────────
def valid_slug(s):
    if not SLUG_RE.match(s) or '..' in s or s.endswith('.'):
        refuse(EXIT_REFUSED, 'illegal file slug (want [A-Za-z0-9][A-Za-z0-9._-]{0,127}, '
                             'no "..", no trailing "."): %r' % s[:80])
    return s


def valid_repo(s):
    if s.endswith('.git'):
        s = s[:-4]
    if not REPO_RE.match(s):
        refuse(EXIT_REFUSED, 'illegal repo name (want [A-Za-z0-9][A-Za-z0-9_-]{0,63}, '
                             'optional .git): %r' % s[:80])
    return s


def repo_from_git_arg(tok):
    """The single path argument git sends: 'name.git', '/name.git' (ssh://
    URL form), with or without git's single quotes. It names a repo in this
    client's namespace, never a filesystem path."""
    if len(tok) >= 2 and tok[0] == "'" and tok[-1] == "'":
        tok = tok[1:-1]
    if tok.startswith('-'):
        refuse(EXIT_REFUSED, 'option-shaped git argument refused: %r' % tok[:80])
    if "'" in tok or '\\' in tok:
        refuse(EXIT_REFUSED, 'quoted or escaped git path refused')
    if tok.startswith('/'):
        tok = tok[1:]
    if '/' in tok or tok.startswith('~'):
        refuse(EXIT_REFUSED, 'git path must name a repo in your namespace, not a path: %r'
               % tok[:80])
    return valid_repo(tok)


# ── file verbs ────────────────────────────────────────────────────────────
def file_put(store, slug, peer, want_sha=None):
    slug = valid_slug(slug)
    lim = store.limits
    store.lock()
    if lstat_at(store.files_fd, slug) is not None:
        refuse(EXIT_REFUSED, 'files/%s already exists (uploads never replace; '
                             '`file rm %s` first)' % (slug, slug))
    n_files = sum(1 for n in os.listdir(store.files_fd) if not n.startswith('.'))
    if n_files >= lim['max_files']:
        refuse(EXIT_QUOTA, 'file count limit reached (%d)' % lim['max_files'])
    remaining, used = store.remaining()
    if remaining <= 0:
        refuse(EXIT_QUOTA, 'client quota exhausted (%d of %d bytes used)' % (used, lim['quota_bytes']))
    cap = min(lim['max_file_bytes'], remaining)
    capname = 'per-file limit' if cap == lim['max_file_bytes'] else 'remaining client quota'

    tmp = '.part-%s' % base64.b32encode(os.urandom(10)).decode('ascii').lower()
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                 0o600, dir_fd=store.files_fd)
    linked = False
    soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
    try:
        # Belt: the kernel refuses writes past the cap even if the count below
        # were wrong. SIGXFSZ ignored so the overrun is an EFBIG, not a kill.
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        if hard == resource.RLIM_INFINITY or hard > cap + 1:
            resource.setrlimit(resource.RLIMIT_FSIZE, (cap + 1, hard))
        h = hashlib.sha256()
        n = 0
        src = sys.stdin.buffer
        while True:
            chunk = src.read(65536)
            if not chunk:
                break
            n += len(chunk)
            if n > cap:
                refuse(EXIT_QUOTA, 'upload exceeds the %s (%d bytes); nothing was stored'
                       % (capname, cap))
            os.write(fd, chunk)
            h.update(chunk)
        resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))
        os.fsync(fd)
        os.fchmod(fd, 0o600)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or st.st_size != n:
            refuse(EXIT_REFUSED, 'staged upload changed under us; nothing was stored')
        # A dropped connection reads as a clean EOF; only the client's own
        # digest can tell a truncated upload from a complete one.
        if want_sha is not None and h.hexdigest() != want_sha:
            refuse(EXIT_REFUSED, 'content digest mismatch (received %d bytes, sha256=%s; a '
                                 'truncated transfer?); nothing was stored' % (n, h.hexdigest()))
        store.verify_chain()
        try:
            os.link(tmp, slug, src_dir_fd=store.files_fd, dst_dir_fd=store.files_fd,
                    follow_symlinks=False)
        except OSError as e:
            if e.errno == errno.EEXIST:
                refuse(EXIT_REFUSED, 'files/%s appeared during the upload; nothing was stored' % slug)
            raise
        linked = True
    finally:
        os.close(fd)
        resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))
        try:
            os.unlink(tmp, dir_fd=store.files_fd)
        except OSError:
            pass
    digest = h.hexdigest()
    store._append_meta('uploads.tsv', [
        time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'put', slug, str(n), digest, peer])
    store.audit('file put slug=%s bytes=%d sha256=%s stored' % (slug, n, digest))
    sys.stdout.write('sha256=%s bytes=%d slug=%s\n' % (digest, n, slug))
    return 0 if linked else EXIT_INTERNAL


def file_list(store):
    store.lock(exclusive=False)
    digests = {}
    for row in store._read_meta('uploads.tsv'):
        if len(row) >= 5 and row[1] == 'put':
            digests[row[2]] = row[4]
        elif len(row) >= 3 and row[1] == 'rm':
            digests.pop(row[2], None)
    for name in sorted(os.listdir(store.files_fd)):
        if name.startswith('.'):
            continue
        if not SLUG_RE.match(name) or '..' in name:
            # Not a name this helper creates; never echo it (it could carry
            # terminal escapes).
            sys.stdout.write('<unlisted: a name the channel did not create>\t-\t-\n')
            continue
        st = lstat_at(store.files_fd, name)
        if st is None:
            continue
        if stat.S_ISREG(st.st_mode):
            sys.stdout.write('%s\t%d\t%s\n' % (name, st.st_size, digests.get(name, '-')))
        else:
            sys.stdout.write('%s\t-\tNOT-A-REGULAR-FILE (ignored)\n' % name)
    remaining, used = store.remaining()
    sys.stdout.write('# used=%d quota=%d\n' % (used, store.limits['quota_bytes']))
    store.audit('file list')
    return 0


def file_rm(store, slug):
    slug = valid_slug(slug)
    store.lock()
    st = lstat_at(store.files_fd, slug)
    if st is None:
        refuse(EXIT_REFUSED, 'files/%s does not exist' % slug)
    if stat.S_ISDIR(st.st_mode):
        refuse(EXIT_REFUSED, 'files/%s is a directory; refused' % slug)
    os.unlink(slug, dir_fd=store.files_fd)   # unlinks a symlink itself, never its target
    store._append_meta('uploads.tsv', [
        time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'rm', slug, str(st.st_size), '-', '-'])
    store.audit('file rm slug=%s' % slug)
    sys.stdout.write('removed %s\n' % slug)
    return 0


# ── git plumbing ──────────────────────────────────────────────────────────
def git_bin():
    for d in os.environ.get('PATH', '/usr/bin:/bin').split(':'):
        if d and os.path.isabs(d):
            p = os.path.join(d, 'git')
            if os.path.isfile(p) and os.access(p, os.X_OK):
                return p
    refuse(EXIT_INTERNAL, 'git not found on the server PATH')


def git_env():
    """A scrubbed environment: no GIT_* from anywhere, no global or system
    config, no HOME config, no prompt."""
    env = {}
    for k in ('PATH', 'LANG', 'LC_ALL', 'TZ'):
        if k in os.environ:
            env[k] = os.environ[k]
    env.update({
        'HOME': '/nonexistent',
        'XDG_CONFIG_HOME': '/nonexistent',
        'GIT_CONFIG_NOSYSTEM': '1',
        'GIT_CONFIG_GLOBAL': '/dev/null',
        'GIT_CONFIG_SYSTEM': '/dev/null',
        'GIT_TERMINAL_PROMPT': '0',
        'GIT_NO_REPLACE_OBJECTS': '1',
    })
    return env


# Forced on every git invocation. Command-line -c outranks every config file.
GIT_PINNED = [
    '-c', 'core.hooksPath=/dev/null',
    '-c', 'core.fsmonitor=false',
    '-c', 'receive.fsckObjects=true',
    '-c', 'transfer.fsckObjects=true',
    '-c', 'receive.autogc=false',
    '-c', 'receive.advertisePushOptions=false',
    '-c', 'receive.denyCurrentBranch=refuse',
    '-c', 'receive.denyDeleteCurrent=refuse',
    '-c', 'gc.auto=0',
    # Keep every received pack as a pack. Below the unpack limit (default
    # 100 objects) receive-pack runs unpack-objects, which expands deltas
    # into full loose objects: a 4.2 MB pack stored as 100.7 MB, measured
    # against an 8 MiB quota (your-org/nexus-code#1963 skeptic B1). Kept as
    # a pack, what is stored is what receive.maxInputSize bounded.
    '-c', 'receive.unpackLimit=1',
    '-c', 'transfer.unpackLimit=1',
]


def spawn_git(args, fsize=None, **kw):
    """git in its OWN session, so a timeout can kill the whole tree.
    receive-pack hands the stream to index-pack; killing receive-pack alone
    left index-pack reading the client for 102 s after a 4 s timeout, with
    the client lock already released (your-org/nexus-code#1963 skeptic B2)."""
    cmd = [git_bin()] + GIT_PINNED + args

    def child_limits():
        # In the child only: a write past the push budget fails the push
        # instead of filling the disk.
        if fsize is not None:
            _, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
            if hard == resource.RLIM_INFINITY or hard > fsize:
                resource.setrlimit(resource.RLIMIT_FSIZE, (fsize, hard))
    return subprocess.Popen(cmd, env=git_env(), preexec_fn=child_limits,
                            start_new_session=True, **kw)


def kill_group(p):
    """SIGKILL p's whole process group. Called only while p is unreaped, so
    its pid (the group id) cannot have been recycled."""
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    try:
        p.wait(timeout=30)
    except subprocess.TimeoutExpired:
        pass


def run_git(args, capture=False, timeout=120, fsize=None):
    p = spawn_git(args, fsize, stdin=subprocess.DEVNULL,
                  stdout=subprocess.PIPE if capture else None,
                  stderr=subprocess.PIPE if capture else None)
    try:
        out, err = p.communicate(timeout=timeout)
    except BaseException:
        kill_group(p)
        raise
    if not capture:
        return p.returncode, '', ''
    return p.returncode, out.decode('utf-8', 'replace'), err.decode('utf-8', 'replace')


PKT_LEN = re.compile(b'^[0-9a-fA-F]{4}$')
# What a v0 push may send before the flush, and nothing else: optional
# `shallow <oid>` lines, then `<old> <new> <ref>` commands (the first one
# carries capabilities after a NUL). receive-pack also parses blocks it never
# advertised, `push-cert` among them, whose body lines become ref commands
# the relay would not count (skeptic D1); an allowlist refuses those and any
# later block of the same kind by construction.
_OID = b'(?:[0-9a-f]{40}|[0-9a-f]{64})'
PUSH_SHALLOW = re.compile(b'^shallow ' + _OID + b'\n?$')
PUSH_COMMAND = re.compile(b'^' + _OID + b' ' + _OID + b' refs/[^\x00-\x20\x7f]+(?:\x00[^\n]*)?\n?$')


def relay_push(child, state):
    """Copy the client's push stream (fd 0) to receive-pack, counting the
    ref-update commands on the way. A v0 push sends its commands as
    pkt-lines ending in a flush-pkt, then the pack. receive-pack writes no
    ref before it has read the flush and the whole pack, so cutting the
    stream before the flush lands nothing. Over MAX_REF_UPDATES commands,
    on anything that is not a pkt-line, or on a pre-flush pkt-line that is
    neither a shallow line nor a ref command (PUSH_COMMAND), the child's
    stdin is closed there and git aborts the push. No server-side hook is involved."""
    dst = child.stdin.fileno()
    buf = b''

    def fill(n):
        nonlocal buf
        while len(buf) < n:
            chunk = os.read(0, 65536)
            if not chunk:
                return False
            buf += chunk
        return True
    try:
        while True:
            if not fill(4):
                return
            hdr = buf[:4]
            if not PKT_LEN.match(hdr):
                state['error'] = 'not a pkt-line'
                return
            n = int(hdr, 16)
            if n == 0:                      # flush: the command list is over
                break
            if n < 4:
                state['error'] = 'unexpected special pkt-line'
                return
            if not fill(n):
                return
            line = buf[4:n]
            if PUSH_SHALLOW.match(line):
                state['shallow'] += 1
                if state['shallow'] > MAX_SHALLOW_LINES:
                    state['error'] = 'more than %d shallow lines' % MAX_SHALLOW_LINES
                    return
                _write_all(dst, buf[:n])
                buf = buf[n:]
                continue
            if not PUSH_COMMAND.match(line):
                state['error'] = ('a pkt-line before the flush is not a ref command '
                                  '(push certificates and other blocks are not accepted)')
                return
            state['commands'] += 1
            if state['commands'] > MAX_REF_UPDATES:
                state['over'] = True
                return
            _write_all(dst, buf[:n])
            buf = buf[n:]
        _write_all(dst, buf)
        buf = b''
        while True:
            chunk = os.read(0, 65536)
            if not chunk:
                return
            _write_all(dst, chunk)
    except OSError:
        return                              # git went away (EPIPE) or fd 0 closed
    finally:
        try:
            child.stdin.close()
        except OSError:
            pass


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        n = os.write(fd, view)
        view = view[n:]


def serve_git(args, timeout, fsize, relay):
    """Run upload-pack or receive-pack on the client's stream. Returns
    (rc, relay state). TimeoutExpired propagates after the group is killed."""
    child = spawn_git(args, fsize, stdin=subprocess.PIPE if relay else None)
    state = {'commands': 0, 'shallow': 0, 'over': False, 'error': None}

    def on_signal(signum, _frame):
        kill_group(child)
        raise Refusal(EXIT_INTERNAL, 'git service interrupted by signal %d' % signum)
    old = {sig: signal.signal(sig, on_signal) for sig in (signal.SIGTERM, signal.SIGHUP)}
    t = None
    try:
        if relay:
            t = threading.Thread(target=relay_push, args=(child, state))
            t.daemon = True                 # may sit in read(0) after git is gone
            t.start()
        try:
            rc = child.wait(timeout=timeout)
        except BaseException:
            kill_group(child)
            raise
        if t is not None:
            t.join(5)
        return rc, state
    finally:
        for sig, h in old.items():
            signal.signal(sig, h)


def sweep_quarantine(rfd):
    """Remove leftovers of a push that died: receive-pack's quarantine
    directories and index-pack temp files. Run under the client lock, which
    no live push can share (a push holds it exclusively, and with the
    process-group kill no git outlives its helper). Returns the count."""
    swept = 0
    ofd = open_dir_at(rfd, 'objects', 'objects/')
    try:
        os.fchdir(ofd)
        for e in os.listdir(ofd):
            st = lstat_at(ofd, e)
            if st is None:
                continue
            if (e.startswith('tmp_objdir-incoming-') or e.startswith('incoming-')) \
                    and stat.S_ISDIR(st.st_mode):
                shutil.rmtree(e, ignore_errors=True)   # fd-based, relative to objects/
                swept += 1
            elif e.startswith('tmp_obj_') and stat.S_ISREG(st.st_mode):
                os.unlink(e)
                swept += 1
        pst = lstat_at(ofd, 'pack')
        if pst is not None and stat.S_ISDIR(pst.st_mode):
            pfd = open_dir_at(ofd, 'pack', 'objects/pack/')
            try:
                for e in os.listdir(pfd):
                    if e.startswith(('tmp_pack_', 'tmp_idx_', 'tmp_rev_')):
                        st = lstat_at(pfd, e)
                        if st is not None and stat.S_ISREG(st.st_mode):
                            os.unlink(e, dir_fd=pfd)
                            swept += 1
            finally:
                os.close(pfd)
    finally:
        os.fchdir(rfd)
        os.close(ofd)
    return swept


def repo_config(principal, name):
    return [
        ('core.hooksPath', '/dev/null'),
        ('receive.fsckObjects', 'true'),
        ('transfer.fsckObjects', 'true'),
        ('fetch.fsckObjects', 'true'),
        ('receive.autogc', 'false'),
        ('receive.advertisePushOptions', 'false'),
        ('gc.auto', '0'),
        ('nexus.remotePrincipal', principal),
        ('nexus.remoteRepo', name),
    ]


def repo_init(store, name):
    name = valid_repo(name)
    lim = store.limits
    store.lock()
    reg = store.registry()
    if name in reg:
        refuse(EXIT_REFUSED, 'repo %s already exists' % name)
    if len(reg) >= lim['max_repos']:
        refuse(EXIT_QUOTA, 'repo count limit reached (%d)' % lim['max_repos'])
    remaining, used = store.remaining()
    if remaining <= 0:
        refuse(EXIT_QUOTA, 'client quota exhausted (%d of %d bytes used)' % (used, lim['quota_bytes']))
    dirname = name + '.git'
    try:
        os.mkdir(dirname, 0o700, dir_fd=store.repos_fd)   # atomic: EEXIST is a refusal
    except OSError as e:
        if e.errno == errno.EEXIST:
            refuse(EXIT_REFUSED, 'repos/%s already exists but is not channel-registered; refused'
                   % dirname)
        raise
    rfd = open_dir_at(store.repos_fd, dirname, 'the new repo')
    ok = False
    try:
        st = os.fstat(rfd)
        os.fchdir(rfd)
        rc, _, err = run_git(['init', '--bare', '--quiet', '--template=', '.'], capture=True)
        if rc != 0:
            refuse(EXIT_INTERNAL, 'git init failed: %s' % err.strip()[:200])
        for k, v in repo_config(store.principal, name):
            rc, _, err = run_git(['config', '--file', 'config', k, v], capture=True)
            if rc != 0:
                refuse(EXIT_INTERNAL, 'git config %s failed: %s' % (k, err.strip()[:200]))
        verify_repo_layout(rfd, store.principal, name)
        ok = True
    finally:
        os.close(rfd)
        if not ok:
            # Remove what we created, so a failed init never strands an
            # unregistered directory. rmtree is fd-based on Linux
            # (rmtree.avoids_symlink_attacks), relative to repos/.
            os.fchdir(store.repos_fd)
            shutil.rmtree(dirname, ignore_errors=True)
        os.chdir('/')
    store._append_meta('repos.tsv', [name, str(st.st_dev), str(st.st_ino),
                                     time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())])
    store.audit('repo init name=%s' % name)
    sys.stdout.write('created %s.git (bare). Remote URL path: %s.git\n' % (name, name))
    return 0


def repo_list(store):
    store.lock(exclusive=False)
    for name, (_, _, created) in sorted(store.registry().items()):
        sys.stdout.write('%s.git\t%s\n' % (name, created))
    store.audit('repo list')
    return 0


def verify_repo_layout(rfd, principal, name):
    """Refuse anything a channel repo must not contain. Caller's cwd is rfd."""
    for entry in FORBIDDEN_REPO_ENTRIES:
        if lstat_at(rfd, entry) is not None:
            refuse(EXIT_REFUSED, 'repo %s contains %s/ (no server-side hooks or links are '
                                 'allowed); refused' % (name, entry))
    cst = lstat_at(rfd, 'config')
    if cst is None or not stat.S_ISREG(cst.st_mode):
        refuse(EXIT_REFUSED, 'repo %s has no regular config file' % name)
    ofd = open_dir_at(rfd, 'objects', 'objects/')
    try:
        ist = lstat_at(ofd, 'info')
        if ist is not None:
            if not stat.S_ISDIR(ist.st_mode):
                refuse(EXIT_REFUSED, 'repo %s objects/info is not a directory' % name)
            ifd = open_dir_at(ofd, 'info', 'objects/info/')
            try:
                for entry in FORBIDDEN_OBJECT_INFO:
                    if lstat_at(ifd, entry) is not None:
                        refuse(EXIT_REFUSED, 'repo %s has objects/info/%s; refused' % (name, entry))
            finally:
                os.close(ifd)
    finally:
        os.close(ofd)
    # Strict walk: any symlink or special file anywhere in the repo refuses.
    walk_usage(rfd, [MAX_WALK_ENTRIES], strict=True, where=name + '.git')
    # Config: --file reads ONLY that file and does not follow include.*.
    rc, out, err = run_git(['config', '--file', 'config', '--list'], capture=True)
    if rc != 0:
        refuse(EXIT_REFUSED, 'repo %s config does not parse: %s' % (name, err.strip()[:200]))
    seen = {}
    for line in out.splitlines():
        key, _, val = line.partition('=')
        key = key.lower()
        if key not in ALLOWED_REPO_KEYS:
            refuse(EXIT_REFUSED, 'repo %s config carries a key outside the allowlist: %s'
                   % (name, key[:80]))
        seen[key] = val
    want = {'core.bare': 'true', 'core.hookspath': '/dev/null',
            'nexus.remoteprincipal': principal, 'nexus.remoterepo': name}
    for k, v in want.items():
        if seen.get(k) != v:
            refuse(EXIT_REFUSED, 'repo %s config: %s is %r, want %r' % (name, k, seen.get(k), v))


def open_registered_repo(store, name):
    reg = store.registry()
    if name not in reg:
        refuse(EXIT_REFUSED, 'repo %s was not created through the channel (`repo init %s` first)'
               % (name, name))
    dev, ino, _ = reg[name]
    rfd = open_dir_at(store.repos_fd, name + '.git', 'repo %s' % name)
    st = os.fstat(rfd)
    if (st.st_dev, st.st_ino) != (dev, ino):
        os.close(rfd)
        refuse(EXIT_REFUSED, 'repos/%s.git is not the directory the channel created '
                             '(replaced since init); refused' % name)
    return rfd


def refs_snapshot():
    rc, out, _ = run_git(['for-each-ref', '--format=%(objectname) %(refname)'], capture=True)
    snap = {}
    if rc == 0:
        for line in out.splitlines():
            sha, _, ref = line.partition(' ')
            snap[ref] = sha
    return snap


def git_serve(store, service, token):
    name = repo_from_git_arg(token)
    lim = store.limits
    pushing = service == 'receive-pack'
    store.lock(exclusive=pushing)
    rfd = open_registered_repo(store, name)
    try:
        os.fchdir(rfd)
        swept = sweep_quarantine(rfd)
        if swept:
            store.audit('git %s repo=%s swept %d leftover(s) of an aborted push' % (service, name, swept))
        verify_repo_layout(rfd, store.principal, name)
        store.verify_chain()
        args = []
        fsize = None
        if pushing:
            remaining, used = store.remaining()
            if remaining <= 0:
                refuse(EXIT_QUOTA, 'client quota exhausted (%d of %d bytes used); push refused'
                       % (used, lim['quota_bytes']))
            max_in = max(1, min(lim['max_push_bytes'], remaining))
            args = ['-c', 'receive.maxInputSize=%d' % max_in, 'receive-pack', '.']
            before = refs_snapshot()
            fsize = max_in + (64 << 20)
        else:
            args = ['upload-pack', '--strict', '--timeout=%d' % lim['git_idle_timeout'], '.']
        store.audit('git %s repo=%s start' % (service, name))
        try:
            rc, relay = serve_git(args, lim['timeout'], fsize, relay=pushing)
        except subprocess.TimeoutExpired:
            store.audit('git %s repo=%s TIMEOUT after %ds (process group killed)'
                        % (service, name, lim['timeout']))
            refuse(EXIT_INTERNAL, 'git %s exceeded %ds; aborted' % (service, lim['timeout']))
        if pushing:
            after = refs_snapshot()
            changes = []
            for ref in sorted(set(before) | set(after)):
                if before.get(ref) != after.get(ref):
                    changes.append('%s:%s..%s' % (ref, (before.get(ref) or '0')[:12],
                                                  (after.get(ref) or '0')[:12]))
            # The ref audit line is written FIRST: the accounting below can
            # itself refuse (entry ceiling), and a push that landed must
            # never go unlogged (skeptic B3).
            store.audit('git receive-pack repo=%s rc=%d refs=%d commands=%d %s'
                        % (name, rc, len(changes), relay['commands'], ' '.join(changes[:50])))
            if relay['over']:
                store.audit('git receive-pack repo=%s REFUSED: more than %d ref commands; '
                            'stream cut before the flush, no ref written' % (name, MAX_REF_UPDATES))
                refuse(EXIT_QUOTA, 'push carries more than %d ref updates; refused '
                                   '(nothing was written)' % MAX_REF_UPDATES)
            if relay['error']:
                store.audit('git receive-pack repo=%s REFUSED: %s' % (name, relay['error']))
                refuse(EXIT_REFUSED, 'push stream refused: %s' % relay['error'])
            try:
                remaining, used = store.remaining()
            except Refusal as r:
                store.audit('git receive-pack repo=%s accounting refused after the push: %s'
                            % (name, r.msg))
                return rc
            store.audit('git receive-pack repo=%s used=%d' % (name, used))
            if remaining < 0:
                store.audit('git receive-pack repo=%s OVER QUOTA by %d bytes; further pushes refused'
                            % (name, -remaining))
        else:
            store.audit('git upload-pack repo=%s rc=%d' % (name, rc))
        return rc
    finally:
        os.chdir('/')
        os.close(rfd)


# ── entry ────────────────────────────────────────────────────────────────
def parse_args(argv):
    opts = {}
    i = 0
    keys = ('--principal', '--store', '--grants', '--log', '--peer',
            '--max-file-bytes', '--quota-bytes', '--max-files', '--max-repos',
            '--max-push-bytes', '--timeout', '--git-idle-timeout')
    while i < len(argv) and argv[i].startswith('--') and argv[i] != '--':
        if argv[i] not in keys or i + 1 >= len(argv):
            refuse(EXIT_INTERNAL, 'bad server-side option %r' % argv[i][:40])
        opts[argv[i][2:].replace('-', '_')] = argv[i + 1]
        i += 2
    if argv[i:i + 1] == ['--']:
        i += 1
    return opts, argv[i:]


def int_opt(opts, key, default):
    v = opts.get(key, str(default))
    if not re.match(r'\A[0-9]{1,15}\Z', v) or int(v) <= 0:
        refuse(EXIT_INTERNAL, 'server limit %s is not a positive integer' % key)
    return int(v)


def main(argv):
    os.umask(0o077)
    opts, rest = parse_args(argv)
    principal = opts.get('principal', '')
    audit = Audit(opts.get('log', ''), principal)
    try:
        if not PRINCIPAL_RE.match(principal):
            refuse(EXIT_INTERNAL, 'invalid server-side principal')
        for k in ('store', 'grants'):
            if not os.path.isabs(opts.get(k, '')):
                refuse(EXIT_INTERNAL, '--%s must be an absolute server path' % k)
        limits = {
            'max_file_bytes': int_opt(opts, 'max_file_bytes', 64 << 20),
            'quota_bytes': int_opt(opts, 'quota_bytes', 512 << 20),
            'max_files': int_opt(opts, 'max_files', 1000),
            'max_repos': int_opt(opts, 'max_repos', 20),
            'max_push_bytes': int_opt(opts, 'max_push_bytes', 256 << 20),
            'timeout': int_opt(opts, 'timeout', 1800),
            'git_idle_timeout': int_opt(opts, 'git_idle_timeout', 300),
        }
        verb = rest[0] if rest else ''
        sub = rest[1] if len(rest) > 1 else ''
        args = rest[2:]
        if rest[:2] == ['file', 'put'] and len(rest) == 5 and rest[3] == '--sha256':
            if not SHA256_RE.match(rest[4]):
                refuse(EXIT_REFUSED, '--sha256 wants 64 lowercase hex digits')
            want_sha = rest[4]
            rest = rest[:3]
            args = rest[2:]
        else:
            want_sha = None
        shapes = {('file', 'put'): 1, ('file', 'list'): 0, ('file', 'rm'): 1,
                  ('repo', 'init'): 1, ('repo', 'list'): 0,
                  ('git', 'upload-pack'): 1, ('git', 'receive-pack'): 1}
        if (verb, sub) not in shapes or len(args) != shapes[(verb, sub)]:
            refuse(EXIT_REFUSED, 'unknown transfer operation')
        fp = require_grant(principal, opts['grants'])
        audit('%s %s key=%s' % (verb, sub, fp))
        store = Store(opts['store'], principal, limits, audit)
        if verb != 'git':
            # One wall-clock bound per operation: a client trickling an upload
            # cannot hold its store lock forever. git ops are bounded by the
            # subprocess timeout instead.
            def _expired(signum, frame):
                refuse(EXIT_INTERNAL, 'operation exceeded %ds; aborted, nothing was stored'
                       % limits['timeout'])
            signal.signal(signal.SIGALRM, _expired)
            signal.alarm(limits['timeout'])
        peer = opts.get('peer', '-') or '-'
        if verb == 'file':
            if sub == 'put':
                return file_put(store, args[0], peer, want_sha)
            if sub == 'list':
                return file_list(store)
            return file_rm(store, args[0])
        if verb == 'repo':
            if sub == 'init':
                return repo_init(store, args[0])
            return repo_list(store)
        return git_serve(store, sub, args[0])
    except Refusal as r:
        audit('REFUSED(%d): %s' % (r.code, r.msg))
        sys.stderr.write('remote-transfer: refused: %s\n' % r.msg)
        return r.code
    except Exception as e:   # fail closed, never a traceback to the client
        audit('ERROR(%d): %s: %s' % (EXIT_INTERNAL, type(e).__name__, str(e)[:200]))
        sys.stderr.write('remote-transfer: internal error (failed closed)\n')
        return EXIT_INTERNAL


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
