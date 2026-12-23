# A7 -- growth guard: a Windows image backup on a file share (design, Owner 2026-12-23)

Owner, 23.12 (#D14): "warto strażnika nauczyć odporności na ten proces"; "Tak, przygotuj projekt
#D14 teraz". Design only, no code. Every night a Windows computer writes its system image
(`WindowsImageBackup`) to a file share, a container's dataset. It overwrites one 173 GiB `.vhd`
in place, compressed data, no new logical data: the shape of encryption. Three false alarms on
20.12. Switching that copy off is asked for separately; this design is for the next such share.

## Reviewer's ruling (2026-12-23, PR #1815 comment 8004709371): design only, no code authorized

- **Part 1: ACCEPTED**, first, on the Owner's word. The alarm stays unconditional. Time and output
  are bounded over the WHOLE run, not 60 s for each dataset. A failed, cut-off or unknown list is
  reported as unavailable or incomplete. Names are sanitized for mail and log; no shell, mount or
  permission change. Tests: an error, a timeout, unusual names, a later dataset still alarming.
- **Part 2: ACCEPTED WITH CHANGES**, and only after the Owner accepts the residual. Before code the
  contract below is amended:
  1. The entry names ONE existing backup folder in the dataset, not any folder of that name.
  2. Canonical containment and exact snapshot identity; only regular files of the end snapshot, no
     symlink followed, no other dataset or mount entered. A file with a hard link outside the
     folder does not qualify.
  3. Directory `M` is not "only the time changed": owner, permissions, ACL and identity are
     verified as unchanged, or the pair alarms.
  4. The image deleted or renamed, or a companion or catalog file removed: alarm by default. An
     exception for Windows' own cleanup needs evidence. (Measured: the pair at the start of a copy,
     22.12 22:17-23:17, holds 18 removed files and 2 renames in the folder; it was no alarm.)
  5. The three signatures do not show that the image is intact or can be restored.
  6. Tests added: symlink, hard link, directory metadata, deletion, a foreign folder of the same
     name, a cut-off diff, a vanished snapshot, an ordinary file outside. Nothing privileged on production.
- **Cap:** per pair is reasonable, but does not bound the sum. Either a rolling 24-hour total
  derived from it, or the Owner is told plainly that repeated pairs under the cap can hide any amount
  of change inside that folder.

## Invariant (as submitted; the ruling above amends Part 2)

The guard stays silent about a hot pair for this cause only when `zfs diff` of exactly this pair
ended well and EVERY changed object belongs to a Windows image backup (or is a directory above its
folder with only its time changed), the image still has its signatures, and the pair is under the
cap of an entry the operator made for this dataset. One other changed file, one unknown line, an
error or a timeout: the alarm goes out as today.

Unlike the Windows defragmentation proof (#S5, A6) this is no overlap in time: the list names
everything that changed in the pair.

## Measured (production file server, 566 GiB referenced, ZFS 2.1.9; read only, 23.12)

- `zfs diff -H -F` of two snapshots: 0.0 to 4.4 s (1 to 1094 lines), at `nice 19`. No snapshot or
  mount was left behind.
- The span 01:27-02:37 of 20.12, which contains the third alarm pair: one line, the `.vhd`. The
  snapshots of the first two alarm pairs are gone, so their file lists cannot be read any more.
- A prototype of the rule over the 8 spans of 19-23.12 with changes: 2 proved, both with only the
  image folder; 6 alarm, each because of an ordinary file or directory outside it. Of those 6, 3
  hold an image write and ordinary work together: such a pair stays an alarm, by design.
- The image in 4 snapshots, two of them taken during a copy: bytes 0-7 and the first 8 of the last
  512 are `conectix`, bytes 512-519 `cxsparse`.
- Files seen in the folder: `.vhd`, `.xml`, `MediaId`, `GlobalCatalog`, `BackupGlobalCatalog`.
- Pairs written by the copy: 4 466 to 54 726 MiB. Most do not alarm, because their data
  compresses a little more.
- The relationship's account may not run `zfs diff`: "The sys_mount privilege or diff delegated
  permission is needed" (lab, ZFS 2.4.4).

## Part 1 -- what changed, in every alarm of a file dataset (never silences)

For a hot pair of a local, mounted filesystem the alarm line gets: how many files are new,
changed, removed and renamed; the three directories with most of them; the three most frequent
extensions of new and renamed files. The guard runs as root; `nice 19`, limit 60 s. Names stay
escaped as `zfs diff` prints them, are cut to 80 characters and reach no shell. No answer: "lista
zmian: brak (<reason>)", and the alarm goes out just the same. This is the file evidence of the
1.1 scope, item 4 (a). Lists of ransom-note names and extensions are not part of A7.

## Part 2 -- the proof `win-image` (opt-in, one dataset)

Proposed: `growth-known add ID --dataset=DATASET --image-backup --cap=MiB --why=TEXT [--expires=...]`, a local
entry, checked and expiring like an hours entry. The repository file refuses this kind: no
global exception. Checked by the guard on the host that holds the dataset, in this order:

1. The dataset is a local filesystem, mounted, and named by the entry; L is under the cap.
2. `zfs diff -H -F <start> <end>`: rc 0, empty stderr, at least one line, each of a known shape
   (type, kind, absolute path under this mountpoint; a rename has two paths).
3. Files (`F`): the path has a component named exactly `WindowsImageBackup`, and the name is one of
   the five kinds above. A rename must meet this on both sides: `x.vhd -> x.vhd.locked` alarms.
4. Directories: inside that folder anything. Outside it only `M` (a changed time) of a directory
   above the folder. Any other kind (link, device, socket) alarms.
5. At least one `.vhd` is new or changed, and each such image has the three signatures in the END
   snapshot, read as root from `.zfs/snapshot`, 8 bytes each. `.vhdx` was not measured: it alarms.

All five: `znana:<id>` in the log, `state/known` and `pairs.tsv`, no mail. Any other result: the
alarm, with the first reason and the list of Part 1.

Not covered, alarm as today: a remote source's file dataset and a replica (it is not mounted).
No new permission is given to any account, and the format of the source's verdicts does not change.

## Path map

| the input | result |
|---|---|
| `zfs diff` fails, times out, a snapshot goes away meanwhile | alarm, "lista zmian: brak" |
| rc 0 but no line, a cut-off or unknown line | alarm |
| an image write and one ordinary file in one pair | alarm |
| the image encrypted whole, or its first or last block | alarm (signature) |
| the image renamed, a foreign file in the folder | alarm |
| a folder of that name made by an attacker, files moved in | alarm: names, and the rename's other side |
| the entry expired, over the cap, malformed | alarm, as for every entry |

## Residual, for the Owner before Part 2 is coded (S8)

Encryption of the middle of the image only, the signatures and the name left alone, under the cap,
during the entry's life: no mail. The harm is this backup copy; the share's other files are not
touched in such a pair, or it alarms. The older snapshots of the image stay as long as retention
keeps them. An attacker who writes nothing but valid `.vhd` files into that folder is not seen either.

## Tests

- Parser cases on a stubbed `zfs diff`: each row of the map, names with spaces, tabs, a newline
  and non-ASCII characters, several images, a lookalike folder (`WindowsImageBackup2`).
- Real ZFS (lab suite): a file dataset, an in-place overwrite of a sparse `.vhd`, then the same with one
  more file changed, with the image renamed, and with its first block overwritten.
- Negative control: the case of 20.12 alarms on the current guard.

## Asked of the Reviewer

1. Is Part 1 ready to be coded on its own? It changes only the text of an alarm.
2. Is the invariant of Part 2 sufficient for an opt-in entry, given the residual above?
3. Is one cap per pair enough here? #S5 needed a cumulative one because its proof was an overlap
   in time; here every file changed outside the folder alarms whatever its size.
