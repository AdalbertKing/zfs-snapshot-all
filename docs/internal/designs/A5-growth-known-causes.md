# A5 -- growth guard: known causes of false alarms (design, Owner 2026-12-16)

The Owner asked for a database of false alarms (#A5). It ships with updates to every host. On
suspicion, the guard checks whether a known cause's conditions hold before it sends the alarm.

## Invariant

The guard stays silent about a hot pair only when a check on the host has proved the cause in
the pair's window, and the increment is under that cause's cap. It never assumes a known cause
from a dataset name or a time of day alone.

## Owner's decisions (16.12)

- D1, commands inside customer VMs (`qm guest exec`, read-only event log): YES.
- D2, a proved cause: NO MAIL. A log line and `$STATE/known`.
- D3, who adds a cause: first "only through a release" (A). Later the same day the Owner chose
  "rekord do bazy dopisywany czasownikiem" (a verb, for a future agent that reads the log mails
  and reaches the collectors over VPN: diagnose, report, make the guard immune), working
  "lokalnie od razu, z linią zgłoszenia do repo". So: `zfs-backup.sh growth-known add` writes a
  local file read together with the repository file, and prints the line to report. The
  repository file is still what a release takes to every host.
- D4, collector: no root on the source. The source's root guard checks its own VMs; the
  collector would read that verdict through the existing ssh as the delegated account. NOT IN
  STEP 1 (below).
- Cap: silence only up to a cap. Implemented as a fixed `cap_MiB` per cause in the file, not
  "3x the largest seen before". A cap learned from earlier silenced pairs ratchets: each
  proved pair would raise the next cap.

## Step 1 (REV-20261216-B28)

1. `hostscripts/growth-known.tsv`: id, check, argument, cap_MiB, description. Only the check
   `win-event` exists (log|provider|IDs). The id, check, argument and cap must each match a
   fixed pattern; the description is only printed. A bad line is skipped and named in the
   alarm. Nothing from the file reaches a shell.
2. A hot pair on a local `vm-<id>-disk-<n>` where `qm status` says running, `ostype` is `win*`,
   and a disk of that VM in `qm config` has a `pvesm path` equal to `/dev/zvol/<dataset>`. A
   collector's replica of a source VM is not a disk of any local VM, even when a local VM has
   the same ID. Two storages of one lab host each hold a `vm-111-disk-0` (measured).
   Then `qm guest exec <id> --timeout 60 -- powershell.exe ... Get-WinEvent` with
   StartTime and EndTime set to the pair's two creation times. Measured on PVE (VM 111, lab):
   the result is JSON with `exitcode` and `out-data`; `qm` exits 0 even when the command
   failed; with no agent it exits 255.
3. Anything short of a proof means the alarm goes out as before, with a `[...]` note. That
   covers no answer, 0 events, over the cap, not Windows, VM not here, not this VM's disk, a bad
   line, and a file that is missing or not trusted.
4. Step 1 does not check a replica on a collector (point 2) or a remote entry (U172); their
   alarms are unchanged. A source with no config of its own (U173) has nothing to watch
   (`roots()` returns 0 with no config; read in the code).

5. Verbs (`growth-guard.sh --known-list|--known-add|--known-remove|--diagnose`, called by
   `zfs-backup.sh growth-known list|add|remove|diagnose`). They take no lock, write no state and
   send no mail. `add` checks its fields by the same `known_valid` as the files, refuses an
   existing ID, and replaces the local file in one step (`mktemp` in its directory, `mv`).
   `remove` takes only a local entry. `diagnose` runs the same VM check (`vm_of`) and the
   same queries, then one overview: System and Application events grouped by provider and ID.
6. PowerShell strings are only in single quotes. Windows strips double quotes off a command
   line, and `-Command` joins its arguments with spaces. This was not measured on a Windows
   guest (MANUAL).

## Step 2 (D4, not started)

The source's guard writes its verdicts by pair GUID. A snapshot GUID survives send/receive.
The collector maps a replica dataset to its source through the relation records, and reads
the verdicts as the delegated account (an ACL, as in B03). With no verdict yet, the collector
waits one or two runs before it alarms. Open point: a "snapshots on the source only" source
(U173) has no guard, so there is no verdict to read.
