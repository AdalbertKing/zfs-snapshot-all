# #A1 -- a replica copy of a pvesr target sends base -> newest (design, lane D, before the code)

Status: proposal; no code. Owner's #A1 (UWAGI 12q), measured 2026-12-14; Owner asked for this
path map. Code follows only the Owner's acceptance and the Reviewer's answer.

## Measurement (lab .96, ZFS 2.1.11 as on the production host; PVE commands from ZFSPoolPlugin.pm)

- A: our `zfs send -I` of a snapshot the pvesr SOURCE pruned meanwhile -> pvesr's `zfs recv -F`
  on the target fails `cannot receive incremental stream: dataset is busy`, rc 1; the target
  snapshot is left renamed `@recv-<pid>-1`; after our send ends, pvesr's next run rc 0.
- B: the sent snapshots still exist on the source -> pvesr's receive rc 0 during our send.
- So pvesr fails only while a replica sends snapshots its source prunes; with the full history
  (`-I`, days of hourly/daily snapshots, a copy of hours) that is the normal case.

## Invariant

A replica copy whose source dataset is a pvesr target (`is_pvesr_managed`, lib-zfs-snap.sh:545)
sends `-i <common base> <newest>` instead of `-I`, whatever `history` says; other datasets as today.
No hold, no destroy, no receive-side change.

## Path map

1. Reads: the per-dataset pass of `snapget.sh` (replica lines: gen-cron.sh:5051 `-R`, expanded to
   a dataset list, snapget.sh:3616, each through `process_dataset`, :3961); the choice at
   snapget.sh:2664-2667 (`incr_flag`). The bookmark
   branch already sends `-i` (:2678). The full branch (no base, first copy): `-H` (full history
   -R stream, :2683) dropped for a pvesr dataset -> newest only. `-r` (one stream) is no replica path.
2. Other writers of the source dataset: pvesr (`zfs recv -F`, `zfs rollback -r` on error, prunes
   what its source pruned); the package's own snapshots on the collector; another run of the same
   replica (not changed by this design). After the change our stream references only the base
   and the newest snapshot.
3. State changes between the choice and the send: pvesr destroys the base or the newest ->
   our send of that dataset fails, as today (the retry at snapget.sh:3966-3972 covers only runs
   on existing snapshots, `USE_EXISTING_SNAPSHOT=1`).
   Residual: the base itself pruned by the pvesr source during a long copy (the base is the
   last common one; whether it outlives a copy depends on its family's retention) -> conflict as today.
4. The probe fails or answers nothing -> treated as pvesr (`is_pvesr_managed` returns 0 on a failed
   probe) -> `-i`: one run without intermediates, never a hold. Partial answer: the probe greps
   `@__replicate_` in the dataset's own list.
5. No ZFS mutation addressed by name is added; the receive into the medium is the existing one.
6. Not destructive.

## Cost and what is said

- The medium keeps, for pvesr datasets only, the state at each copy, not the snapshots between
  copies (the `history = newest` trade, now forced for them). `history = all` on such a replica
  is said: the run log per dataset and add-replica's existing pvesr warning (zfs-backup.sh:9749).
- Tests: snapget/cron fixtures with an `@__replicate_` source: `-i` chosen, `-H` dropped, a
  non-pvesr sibling still `-I`; probe failure -> `-i`. Live check on .96 (scenario A repeated:
  pvesr rc 0 during the copy): MANUAL until run.
