# Scrub of a replica medium (owner note #29) -- design, 2026-11-29

Owner, 2026-11-29: "30 dni, sam według progu plus przycisk w GUI". Later the same day, about
when it runs: after a good copy, the export waits for the scrub at most 60 minutes, then
pauses it and exports. The next good copy of that disk resumes it.

**Case.** A rotating disk lies in a drawer for weeks. A bad block shows up only at restore.
A scrub reads; on a single-disk medium it repairs nothing (on a redundant pool ZFS may rewrite
damaged blocks). How it behaves on SMR is not measured. On a large USB disk it can take hours, so it cannot
hold every run.

## Lab facts (2026-11-29, a pool on a file on ext4; one try each)

| | pve10, ZFS 2.2.10 | pve14, ZFS 2.1.11 (fleet) |
|---|---|---|
| `scrub -p`, export, import | still "scrub paused", same start date | the same |
| `zpool scrub` after that | resumes where it stopped | the same |
| export while a scrub runs | `pool is busy`, rc 1, pool stays | not decided (the scrub ended in 2 s) |
| `zpool scrub -w` on a running scrub | error "currently scrubbing" | -- |
| waiting | `zpool wait -t scrub` | `zpool wait -t scrub` |

So the gate pauses the scrub before every export. It never relies on export to stop it.

## What it is

In `zfs-media-gate.sh detach`, only on the path that exports (this run imported the pool),
before `bounded_export`:

1. **Due?** The answer comes from the pool's own `zpool status` scan line, not from a state
   file. The disk carries its own last scrub, so two rotating disks under one label do not
   share an answer.
   - "scrub paused": due (resume).
   - "scrub in progress": somebody started it; wait as below.
   - "resilver": not touched.
   - "scrub repaired ... on <date>" older than `MEDIA_SCRUB_DAYS` (30): due.
   - "none requested", "scrub canceled", or a date that does not parse: due. A scrub only
     reads, so a doubt starts one.
   - `MEDIA_SCRUB_DAYS=0` turns it off.
2. **Only after a good copy** (`--engine-rc 0`). A failed run exports at once, as today.
3. **Run:** `zpool scrub POOL` (starts or resumes), then `timeout MEDIA_SCRUB_WAIT zpool wait
   -t scrub POOL` (3600 s).
   - Finished: read "with N errors" from the scan line and the health from `zpool list -H
     -o health POOL`.
   - Timed out: `zpool scrub -p POOL`.
   - A failed start or pause is said and the export still runs. If the export then fails,
     the existing "DO NOT UNPLUG" path speaks.
4. **Record:** `$STATE_DIR/$LABEL.scrub`, one line `<epoch> <state> <errors> <health>`, where
   state is done, paused or failed. It is written by the gate's scrub code only.
5. **Report:** the existing age monitor (`zfs-media-gate.sh age`, already in cron with
   `notify-warn`) reads the record. Scrub errors > 0, a pool not ONLINE after a scrub, or a
   `failed` record give a WARNING verdict, which becomes a [WARNING] in the digest.
6. **GUI button:** the replica's edit window (F6, Enter, `e`) offers "Sprawdź dysk teraz
   (zpool scrub)…" for a removable medium. It runs `zfs-backup.sh scrub-media NAME --yes` in
   the background: gate `attach`, then the gate's `scrub` verb, then `detach`.
   - The `scrub` verb scrubs the imported pool whoever imported it, whatever the date, and
     with `MEDIA_SCRUB_DAYS=0` too, with no time limit (`MEDIA_SCRUB_WAIT=0`). It imports
     and exports nothing.
   - A medium left imported, as on the lab, is scrubbed too. The detach path alone would
     never reach it.

## Path map (lane D, WORKFLOW S5)

1. **What it touches:** only the medium pool of this replica, by name. In `detach`, only
   after the gate proved it ours (`marker_is_ours`). The `scrub` verb takes any imported pool
   of that name. It only reads blocks. No dataset, snapshot or retention change.
2. **Who else acts on that pool:**
   - another run holds it (`running_holder`): detach leaves it alone before this point. The
     `scrub` verb does not check this, so a scrub may run beside a copy. That only reads, and
     it slows the copy;
   - a resilver: not touched;
   - a scrub somebody started by hand: waited for, then paused like ours;
   - the cron job and the udev trigger: one job lock. `scrub-media` takes no job lock; its
     attach and detach go through the gate's run record like any run.
3. **State changing between read and act:**
   - the scan line is read just before the start;
   - a scrub ending between the read and `zpool scrub` makes `zpool scrub` start a new one.
     That is harmless and only reads;
   - a disk pulled during the wait makes `zpool wait` return or hang. It is bounded by
     `timeout`, and the export path then reports as it does today.
4. **rc != 0, empty, partial:**
   - a start that fails: say, record failed, export;
   - a pause that fails: say, export (it may fail busy and say DO NOT UNPLUG);
   - a scan line that cannot be read: due;
   - a status that cannot be read after the wait: record failed.
5. **Atomicity:** no destroy anywhere. The record is written with a temp file and `mv`.
   Losing it only means the next run asks the pool again.

## Round 2 (REV-20261129-B02, CHANGES-REQUIRED on 7ae9f4a4)

- **B1, identity across the wait:** `SCRUB_GUID` is the GUID proved before the scrub (in
  `detach` on the exporting path after the ownership check, just before the scrub; for `scrub-media` the GUID read after its attach, passed
  as `MEDIA_SCRUB_GUID`). Before the pause, the result and the export the pool under the name
  must still have it. If not, or if it cannot be read: no pause, no export, the marker stays, the
  record is `failed`, `<label>.export` says `refused`, rc 2.
- **B2:** only "resilver in progress" is left alone; a finished resilver is due.
- **B3, the outcome outlives the run:** every detach path that ends rc 2 with the pool
  imported writes `<label>.export` (`failed` or `refused`). `age` turns it into a WARNING "DO NOT UNPLUG" while
  the pool is imported. The gate's next import of the medium removes it. `scrub-media` writes
  `<NAME>.scrub-media.log`; its last line is the outcome.
- **Note:** a result without an error count or a health is `failed`, never a clean scrub.

## Round 3 (REV-20261129-B02, design 8cfb8fac, ruled ACCEPTED-WITH-CHANGE)

- **Pin:** the gate's `attach` writes the GUID it accepted to `MEDIA_ATTACH_GUID_FILE`: on
  its own import, the GUID it records in the marker; with a marker of an interrupted run, that
  marker's GUID; on someone else's import, the pool's GUID at that point. `scrub-media` pins
  that GUID, not a later `zpool get`. Empty or not a number: no scrub, no detach, rc 2. In the
  gate, a `MEDIA_SCRUB_GUID` that is set but empty or malformed is refused by `scrub` and by
  `detach` (the marker stays). Unset means a direct call, which pins what is there.
- **Outcome:** `emit` also writes its status word to `MEDIA_OUTCOME`, a file in a private
  directory of this run (`mktemp -d`). "The disk can be unplugged" needs detach rc 0 AND
  `exported`. `left_alone` says "stays imported ... DO NOT UNPLUG", and anything else is rc 2.
  The `zpool list` probe in `scrub_media_run` is gone.
- **Log:** each run gets its own `<NAME>.scrub-media.<run>.log`, created with a PENDING first
  line (noclobber) before anything touches the disk. The GUI calls `scrub-media NAME
  --new-log` first and starts the background run with `--yes --log=PATH`. The run holds the
  log with `flock` and accepts it only while it holds nothing but its PENDING line. No log
  means no run.

## Round 4 (CHANGES-REQUIRED on 12cf227b, local repairs within the ruling)

- **The accepted GUID is carried, not re-read.** With the pool already imported, attach reads
  its GUID once and checks it against `--guids`. Before it publishes the pin, it checks the
  pool under the name is still that disk (`attach_pin_ok`): `check_dataset` and the preflight
  run in between. Our interrupted import needs the marker's GUID to equal it as well. A
  change means rc 2, no pin, nothing exported, and the marker kept. A new import must have a
  readable, allowed GUID, the same as the id it was imported by when there was one. Otherwise
  it is refused (round 5: and not exported).
- **One success status.** Only the success line of `scrub_media_run` ends `SAFE TO UNPLUG.`
  Every other END line, attach busy or failed included, ends `DO NOT UNPLUG THE DISK.` The
  GUI tells the operator to wait for `SAFE TO UNPLUG`.

- **Round 5: no export of an identity that is not proved.** The GUID is read once right after
  the import, before the dataset check. Every export attach makes goes through
  `attach_put_back`: the pool under the name must still be that GUID. A GUID that is
  unreadable, not allowed or not the imported id is never exported. The gate then says DO NOT
  UNPLUG, writes the export record (`age` keeps warning while the pool is imported) and, when
  the disk was imported by id, keeps that id in the ownership marker, so `detach` can export it
  only when that disk is back under the name. The same holds for a new import's dataset refusal, the
  preflight refusal of a new or our interrupted import, and an unwritable marker.
- **Round 5: the initial state too.** The PENDING line ends `DO NOT UNPLUG THE DISK.`; the GUI
  waits for an END line that ends `SAFE TO UNPLUG.`

## Limits

- A run that is killed during the wait leaves the scrub running. The next detach pauses it,
  or the next good copy resumes it.
- After a good copy the job takes up to 60 minutes longer whenever a scrub is due or paused: once a scrub has started, each good copy waits again until it finishes.
