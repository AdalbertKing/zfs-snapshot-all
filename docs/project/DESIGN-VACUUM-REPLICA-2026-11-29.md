# Vacuum replica ("odkurzacz", owner note #42) -- design, 2026-11-29

Owner, 2026-11-29: "Ruszaj z odkurzaczem. Jest mi potrzebny w trzech firmach z małym rpool."

**Case.** One host with a small rpool (512 GB). The source keeps only a short window
(e.g. 24 hourly + 1 daily + 1 monthly). The replica disk must **collect** what the source
drops and keep its own longer grid per family.

**Why today's kinds do not do it.**
- `passive` (`snapget -e -M`) mirrors: it destroys on the disk what left the source.
- `keep = N` carries only the replica's own family, one point per run, and no grid.
- `history = all` carries the families, but nothing prunes them on the disk.

## What it is

```
[replica:<name>]
passive = yes
vacuum  = automated_hourly:48 automated_daily:30 automated_weekly:8 automated_monthly:12 automated_yearly:3
```

- **Copy:** `snapget.sh -e [-R] [-E ...] SRC DST`. That is passive without `-M`: it takes the
  source's newest snapshot and `-I` carries every snapshot in between. Nothing on the disk is
  destroyed because the source lost it.
  - When the source destroyed the common base, the bookmark bridge of snapget.sh (2026-11-11; the `#tgt-` bookmark is lib-zfs-snap.sh `record_send_bookmark`)
    sends `-i` bookmark -> oldest remaining, then `-I` to the newest. No gap is left beyond what
    the source no longer has.
- **Prune on the disk:** only after a successful copy, inside the same media-gate window as
  `keep = N` (W18). There is one `delsnaps.sh [-R] "DST/<src>" "<family>" -M<n>` per family,
  each keeping the N newest of that family. The rc folds into the copy's rc.
- **Families not in the list** are never pruned (kept). The plan names them.
- **Source:** untouched, except the `#tgt-` bookmark snapget already refreshes. No own
  snapshots, no `--source-keep`.
- No engine change: `gen-cron.sh` (parse, validate, emit), `add-replica --vacuum=`, the wizard's
  4th answer, docs pl and en.

## Validation (gen-cron and add-replica refuse)

- `vacuum` needs `passive = yes`. It refuses `keep`, and a `history` other than `all`.
- Every count is a whole number >= 1. A family name matches `[A-Za-z0-9._-]+` (it lands in a
  cron line).
- A family must not be a prefix of another listed one, because delsnaps matches literally
  (`automated_daily` would also catch `automated_daily_x`).

## Path map (lane D, WORKFLOW S5)

1. **What reaches the disk:**
   - the first full copy of the source's newest snapshot;
   - `-I` increments from the common base;
   - the bookmark bridge;
   - nothing else is written by this relation. Prune reads and destroys only `DST/<src>` and
     its children.
2. **Who else makes these names:**
   - The source's own cron tiers make the families.
   - pvesr, vzdump and migration snapshots are kept out by `-E` (as in passive).
   - Manual snapshots on the disk: not in a family, so never pruned. If newer than the base, the
     divergence gate refuses the copy (as today).
   - A rotated disk with the same pool name holds its own history. Each disk collects only what
     the source had while it was plugged in.
3. **State changing between read and act:**
   - Copy and prune run one after the other in one cron line, under the media gate and the
     job lock. A second run of the job is rc 75 (seen live 28.11).
   - The source cannot destroy the snapshot being sent (in-flight hold).
4. **rc != 0, empty, partial:**
   - A failed copy runs no prune.
   - A failed prune makes the run rc != 0 and keeps the rest.
   - An empty family list on the disk destroys nothing.
   - A partial `-R` copy: the datasets that failed prune nothing new, because their newest is
     still the base.
5. **Atomicity of a destroy by name:**
   - The base of the next increment is the newest snapshot on the disk (the last one received).
   - Its family keeps N >= 1 newest, so it is never destroyed. A base in a family not listed is
     never pruned.
   - Crash after the copy and before the prune: the next run prunes.
   - The prune is local to the disk; ssh 255 can only hit the copy (a remote source), which then
     runs no prune.

**Limits, said in the plan and the docs:**
- The job must run more often than the source's shortest window (hourly 24 means a run at
  least every few hours; default hourly). Otherwise those points never reach the disk.
- A disk that was unplugged for a week has a week's gap, filled only by what the source still
  keeps.

## Proof before submission

Lab pve9, loop pools, the generated cron line run by hand. Each step must hold:

1. Source with hourly/daily families. First copy, then the source drops old ones and makes new
   ones.
2. Second run: the disk keeps the dropped ones, the grid prunes per family, and the newest
   (base) stays.
3. The source destroyed the base: the bookmark bridge carries the next run.
4. Negative control: `passive` without `vacuum` destroys the dropped ones (the old behaviour).

## The GUI offers three variants (owner, 2026-11-30)

The vacuum has its own retention, independent of the relation, and the choice is limited:
`automated_daily:10 automated_weekly:8 automated_monthly:` 12, 36 or 60, with `-E automated_hourly
-E automated_yearly` added to the skipped families. `--vacuum=` still takes any grid.

Measured on the lab the same day (pve9, pools on tmpfs, snapget.sh of main 1426b3a5):
- excluded families between the kept ones do not reach the disk, from a common snapshot and from a bookmark;
- an earlier mirror or full-grid vacuum whose newest common snapshot is an hourly one goes on without a full copy;
- the first copy carries one snapshot, the newest that is not excluded; `-H` with `-E` refuses when an
  excluded snapshot comes first;
- under `-R` a dataset holding only excluded snapshots is skipped and the run ends 0 while another one
  is copied; with none left the run ends 1. The plan therefore lists such datasets; one that
  becomes like that later is named by the run (`NOT COPIED: ...`) and is a WARNING in the daily report
  (#50, 2026-11-30).
