# A8 -- growth guard: what changed inside a VM disk (design, Owner 2026-12-27)

Owner, 27.12: look into the snapshots the way the GUI does and list the files changed inside, also
for datasets "które migawkowane są na innym host niż kolektor lub pracują poprzez qemu na innym
host"; "Tak, przygotuj". Until this package a VM disk's alarm said how much data grew,
never which files (`changes_one` returns nothing for a zvol).

## Change of way before the code (2026-12-27, Owner's "Tak, zacznij listę plików w alarmach strażnika")

**The changed blocks of the pair are read from `zfs send -i @a disk@b`, not two tables from two devices.**
An NTFS file record names its file, folder, size and dates by itself, so the records in the changed
blocks are enough: a file counts when one of its dates falls between the snapshots.

| | table of two snapshots (below) | the pair's stream (chosen) |
|---|---|---|
| host device, `snapdev`, udev, LVM, a restart in the middle | yes: conditions 1 and 2 | none: points 1 and 2 of the ruling have nothing left to protect |
| written on the pool | `snapdev`, twice | nothing |
| root opens the guest's disk | yes, partitions | no; the reader gets a pipe |
| the copy comes later, or snapshots only on the source | a gap | the host that alarms has the pair; a remote source is read over the relation's ssh, as `zfs send -nP` is today |
| cost | the table's size | the pair's size, cut at the run's 60 s |
| lost | | removed files (a freed record keeps its old dates); rename and change are one number; a folder not in the changed blocks is not named |

Lab, PVE 9.3, a zvol pair of 68 MB (8000 files; 2000 rewritten, renamed to `.locked`, dates put
back; 100 changed, 50 and one 60 MiB file new, 30 removed): 0.13 s; 51 new, 2100 changed or renamed,
`.locked` 2000, the right folders, the large file named; the 30 removed are not seen.

Points 3 to 5: the reader runs as uid 65534 without privileges, gets a pipe and nothing else, and
sets itself limits (memory, processor time, no process, no file to open); unknown input is "brak", never zero;
the text says that contents were not checked; the limits and the background of A7 hold.
**The numbers are estimates** (REV-20261227-B47 F2): a record does not say which volume it belongs to, so it
can be counted twice or missed, and the mail says so. A disk written by Windows was read once on
production (27.12, the Owner's word), not compared with the guest's own list.
The Reviewer judges this way in REV-20261227-B47. The sections below stand as the record of the first one.

## Reviewer's ruling (2026-12-27, issue #1383 comment 8128172989): ACCEPTED WITH CHANGES, no code authorized

1. Unattended `snapdev=visible` only after a lab proof that the host activates, assembles or mounts
   nothing from a guest's snapshot, also at boot before the cleanup; host services are not switched
   off globally. Where that cannot be guaranteed: no list on that host. (Trial below.)
2. One lock and one holder lifecycle with the browser. Before the change a lasting record: dataset
   GUID, old value and its source. A visible state that was there before, or another holder, is
   never undone. Recovery after SIGKILL and restart; an unresolved state skips the list and tells
   the operator. Tests: overlaps, an interrupted restore, a renamed or replaced dataset.
3. Root opens only verified snapshot devices, read-only (identity, bounds, partition offset, no
   symlink). The program inherits no other descriptor, has limits on output, memory, I/O and time,
   and all its children are reaped. It fails closed; no raw name reaches a shell or a mail header.
4. "Metadata changed" is worded "content not verified", never unchanged, safe or defragmentation.
   Reused records, hard links and incomplete tables are handled conservatively, partial counts are
   named as partial; unsupported is "unavailable", never zero changes.
5. The alarm goes out on time also after a crash or a timeout. Tests on a real Windows VM's zvol
   snapshots in the lab: not cleanly closed, fragmented, defragmented, hostile, performance.

## Trial of point 1 (lab, 27.12, the Owner's word "Tak, zrób próbę")

A guest disk with traps: LVM, an MD mirror (both halves), swap, a partition with the host's own ESP
file-system ID. Two hosts: PVE 9.3 as installed (LVM's filter rejects `zd*`, no `mdadm`) and
Debian 13 with `lvm2` and `mdadm` added, no filter.

| device visible to the host | PVE | Debian + lvm2 + mdadm |
|---|---|---|
| the copy's own zvol (visible today, without A8) | nothing activated | **LVM volume activated, MD mirror assembled** |
| its snapshot | nothing active | nothing active |
| the snapshot, visible across a restart | nothing active | nothing active, but LVM **tried**: refused only because a snapshot is read-only; a failed unit left |
| a snapshot with the host's ESP ID | **`/dev/disk/by-uuid/<ESP>` points to the guest's partition** | **the same** |
| the last row with the shield | link stays with the host | link stays; no attempt, also after a restart |

No swap was enabled and nothing was mounted in any case. **Without a shield condition 1 is not met on
either host.** The shield is one udev rule for zvol snapshots only, before `60-persistent-storage`:

`SUBSYSTEM=="block", KERNEL=="zd*", ACTION!="remove", PROGRAM=="/usr/lib/udev/zvol_id $devnode", RESULT=="*@*", ENV{UDEV_DISABLE_PERSISTENT_STORAGE_RULES_FLAG}="1"`

- Its cost: `lsblk` no longer shows the partition types of a snapshot, and the GUI's browser reads
  them there (`tui/browse.sh:617`). The browser must read them with `blkid -p` in the same change.
- The browser has the same exposure today, while a person holds a snapshot open.
- Commands run by hand (`vgs`) still see the guest's LVM on a host without the filter.
- **Not tried:** a guest's ZFS pool, `multipath` with a guest that has it, older PVE (6.4 to 8), the
  shield after a restart on PVE, `mdadm` on PVE, a mount by that ID (the link alone was read), the
  copy's own zvol with the ESP ID.

## Invariant

The list only informs. It silences, delays and decides nothing: the alarm goes out as today, and a
missing list is one line with its reason. The guard mounts no file system of the guest, and no root
program of ours reads more of it than the partition table (what the kernel itself reads: "Open", 2).

## Two ways

| | walk (mount both read-only as the GUI does, compare the trees) | table (read the NTFS `$MFT` of both) |
|---|---|---|
| who reads the guest's data | the kernel (`ntfs3`) or root's `ntfs-3g` | one program without privileges |
| mounts | two | none |
| a name, size or date changed | yes | yes |
| contents rewritten, date put back | the change time shows it | only as "metadata changed" |
| only moved on the disk (defragmentation) | not visible | a kind of its own (written, not tested) |
| file systems | NTFS, ext4, xfs | NTFS only |

The `$MFT` is NTFS's own table: one record (1 KiB here) for each file, with name, folder, size,
dates and place on the disk. Equal records are skipped without being parsed.

## Measured (lab, 27.12, prototype not in the repository)

An artificial NTFS image of 200 000 small files (table 195 MiB) and its changed copy: 5000 files
rewritten and renamed to `.locked` with their dates put back, 100 changed, 50 new, 30 removed, 3
rewritten in place with the date put back.

| | lab host, kernel 6.1 | lab host, kernel 7.0 |
|---|---|---|
| table, run as uid 65534 | 0.8 s | 0.3 s |
| walk, `ntfs-3g` | 10.4 s | 10.0 s |
| walk, `ntfs3` | no module | 5.6 s |

- The table gave 5000 renamed with extension `locked`, 100 changed, 50 new, 30 removed. The 3
  rewritten in place came out as "only metadata": the list cannot say their contents changed. The
  same holds for 250 larger files of the 5000: seen as renamed, not as rewritten.
- Random bytes instead of a disk: refused ("not NTFS").
- **Not measured:** a disk written by Windows, a zvol snapshot (plain image files were used), a
  slow disk pool, a real defragmentation, a volume not cleanly closed. The caches were dropped
  with `drop_caches`; that the ZFS cache was then empty was not checked.

## Proposed first: the table, on the host that holds a copy (superseded)

1. Only for a pair that already alarms, on a zvol of this host: the collector's own copy, so where
   the VM runs does not matter. The run's total limits of A7 (60 s, 10 pairs) hold for both kinds.
2. The two snapshots become readable as in the GUI: `snapdev=visible` on the copy under the
   browser's lock and its holder marks, put back when the last holder leaves (the browser already
   allows several at once). This is the only write to the pool.
3. Root finds the partitions from the partition table and opens them read-only. The program gets
   only the open files: uid 65534, no new privileges, no network, limits on memory and time.
4. Its answer is untrusted: counts, three folders, three extensions; cleaned and cut as in A7.
5. The mail adds one line for each NTFS partition, in A7's form. Many files "only moved" is said
   in those words and not as a verdict "defragmentation": a virus can put dates back.

The code should be shared with the browser (steps 2 and 3), not copied from it.

## Not covered: one line with the reason

| the case | why |
|---|---|
| snapshots kept on the source only | with the table: no copy here. With the stream: covered for VM disks |
| BitLocker, an encrypted copy without its key | not readable; the guard never loads a key |
| ext4, xfs, LVM, RAID (Linux guests) | would need the walk, so the kernel reading a possibly hostile disk unattended |
| a database | one large file "changed", nothing more |
| a container's unmounted copy | the list of A7 requires a mounted dataset; a separate small question |

## Path map

| the input | result |
|---|---|
| a snapshot goes away, the device does not appear, a time limit | alarm, "lista zmian: brak (...)" |
| a crafted or damaged table, a loop of folders | the program ends or is stopped; alarm |
| the guard is killed while `snapdev` is visible | the next run puts it back from the browser's record of the old value (to be proved) |
| the host restarts at that moment | the browser's record is in `/run` and is lost: the guard needs its own lasting one |
| a very fragmented table (its map outside record 0) | the prototype refuses; to be read in the code |

## Open before code (of the table; superseded)

1. A measurement on a real Windows disk's copy: the table's size, the time, a defragmented pair. On a
   production collector it changes `snapdev` for a moment: the Owner's separate word.
2. `snapdev=visible` shows the guest's partitions to the host's own tools (udev, LVM), as with the
   GUI today, but unattended. The Reviewer's ruling is asked for this point and for step 3 of the proposal.
3. The program is Python 3, which the GUI needs already. A host without it: "lista zmian: brak (...)".
   The installer (`deploy.sh`) must bring the program with the guard.
