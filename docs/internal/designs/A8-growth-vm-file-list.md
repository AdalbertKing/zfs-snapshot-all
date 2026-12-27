# A8 -- growth guard: what changed inside a VM disk (design, Owner 2026-12-27)

Owner, 27.12: look into the snapshots the way the GUI does and list the files changed inside, also
for datasets "które migawkowane są na innym host niż kolektor lub pracują poprzez qemu na innym
host"; "Tak, przygotuj". Design only, no code. Today a VM disk's alarm says how much data grew,
never which files (`changes_one` returns nothing for a zvol).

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

## Proposed: the table, on the host that holds a copy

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
| snapshots kept on the source only | the collector holds no copy; on the source its own guard can later use the same program for its own alarm; the relationship's account gets no new right |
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

## Open before code

1. A measurement on a real Windows disk's copy: the table's size, the time, a defragmented pair. On a
   production collector it changes `snapdev` for a moment: the Owner's separate word.
2. `snapdev=visible` shows the guest's partitions to the host's own tools (udev, LVM), as with the
   GUI today, but unattended. The Reviewer's ruling is asked for this point and for step 3 of the proposal.
3. The program is Python 3, which the GUI needs already. A host without it: "lista zmian: brak (...)".
   The installer (`deploy.sh`) must bring the program with the guard.
