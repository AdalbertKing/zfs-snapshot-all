# A6 -- growth guard: Windows defragmentation as a global known cause (design, Owner 2026-12-19)

Owner, 19.12 (#S5): "uodpornij detektor na to zdarzenie globalnie". Source: three sites. A
scheduled full defragmentation in a Windows guest (`\Microsoft\Windows\Defrag\ScheduledDefrag`)
gave hot pairs of 23 GiB and 39.6 GiB (one VM, one run) and 25 GiB (another VM, a daily pair).
About once a month on each VM. New logical data 0-1 %. The task is now disabled on those three
VMs (Owner); this design is for the fleet.

## Reviewer's ruling (2026-12-19, PR #1756 comment 7856684984): ACCEPTED WITH CHANGE, design only

It does not authorize suppressing any alarm. There is no default global exception until the
Owner accepts the residual.

- **B first.** Report the ScheduledDefrag state per Windows VM: enabled, disabled or unknown.
  Read only. Never disable it automatically. Never imply that turning off all SSD optimization
  or retrim is harmless.
- **A** is opt-in only. It needs M1-M3 and the Owner's explicit S8 acceptance of the coincident
  encryption risk, the cap and the digest change. Before any code for A, the invariant below is
  amended:
  1. The start and the end proof bind to the SAME successful full-defrag run and to the affected
     volume or disk, not merely to the VM plus an event in the window. Any of these alarms,
     never suppresses:
     - an ambiguous or unmapped run, an aborted one;
     - a stale or reused event;
     - a guest-agent error;
     - clock uncertainty.

     M3 shows the volume mapping, or bounds and accepts its absence explicitly.
  2. A stable identity for the pair and the run. The cap is cumulative across all pairs and
     disks of that VM and run. The accounting is durable, atomic and idempotent across a
     restart, a retry and the collector and source paths. No budget or digest line is counted
     twice. Nothing resets when state is truncated.
  3. WAIT only for a positively identified run in progress that overlaps the pair. The deadline
     is fixed from the pair's end, and no new task start or 258 resets it. The pair stays
     pending until the verdict; a failure or timeout alarms at once.
  4. Tests:
     - a retrim with coincident encryption;
     - a full defrag on a different volume;
     - an aborted or rebooted run;
     - an unrelated 258 before or after;
     - a duplicate run or a restart;
     - two disks crossing the cap.
- A proof is evidence of overlap, not evidence that the I/O was caused by defragmentation.
- No REV yet; the implementation gets the normal review.

## Done: a note in the alarm (2027-01-01, Owner: "Tak" to "dopisek o defragmentacji w alarmie")

- Neither A nor B: nothing is withheld, and nothing is reported apart from an alarm. The alarm of a local Windows VM's
  disk quotes the 258 events since the start of the pair and the state and last start of `ScheduledDefrag`. Not asked: a
  VM on a remote source, `--plan`, `--diagnose`.
- Measured on a Windows 10 (PL), 2027-01-01: the text of event 258 names the operation ("defragmentacja" or
  "ograniczenie ponowne") and the volume, one event for each volume and operation. That answers M3 for the event there. M1 is
  open: a text in the guest's language is no language-independent mark. M2 was not measured.

## Invariant (as submitted; amended by the ruling above before A is coded)

The guard stays silent about a hot pair for this cause only when the guest proves that a FULL
defragmentation (not a retrim) ran in the pair's window. The run's pairs together must be under
the cap. This VM must have had no other proved defragmentation run in the 14 days before. Every
pair the guard lets through is named in the next digest. It never decides from an event ID alone.

## Why a `win-event` line is not enough (measured, #S5)

The check kind `win-event` exists (`growth-guard.sh` `known_valid`); the repository file has no
such line. The session that measured #S5 proposed one. It would fail as follows:

1. Event `Application|Microsoft-Windows-Defrag|258` is written when an operation ENDS. The first
   pair of a long run (23 GiB, written between the task start 16:16:24 and the snapshot 16:20:01)
   has no 258 in its window.
2. The weekly retrim writes the same ID 258. Only the localized message text says which. With a
   `win-event` line, a retrim in the window "proves" the cause for in-place encryption in the
   same window, up to the cap.
3. The host cannot tell the two apart:
   - both are incompressible; a hot pair already has L/C <= `MAXR` (default 1.10);
   - both have ~0 % new logical data;
   - both read about as much as they write (RRD on one VM: 27.6 vs 27.5 MB/s).

   The proof has to come from the guest.

## Design

- New check kind `win-defrag` in `growth-guard.sh`, and one TAB-separated repository line:
  `win-defrag`, `win-defrag`, `-`, `<cap_MiB>`, `defragmentacja dysku Windows`, `-`.
- Guest query, read only, one `qm guest exec` per VM (same gate as now: running, `win*`, the
  zvol is its disk). It returns:
  - (a) the ScheduledDefrag task's `LastRunTime` and `State`;
  - (b) the 258 events of [t0, now], each with a mark of the operation (M1).
- New state file `$STATE/defrag`: one line per proved pair (VM, run start, t1, L), dropped after
  30 days. The cap and the 14-day rule read it; `$STATE/known` has no L and is cut to 2000 lines.
- Decision per pair (PROVED depends on M1; without a language-independent mark the design
  comes back):
  - PROVED needs all of:
    - a full-defrag 258 in [t0, t1 + 6 h];
    - the task's run started before t1;
    - the run's pairs in `$STATE/defrag` plus this one at most the cap;
    - no other run of this VM in `$STATE/defrag` in the 14 days before.
  - WAIT: the task is `Running` now and started before t1, but no 258 yet. Like a replica's
    `sv=2`: the pair stays unseen and is judged next run. After 6 h without a full-defrag 258,
    it alarms.
  - otherwise: NOT PROVED, so it alarms as today.
- New-data bound: proved only if new logical data <= 5 %. It is fixed in the code for this kind,
  not a TSV column; `min_new_pct` stays a lower bound. Defragmentation does not add data;
  encryption that writes copies does.
- Cap: per run, not per pair (the two pairs of one run were 62.9 GiB). Proposed 64 GiB, from
  three measurements. The Owner sets it.
- Digest: today a proved pair only gets a log line and `$STATE/known` (A5 D2, "a proved cause:
  NO MAIL"). For this cause each proved pair also goes into the existing alert queue as a
  non-urgent note that the digest lists: "defragmentacja w gościu VM <id>: <MiB>". This is a
  departure from D2, the Owner's decision.

## To measure before the code (lab Windows guest; none of this is verified yet)

- M1: a language-independent mark of full defrag vs retrim in event 258: `Properties[]` indices
  on an EN and a PL guest. If there is none, the design comes back to the Reviewer.
- M2: does `Get-ScheduledTaskInfo` show `Running` and `LastRunTime` for the whole run, also
  after a guest reboot mid-run?
- M3: on a multi-volume guest, one 258 per volume, or one for the run?

## Residual risk and the Owner's decision (S8)

- Decision: is a hot pair inside a real monthly full defragmentation allowed through, with a
  digest line? Then encryption in that window, under the cap, is not alarmed. The host sees the
  same I/O for both, so the guard alone cannot close this.
- Options:
  - A: this design;
  - B: keep ScheduledDefrag disabled in the guests, and have `deploy.sh --check-only` report a
    Windows VM where it is enabled. No new known cause, no residual.
- Recommendation: B first, on every host, and A only for guests where the task must stay on. B
  has no residual and needs no M1.
- Meanwhile: the task is off on the three measured VMs. Every other Windows VM alarms on its
  next full defragmentation, as today.

## Path map

- `hostscripts/growth-guard.sh`:
  - `known_valid`: the new kind in its kind list;
  - `known_check`: the new branch;
  - `$STATE/defrag`: write and read, trimmed to 30 days;
  - a PowerShell block next to `ps_window`;
  - WAIT like `sv=2`;
  - the digest note.
- `hostscripts/growth-known.tsv`: the header's list of kinds, one line.
- `zfs-backup.sh growth-known diagnose`: prints the new kind's verdict.
- Option B: `deploy.sh --check-only`, a read-only `qm guest exec` per running Windows VM.
- Tests: `test/alertmail` (stubbed `qm guest exec`):
  - retrim only;
  - full defrag;
  - first pair before 258 (WAIT, then PROVED, or an alarm after 6 h);
  - over the cap across two pairs;
  - a second run within 14 days;
  - new data > 5 %.
- No engine, no retention, nothing destructive: lane Z. It changes what proves an alarm away,
  so this design is the Reviewer's focused check (WORKFLOW S5), before any code.
