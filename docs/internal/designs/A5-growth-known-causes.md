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
   Then `qm guest exec <id> --timeout 120 -- powershell.exe ... Get-WinEvent` with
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
   `zfs-backup.sh growth-known list|add|remove|diagnose`). They take no lock and send no growth
   alarm; they write nothing in `$STATE` beyond what every run creates (the directory, empty
   `cache` and `seen`). Bad `[growth]` settings still alert before any verb runs, as for every
   run. `add` checks its fields by the same `known_valid` as the files, refuses an
   existing ID, and replaces the local file in one step (`mktemp` in its directory, `mv`).
   `remove` takes only a local entry. `diagnose` runs the same VM check (`vm_of`) and the
   same queries, then one overview: System and Application events grouped by provider and ID.
6. The Owner's answer of 16.12 to "what does an immunising entry hold": "dodać do wpisu pole
   minimalny odsetek nowych danych, a do wpisu lokalnego datę ważności".
   - `min_new_pct` (6th column, optional): the least share of new logical data in the
     increment (`logicalreferenced` of b minus a, over L; the measure of #52). It is checked
     before the guest is asked. Below it, or not measured, the cause proves nothing. Reason:
     one update event in the window must not cover an encryption in the same hour; an install
     writes new data, encryption in place rewrites. The second half is the field report's
     reading, not measured on a real attack.
   - Expiry (7th column, local file only): `add` sets it, by default 30 days. An expired entry
     proves nothing; the alarm and `list` say so. The repository file has no expiry: a line
     with one is bad. Reason: a one-off silencing by an agent must not stay for good if
     nobody reports it.
   - `win-update` has `min_new_pct` 40 since the measurement below. 40 is the field report's
     threshold; the share for a cumulative update is still not measured.
7. PowerShell strings are only in single quotes. Windows strips double quotes off a command
   line, and `-Command` joins its arguments with spaces. Measured 2026-12-16 on a production
   Windows 11 guest (PowerShell 5.1, CLR 4.0.30319.42000), read-only, with the guard's own
   strings: the window came back exactly as sent, `FromUnixTimeSeconds` works, the answer is
   `KNOWN=<n>` and `EV|...` lines as parsed.
8. The measurement also showed `win-update` too broad: 615 events 19/43/44 in 30 days, event
   19 two to thirteen times a day. Grouped by title: Store apps (one runtime 63 times, Xbox,
   Store) and Defender definitions (KB2267602); OS updates few (KB5143579, KB5137299,
   KB5135566, the removal tool KB890830, the Defender platform KB4052623). Alone, the cause
   was proved for nearly every daily pair. Fix now: the 40 % floor (Owner: "Zgłoś i popraw").

   Next, a language-independent filter (designed here; built in B29 the other way round, below). Event 19 has four properties:
   title, update GUID, revision, service GUID. Store apps carry service
   `855e8a7c-ecb4-4ca3-b045-1dfa50104289`, Windows Update `9482f4b4-e343-43b6-b170-9a65bc822c77`
   (measured on that guest). Titles are in the guest's language; KB numbers are not. A check
   `win-update-kb`: an event 19 whose service is Windows Update and whose title holds a KB
   number outside a list of frequent small ones (KB2267602 definitions; others only after
   measuring). The list and the service GUID go in the file, as data.

   Built in REV-20261216-B29, changed by a second measurement on that guest (event 19 in 30
   days, by service and KB). The OS updates KB5143579, KB5137299 and KB5135566 came from
   service `8b24b027-1dee-babb-9a95-3517dfb9c552`, not from Windows Update's `9482f4b4-...`, so
   "service is Windows Update" would have missed the very updates that write gigabytes. The
   check is the other way round:
   - a KB in the title is required;
   - the services and KBs listed are left out: the Store, KB2267602 (76 in 30 days), KB890830 and
     KB4052623 (once each, small).

   The exact PowerShell the guard builds counted 3 on that guest for those 30 days: the three OS
   updates.

8. Features of each pair. The Owner asked whether the growth's figures are a signature of the
   process behind it, and said yes to keeping them. Every judged pair of at least
   `min_mib` goes to `$STATE/pairs.tsv`, 12 columns: run, dataset, snapshot, t0, t1, L, C,
   rate, median, change of logical data, verdict, note. One run shares one run id, so a cascade
   over datasets can be counted. Nothing reads the file yet. Later (Owner: "w późniejszym
   etapie"): look for published ransomware signatures, then teach the guard to recognise
   attacks next to the known exclusions.
9. **The guest's answer is one complete JSON document** (REV-20261216-B28 F1, class repeated).
   Invariant: a known cause silences an alarm only when `qm`'s answer, read by a real JSON
   parser, says that the command ended with success, and its whole stdout is the count.
   Every other answer keeps the alarm. Path map:
   1. `guest_ps`: `qm guest exec` stdout only goes to `KQ_RAW`, stderr to `KQ_ERR` (note text
      only), the exit of `timeout`/`qm` to `KQ_RC`. If `KQ_RC` is not 0, there is no proof.
   2. `guest_out`: `python3` reads `KQ_RAW` on stdin with `json.loads`. An `object_pairs_hook`
      refuses a duplicate key at any depth, `parse_constant` refuses NaN and Infinity, and
      `json.loads` refuses trailing data and a cut-off document.
   3. The top level must be an object. `exited` must be the integer 1 and `exitcode` the integer
      0: `true` and `"0"` are refused. `out-data` must be a string. `signal` must be absent. Any
      `*-truncated` key must be absent or false.
   4. It prints `out-data` and exits 0. Any exception, a non-zero exit or a missing `python3`
      means no proof: the alarm, noted "brak odpowiedzi".
   5. `cause_count` takes the count only when the whole `out-data` is `KNOWN=<1-7 digits>`
      plus the line end. `diagnose` reads its `EV|` lines from that `out-data` only. No line
      pattern on `KQ_RAW` decides anything: the round-2 greps go.
   `python3`: PVE 8.4 and 9.3 via `libpve-storage-perl`. Regressions: the Reviewer's cut-off
   object, duplicate `exitcode`/`exited`, `true`/`"0"`, trailing data.

## Step 2 (D4, REV-20261216-B30)

Built in REV-20261216-B30. The Owner chose route A and a wait of one run ("Droga A",
"Tak, 1 bieg"; `OWNER-DECISIONS.md` 2026-12-16). Measured on the lab first: a pull source
(.98) has no `jobs.*.conf`, so its guard judged nothing (`roots`, U173). The first sketch
(read the source's normal verdicts) would have found none.

**Source** (every host with `alert = on`, every run, with or without a config; no alarm mail, a
failure to judge goes into the error mail):
1. Each local zvol `vm-<id>-disk-<n>` that is a disk of a running Windows VM here (`vm_of`).
   For every consecutive pair of its snapshots from the last two days, whose end GUID has no
   verdict yet:
   - L comes from `zfs send -nP -i`, through the same cache as the main loop;
   - `small` when L < `min_mib`;
   - else `known:<id>` when `known_check` proves a cause (with that cause's cap and least
     share of new data);
   - else `none`.
2. These verdicts go to `/var/lib/zfs-growth-verdicts/verdicts.tsv`, mode 0644, written to a
   temporary file and renamed. The directory is root's own, 0755, and is checked on every run.
   It is not `/var/lib/zfs-snapshot-all`, which is 2775 for group `zfsalert`: that group holds a
   non-root account, which could forge a verdict (found by the adversarial pass). The guard
   writes the file after the alarm mail. It writes only with `alert = on`, because `off` stops
   the guard at once. The first line is `# ran <epoch>`. Each verdict line holds: end
   GUID, start GUID, dataset, verdict, L, cap, min_new, end time. Lines are kept for 8 days.
   - 0644: the file holds zvol names, snapshot GUIDs and cause ids. `zfs list` already shows
     names and GUIDs to any local user.

**Collector** (a hot pair of a local zvol `vm-<id>-disk-<n>` that is no VM disk here):
3. `zfs-backup.sh growth-verdicts` reads each relation record field by field, never sourced.
   It loads the relation's connection (`load_client_and_connection`: account, key, pinned host
   key) and runs `cat` of the file through the pair gate, as the relation's own account. That is
   the existing pattern of `fetch_committed_scope`, so there is no root on the source (D4).
4. The relation is the ACTIVE record whose `MANAGED_DATASETS` holds the dataset or a parent of
   it. Snapshot GUIDs survive send/receive.
   - Walk back from the pair's end GUID along the start GUIDs to the pair's start GUID. Every
     link's source dataset name must end the replica's name (`.../<source name>`), and its
     verdict must be
     `small` or `known`; at least one must be `known`.
   - The collector's own L must be under the smallest cap of those links.
   - The collector's own share of new data must be at least their largest min_new.

   Then the cause counts as proved: no mail, and the log line and `$STATE/known` name "werdykt
   źródła".
5. Otherwise:
   - if the source ran (`# ran`) at or after the end snapshot's time, the alarm goes now;
   - if it has not run since, the pair waits one run (`$STATE/defer`, by end GUID, not marked
     seen), then alarms with "brak werdyktu źródła";
   - no relation, an unreadable file or an ssh failure: the alarm goes now, with the reason.

   A "snapshots on the source only" relation (U172, a remote entry) stays as it is: alarm.

Remaining risk:
- Whoever is root on the source can write the file and silence the collector. That needs host
  root, not a guest; the cap bounds it.
- A `none` written after a failed guest query is never judged again (kept 8 days). The
  collector alarms at once on it, so it fails closed.

## Step 3 (REV-20261217-B31)

Owner 2026-12-17 ("Tak, rób paczkę", "Akceptuję"), after the first nights with `alert = on` on
two production hosts: a Windows VM whose nightly SQL backup is a named instance, and a Linux
container (a Samba file share) that receives nightly archives. Neither could be silenced.

1. `win-event`: the provider may hold `$`. A named SQL Server instance logs as
   `MSSQL$<instance>`. The provider goes into a single-quoted PowerShell string through
   `qm guest exec`, with no shell in the guest, and PowerShell does not expand `$` in single
   quotes. A quote stays refused.
2. `dataset-hours`, argument `DATASET|HH-HH` (`00`..`24`, start before end). A pair of that
   dataset whose start and end lie inside those hours of one local day, with L under the cap,
   is a known cause. `min_new_pct` applies as for the other checks. No guest is asked, so the
   check works for any dataset, a container included.
   - Round 2 (Reviewer F1, F2): the bounds are compared in seconds. An end at exactly 24:00
     (the next day's 00:00:00) is inside `..-24`. Bad or reversed timestamps fail closed. The
     entry needs a finite expiry on load as on add, so a hand-written line without one is bad.
   - Local only. A dataset name belongs to one host, so the line is bad in the repository file
     and `add` prints nothing to report. `add` refuses a dataset this host does not have.
   - Rejected alternatives: switching the guard off for a dataset (a file share is the first
     target of encryption) and a per-dataset `factor` (it would weaken the guard all day).
   - On a collector a VM replica that the entry does not prove keeps the B30 path.
3. `diagnose` printed `${L:+..}${L:-..}`, which prints both when L is set. It now prints each
   value once. It shows the largest pair of the dataset in the last 8 days from `pairs.tsv`,
   which helps choose a cap, and judges hours entries for a dataset that is no VM disk.

Remaining risk: encryption that runs inside the window and stays under the cap is not mailed.
That is the price of the entry. The cap and the hours bound it, and the entry expires.
