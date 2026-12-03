# monitor/job-template/

Data files of the standard Slurm job template (`ng job-new`, `monitor/job-new`, #509).
A job built from the template pins every file here by sha256, so **never edit one in
place**: a change is a new file plus a new floor version in `monitor/job-new`.

| File | What it is |
|---|---|
| `netfb-control.txt` | The control for the template's network-fallback count. Lines 1 and 2 are copied verbatim from lines 2 and 3 of a REAL sandbox job log (dep-manager record job 1000106's frozen 0444 copy, the control source that `tools/make_job.py` pins). Line 1 is the banner the sandbox writes when its network filter falls back to open. Line 3 is a PLANTED near-miss: the banner followed by extra text. The job counts the banner with `grep -cxF` (whole line, fixed string) and must get exactly **1**. A substring count gives 2, and a missing grep or an unreadable file gives no number, so the control fails in all of those cases. |

The job writes no copy of its log anywhere (floor v4, #2133).

The real log the job counts in is
`<sandbox state>/slurm-logs/__abs__<job dir>/slurm-<job id>.log`. The job dir's own
`slurm-<id>.log` is only a symlink to that file, made at the end of the job.

Docs: `docs/reference/job-template.md`.
