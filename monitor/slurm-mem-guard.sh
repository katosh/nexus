#!/bin/bash
# monitor/slurm-mem-guard.sh — a PER-PROCESS memory limit (RLIMIT_AS) set to
# `--mem`, PROVEN to fire, for a Slurm job on a cluster that does not enforce
# `--mem`. It does not bound a multi-process job's total (see below).
#
# WHY. Here Slurm enforces neither `--mem` nor `--time` (a 12G job was measured
# using 457 GiB), so a job bounds itself with `ulimit -v`. Lanes hand-rolled
# the fire test, and the common shape counts ANY non-zero rc of an over-limit
# allocation as "the guard fired": a missing interpreter (127), a crash (139),
# a bad flag (2) all PASS it. Here, "fired" means ONE specific signature: the
# interpreter ran, the allocation raised MemoryError, and it said so on stdout
# with a dedicated rc. Anything else is INCONCLUSIVE, never a pass.
#
# WHAT IT DOES NOT BOUND — read this before relying on it. `ulimit -v` sets
# RLIMIT_AS, which is PER PROCESS: every process in the job inherits the SAME
# N KiB limit, each one separately. It does NOT bound the job's TOTAL. A job
# that runs several processes at once (a worker pool, `xargs -P`, background
# jobs, multiprocessing) can use up to N KiB in EACH of them. Measured on this
# host: two children under a 2048 MiB guard each held 1536 MiB at the same
# time, about 3 GiB in total, with no MemoryError. A multi-process job
# therefore STILL NEEDS an RSS watchdog over its whole process tree (summing
# every descendant's RSS) to stay within --mem. This helper alone is enough
# only for a job whose memory is held by ONE process at a time.
#
# Usage (inside the job, by absolute path). PER-PROCESS limit only: it does
# not bound a multi-process job's total, which still needs an RSS watchdog.
#   slurm-mem-guard.sh --mem-kb N [--python /abs/python3] [-- cmd args…]
#   slurm-mem-guard.sh --mem-kb N --check [--python /abs/python3]
#
#   --mem-kb N   the PER-PROCESS limit in KiB, normally --mem (8G is 8388608). Sets `ulimit -v N`
#                for this process, proves it, then EXECs `cmd` under it.
#   --check      do not set a limit: prove the one this shell ALREADY has
#                (it must be set and <= N). For a job body that ran
#                `ulimit -v` itself: a child inherits the limit, so a plain
#                call checks the caller's.
#   --python P   the interpreter used by both arms (default /usr/bin/python3;
#                under --export=NONE give an absolute path).
#
# Both arms run the same tiny program with the same interpreter:
#   CONTROL  allocates 64 MiB, must print MEMGUARD_ALLOC_OK and exit 0.
#            Proves the interpreter RUNS here, so the fire arm is meaningful.
#   FIRE     allocates N KiB + 64 MiB, must print MEMGUARD_FIRED MemoryError
#            and exit 42. Exact stdout AND exact rc.
#
# Exit codes (clear of the timeout/missing-command set 124-127/137/143):
#   0   guard proven (no command), or the command's own rc after exec
#   2   usage
#   13  the limit could not be set, or (--check) is absent / above N
#   14  CONTROL failed: the interpreter does not run (missing, crashes, …)
#   15  the guard did NOT fire: the over-limit allocation SUCCEEDED
#   16  FIRE arm INCONCLUSIVE: no MemoryError signature (crash, wrong rc, …)
# One `SENTINEL slurm-mem-guard …` line is printed either way. It names the
# limit as `ulimit-v=` (per process), never as a job total.
set -u
mem_kb=""; py=/usr/bin/python3; check=0
while (( $# > 0 )); do
    case "$1" in
        --mem-kb) [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] || { echo "slurm-mem-guard: --mem-kb needs a positive integer (KiB)" >&2; exit 2; }
                  mem_kb=$2; shift 2 ;;
        --python) [[ $# -ge 2 && -n "$2" ]] || { echo "slurm-mem-guard: --python needs a path" >&2; exit 2; }
                  py=$2; shift 2 ;;
        --check)  check=1; shift ;;
        --)       shift; break ;;
        -h|--help) sed -n '/^# Usage/,/^# One /p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
        *) echo "slurm-mem-guard: unknown argument: ${1:0:40}" >&2; exit 2 ;;
    esac
done
[[ -n "$mem_kb" ]] || { echo "slurm-mem-guard: --mem-kb is required" >&2; exit 2; }
(( check && $# > 0 )) && { echo "slurm-mem-guard: --check takes no command" >&2; exit 2; }

if (( check )); then
    cur=$(ulimit -v)
    if [[ "$cur" == unlimited ]] || ! [[ "$cur" =~ ^[0-9]+$ ]] || (( cur > mem_kb )); then
        echo "SENTINEL slurm-mem-guard verdict=no-limit ulimit-v=$cur want<=$mem_kb"
        exit 13
    fi
else
    ulimit -v "$mem_kb" 2>/dev/null || { echo "SENTINEL slurm-mem-guard verdict=no-limit could-not-set=$mem_kb"; exit 13; }
    cur=$(ulimit -v)
    [[ "$cur" == "$mem_kb" ]] || { echo "SENTINEL slurm-mem-guard verdict=no-limit ulimit-v=$cur want=$mem_kb"; exit 13; }
fi

# shellcheck disable=SC2016
prog='import sys
try:
    b = bytearray(int(sys.argv[1]))
except MemoryError:
    print("MEMGUARD_FIRED MemoryError"); sys.exit(42)
print("MEMGUARD_ALLOC_OK"); sys.exit(0)'

c_out=$("$py" -c "$prog" $((64 * 1024 * 1024)) </dev/null 2>/dev/null); c_rc=$?
if [[ $c_rc -ne 0 || "$c_out" != MEMGUARD_ALLOC_OK ]]; then
    echo "SENTINEL slurm-mem-guard verdict=control-failed ulimit-v=$cur python=$py control-rc=$c_rc"
    exit 14
fi
f_out=$("$py" -c "$prog" $(( (mem_kb + 65536) * 1024 )) </dev/null 2>/dev/null); f_rc=$?
if [[ $f_rc -eq 0 && "$f_out" == MEMGUARD_ALLOC_OK ]]; then
    echo "SENTINEL slurm-mem-guard verdict=did-not-fire ulimit-v=$cur fire-rc=0"
    exit 15
fi
if [[ $f_rc -ne 42 || "$f_out" != "MEMGUARD_FIRED MemoryError" ]]; then
    echo "SENTINEL slurm-mem-guard verdict=inconclusive ulimit-v=$cur fire-rc=$f_rc (no MemoryError signature)"
    exit 16
fi
echo "SENTINEL slurm-mem-guard verdict=proven ulimit-v=$cur control=ok fire=MemoryError"
(( $# > 0 )) && exec "$@"
exit 0
