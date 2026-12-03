#!/usr/bin/env python3
"""Driver for test-job-precheck-scan.sh (#2075). SYNTHETIC fixtures only (#1762).

  job_precheck_scan_fixture.py unit   <job-precheck>
  job_precheck_scan_fixture.py gen    <out> <nfiles> <nrows> [--plants]
  job_precheck_scan_fixture.py run    <job-precheck> <reference|indexed> <out-file> <script> --config <conf>

unit: the index lookups (DenyIndex, NeedleIndex, MountTable.dev_of) against the pre-#2075
      loops kept verbatim as *_linear, on random and adversarial inputs. Prints one
      'UNIT <name> cases=N mismatches=M' line per lookup, then the first mismatches.
gen:  a lane repository with NFILES tracked files and a served map of NROWS rows, plus,
      with --plants, one planted hit of every kind the repository scan reports.
run:  job-precheck's main() in this process, with the reference (linear) lookups patched
      back in or not; its stdout (the verdict) goes to <out-file>, its rc is the exit code.
Deterministic: random.Random(2075) (chosen).
"""
import contextlib
import hashlib
import io
import os
import random
import subprocess
import sys
import types


def load(path):
    m = types.ModuleType('job_precheck_under_test')
    m.__file__ = path
    sys.modules[m.__name__] = m
    with open(path, encoding='utf-8') as f:
        exec(compile(f.read(), path, 'exec'), m.__dict__)
    return m


# ───────────────────────────── unit ─────────────────────────────

# the skeptic's list (#2075): prefixes of one another (a/ab/aa), case (A, Served), '..' and '.'
# segments (the scan is textual: callers normpath first, the lookups must agree on any text),
# a very long component, and a component with a space
COMPS = ['a', 'b', 'ab', 'a.b', 'x-1', 'data', 'served', 'w1', 'aa', 'A', 'Served', '..', '.',
         'l' * 300, 'w 1']


def rand_path(rng, absolute=True):
    n = rng.randint(0, 5)
    s = ('/' if absolute else '') + '/'.join(rng.choice(COMPS) for _ in range(n))
    r = rng.random()
    if r < 0.15:
        s += '/'                                   # trailing slash
    elif r < 0.25 and s:
        k = rng.randint(0, len(s))
        s = s[:k] + '/' + s[k:]                    # a doubled or inserted slash
    elif r < 0.30:
        s = rng.choice(['/', '', '//', '///', 'a', 'a/'])
    return s


def unit(path):
    jp = load(path)
    rng = random.Random(2075)
    bad = []
    # deny_hit, both modes, 400 random deny lists x 60 queries
    cases = mism = 0
    for _ in range(400):
        deny = [(rng.choice(['served', 'barred', 'deny']), rand_path(rng, rng.random() > 0.05))
                for _ in range(rng.randint(0, 25))]
        c = jp.Classifier(deny, [], None)
        qs = [rand_path(rng, rng.random() > 0.05) for _ in range(50)] + \
             [pre for _, pre in deny][:10]
        for q in qs:
            for anc in (True, False):
                cases += 1
                a, b = c.deny_hit_linear(q, anc), c.deny_hit(q, anc)
                if a != b:
                    mism += 1
                    bad.append(('deny_hit', deny, q, anc, a, b))
    # the same entries in other orders: first-match-by-order must follow the order
    for _ in range(200):
        deny = [(rng.choice(['served', 'barred']), rand_path(rng)) for _ in range(rng.randint(2, 12))]
        qs = [rand_path(rng) for _ in range(20)] + [pre for _, pre in deny]
        for _ in range(3):
            rng.shuffle(deny)
            c = jp.Classifier(list(deny), [], None)
            for q in qs:
                for anc in (True, False):
                    cases += 1
                    a, b = c.deny_hit_linear(q, anc), c.deny_hit(q, anc)
                    if a != b:
                        mism += 1
                        bad.append(('deny_hit-order', deny, q, anc, a, b))
    print('UNIT deny_hit cases=%d mismatches=%d' % (cases, mism))

    # text_deny: random texts built from the entries' own spellings and noise
    class Stub(object):
        pass
    cases = mism = 0
    noise = ['"', "'", ' ', '\n', '\\\n', 'x', '=', '(', '/', '//', 'ab', 'served/', '.']
    for _ in range(400):
        deny = [(rng.choice(['served', 'barred', 'deny']), rand_path(rng, rng.random() > 0.1))
                for _ in range(rng.randint(0, 25))]
        for _ in range(30):
            parts = []
            for _ in range(rng.randint(0, 12)):
                r = rng.random()
                if r < 0.4 and deny:
                    e = rng.choice(deny)[1]
                    k = rng.randint(0, len(e))
                    parts.append(e[:k] if rng.random() < 0.5 else e)   # truncated or whole
                elif r < 0.7:
                    parts.append(rand_path(rng))
                else:
                    parts.append(rng.choice(noise))
            text = ''.join(parts)
            res = []
            for meth in (jp.Precheck.text_deny_linear, jp.Precheck.text_deny):
                s = Stub()
                s.deny, s.notes = deny, []
                s.small_no = s.notes.append
                res.append((meth(s, 'w', text), s.notes))
            cases += 1
            if res[0] != res[1]:
                mism += 1
                bad.append(('text_deny', deny, text, res[0], res[1]))
    print('UNIT text_deny cases=%d mismatches=%d' % (cases, mism))

    # dev_of: random mount tables (repeated mount points: the LAST wins)
    cases = mism = 0
    for _ in range(400):
        mt = object.__new__(jp.MountTable)
        mt.mounts = [(rand_path(rng), (rng.randint(0, 3), rng.randint(0, 3)))
                     for _ in range(rng.randint(1, 15))]
        for _ in range(40):
            q = rand_path(rng, rng.random() > 0.05)
            cases += 1
            a, b = mt.dev_of_linear(q), mt.dev_of(q)
            if a != b:
                mism += 1
                bad.append(('dev_of', mt.mounts, q, a, b))
    print('UNIT dev_of cases=%d mismatches=%d' % (cases, mism))
    for b in bad[:5]:
        print('MISMATCH %r' % (b,))
    return 1 if bad else 0


# ───────────────────────────── gen ─────────────────────────────

def sha(p):
    with open(p, 'rb') as f:
        return hashlib.sha256(f.read()).hexdigest()


def gen(out, nfiles, nrows, plants):
    rng = random.Random(2075)
    out = os.path.abspath(out)
    lane = os.path.join(out, 'lane')
    for d in ('lane/jobs', 'lane/out', 'scr', 'served', 'canon', 'barred-dir'):
        os.makedirs(os.path.join(out, d), exist_ok=True)
    served = os.path.join(out, 'served')
    with open(os.path.join(out, 'barred.txt'), 'w') as f:
        f.write('# synthetic barred list\n%s/barred-dir\n' % out)
    with open(os.path.join(out, 'map.tsv'), 'w') as f:
        f.write('section\tlink_name\tlink_text\trealpath_recorded\thop\tcontent_sha256\t'
                'content_sha_kind\tlatest_source\n')
        for i in range(nrows):
            p = '%s/s%03d/w%d/f%05d.zarr' % (served, i % 400, i % 7, i)
            f.write('LINK\tsite%d\t%s\t%s\tsingle-hop\t\t\tw1\n' % (i, p, p))
        f.write('LINK\tshare\t%s/share\t%s/share\tsingle-hop\t\t\tw1\n' % (lane, lane))
    py = os.path.realpath(sys.executable)
    with open(os.path.join(out, 'conf'), 'w') as f:
        f.write('exclude_nodes = node01,node02\nsmall_cpu_hours_max = 10\n'
                'time_margin_seconds = 300\n')
        f.write('barred_paths = %s/barred.txt\nbarred_paths_sha256 = %s\n'
                % (out, sha(out + '/barred.txt')))
        f.write('served_map = %s/map.tsv\nserved_map_sha256 = %s\n' % (out, sha(out + '/map.tsv')))
        f.write('deny_prefix = %s/canon/\n' % out)
        for a in ('/dev/null', '/usr/', os.path.dirname(py) + '/', out + '/scr/'):
            f.write('allow_prefix = %s\n' % a)
        for s in ('/usr/', '/bin/', '/lib/', '/lib64/', '/etc/', '/dev/', '/app/', '/opt/conda/',
                  os.path.dirname(py) + '/'):
            f.write('system_prefix = %s\n' % s)
        f.write('scratch_prefix = %s/scr/\nmem_guard_name = slurm-mem-guard.sh\n' % out)
    vocab = ['data/x_%d.csv' % i for i in range(300)] + ['cfg/p%d.yaml' % i for i in range(100)] + \
        ['results', 'figures', 'logs/run.log', 'params.json', 'utf-8', 'r', 'w', 'obs', 'var',
         'leiden', 'SAMPLE_A', 'SAMPLE_B'] + ['col_%d' % i for i in range(200)] + \
        ['../ref/g%d.gtf' % i for i in range(50)]
    ndirs = max(1, nfiles // 40)
    for k in range(nfiles):
        d = 'pkg/m%02d' % (k % ndirs)
        os.makedirs(os.path.join(lane, d), exist_ok=True)
        ext = ('.py', '.py', '.py', '.sh', '.R', '.md', '.txt')[k % 7]
        lines = ['# synthetic module %d' % k]
        for j in range(60):
            a, b = rng.choice(vocab), rng.choice(vocab)
            lines.append('v%d = load("%s", %r, "tmp/u%d_%d.bin", "/usr/share/w1/%d")'
                         % (j, a, b, k, j, j % 9))
        with open(os.path.join(lane, d, 'f%04d%s' % (k, ext)), 'w') as f:
            f.write('\n'.join(lines) + '\n')
    expect = []
    if plants:
        P = os.path.join(lane, 'plant')
        os.makedirs(P, exist_ok=True)
        os.makedirs(os.path.join(lane, 'data'), exist_ok=True)

        def put(name, body, want):
            with open(os.path.join(P, name), 'w') as f:
                f.write(body + '\n')
            expect.append(want)
        s1 = '%s/s001/w1/f00001.zarr' % served
        put('t_served.md', 'see %s/x' % s1, 'tracked plant/t_served.md names served prefix')
        put('t_barred.md', 'see %s/barred-dir/y' % out, 'tracked plant/t_barred.md names barred prefix')
        put('t_canon.md', 'see %s/canon/z' % out, 'tracked plant/t_canon.md names deny prefix')
        put('dyn.py', 'm = importlib.import_module(name)', 'plant/dyn.py loads code dynamically')
        put('anc.py', 'root = "%s/"' % served, 'which is an ancestor of served prefix')
        put('unp.py', 'p = "/opt/elsewhere/w1/x"', 'names /opt/elsewhere/w1/x, outside the repository')
        put('repodir.py', 'p = "%s/pkg/m00"' % lane, 'names pkg/m00, a repository DIRECTORY')
        put('rel_share.py', 'open("share/x.csv")', "names 'share/x.csv', which resolves to share/x.csv")
        put('rel_up.py', 'open("../served/s002/w2/f00002.zarr")',
            "names '../served/s002/w2/f00002.zarr', which resolves to")
        put('rel_anc.py', 'os.listdir("../served/s003/w3")',
            "names '../served/s003/w3', which resolves to %s/s003/w3, an ancestor" % served)
        put('abs_dot.py', 'p = "%s/./s005/w5/f00005.zarr/x"' % served,
            'names %s/s005/w5/f00005.zarr/x, which is under served prefix' % served)
        put('rel_codedir.py', 'open("../../served/s006/w6/f00006.zarr")',
            "names '../../served/s006/w6/f00006.zarr', which resolves to %s/s006/w6/f00006.zarr, under"
            % served)
        put('rel_barred.py', 'open("../barred-dir/q")', "names '../barred-dir/q'")
        put('rel_canon.py', 'open("../canon/q")', "names '../canon/q'")
        # LSTAT-tagged: reported only while the distinct in-repo literals stay under the scan's
        # lstat budget (SCAN_FILES_MAX); past it the scan is small=no, fail-closed, and stops lstat-ing
        put('rel_dir.py', 'os.listdir("pkg")', "LSTAT\tnames 'pkg', the repository DIRECTORY pkg")
        put('rel_hl.py', 'open("data/hl.bin")', "LSTAT\tnames 'data/hl.bin', which resolves to data/hl.bin, a file with 2 hard links")
        with open(os.path.join(lane, 'data', 'hl.bin'), 'w') as f:
            f.write('w1\n')
        os.link(os.path.join(lane, 'data', 'hl.bin'), os.path.join(out, 'hl-twin.bin'))
        expect.append('tracked data/hl.bin has 2 hard links')
        os.symlink('%s/s004/w4/f00004.zarr' % served, os.path.join(P, 'lnk'))
        expect.append('tracked symlink plant/lnk -> %s/s004/w4/f00004.zarr is under served prefix' % served)
    with open(os.path.join(lane, 'jobs', 'run.py'), 'w') as f:
        f.write('print("w1")\n')
    open(os.path.join(lane, 'out', '.keep'), 'w').close()
    with open(os.path.join(lane, 'jobs', 'c.sbatch'), 'w') as f:
        f.write('#!/bin/bash\n#SBATCH --job-name=w1 --export=NONE\n#SBATCH --time=0:30:00\n'
                '#SBATCH --cpus-per-task=2\n#SBATCH --mem=4G\n#SBATCH --exclude=node01,node02\n'
                'set -euo pipefail\nulimit -v 4194304\nOUT=out/run_$SLURM_JOB_ID\n'
                'mkdir "$OUT" || exit 3\n'
                'timeout -k 60 600 %s jobs/run.py > "$OUT/log.txt" 2>&1 < /dev/null\n'
                'rc=$?\necho "END_MARKER rc=$rc"\nexit $rc\n' % py)
    g = ['git', '-C', lane, '-c', 'user.email=t@example.invalid', '-c', 'user.name=t']
    subprocess.check_call(['git', 'init', '-q', lane])
    subprocess.check_call(g + ['add', '-A'])
    subprocess.check_call(g + ['commit', '-qm', 'init'])
    if plants:
        # untracked, after the commit: an untracked hard link and untracked code beside tracked code
        with open(os.path.join(lane, 'scratch.bin'), 'w') as f:
            f.write('w1\n')
        os.link(os.path.join(lane, 'scratch.bin'), os.path.join(out, 'scratch-twin.bin'))
        expect.append('untracked scratch.bin in the repository has 2 hard links')
        with open(os.path.join(lane, 'plant', 'extra.py'), 'w') as f:
            f.write('x = 1\n')
        expect.append('plant/extra.py')
    with open(os.path.join(out, 'expect.txt'), 'w') as f:
        f.write('\n'.join(expect) + ('\n' if expect else ''))
    print(lane)
    return 0


# ───────────────────────────── run ─────────────────────────────

def run(path, mode, outfile, argv):
    jp = load(path)
    if mode == 'reference':
        jp.Classifier.deny_hit = jp.Classifier.deny_hit_linear
        jp.Precheck.text_deny = jp.Precheck.text_deny_linear
        jp.MountTable.dev_of = jp.MountTable.dev_of_linear
    elif mode != 'indexed':
        raise SystemExit('mode must be reference or indexed')
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = jp.main(argv)
    with open(outfile, 'w') as f:
        f.write(buf.getvalue())
    return rc


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[0] == 'unit':
        sys.exit(unit(a[1]))
    if a[0] == 'gen':
        sys.exit(gen(a[1], int(a[2]), int(a[3]), '--plants' in a))
    if a[0] == 'run':
        sys.exit(run(a[1], a[2], a[3], a[4:]))
    raise SystemExit(__doc__)
