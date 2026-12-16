# #S3 points 1-2 -- a removable replica knows each of its disks (design, before the code)

Status: accepted by the Owner on 16.12 ("Tak, przyjmuję": the three decisions at the end as
proposed); implemented as REV-20261216-B26. Owner's #S3 (15.12; points 3-5 are in B24/B25),
mock-ups shown 16.12, Owner: "Tak, przygotuj". The Reviewer's answer on the gate part comes in
the first verdict on B26 (WORKFLOW S5: a ruling before code only after a second rejection).

## What is missing today (read from the tree, 16.12)

Every state file of the media gate is per replica label (`STATE_DIR`, zfs-media-gate.sh:226),
not per disk:

- `<label>.last-seen`: when any disk of the replica was last imported (attach, :1817/1830/1913);
- `<label>.current`: when any disk last got a good copy (`mark_current`, :811, from attach's
  skip :1643 and detach :2042/2073);
- `<label>.synced`: `guid=` of the disk that got the last good copy, and the newest source
  snapshot per dataset (`record_write`, :596-613; detach, after `mark_current`);
- `<label>.tree`: per dataset of the medium, `used` and the newest snapshot's creation
  (`record_tree`, :326-340; detach :2083, while imported) -- one reading, of the last disk;
- `medium_size` / `medium_alloc` in `list-replicas`: `zpool list`, only while imported.

In the gate, model and serial are read only in `medium_desc` (:300-315, bounded by
`MEDIA_DESC_TIMEOUT`): attach (:1948) and detach (:2082) print them in a log line and keep
nothing. (zfs-backup.sh reads them too, unbounded, for the free-disk list of `prepare-media`,
:9006-9007.) So the GUI cannot say which disk is in, and `Wykonana` (Done) is the newest copy
on ANY disk (Salamon: 13.12 from disk A while disk B was in and disk B's first copy was running).

## Proposal

### Gate: one record per disk

`<label>.disk.<guid>`. One `key=value` per line, read as data (awk; never sourced). It is written
by a temp file and `mv -f`, as `.rotation` is. The keys:

| key | written | value |
|---|---|---|
| `model`, `serial` | attach, after the GUID check (:1867-1870 / :1654), from the `medium_desc` reading attach already makes (:1948) | `lsblk` of the pool's disk, bounded |
| `seen` | attach, with `.last-seen` | epoch |
| `current` | `mark_current`: the scan GUID on attach's skip path (:1616, :1643), `pool_guid` on detach (:2066, :2073) | epoch |
| `newest` | detach, from the same `zfs list` as `record_tree` | creation epoch of the newest snapshot on this disk |
| `alloc`, `size` | detach, while imported | `zpool list -Hp -o size,alloc` bytes, as list-replicas reads them (zfs-backup.sh:10350) |

Rules:

- A record write never changes the gate's result. A failure is one `note:` line, as with
  `record_tree` today. Attach, detach and the guards around them are not reordered.
- Only the GUID verified by the existing checks is written. A refused identity (wrong medium,
  :1869-1877) writes no record.
- A key that cannot be read is left as it was, never set to 0 or empty.
- Removing a disk from the replica (B25 `Usuń dysk`) leaves its record. The GUI lists only
  GUIDs in `media_guids`, so an old record is never shown and nothing has to be deleted.
- First run after the update: no records yet. `list-replicas` seeds the view from `.synced`
  (`guid=`) plus the mtime of `.current`, which gives "last good copy" for the one disk it
  names. The others read `-` until they are next inserted. Nothing is written by the reader.

### `list-replicas --json`

Two new fields:

- `disks`: one object per GUID in `media_guids`: `guid`, `model`, `serial`, `size`, `seen`,
  `current`, `newest`, `alloc`; missing keys are null. Read from the record files only.
- `here_guid`: the GUID of the disk now in the slot. Free where the probe already reads it:
  `available` (the inline awk on `zpool import`, :10297, when `media_guids` is set) and
  `wrong_medium` (:10308-10311). For `here` (an imported, accepted disk) no GUID is read today:
  one new read-only `zpool get -H -o value guid <pool>`, bounded like the other calls there.

### GUI (F6)

```
Lista
 Replika   Dysk             Zajęte  Wykonana             Przebieg
 replika   XS1000 …K4T2     1%      - (ten dysk: brak)   kopia trwa od 22:26
 replika   brak             -       13.12 22:04 (WD …2627) brak dysku 15.12 22:04

Szczegóły, Dyski
   Dysk          ID puli        Podłączony   Ost. kopia   Najnowsza migawka  Zajęte
 ► XS1000 …K4T2  …8231795016    15.12 22:26  -            -                  1% z 928 GiB
   WD 2627 …     …9568365431    13.12 22:04  13.12 22:04  13.12 22:00        44% z 1,8 TiB
```

- `Dysk` (list): the disk in the slot, by model and the last 4 characters of its serial (no
  record yet: `…<last 4 of GUID>`), or `brak`. Fixed medium: unchanged (`wewnętrzny`).
- `Wykonana`: `current` of the disk in the slot. With no disk in: the newest `current` of the
  replica's disks, with that disk's short name.
- Details: the table above replaces `Dyski  2 po ID puli: ...`. `Nośnik` and
  `Ostatnio podłączony` stay (replica level).
- Runs (point 3's `Dysk` column): not in this package. A run's disk would need the gate to
  print the GUID in a line `job-stats` can read. Proposed as a follow-up, only if wanted.
  Ordered by the Owner on 2026-12-16 ("Rób kolumnę Dysk w zakładce"): REV-20261216-B27.

## Path map (WORKFLOW S5; the gate is a guard path, so it is mapped although nothing is destroyed)

1. Reads: attach's GUID check (:1867-1870, :1654), detach's `mark_current`/`record_tree` block
   (:2039-2083), `list-replicas` (`cmd_list_replicas`, zfs-backup.sh:10200-10429), GUI `render_nosniki` and
   `replica_detail_pairs`.
2. Other writers of the files: none. The record is new, and per GUID one gate process
   imports a disk at a time. Attach holds `<label>.running.lock`. Detach writes before its EXIT
   trap takes that lock (:1986, :663-665), as it already does for `.current`/`.synced`. Two hosts never share `STATE_DIR`.
3. State changes between the reading and the write: the disk is pulled after the GUID check.
   The `lsblk` reading fails or times out, and the record keeps its old model/serial. A record
   says when it was written; it is never a guard.
4. Failure or partial answer: every reading bounded (`MEDIA_DESC_TIMEOUT`). An empty answer
   leaves the key. No read decides import, export, skip or the engine run.
5. No ZFS mutation is added. New reads: the `zpool list -Hp` at detach that `list-replicas`
   already does while imported, and one `zpool get guid` in `list-replicas` for `here`. The
   `lsblk` at attach exists today (`medium_desc`, :1948); only its answer is now kept.
6. Not destructive. Nothing is removed: old records stay.

## Cost

- Gate: about 40 lines (helper shared with `medium_desc`, two write points). `list-replicas`:
  a reader of about 30 lines. GUI: list cell, `Wykonana`, details table, about 80 lines.
- Tests: mediagate (record written on attach/detach, not on refusal, write failure is a note
  and rc unchanged, key kept on an empty reading); zfsbackup (`disks`/`here_guid`, the seed
  from `.synced`); tui (list and table from a fixture with two disks, one in). Negative
  control on the B25 head.
- MANUAL: Salamon's two disks after the release (the records fill at the next insertion of each).

## Decisions for the Owner

1. The disk's name in the GUI is its model plus the last 4 characters of its serial. Proposed:
   no new config key now. An own name ("A", "poniedziałek") would be a `media_names` key set in
   `Dodaj dysk`; it can come later.
2. The `Dysk` column in Runs stays out of this package (follow-up).
3. The `Wykonana` cell with no disk in names the disk the newest copy is on.
