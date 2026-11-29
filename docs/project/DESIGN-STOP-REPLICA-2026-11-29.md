# Stopping a hung replica run (owner note #46b) -- design, 2026-11-29

Owner, 2026-11-29, choosing from three options: "Przycisk + sam po 6 h". That means a verb
and a GUI button, plus the medium monitor stopping the run by itself after 6 hours with no
bytes written (the CRITICAL threshold), with an [ALERT].

**Case.** A customer's pve0, 27.11:
- the `weekly-rotate` replica sent from a pvesr target to a medium that had stopped writing;
- the snapshot being sent could not be destroyed ("dataset is busy");
- pvesr 100-0 failed every run for days;
- today the code only reports STALLED (`zfs-media-gate.sh age`: WARNING after 1 h, CRITICAL
  after 6 h) and hints `kill <pid>` (`zfs-backup.sh`, the replica restart warning).

## Lab facts (pve10, ZFS 2.2.10, 2026-11-29, one try)

Two pools on files on ext4. The medium pool was on `dm-linear`, hung with `dmsetup suspend`
during `zfs send | zfs recv`, under a `bash` with a TERM trap like the engine's.

| step | result |
|---|---|
| medium hung | send in `pipe_write`, recv in `cv_wait_common`; `zfs destroy` of the source snapshot: "dataset is busy" |
| TERM to the engine shell only | nothing in 5 s: bash runs the trap only after the foreground pipeline ends |
| TERM to the shell's children (send, recv) | send dies, recv stays until the medium comes back; `zfs destroy` of the source snapshot: rc 0 |
| `dmsetup resume` | recv and the shell end |

So:
- the stop is a signal to the engine's CHILDREN, not to the engine PID;
- it frees the source even while the medium still hangs;
- the engine's own trap runs only when recv returns. It cannot be relied on to release the
  in-flight hold.

## What it is

1. **`zfs-backup.sh stop-replica NAME [--yes]`**:
   - It finds the running engine from its progress record (`"pid":<engine $$>`, state
     `running`, label of this replica), checked against `/proc/<pid>` (cmdline holds
     `snapget.sh`/`snapsend.sh` and `-L NAME`).
   - Without `--yes`: the plan (PID, dataset, bytes, how long without bytes).
   - With `--yes`: TERM to the engine's child processes. After 10 s, KILL to the ones still
     alive, except a process in state D (it cannot die; this is said).
   - Then `release_inflight` for this run's record, which is checked by GUID as today. The
     progress record is marked `interrupted`.
   - It does not export the medium. The job wrapper's detach runs when the engine ends; when
     the medium is gone, the existing "DO NOT UNPLUG" path speaks.
2. **GUI:** the replica's edit window gets "Przerwij bieg" while a run of it is running. It
   shows the plan, then asks Przerwij/Wstecz, with Wstecz as the default.
3. **Automatic:** `zfs-media-gate.sh age` at CRITICAL (6 h with no bytes, `ZFS_STALL_CRIT`)
   runs `stop-replica NAME --yes` once per run. Its verdict line says "stopped by the
   monitor", so the [ALERT] reaches the mail. `ZFS_STALL_STOP=0` turns this off.

## Path map (lane D, WORKFLOW S5)

1. **What it touches:**
   - processes: only the children of one engine PID, proved by `/proc` to be this replica's
     run;
   - the hold: the one hold this run's record names (by GUID);
   - one progress record.
   - No dataset, no snapshot destroy, no pool export.
2. **Who else acts:**
   - the engine itself: its trap runs later. `release_inflight` is safe to run twice, because
     the record and the hold are read again;
   - the next run: `release_stale_inflight` as today;
   - pvesr: it is freed;
   - the GUI and the monitor at once: one lock file per replica around the stop.
3. **State changing between read and act:** the PID is reused after the run ends, so the
   `/proc` start time is compared with the record. A run that ended meanwhile means there is
   nothing to stop, rc 0.
4. **rc != 0:**
   - no record, or a record that is not running: nothing to stop, said, rc 0;
   - a child in state D: said, and the hold is still released (the source is freed by the
     send's death, as measured);
   - `release_inflight` failing: said, rc 1, and the next run retries.
5. **Atomicity:** only signals and the existing hold/record code; nothing is destroyed.

## Measured with the real engine (pve10, 2026-11-29)

Replica `sejf-a` (`hdd/backups` -> `replab`), started by its own cron line. `replab` is a
file vdev, which ZFS would not open through a loop or `dm-linear` device ("cannot open"), so
the stall stand-in was SIGSTOP on `zfs recv -F -s -u` of a new 1.5 GB dataset. A stopped
process ignores TERM, like one in D.

1. **Target the engine, not the job.** In the first try `pgrep` matched `zfs-job.sh`, whose
   command line carries the cron text. TERM to the job's children made the job log
   `END rc=143`, while `snapget` (now PPID 1) went on copying and finished 14 datasets
   `verified`. So the verb finds the engine from the pid in `media/<name>.running`. That pid
   is the inner `sh`, and its child is `snapget.sh`. The verb never signals `zfs-job.sh` or
   the wrappers.
2. With the engine's children TERMed, `zfs send` died and the stopped `recv` stayed. After
   KILL of the `recv`, the engine logged `Transfer failed`. Detach left the pool imported (it
   was already imported), and the job ended `rc=1` within a second.
3. **The in-flight hold stays.** `zfssnapall_inflight` was still on the source snapshot after
   the job ended. `zfs destroy` gave "dataset is busy". So `release_inflight` is required.
4. The progress record ended `state: failed`, and the engine wrote it itself, so the verb does
   not need to mark it. `media/<name>.running` still names the dead pid after the job ends.
   How `age` reads a stale record is not measured.
5. The medium kept a partial receive with a `receive_resume_token` (`-s`). Whether the next
   run resumes it or starts again is not measured.

## Not measured yet

- A real hung medium (USB pulled, or a disk vdev on `dm-linear`), not SIGSTOP.
- A medium that is pulled out (USB), not suspended.
- ZFS 2.1.11 (pve14).
