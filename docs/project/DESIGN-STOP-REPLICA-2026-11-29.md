# Stopping a hung replica run (owner note #46b) -- design, 2026-11-29

Owner, 2026-11-29, choosing from three options: "Przycisk + sam po 6 h". That means a verb
and a GUI button, plus the medium monitor stopping the run by itself after 6 hours with no
bytes written (the CRITICAL threshold), with an [ALERT].

**Case.** A customer's pve0, 27.11:
- the `weekly-rotate` replica sent from a pvesr target to a medium that had stopped writing;
- the snapshot being sent could not be destroyed ("dataset is busy");
- pvesr 100-0 failed every run for days;
- until this change the code only reported STALLED (`zfs-media-gate.sh age`: WARNING after
  1 h, CRITICAL after 6 h); nothing stopped the run.

## Lab facts without the engine (pve10, ZFS 2.2.10, 2026-11-29, one try)

Two pools on files on ext4. The medium pool was on `dm-linear`, hung with `dmsetup suspend`
during `zfs send | zfs recv`, under a `bash` with a TERM trap like the engine's.

| step | result |
|---|---|
| medium hung | send in `pipe_write`, recv in `cv_wait_common`; `zfs destroy` of the source snapshot: "dataset is busy" |
| TERM to the engine shell only | nothing in 5 s: bash runs the trap only after the foreground pipeline ends |
| TERM to the shell's children (send, recv) | send dies, recv stays until the medium comes back; `zfs destroy` of the source snapshot: rc 0 |
| `dmsetup resume` | recv and the shell end |

So:
- the stop is a signal to the engine's DESCENDANTS, not to the engine PID;
- without the engine the source was freed while the medium still hung. With the real engine
  the in-flight hold stays, by its resume policy (measurement below, point 3).

## What it is

1. **`zfs-backup.sh stop-replica NAME [--yes]`**, which calls `zfs-media-gate.sh stop`:
   - It finds the run from the pid in `media/<name>.running`, checked by its `/proc` start
     time (`running_holder`). The engine is that pid's own child whose command line names
     `snapget.sh` or `snapsend.sh`.
   - Without `--yes`: the plan (the run's pid and start time, and what will be signalled).
   - With `--yes`: TERM to the engine first, then to every process under it (recursively). The
     engine's trap runs when the transfer under it ends, marks the progress `interrupted` and
     exits 143. After 10 s (`MEDIA_STOP_WAIT`), KILL to the processes still alive, except one in
     state D (it cannot die; this is said). Then up to 30 s more (`MEDIA_STOP_ENGINE_WAIT`) for
     them all to end, else rc 4.
   - The whole run: after an engine ends, every further engine the same holder starts (the next
     source of the cron line) is stopped the same way, until the holder is gone or at its detach.
     TERM to the engine alone also keeps a `-R` engine from its next dataset. No engine for
     `MEDIA_STOP_IDLE` (30 s), the holder alive and no detach: rc 4, not proved stopped
     (REV-20261130-B01 B2). A restart whose `zfs destroy` after the stopped engine takes longer
     gives that rc 4 as well.
   - Descendants are read only under a process proved by PID and start time; a process once
     proved is followed after it is reparented, one of a reused PID is never adopted (B1).
   - The hold is NOT released (measurement, point 3). The engine keeps its in-flight record
     and its hold after a failed transfer on purpose: they and the medium's receive token
     are how the next run resumes (measured, point 5). The verb names the hold and gives the
     manual `zfs release` for an admin who would rather free the snapshot. The engine writes
     the progress record by itself: `interrupted` after the TERM.
   - It does not export the medium. The job wrapper's detach runs when the engine ends; when
     the medium is gone, the existing "DO NOT UNPLUG" path speaks.
2. **GUI:** the replica's edit window gets "Przerwij bieg" (always shown; with no run going on,
   the verb's refusal is shown instead of a plan). It shows the plan, then asks
   Przerwij/Wstecz, with Wstecz as the default.
3. **Automatic:** `zfs-media-gate.sh age` at CRITICAL (6 h with no bytes, `ZFS_STALL_CRIT`)
   calls the same `stop_run`, on each CRITICAL check (a repeat is harmless). Its line says
   "STOPPED automatically (ZFS_STALL_STOP=0 turns this off)", or why the stop failed, so the
   [ALERT] tells what was done. `ZFS_STALL_STOP=0` turns this off.

## Path map (lane D, WORKFLOW S5)

1. **What it touches:**
   - Processes: only the descendants of one engine PID, the child of the replica's run
     holder (proved by `/proc`).
   - No hold, no record, no dataset, no snapshot destroy, no pool export.
2. **Who else acts:**
   - the engine itself ends the transfer and writes its progress record;
   - the job wrapper runs detach;
   - the next run resumes from the hold and the receive token (`release_stale_inflight` as
     today);
   - the GUI and the monitor at once: no lock. A second stop finds no live
     holder (rc 1), or the holder still there with no engine (rc 3). Signals are idempotent.
3. **State changing between read and act:** the holder's PID is checked by its `/proc` start
   time against the record (`running_holder`). The engine is looked up among the holder's own
   children by its command line, never by a `pgrep` over the whole host. That `pgrep`
   matched `zfs-job.sh` in the first lab run.
   - Pinned (Reviewer FYI on #1405): `age` reads the claim once (`running_claim`: pid, start
     time, since) and its automatic stop passes that "pid start". If another run holds the
     medium by then (the stalled one ended, a new one started), the stop refuses with rc 5
     and signals nothing. The manual stop has no pin; `--expect PID:START` is the pinned
     form for scripts.
   - Every PID is carried with its start time from `/proc` (engine and each descendant) and
     re-read just before TERM, before KILL, and in the wait loops. A PID that now belongs to
     another process is not signalled. Bash has no pidfd, so a reuse in the short window
     between that read and `kill` stays possible.
   - The stall clock is keyed the same way (Reviewer on #1408): `<label>.flow` holds
     `pid:start`, the time of the last change, and the progress signature. A run that reuses
     a PID and shows the same signature starts a new clock, so it never inherits an old 6 h
     stall and its automatic stop. A record in the old format (pid alone) never matches, so
     the clock restarts once after the update.
4. **rc:** 0 stopped; 1 nothing running; 3 the run is not copying now (attach, detach or
   scrub): nothing done; 4 the engine outlived the stop (a child in D: the medium hangs);
   5 pinned stop, and the holder is not the run that was assessed.
5. **Atomicity:** only signals; no state record is written and nothing is destroyed (a stats
   line may be appended).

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
   the job ended, and `zfs destroy` gave "dataset is busy". Reading the code showed that this
   is the engine's resume policy, not a leak. So the stop keeps the hold (step 1).
4. The progress record ended `state: failed` (first form of the stop, which did not
   TERM the engine; now `interrupted`), and the engine wrote it itself, so the verb does
   not need to mark it. `media/<name>.running` still names the dead pid after the job ends.
   How `age` reads a stale record is not measured.
5. The medium kept a partial receive with a `receive_resume_token` (`-s`). **The next run
   resumes it.** Measured later the same evening, after a stop through the GUI: the next
   cron line printed the "resume token contents" with `toname` = the stopped snapshot. That
   resume then failed "out of space", because the lab medium is 960 MiB and the dataset
   1.5 GB.
6. GUI walk (tmux on pve10, the branch's tree): "Stop the run (hung disk)…" on the replica's
   edit card. The plan showed the pid. Back changed nothing (the `recv` was still there).
   Abort gave "DONE: the copy is stopped…" and the job ended `rc=1`; the hold stayed.

## Counterexamples before the submission (2026-11-30, fresh-context agent)

The first form signalled only the engine's descendants. Two counterexamples, both confirmed on
the code: a replica of several sources went on to the next engine after `stop` said rc 0, and one
`-R` engine went on to its next dataset. Measured with the real engine on pve10,
`SM_ONLY=stop ./test/slowmedium/run.sh`, two sources: the new gate 10/0; the old gate 4/6 (it
reported rc 0 while the second source was copying). An empty `--expect` was an unpinned stop; now
it is refused (rc 2).

6. **Resume from a pvesr target.** When the stopped copy read from a pvesr target, the next run
   completes it and then reports FAILED once ("Unanchored": that source is never held, so no
   record carries the point). The run after it was rc 0 (pve10). That is the engine's rule
   (REV-20261128-B01), not the stop's.

## Not measured yet

- A real hung medium (USB pulled, or a disk vdev on `dm-linear`), not SIGSTOP.
- A medium that is pulled out (USB), not suspended.
- ZFS 2.1.11 (pve14).
